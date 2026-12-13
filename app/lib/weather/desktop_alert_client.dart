import 'package:cache_search/cache_search.dart' show CoreTransport;

typedef DesktopAlertStatus = ({bool enabled, bool available});

/// Only a browser running on this Cache server can configure this user's desktop.
bool isDesktopAlertOrigin(Uri uri) => const {'localhost', '127.0.0.1', '::1'}.contains(uri.host);

class DesktopAlertClient {
  const DesktopAlertClient(this.transport, {this.canNotifyInTab, this.notifyInTab, this.origin});

  final CoreTransport transport;
  final bool Function()? canNotifyInTab;
  final bool Function(Map<String, dynamic> notice)? notifyInTab;
  final Uri? origin;

  Future<DesktopAlertStatus> _state(String op, Map<String, dynamic> args) async {
    final data = await transport.call(op, args) as Map;
    return (enabled: data['enabled'] == true, available: data['available'] == true);
  }

  Future<DesktopAlertStatus> status() => _state('desktopAlerts.state', const {});
  Future<DesktopAlertStatus> setEnabled(bool on) => _state('desktopAlerts.set', {'enabled': on, if (on) 'origin': (origin ?? Uri.base).origin});

  /// Null leaves delivery to the browser. A count means the helper owns delivery.
  Future<int?> check() async {
    final notify = notifyInTab;
    if (notify == null || canNotifyInTab?.call() != true) {
      return await transport.call('desktopAlerts.check', const {}) as int?;
    }
    final batch = await transport.call('desktopAlerts.claim', const {});
    if (batch == null) return null;
    final notices = (batch as Map)['notices'] as List;
    if (notices.isEmpty) return 0;
    final shown = <int>[];
    try {
      for (var i = 0; i < notices.length; i++) {
        if (notify((notices[i] as Map).cast<String, dynamic>())) shown.add(i);
      }
    } finally {
      await transport.call('desktopAlerts.ack', {'token': batch['token'], 'shown': shown});
    }
    if (shown.length == notices.length) return shown.length;
    // A browser that declined a popup leaves it for the desktop.
    final fallback = await transport.call('desktopAlerts.check', const {}) as int?;
    return shown.length + (fallback ?? 0);
  }
}
