import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';

import '../platform.dart' as plat;

/// How far the person has let Cache use the phone's position.
enum LocationAccess {
  /// Allowed all the time, so alerts and updates can work in the background.
  always,

  /// Allowed while Cache is open.
  whileUsing,

  /// Not allowed (never asked, or said no this time): asking again shows the system prompt.
  denied,

  /// Refused for good: only the phone's settings can change it.
  blocked,
}

/// Reads the real permission, behind a seam for tests. (LocationService does the asking; this tells "always" from "while using",
/// which it does not.)
abstract class LocationAccessProbe {
  Future<LocationAccess> read();

  /// Asks the phone for "all the time" once "while using" is given (Android 11 and later sends the person to the settings page for
  /// it; iPhone shows "Change to Always Allow"), and gives what the phone allows afterwards. The default only reads.
  Future<LocationAccess> upgrade() => read();
}

class GeolocatorAccessProbe implements LocationAccessProbe {
  GeolocatorAccessProbe({
    MethodChannel? channel,
    bool? android,
    Future<LocationPermission> Function()? check,
    Future<LocationPermission> Function()? requestCombined,
  })  : _channel = channel ?? const MethodChannel('co.cache/network_access'),
        _android = android ?? plat.isAndroid,
        _check = check ?? Geolocator.checkPermission,
        _requestCombined = requestCombined ?? Geolocator.requestPermission;

  /// MainActivity's permission channel: it asks for "all the time" on Android 11 and later.
  final MethodChannel _channel;
  final bool _android;
  final Future<LocationPermission> Function() _check;
  final Future<LocationPermission> Function() _requestCombined;

  /// Android 11 (SDK 30) and later drop a background permission that is requested together with the foreground ones ("background
  /// permissions must be requested alone after foreground permissions are already granted"), so MainActivity asks for it alone, and
  /// Android shows its "Allow all the time" page. It answers "granted", "denied", or "unsupported" below SDK 30, where the old
  /// combined request is still right (as it is on iPhone).
  @override
  Future<LocationAccess> upgrade() async {
    try {
      if (await read() == LocationAccess.whileUsing) {
        var combined = true;
        if (_android) {
          try {
            combined = await _channel.invokeMethod<String>('backgroundLocation') == 'unsupported';
          } on MissingPluginException {
            combined = true;
          }
        }
        if (combined) await _requestCombined();
      }
    } catch (_) {}
    return read();
  }

  @override
  Future<LocationAccess> read() async {
    try {
      return switch (await _check()) {
        LocationPermission.always => LocationAccess.always,
        LocationPermission.whileInUse => LocationAccess.whileUsing,
        LocationPermission.deniedForever => LocationAccess.blocked,
        _ => LocationAccess.denied,
      };
    } catch (_) {
      return LocationAccess.denied;
    }
  }
}

/// Said when the person goes on to the phone's "Allow all the time" step and does not allow it: the switch stays off.
const String kAlwaysDeclined = 'Allow all the time was not chosen, so sharing works only while Cache is open.';
