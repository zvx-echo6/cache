import 'package:flutter/services.dart';

import 'app_log.dart';

/// Whether Cache should hold a foreground service so its Reticulum connections live while it is in the background (Android).
/// On while sharing runs over Reticulum with at least one linked device or group (a member of a group with no linked device still
/// hears join requests and decisions); off when sharing is off, not running yet, or there is nothing to keep connected. iOS and the desktop have no such service: [android] false is always off.
bool connectionKeepWanted({required bool android, required bool reticulum, required bool sharingRunning, required int linkedDevices, int groups = 0}) =>
    android && reticulum && sharingRunning && (linkedDevices > 0 || groups > 0);

/// The Android foreground service that keeps Reticulum connected in the background (MainActivity,
/// "co.cache/connection_keep"; ConnectionKeepService.kt). Told only changes: the same answer twice sends nothing.
class ConnectionKeep {
  ConnectionKeep({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('co.cache/connection_keep');

  final MethodChannel _channel;
  bool _on = false;

  /// Whether the service was last asked to run.
  bool get on => _on;

  /// Starts the service when [wanted] turns true, stops it when it turns false.
  Future<void> apply(bool wanted) async {
    if (wanted == _on) return;
    _on = wanted;
    try {
      final ok = await _channel.invokeMethod<bool>(wanted ? 'start' : 'stop');
      // Android refused (started from the background): asked again at the next change, and sharing carries on in front.
      if (wanted && ok == false) {
        _on = false;
        logInfo('Connection: the background service could not start');
      }
    } on MissingPluginException {
      _on = false; // no native side (tests, other platforms)
    } on PlatformException catch (e, st) {
      _on = false;
      logError('Connection: the background service call failed', error: e, stack: st);
    }
  }
}
