import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:geolocator/geolocator.dart';

import '../location/position_source.dart';
import '../platform.dart' as plat;
import '../settings/location_access.dart';

/// Keeps the phone's position coming while Cache is closed, but only while location is shared with a group and the phone has given
/// "all the time".
///
/// Android uses a location foreground service with its own stream. iPhone uses background location updates
/// (the "location" background mode is already in Info.plist). It asks for nothing of its own. To save battery it asks the phone
/// for a fix only after 100 m of movement (the same distance as the sharing rule; the 30 s gap and the 15-minute heartbeat are kept by
/// GroupsLocationFeed, which takes these fixes through [fix]). iPhone keeps its group location session active while stationary.
class GroupsBackgroundLocation extends ChangeNotifier with WidgetsBindingObserver {
  GroupsBackgroundLocation({
    required this.access,
    required this.wanted,
    this._positions,
    Future<Fix> Function()? current,
    this.onHeartbeat,
    bool? android,
    bool? ios,
  })  : _current = current ?? ((android ?? plat.isAndroid)
            ? GeolocatorSource(currentSettings: AndroidSettings(
                accuracy: LocationAccuracy.high,
                timeLimit: const Duration(seconds: 6),
                maxUpdateAge: Duration.zero,
              ))
            : GeolocatorSource()).current,
        _android = android ?? plat.isAndroid,
        _ios = ios ?? plat.isIOS;

  /// Reads how far the phone lets Cache use the position.
  final LocationAccessProbe access;

  /// Whether location is shared with any group now.
  final bool Function() wanted;

  final Stream<Position> Function(LocationSettings settings)? _positions;
  final Future<Fix> Function() _current;
  final bool _android, _ios;
  final Future<void> Function()? onHeartbeat;

  static const _androidControl = MethodChannel('co.cache/group_location');
  static const _androidEvents = EventChannel('co.cache/group_location_events');
  static const _iosEvents = EventChannel('co.cache/group_location_ios');

  bool get _nativeAndroid => _android && _positions == null;

  Stream<Position> _androidPositions() => _androidEvents.receiveBroadcastStream().where((event) {
    if (event != 'heartbeat') return true;
    final beat = onHeartbeat;
    if (beat != null && wanted() && WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      unawaited(beat());
    }
    return false;
  }).map((event) => Position.fromMap((event as Map).cast<String, dynamic>()));

  StreamSubscription<Position>? _sub;
  Fix? _fix;
  bool _busy = false, _again = false, _observing = false;

  /// The latest fix the background service gave, or null.
  Fix? get fix => _fix;

  bool get running => _sub != null;

  /// The stream filters out small movements. Re-read the position for a stationary heartbeat.
  Future<Fix?> refresh() async {
    final sub = _sub;
    if (sub == null || !wanted()) return null;
    try {
      if (await access.read() != LocationAccess.always || !identical(_sub, sub) || !wanted()) return null;
      final reading = await _current();
      if (!identical(_sub, sub) || !wanted()) return null;
      if (_fix == null || !reading.time.isBefore(_fix!.time)) _fix = reading;
      return _fix;
    } catch (_) {
      return null;
    }
  }

  /// Starts watching the app's lifecycle (a person may change the permission in the phone's settings while Cache is away).
  void attach() {
    if (_observing) return;
    _observing = true;
    WidgetsBinding.instance.addObserver(this);
    unawaited(apply());
  }

  void detach() {
    if (_observing) WidgetsBinding.instance.removeObserver(this);
    _observing = false;
    unawaited(_stop());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(apply());
  }

  /// Starts or stops the service to match: running while sharing is on and the phone has given "all the time". Call it when sharing
  /// changes and after a permission is asked.
  Future<void> apply() async {
    if (!_android && !_ios) return;
    if (_busy) {
      _again = true;
      return;
    }
    _busy = true;
    try {
      do {
        _again = false;
        final should = wanted() && await access.read() == LocationAccess.always;
        if (should && _sub == null) {
          _start();
        } else if (!should && _sub != null) {
          await _stop();
        }
      } while (_again);
    } finally {
      _busy = false;
    }
  }

  void _start() {
    final LocationSettings settings = _android
        ? AndroidSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 100,
            intervalDuration: const Duration(seconds: 30),
          )
        : AppleSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 100,
            activityType: ActivityType.other,
            pauseLocationUpdatesAutomatically: false,
            showBackgroundLocationIndicator: true,
            allowBackgroundLocationUpdates: true,
          );
    final positions = _positions?.call(settings) ?? (_android ? _androidPositions() :
        _iosEvents.receiveBroadcastStream(settings.toJson()).map(Position.fromMap));
    _sub = positions.listen(
      (p) {
        _fix = Fix(lat: p.latitude, lon: p.longitude, accuracyM: p.accuracy, time: p.timestamp);
        notifyListeners();
      },
      onError: (Object _) {},
    );
  }

  Future<void> _stop() async {
    final sub = _sub;
    _sub = null;
    _fix = null;
    await sub?.cancel();
    if (sub != null && _nativeAndroid) {
      try {
        await _androidControl.invokeMethod<void>('stop');
      } on PlatformException {
        // The system may already have ended the service.
      } on MissingPluginException {
        // No Android service is available.
      }
    }
  }

  @override
  void dispose() {
    detach();
    super.dispose();
  }
}
