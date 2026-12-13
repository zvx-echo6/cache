import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../../app/lib/files.dart' show writeStringAtomicSync;
import '../../../app/lib/weather/alert_policy.dart';
import '../../../app/lib/weather/alert_preferences.dart';
import '../../../app/lib/weather/alert_source_view.dart';
import '../../../app/lib/weather/place_alert_rule.dart';
import '../../../app/lib/weather/watch_place.dart';
import '../../../packages/cache_search/lib/src/errors.dart';

/// A notification session belongs to the user running Cache. System services do not
/// inherit that user's login environment; the user bus lives in their runtime directory.
class DesktopNotificationBus {
  const DesktopNotificationBus();

  Future<String?> _call(String method, List<String> args) async {
    if (!Platform.isLinux) return null;
    try {
      final status = await File('/proc/self/status').readAsString();
      final uid = RegExp(r'^Uid:\s+\d+\s+(\d+)', multiLine: true).firstMatch(status)?.group(1);
      if (uid == null || uid == '0') return null;
      final result = await Process.run('/usr/bin/busctl', [
        '--address=unix:path=/run/user/$uid/bus', '--auto-start=no', '--timeout=3s', '--', 'call',
        'org.freedesktop.Notifications', '/org/freedesktop/Notifications', 'org.freedesktop.Notifications', method, ...args,
      ]);
      return result.exitCode == 0 ? result.stdout as String : null;
    } on FileSystemException {
      return null;
    } on ProcessException {
      return null;
    }
  }

  Future<bool> available() async => await _call('GetServerInformation', const []) != null;

  Future<bool> show(NewAlert alert, AlertDelivery how, Uri? origin) async {
    final capabilities = await _call('GetCapabilities', const []);
    final body = const HtmlEscape().convert(alert.body);
    final link = origin != null && (capabilities?.contains('"body-hyperlinks"') ?? false)
        ? '\n<a href="${const HtmlEscape().convert(desktopAlertLink(origin, alert))}">Open alert in Cache</a>' : '';
    return await _call('Notify', [
      'susssasa{sv}i', 'Cache', '0', 'dialog-warning', alert.title, '$body$link', '0', '2',
      'urgency', 'y', alert.serious ? '2' : how == AlertDelivery.silent ? '0' : '1',
      'suppress-sound', 'b', how == AlertDelivery.silent ? 'true' : 'false', '-1',
    ]) != null;
  }
}

Uri? localAlertOrigin(Object? value) {
  final uri = value is String ? Uri.tryParse(value) : null;
  if (uri == null || !{'http', 'https'}.contains(uri.scheme) || !{'localhost', '127.0.0.1', '::1'}.contains(uri.host) ||
      uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment || (uri.path.isNotEmpty && uri.path != '/')) {
    return null;
  }
  return Uri.parse(uri.origin);
}

String desktopAlertLink(Uri origin, NewAlert alert) => '${origin.origin}/#cachealert=${Uri.encodeComponent(alert.payload)}';

typedef DesktopNotice = Future<bool> Function(NewAlert alert, AlertDelivery how, Uri? origin);
typedef _Delivery = ({NewAlert alert, AlertDelivery how});

/// Selects the same alerts as the phones from the current stored feeds, with the
/// person's settings on this server. Timer and foreground checks share one in-flight run.
class DesktopAlerts {
  DesktopAlerts({required this.support, required this.enabledFile, required this.available, required this.show});

  final Directory support;
  final File enabledFile;
  final Future<bool> Function() available;
  final DesktopNotice show;
  Future<int>? _checking;
  ({String token, DateTime expires, List<_Delivery> notices})? _claim;

  bool get enabled => enabledFile.existsSync();
  File get _history => File('${enabledFile.parent.path}/desktop-alerts-told.json');
  File get _browserHistory => File('${support.path}/alerts_told.json');

  Future<Map<String, Object?>> state() async => {'enabled': enabled, 'available': await available()};

  Future<Map<String, Object?>> setEnabled(bool value, {Uri? origin}) async {
    if (value && !enabled) {
      if (!await available()) throw const CacheSearchException('unavailable', 'Sign in to the Linux desktop to receive notifications.');
      enabledFile.parent.createSync(recursive: true);
      _write(_history, _mergeHistory(_readHistory(_history), _readHistory(_browserHistory)));
      _write(enabledFile, {'origin': origin?.origin});
    } else if (!value && enabled) {
      enabledFile.deleteSync();
      _claim = null;
      await _checking;
      _write(_browserHistory, _mergeHistory(_readHistory(_history), _readHistory(_browserHistory)));
    }
    return state();
  }

  static void _write(File file, Object value) {
    writeStringAtomicSync(file, jsonEncode(value));
  }

  static Object? _read(File file) {
    if (!file.existsSync()) return null;
    return jsonDecode(file.readAsStringSync());
  }

  static List<Object?> _readHistory(File file) {
    // Older browsers keep a backup for recovery. If both versions are unreadable,
    // show alerts still in force once instead of missing one.
    for (final f in [file, File('${file.path}.bak')]) {
      try {
        final list = _read(f);
        if (list is List) return list.cast<Object?>();
      } on FormatException {
        continue;
      } on FileSystemException {
        continue;
      }
    }
    return [];
  }

  static List<Object?> _mergeHistory(List<Object?> existing, List<Object?> incoming) {
    final result = <String, Object?>{for (final item in [...existing, ...incoming]) jsonEncode(item): item}.values.toList();
    return result.length > 500 ? result.sublist(result.length - 500) : result;
  }

  Future<int> check(Map<WatchPlace, List<AlertSourceView<AlertSource>>> Function() readViews, DateTime now) {
    if (!enabled || _hasClaim(now)) return Future.value(0);
    return _checking ??= _deliver(readViews, now).whenComplete(() { _checking = null; });
  }

  bool _hasClaim(DateTime now) {
    if (_claim case final claim? when now.isBefore(claim.expires)) return true;
    _claim = null;
    return false;
  }

  // The first tab with notification permission reserves the notices. The timer can
  // take over after a tab closes without confirming delivery.
  Future<Map<String, Object?>?> claim(Map<WatchPlace, List<AlertSourceView<AlertSource>>> Function() readViews, DateTime now) async {
    var active = _checking;
    while (active != null) {
      await active;
      active = _checking;
    }
    if (!enabled) return null;
    if (_hasClaim(now)) return {'notices': []};
    final notices = _fresh(readViews, now);
    final token = '${now.microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 30)}';
    if (notices.isNotEmpty) _claim = (token: token, expires: now.add(const Duration(seconds: 30)), notices: notices);
    return {'token': token, 'notices': [
      for (final d in notices) {
        'title': d.alert.title, 'body': d.alert.body, 'payload': d.alert.payload,
        'quiet': d.how == AlertDelivery.silent, 'extreme': d.alert.extreme,
      },
    ]};
  }

  bool acknowledge(Object? token, Object? shown) {
    final claim = _claim;
    if (claim == null || token != claim.token || shown is! List) return false;
    _claim = null;
    _remember([for (final i in shown.whereType<int>().toSet()) if (i >= 0 && i < claim.notices.length) claim.notices[i].alert]);
    return true;
  }

  void _remember(List<NewAlert> alerts) {
    if (alerts.isEmpty) return;
    _write(_history, _mergeHistory(_readHistory(_history), [
      for (final a in alerts) ...[...a.allAddresses, ...a.marks, for (final told in a.told) told.toJson()],
    ]));
  }

  List<_Delivery> _fresh(Map<WatchPlace, List<AlertSourceView<AlertSource>>> Function() readViews, DateTime now) {
    final preferences = (_read(File('${support.path}/preferences.json')) as Map?) ?? {};
    final ruleMap = (_read(File('${support.path}/$kPlaceAlertsFile')) as Map?) ?? {};
    final choice = preferences['popUpFor'] == null && preferences['alertPopups'] == false
        ? PopUpFor.none : PopUpFor.byName(preferences['popUpFor']);
    final hours = preferences['quiet'];
    final quiet = hours is Map ? QuietHours(
      on: hours['on'] != false,
      from: ((hours['from'] as num?)?.toInt() ?? 22 * 60).clamp(0, 1439),
      to: ((hours['to'] as num?)?.toInt() ?? 6 * 60).clamp(0, 1439),
    ) : const QuietHours();
    final history = _readHistory(_history);
    final alerts = pickNewAlerts(readViews(), history.whereType<String>().toSet(),
      rules: (id) => PlaceAlertRule.fromJson(ruleMap[id]),
      toldAlerts: [for (final item in history) ?ToldAlert.fromJson(item)],
    );
    final deliver = <_Delivery>[];
    final suppressed = <NewAlert>[];
    for (final alert in alerts) {
      final how = decideAlertDelivery(choice, quiet, serious: alert.serious, custom: alert.custom, now: now);
      if (how == AlertDelivery.none) {
        suppressed.add(alert);
      } else {
        deliver.add((alert: alert, how: how));
      }
    }
    _remember(suppressed);
    return deliver;
  }

  Future<int> _deliver(Map<WatchPlace, List<AlertSourceView<AlertSource>>> Function() readViews, DateTime now) async {
    final config = _read(enabledFile);
    final origin = config is Map ? localAlertOrigin(config['origin']) : null;
    var shown = 0;
    for (final d in _fresh(readViews, now)) {
      if (!enabled || !await show(d.alert, d.how, origin)) break;
      _remember([d.alert]);
      shown++;
    }
    return shown;
  }
}
