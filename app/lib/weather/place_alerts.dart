import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../app_fs.dart';
import '../files.dart';
import '../notebook/recovery_preferences.dart';
import '../platform/app_log.dart';

import 'place_alert_rule.dart';

export 'place_alert_rule.dart';

/// The places' alert rules, by watched-place id (`here`, `place:<key>`), kept in a small file. A place without one follows the
/// alert setting.
class PlaceAlerts extends ChangeNotifier {
  PlaceAlerts(Future<File> Function() file) : _file = file, _fs = null, _path = '';

  /// A browser: the file is in the support folder on Cache Server, reached through [AppFs].
  PlaceAlerts.appFs(AppFs fs, [this._path = kPlaceAlertsFile]) : _file = null, _fs = fs;

  /// Rules kept in memory only (tests).
  PlaceAlerts.memory() : _file = null, _fs = null, _path = '';

  final AppFs? _fs;
  final String _path;

  final Future<File> Function()? _file;
  Map<String, PlaceAlertRule> _rules = {};
  Future<void>? _read;
  Future<void> _saves = Future.value();
  bool _readFailed = false;

  PlaceAlertRule ruleFor(String placeId) => _rules[placeId] ?? PlaceAlertRule.same;

  /// Reads rules after notebook recovery changed the on-disk settings.
  Future<void> reload() => _serialize(() async {
    await load();
    _rules = {};
    _read = null;
    await load();
    notifyListeners();
  });

  Future<void> load() => _read ??= _load();

  Future<void> _load() async {
    _readFailed = false;
    final file = _file;
    if (file == null && _fs == null) return;
    try {
      final String text;
      if (_fs != null) {
        text = await _fs.readString(AppRoot.support, _path) ?? '';
        if (text.isEmpty) return;
      } else {
        final f = await file!();
        if (!await f.exists()) return;
        text = await f.readAsString();
      }
      final j = jsonDecode(text);
      if (j is! Map) throw const FormatException('Place alerts must be a JSON object');
      _rules = {for (final e in j.entries) '${e.key}': PlaceAlertRule.fromJson(e.value)};
      notifyListeners();
    } catch (e) {
      _readFailed = true;
      logError('Place alerts could not be read', error: e);
    }
  }

  Future<void> _serialize(Future<void> Function() run) {
    final result = _saves.then((_) => run());
    _saves = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> set(String placeId, PlaceAlertRule rule) => _serialize(() => _set(placeId, rule));

  Future<void> _set(String placeId, PlaceAlertRule rule, {bool recovery = false}) async {
    await load();
    if (rule == PlaceAlertRule.same) {
      _rules.remove(placeId);
    } else {
      _rules[placeId] = rule;
    }
    notifyListeners();
    final file = _file;
    final rules = <String, dynamic>{for (final e in _rules.entries) e.key: e.value.toJson()};
    final fs = _fs;
    if (recovery && fs is RecoveryPreferenceWriter) {
      (fs as RecoveryPreferenceWriter).writeRecoveryEffect(_path, rules, (json) {
        if (rule == PlaceAlertRule.same) {
          json.remove(placeId);
        } else {
          json[placeId] = rule.toJson();
        }
      });
      return;
    }
    final text = jsonEncode(rules);
    if (fs != null) {
      await fs.writeStringAtomic(AppRoot.support, _path, text);
      return;
    }
    if (file == null) return;
    final f = await file();
    await f.parent.create(recursive: true);
    await writeStringAtomic(f, text);
  }

  /// A place that is gone takes its rule along.
  Future<void> forget(String placeId) => _serialize(() async {
    await load();
    if (!_rules.containsKey(placeId)) return;
    await _set(placeId, PlaceAlertRule.same);
  });

  Future<Map<String, dynamic>?> recoveryRule(String key) async {
    await load();
    return _rules['place:$key']?.toJson();
  }

  Future<void> applyRecoveryRule(String key, PlaceAlertRule rule) => _serialize(() async {
    if (_readFailed) _read = null;
    await load();
    if (_readFailed) throw StateError('Place alert rules could not be read');
    await _set('place:$key', rule, recovery: true);
  });
}
