import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';

import '../notebook/places.dart' show distanceM;
import 'android_background_positions.dart';

enum PositionUse { screen, groups, recording, guidance }

/// Geolocator caches its position stream on both phones. Manage exactly one
/// subscription and await its cancellation before asking for different settings.
class PositionOwner with WidgetsBindingObserver {
  PositionOwner({
    Stream<Position> Function(LocationSettings)? source,
    this.updateInPlace,
    this.phoneVisible,
    this.retryDelay = const Duration(seconds: 1),
  }) : _source = source ?? _geolocator, _nextRetryDelay = retryDelay;

  static Stream<Position> _geolocator(LocationSettings s) =>
      Geolocator.getPositionStream(locationSettings: s);
  static const _maxRetryDelay = Duration(minutes: 1);

  final Stream<Position> Function(LocationSettings) _source;
  final Future<bool> Function(LocationSettings)? updateInPlace;
  final ValueNotifier<bool>? phoneVisible;
  final Duration retryDelay;
  Duration _nextRetryDelay;
  Timer? _retry;
  bool _waitingForResume = false;
  final Set<_Demand> _demands = {};
  Future<void> _tail = Future.value();
  StreamSubscription<Position>? _upstream;
  LocationSettings? _applied;
  int _generation = 0;
  bool _foreground = true, _attached = false, _closed = false;
  bool get foreground => _foreground && (phoneVisible?.value ?? true);

  void attach() {
    if (_attached) return;
    _attached = true;
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    phoneVisible?.addListener(_queue);
  }

  Stream<Position> positions(PositionUse use, LocationSettings settings) =>
      Stream.multi((out) {
        if (_closed) {
          out.close();
          return;
        }
        final demand = _Demand(use, settings, out);
        _demands.add(demand);
        _queue();
        out.onCancel = () {
          _demands.remove(demand);
          _queue();
          return _tail;
        };
      });

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    setForeground(state == AppLifecycleState.resumed);
  }

  void setForeground(bool value) {
    _foreground = value;
    if (value) _waitingForResume = false;
    _queue();
  }

  void _queue() {
    _tail = _tail.then((_) => _apply());
  }

  LocationSettings? _select() {
    if (_demands.isEmpty) return null;
    final demands = _demands.toList()..sort((a, b) => b.use.index.compareTo(a.use.index));
    final best = demands.first;
    final groups = demands.any((d) => d.use == PositionUse.groups);
    final recording = demands.any((d) => d.use == PositionUse.recording);
    final guiding = demands.any((d) => d.use == PositionUse.guidance);
    final filter = demands.map((d) => d.settings.distanceFilter).reduce(math.min);
    final provided = best.settings;
    if (provided is AndroidSettings) {
      final screen = demands.any((d) => d.use == PositionUse.screen);
      final interval = demands.map((d) => switch (d.settings) {
        AndroidSettings(:final intervalDuration) => intervalDuration ?? const Duration(seconds: 5),
        _ => const Duration(seconds: 5),
      }).reduce((a, b) => a < b ? a : b);
      final notice = provided.foregroundNotificationConfig;
      final purposes = [if (guiding) 'Guiding', if (recording) 'Recording track', if (groups) 'Sharing location'];
      return SharedAndroidSettings(
        groupSharing: groups,
        accuracy: best.use == PositionUse.groups && screen ? LocationAccuracy.best : provided.accuracy,
        distanceFilter: filter,
        intervalDuration: interval,
        forceLocationManager: provided.forceLocationManager,
        maxUpdateAge: provided.maxUpdateAge,
        useMSLAltitude: demands.any((d) => d.settings is AndroidSettings && (d.settings as AndroidSettings).useMSLAltitude),
        foregroundNotificationConfig: notice == null || purposes.length == 1 ? notice :
            ForegroundNotificationConfig(
              notificationTitle: purposes.join(' · '),
              notificationText: [
                if (guiding) notice.notificationText,
                if (recording) 'Open Cache to pause or stop recording.',
                if (groups) 'Location is shared with your groups.',
              ].join(' '),
              notificationChannelName: notice.notificationChannelName,
              notificationIcon: notice.notificationIcon,
              enableWakeLock: guiding,
              setOngoing: true,
            ),
      );
    }
    if (provided is AppleSettings) {
      final screen = demands.any((d) => d.use == PositionUse.screen);
      return AppleSettings(
        accuracy: best.use == PositionUse.groups && screen ? LocationAccuracy.best : provided.accuracy,
        distanceFilter: filter,
        activityType: provided.activityType,
        pauseLocationUpdatesAutomatically: !groups && provided.pauseLocationUpdatesAutomatically,
        allowBackgroundLocationUpdates: provided.allowBackgroundLocationUpdates,
        showBackgroundLocationIndicator: provided.showBackgroundLocationIndicator,
      );
    }
    return LocationSettings(accuracy: provided.accuracy, distanceFilter: filter);
  }

  bool _same(LocationSettings a, LocationSettings? b) {
    if (a.runtimeType != b.runtimeType || a.accuracy != b?.accuracy || a.distanceFilter != b?.distanceFilter) {
      return false;
    }
    if (a is AndroidSettings && b is AndroidSettings) {
      final x = a.foregroundNotificationConfig, y = b.foregroundNotificationConfig;
      return a.intervalDuration == b.intervalDuration && x?.notificationTitle == y?.notificationTitle
          && (a is SharedAndroidSettings && a.groupSharing) == (b is SharedAndroidSettings && b.groupSharing)
          && a.forceLocationManager == b.forceLocationManager && a.maxUpdateAge == b.maxUpdateAge
          && a.useMSLAltitude == b.useMSLAltitude
          && x?.notificationText == y?.notificationText && x?.enableWakeLock == y?.enableWakeLock;
    }
    return a is! AppleSettings || b is AppleSettings &&
        a.activityType == b.activityType &&
        a.pauseLocationUpdatesAutomatically == b.pauseLocationUpdatesAutomatically &&
        a.allowBackgroundLocationUpdates == b.allowBackgroundLocationUpdates &&
        a.showBackgroundLocationIndicator == b.showBackgroundLocationIndicator;
  }

  static int _accuracyRank(LocationAccuracy accuracy) =>
      accuracy == LocationAccuracy.reduced ? -1 : accuracy.index;

  static bool _covers(AppleSettings running, AppleSettings requested) =>
      running.distanceFilter <= requested.distanceFilter &&
      _accuracyRank(running.accuracy) >= _accuracyRank(requested.accuracy) &&
      (!running.pauseLocationUpdatesAutomatically || requested.pauseLocationUpdatesAutomatically);

  Future<void> _apply() async {
    try {
      var next = _select();
      if (next != null && (_retry != null || _waitingForResume)) return;
      if (next == null) {
        _retry?.cancel();
        _retry = null;
        _nextRetryDelay = retryDelay;
      }
      if (next != null && _upstream != null) {
        if (_same(next, _applied)) return;
        final previous = _applied;
        // A While Using iPhone can keep an already running background
        // request. Defer weaker settings until the phone window returns,
        // but apply a stronger request from CarPlay or Siri immediately.
        if (!foreground && previous is AppleSettings && previous.allowBackgroundLocationUpdates &&
            next is AppleSettings && next.allowBackgroundLocationUpdates && _covers(previous, next)) {
          return;
        }
        final update = updateInPlace;
        if (update != null && previous is AndroidSettings && previous.foregroundNotificationConfig != null &&
            next is AndroidSettings && next.foregroundNotificationConfig != null && await update(next)) {
          _applied = next;
          return;
        }
      }
      await _cancel();
      next = _select();
      if (next == null || _closed) return;
      final generation = _generation;
      _applied = next;
      var reportedError = false;
      _upstream = _source(next).listen(
        (p) {
          if (generation != _generation) return;
          reportedError = false;
          _nextRetryDelay = retryDelay;
          for (final demand in _demands.toList()) {
            if (demand.accept(p)) demand.out.add(p);
          }
        },
        onError: (Object e, StackTrace st) {
          if (generation != _generation) return;
          reportedError = true;
          if (e is PlatformException && e.code == 'group_location_resume_needed') _waitingForResume = true;
          _notifyError(e, st);
        },
        onDone: () {
          if (generation != _generation) return;
          if (reportedError) {
            _ended();
          } else {
            _ended(StateError('Location stream ended'), StackTrace.current);
          }
        },
      );
    } catch (e, st) {
      _ended(e, st);
    }
  }

  Future<void> _cancel() async {
    _generation++;
    final stream = _upstream;
    _upstream = null;
    _applied = null;
    await stream?.cancel();
  }

  void _ended([Object? error, StackTrace? stack]) {
    if (_closed || _demands.isEmpty) return;
    if (error != null) _notifyError(error, stack ?? StackTrace.current);
    if (_retry != null || _waitingForResume) {
      if (_waitingForResume) _tail = _tail.then((_) => _cancel());
      return;
    }
    _retry = Timer(_nextRetryDelay, () {
      _retry = null;
      _queue();
    });
    // A persistent Android setup failure delivers an error and ends without
    // a fix. Keep the demands alive and give the failing provider a breather.
    if (_applied is AndroidSettings) {
      final doubled = _nextRetryDelay * 2;
      _nextRetryDelay = doubled < _maxRetryDelay ? doubled : _maxRetryDelay;
    }
    _tail = _tail.then((_) => _cancel());
  }

  void _notifyError(Object error, StackTrace stack) {
    for (final demand in _demands.toList()) {
      demand.out.addError(error, stack);
    }
  }

  Future<void> close() async {
    if (_attached) {
      WidgetsBinding.instance.removeObserver(this);
      phoneVisible?.removeListener(_queue);
    }
    _closed = true;
    _retry?.cancel();
    _retry = null;
    final active = _demands.toList();
    _demands.clear();
    for (final d in active) {
      unawaited(d.out.close());
    }
    _queue();
    await _tail;
  }
}

class _Demand {
  _Demand(this.use, this.settings, this.out);
  final PositionUse use;
  final LocationSettings settings;
  final MultiStreamController<Position> out;
  Position? _last;

  bool accept(Position p) {
    final previous = _last;
    if (previous != null) {
      if (use == PositionUse.groups || use == PositionUse.screen) {
        final moved = distanceM(previous.latitude, previous.longitude, p.latitude, p.longitude);
        if (moved < settings.distanceFilter) return false;
      }
      // Recorder filtering uses the last *retained* point, plus the quality
      // and timing of intervening fixes. It receives all sampling evidence.
    }
    _last = p;
    return true;
  }
}
