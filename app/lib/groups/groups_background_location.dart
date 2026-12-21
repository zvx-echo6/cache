import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:geolocator/geolocator.dart';

import '../location/position_source.dart';
import '../platform.dart' as plat;
import '../settings/location_access.dart';

/// Keeps the phone's position coming while Cache is closed, but only while location is shared with a group and the phone has given
/// "all the time".
///
/// It is the app's existing way of reading the position with the screen locked, the one guidance uses (nav/nav_position.dart): on
/// Android geolocator's foreground service of type location (already declared, with its notification); on iPhone background location
/// updates (the "location" background mode is already in Info.plist). It asks for nothing of its own. To save battery it asks the phone
/// for a fix only after 100 m of movement (the same distance as the sharing rule; the 30 s gap and the 15-minute heartbeat are kept by
/// GroupsLocationFeed, which takes these fixes through [fix]), and on iPhone the system pauses updates itself while the phone is still.
class GroupsBackgroundLocation extends ChangeNotifier with WidgetsBindingObserver {
  GroupsBackgroundLocation({
    required this.access,
    required this.wanted,
    Stream<Position> Function(LocationSettings settings)? positions,
    bool? android,
    bool? ios,
  })  : _positions = positions ?? ((s) => Geolocator.getPositionStream(locationSettings: s)),
        _android = android ?? plat.isAndroid,
        _ios = ios ?? plat.isIOS;

  /// Reads how far the phone lets Cache use the position.
  final LocationAccessProbe access;

  /// Whether location is shared with any group now.
  final bool Function() wanted;

  final Stream<Position> Function(LocationSettings settings) _positions;
  final bool _android, _ios;

  StreamSubscription<Position>? _sub;
  Timer? _retry;
  Fix? _fix;
  bool _busy = false, _again = false, _observing = false, _disposed = false;
  int _generation = 0;

  /// The latest fix the background service gave, or null.
  Fix? get fix => _fix;

  bool get running => _sub != null;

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
    if (_disposed || !_android && !_ios) return;
    if (_busy) {
      _again = true;
      return;
    }
    _busy = true;
    try {
      do {
        _again = false;
        final should = wanted() && await access.read() == LocationAccess.always;
        if (_disposed) return;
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
            foregroundNotificationConfig: const ForegroundNotificationConfig(
              notificationTitle: 'Sharing your location',
              notificationText: 'Cache shares where you are with your groups. Turn it off in the group.',
              notificationChannelName: 'Location sharing',
              notificationIcon: AndroidResource(name: 'ic_stat_cache', defType: 'drawable'),
              setOngoing: true,
            ),
          )
        : AppleSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 100,
            activityType: ActivityType.other,
            pauseLocationUpdatesAutomatically: true,
            showBackgroundLocationIndicator: true,
            allowBackgroundLocationUpdates: true,
          );
    final generation = ++_generation;
    void ended() {
      if (_disposed || generation != _generation) return;
      unawaited(_stop());
      notifyListeners();
      _retry = Timer(const Duration(seconds: 1), apply);
    }
    _sub = _positions(settings).listen(
      (p) {
        if (generation != _generation) return;
        _fix = Fix(lat: p.latitude, lon: p.longitude, accuracyM: p.accuracy, time: p.timestamp);
        notifyListeners();
      },
      onError: (Object _) {
        if (_disposed || generation != _generation || _fix == null) return;
        _fix = null;
        notifyListeners();
      },
      onDone: ended,
    );
  }

  Future<void> _stop() async {
    _retry?.cancel();
    _retry = null;
    _generation++;
    final sub = _sub;
    _sub = null;
    _fix = null;
    await sub?.cancel();
  }

  @override
  void dispose() {
    _disposed = true;
    detach();
    super.dispose();
  }
}
