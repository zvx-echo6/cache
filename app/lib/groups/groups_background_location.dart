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
    this._retryTimer = Timer.new,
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
  final Timer Function(Duration, void Function()) _retryTimer;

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
  Future<void>? _cancelling;
  Timer? _retry;
  int _retrySeconds = 1, _streamGeneration = 0, _resumeGeneration = 0;
  bool _waitingForResume = false;
  bool _enabled = true, _androidRequested = false;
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
    _enabled = true;
    _observing = true;
    WidgetsBinding.instance.addObserver(this);
    unawaited(apply());
  }

  void detach() {
    if (_observing) WidgetsBinding.instance.removeObserver(this);
    _observing = false;
    _enabled = false;
    unawaited(_stop());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    _resumeGeneration++;
    _waitingForResume = false;
    unawaited(apply());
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
        final should = _enabled && wanted() && await access.read() == LocationAccess.always;
        if (should && _enabled && wanted()) {
          if (_sub == null && _retry == null && !_waitingForResume) {
            await _cancelling;
            if (_enabled && wanted()) _start();
          }
        } else {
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
    final generation = ++_streamGeneration;
    final resumeGeneration = _resumeGeneration;
    try {
      final positions = _positions?.call(settings) ?? (_android ? _androidPositions() :
          _iosEvents.receiveBroadcastStream(settings.toJson()).map(Position.fromMap));
      _androidRequested = _nativeAndroid;
      _sub = positions.listen(
        (p) {
          if (generation != _streamGeneration || !_enabled) return;
          _retrySeconds = 1;
          _fix = Fix(lat: p.latitude, lon: p.longitude, accuracyM: p.accuracy, time: p.timestamp);
          notifyListeners();
        },
        onError: (Object error) => _streamEnded(
          generation,
          waitForResume: _android && error is PlatformException &&
              error.code == 'group_location_resume_needed' && resumeGeneration == _resumeGeneration,
        ),
        onDone: () => _streamEnded(generation),
      );
    } catch (_) {
      _streamEnded(generation);
    }
  }

  void _streamEnded(int generation, {bool waitForResume = false}) {
    if (!_enabled || generation != _streamGeneration) return;
    _cancelling = _cancelStream();
    if (waitForResume) {
      _waitingForResume = true;
      return;
    }
    _retry = _retryTimer(Duration(seconds: _retrySeconds), () {
      _retry = null;
      unawaited(apply());
    });
    _retrySeconds = (_retrySeconds * 2).clamp(1, 60);
  }

  Future<void> _cancelStream() async {
    _streamGeneration++;
    final sub = _sub;
    _sub = null;
    _fix = null;
    try {
      await sub?.cancel();
    } catch (_) {
      // The stream may have failed while releasing its provider.
    }
  }

  Future<void> _stop() async {
    _retry?.cancel();
    _retry = null;
    _retrySeconds = 1;
    final stopAndroid = _androidRequested;
    _androidRequested = false;
    await _cancelStream();
    await _cancelling;
    _cancelling = null;
    if (stopAndroid) {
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
