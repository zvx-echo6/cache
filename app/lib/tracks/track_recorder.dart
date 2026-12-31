import 'dart:async';

import 'package:cache_search/cache_search.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:geolocator/geolocator.dart';

import '../location/position_source.dart';
import '../notebook/notebook_model.dart';
import '../notebook/notebook_state.dart';
import '../notebook/notebook_text.dart' show isoLocal;
import 'track_elevation.dart';
import 'track_filter.dart';
import 'track_model.dart';

/// An app-owned recorder independent of the Maps widget and phone Activity.
class TrackRecorder extends ChangeNotifier with WidgetsBindingObserver {
  TrackRecorder({
    required this.backend,
    required this.position,
    required this.stream,
    required this.serviceChanges,
    required this.foreground,
    required this.android,
    required this.ios,
    this.saved,
    this.elevation,
    DateTime Function()? now,
    Future<int> Function()? elapsedMs,
  }) : _now = now ?? DateTime.now,
       _elapsedMs = elapsedMs ?? _bootMilliseconds;

  final NotebookBackend backend;
  final PositionSource position;
  final Stream<Position> Function(LocationSettings) stream;
  final Stream<ServiceStatus> Function() serviceChanges;
  final bool Function() foreground;
  final bool android, ios;
  final Future<void> Function()? saved;
  final Future<TrackElevation> Function(List<TrackSegment>)? elevation;
  final DateTime Function() _now;
  final Future<int> Function() _elapsedMs;

  static Future<int> _bootMilliseconds() async {
    const channel = MethodChannel('co.cache/track_clock');
    return (await channel.invokeMethod<int>('elapsed'))!;
  }

  static const checkpointEvery = Duration(seconds: 4);
  Future<void> _tail = Future.value();
  Future<void>? _loading;
  StreamSubscription<Position>? _fixes;
  StreamSubscription<ServiceStatus>? _services;
  Timer? _timer;
  int _generation = 0, _writeNumber = 0;
  int? _intervalStart;
  TrackFixFilter? _filter;
  List<RetainedFix> _points = [];
  Map<String, dynamic>? _pendingWrite;
  String? _pendingOp;
  String? _needsPause;
  bool _rejectedWrite = false;
  bool _attached = false, _closed = false, _busy = false, _ticking = false;

  TrackSummary? summary;
  NbEntry? lastSaved;
  String? problem;
  DateTime? pauseCutoff;
  TrackSampling sampling = TrackSampling.balanced;
  bool walking = false;
  bool showScope = false, _scopeSeen = false;
  final _climb = _LiveClimb();
  (double?, double?) get liveHeights => _climb.totals;

  bool get busy => _busy;
  bool get recording => _fixes != null;
  bool get acquiring => _filter?.acquiring ?? false;
  bool get weakGps => _filter?.weak ?? false;
  DateTime? get lastReliableFix => _filter?.lastReliableFix;
  Future<int> bootMilliseconds() => _elapsedMs();
  void noteWalkingSteps(int steps, {required DateTime from, required DateTime at}) {
    if (recording && (_filter?.noteSteps(steps, from: from, at: at) ?? false)) _tick();
  }
  Duration active = Duration.zero;
  int get geometryRevision => summary?.count ?? 0;

  void attach() {
    if (_attached) return;
    _attached = true;
    WidgetsBinding.instance.addObserver(this);
    unawaited(load());
  }

  Future<void> load() => _loading ??= _run(() async {
    try {
      final json = await backend.call('track_recover');
      final preferences = await backend.call('track_preferences');
      _scopeSeen = preferences['scope_seen'] == true;
      if (json.isNotEmpty) {
        _update(json);
        active = summary!.active;
        sampling = summary!.sampling;
      } else {
        sampling = TrackSampling.values.byName(preferences['sampling'] as String);
      }
    } catch (_) {
      problem = 'Track storage could not open. Try again.';
      _loading = null;
    }
    _changed();
  });

  Future<T> _run<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> _action(Future<void> Function() action) async {
    if (_closed || _busy) return;
    _busy = true;
    _changed();
    try {
      await load();
      await _run(action);
    } catch (_) {
      problem = 'Track storage could not write. Try again.';
    } finally {
      _busy = false;
      _changed();
    }
  }

  Future<void> chooseSampling(TrackSampling value) => _action(() async {
    await backend.call('track_preferences', {'sampling': value.name});
    sampling = value;
    if (recording && foreground()) {
      try {
        await _readClock();
        await _write();
        _filter?.sampling = value;
        await _replaceFixDemand();
      } catch (_) {
        await _writeFailed();
      }
    }
  });

  Future<bool> _access({Future<bool> Function()? explain, bool ask = true}) async {
    try {
      if (ask && !await _waitForForeground()) return false;
      var access = await position.permission();
      if (access == LocationPermissionState.deniedForever) {
        problem = 'Allow location in Settings to record.';
        return false;
      }
      if (access != LocationPermissionState.granted && ask) {
        if (explain != null && !await explain()) return false;
        access = await position.requestPermission();
      }
      if (access != LocationPermissionState.granted) {
        problem = access == LocationPermissionState.deniedForever ?
          'Allow location in Settings to record.' : 'Location access is needed to record.';
        return false;
      }
      if (!await position.serviceEnabled()) {
        problem = 'Turn on Location Services to record.';
        return false;
      }
      return true;
    } catch (_) {
      problem = 'Location access could not be checked.';
      return false;
    }
  }

  Future<bool> _waitForForeground() async {
    // The permission result can arrive before both the app and phone window
    // report that they are active. Start native sampling once they do.
    for (var attempt = 0; attempt < 60 && !_closed; attempt++) {
      if (foreground()) return true;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (_closed) return false;
    if (foreground()) return true;
    problem = 'Return to Maps and try again to record.';
    return false;
  }

  Future<void> start({Future<bool> Function()? explain}) => _action(() async {
    if (summary != null) return;
    problem = null;
    // The location explanation is shown once: the dialog, when it was asked, is that one time.
    var explained = false, declined = false;
    final ask = explain == null ? null : () async {
      explained = true;
      final yes = await explain();
      declined = !yes;
      return yes;
    };
    if (!await _access(explain: ask) || !await _waitForForeground()) {
      if (declined) problem = 'Recording not started';
      return;
    }
    final started = _now();
    final boot = await _elapsedMs();
    _update(await backend.call('track_start', {
      'started_local': isoLocal(started.toLocal()),
      'checkpoint_ms': started.millisecondsSinceEpoch,
      'sampling': sampling.name,
    }));
    lastSaved = null;
    walking = false;
    if (summary!.recording) {
      if (!_scopeSeen) {
        showScope = !explained;
        _scopeSeen = true;
        // The recording checkpoint has already committed. A preference write
        // failure must leave the start usable.
        unawaited(backend.call('track_preferences', {'scope_seen': true}).then<void>((_) {}, onError: (Object _) {}));
      }
      await _begin(started, boot);
    }
  });

  Future<void> resume({Future<bool> Function()? explain}) => _action(() async {
    if (summary == null || recording) return;
    problem = null;
    if (!await _retryPause() || !await _access(explain: explain) || !await _waitForForeground()) return;
    final track = summary!;
    final boot = await _elapsedMs();
    final started = _now();
    _update(await backend.call('track_resume', {
      'id': track.id, 'epoch': track.epoch, 'sampling': sampling.name,
    }));
    await _begin(started, boot);
  });

  void setWalking(bool value) {
    if (walking == value) return;
    walking = value;
    if (ios && recording && foreground()) {
      unawaited(_run(() async {
        try {
          await _replaceFixDemand();
        } catch (_) {
          await _pause('stream');
        }
      }));
    }
    _changed();
  }

  Future<void> _replaceFixDemand() async {
    final previous = _fixes;
    if (previous == null || _closed) return;
    _fixes = _listenFixes(_generation);
    await previous.cancel();
  }

  StreamSubscription<Position> _listenFixes(int generation) => stream(_settings()).listen(
    (p) => unawaited(_run(() => _sample(p, generation))),
    onError: (Object e) => _interrupted(generation, e is PermissionDeniedException ? 'permission' :
      e is LocationServiceDisabledException ? 'service' : 'stream'),
    onDone: () => _interrupted(generation, 'stream'),
  );

  LocationSettings _settings() {
    if (android) {
      return AndroidSettings(
        accuracy: sampling == TrackSampling.detail ? LocationAccuracy.best : LocationAccuracy.high,
        distanceFilter: sampling.distanceFilter,
        intervalDuration: sampling.interval,
        useMSLAltitude: true,
        foregroundNotificationConfig: const ForegroundNotificationConfig(
          notificationTitle: 'Recording track',
          notificationText: 'Open Cache to pause or stop',
          notificationChannelName: 'Track recording',
          notificationIcon: AndroidResource(name: 'ic_stat_cache', defType: 'drawable'),
          setOngoing: true,
        ),
      );
    }
    return AppleSettings(
      accuracy: sampling == TrackSampling.detail ? LocationAccuracy.best : LocationAccuracy.high,
      distanceFilter: sampling.distanceFilter,
      activityType: walking ? ActivityType.fitness : ActivityType.other,
      pauseLocationUpdatesAutomatically: false,
      allowBackgroundLocationUpdates: true,
      showBackgroundLocationIndicator: true,
    );
  }

  Future<void> _begin(DateTime started, int boot) async {
    _intervalStart = boot;
    pauseCutoff = null;
    _intervalBase = summary!.active;
    active = _intervalBase;
    _filter = TrackFixFilter(sampling, started, appleHeights: ios, elapsedAtStart: _intervalBase);
    _climb.endRun();
    final generation = ++_generation;
    try {
      _fixes = _listenFixes(generation);
      _services = serviceChanges().listen(
      (status) {
        if (status == ServiceStatus.disabled) _interrupted(generation, 'service');
      },
      onError: (Object _) {},
    );
      _timer = Timer.periodic(checkpointEvery, (_) => _tick());
    } catch (_) {
      await _pause('stream');
    }
  }

  Duration _intervalBase = Duration.zero;
  Future<void> _readClock() async {
    final start = _intervalStart;
    if (start == null) return;
    final boot = await _elapsedMs();
    final measured = _intervalBase + Duration(milliseconds: boot - start);
    if (measured > active) active = measured;
  }

  Future<void> _sample(Position position, int generation) async {
    if (_generation != generation || _closed) return;
    try {
      await _readClock();
      if (_generation != generation || _closed) return;
      _points.addAll(_filter!.add(position, _now(), active));
      // A sleeping phone may deliver a fix before Dart's timer runs.
      // Active time comes from the boot clock, which includes deep sleep.
      if (_points.length >= 64 || active - summary!.active >= checkpointEvery) {
        await _write();
      }
    } catch (_) {
      await _writeFailed();
    }
  }

  void _tick() {
    if (_ticking || !recording) return;
    _ticking = true;
    unawaited(_run(() async {
      try {
        if (!recording) return;
        await _readClock();
        _checkSilence();
        await _write();
      } catch (_) {
        await _writeFailed();
      } finally {
        _ticking = false;
      }
    }));
  }

  void _checkSilence() {
    final wasWeak = weakGps;
    _filter?.checkSilence(active, _now());
    if (weakGps != wasWeak) _changed();
  }

  Future<void> _release() async {
    _generation++;
    final fixes = _fixes, services = _services;
    _fixes = null;
    _services = null;
    _timer?.cancel();
    _timer = null;
    await Future.wait([if (fixes != null) fixes.cancel(), if (services != null) services.cancel()]);
  }

  Future<bool> _write({String? pause}) async {
    final track = summary!;
    final op = pause == null ? 'track_checkpoint' : 'track_pause';
    final args = _pendingWrite ?? {
      'id': track.id, 'epoch': track.epoch, 'count': track.count, 'write': '${track.epoch}-${++_writeNumber}',
      'active_ms': active.inMilliseconds, 'checkpoint_ms': _now().millisecondsSinceEpoch,
      'sampling': sampling.name,
      'reason': ?pause,
      if (pause != null && (pause != 'paused' || _filter?.movingLossAt(active) == true)) 'partial': true,
      'points': [for (final fix in _points) {
        ...fix.point.toJson(), if (fix.gap) 'break_before': 'gap',
      }],
    };
    _pendingWrite = args;
    _pendingOp ??= op;
    final Map<String, dynamic> json;
    try {
      json = await backend.call(_pendingOp!, args);
    } on CacheSearchException catch (error) {
      if (error.code != 'bad_json' && error.code != 'conflict') rethrow;
      _pendingOp = null;
      _pendingWrite = null;
      _points = [];
      _rejectedWrite = true;
      pauseCutoff ??= _now();
      await _release();
      _intervalStart = null;
      await _recoverRejectedWrite();
      _changed();
      return false;
    }
    _pendingWrite = null;
    _pendingOp = null;
    for (final fix in _points) {
      if (fix.gap) _climb.endRun();
      _climb.add(fix.point);
    }
    _points = [];
    _update(json);
    if (foreground() || pause != null) _changed();
    return true;
  }

  Future<void> _recoverRejectedWrite() async {
    _update(await backend.call('track_reject_checkpoint', {
      'id': summary!.id,
      'active_ms': active.inMilliseconds,
      'checkpoint_ms': pauseCutoff!.millisecondsSinceEpoch,
    }));
    active = summary!.active;
    _rejectedWrite = false;
    _needsPause = null;
    problem = 'Some fixes could not be saved. Resume or save the partial track.';
  }

  Future<void> _writeFailed() async {
    _needsPause ??= 'write';
    pauseCutoff ??= _now();
    await _release();
    _intervalStart = null;
    problem = 'Recording paused. Track storage could not write. Try again.';
    _changed();
  }

  Future<bool> _retryPause() async {
    try {
      if (_rejectedWrite) await _recoverRejectedWrite();
      if (_pendingWrite != null) await _write();
      final reason = _needsPause;
      if (reason != null && summary!.recording) await _write(pause: reason);
      _needsPause = null;
      _intervalStart = null;
      return true;
    } catch (_) {
      await _writeFailed();
      return false;
    }
  }

  void _interrupted(int generation, String reason) {
    unawaited(_run(() async {
      if (_generation != generation || !recording) return;
      await _pause(reason);
    }));
  }

  Future<void> _pause(String reason) async {
    try {
      pauseCutoff ??= _now();
      await _readClock();
      _checkSilence();
      await _release();
      _intervalStart = null;
      if (summary?.recording == true && !await _write(pause: reason)) return;
      problem = switch (reason) {
        'permission' => 'Location permission changed. Allow location in Settings to resume.',
        'service' => 'Location Services are off. Turn them on to resume.',
        'stream' => 'Location stopped. Resume when ready.',
        _ => null,
      };
    } catch (_) {
      _needsPause = reason;
      await _writeFailed();
    }
    _changed();
  }

  Future<void> pause() => _action(() async {
    if (recording) await _pause('paused');
  });

  Future<void> stop() => _action(() async {
    if (summary == null) return;
    if (recording) await _pause('paused');
    if (!await _retryPause()) return;
    final track = summary!;
    if (!track.hasLine) {
      problem = 'No path recorded. Resume or discard this recording.';
      return;
    }
    final geometry = await readGeometry(track.id);
    TrackElevation? heights;
    try {
      heights = await (elevation?.call(geometry.segments) ?? trackElevationTotals(geometry.segments));
    } catch (_) {
      // Terrain is optional. The saved path still has its original device heights.
    }
    Map<String, dynamic> savedRow;
    final fallback = {'id': track.id, 'height_partial': true};
    if (heights == null) {
      savedRow = await backend.call('track_finalize', fallback);
    } else {
      try {
        savedRow = await backend.call('track_finalize', {
          'id': track.id,
          'ascent': heights.ascent,
          'descent': heights.descent,
          'height_partial': heights.partial,
          'terrain': [for (final p in heights.terrain) {'seq': p.seq, 'metres': p.metres}],
        });
      } on CacheSearchException catch (error) {
        if (error.code != 'bad_json' || heights.terrain.isEmpty) rethrow;
        savedRow = await backend.call('track_finalize', fallback);
      }
    }
    lastSaved = NbEntry.fromJson(savedRow);
    _clearSession();
    await saved?.call();
  });

  void dismissProblem() {
    problem = null;
    _changed();
  }

  void dismissSaved() {
    lastSaved = null;
    _changed();
  }

  Future<void> discard() => _action(() async {
    final track = summary;
    if (track == null) return;
    await _release();
    await backend.call('track_discard', {'id': track.id});
    _clearSession();
  });

  void _clearSession() {
    summary = null;
    _filter = null;
    _intervalStart = null;
    _points = [];
    _pendingWrite = null;
    _pendingOp = null;
    _needsPause = null;
    _rejectedWrite = false;
    active = Duration.zero;
    walking = false;
    showScope = false;
    _climb.reset();
    problem = null;
  }

  Future<TrackGeometry> readGeometry(String id, {int from = 0}) async =>
      TrackGeometry.fromJson(await backend.call('track_geometry', {'id': id, 'from': from}));

  Future<List<NbEntry>> visible() async {
    final r = await backend.call('track_visible');
    return [for (final entry in r['entries'] as List) NbEntry.fromJson(entry as Map)];
  }

  void _update(Map json) => summary = TrackSummary.fromJson(json);

  void _changed() {
    if (!_closed) notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _tick();
    if (state == AppLifecycleState.resumed && recording) {
      final generation = _generation;
      unawaited(_run(() async {
        if (generation != _generation || !recording || _closed) return;
        if (!await _access(ask: false)) {
          await _pause(problem?.startsWith('Turn on') == true ? 'service' : 'permission');
        }
      }));
    }
    if (state == AppLifecycleState.resumed) _changed();
  }

  @override
  void dispose() {
    if (_attached) WidgetsBinding.instance.removeObserver(this);
    _closed = true;
    if (recording) {
      unawaited(_run(() => _pause('stream')));
    }
    super.dispose();
  }
}


/// Provisional meter totals for the strip. The saved track uses the complete
/// smoothed runs. Consecutive samples must share their source and reference.
class _LiveClimb {
  double _up = 0, _down = 0;
  double? _anchor;
  (String?, String?)? _source;
  bool _measured = false;

  (double?, double?) get totals => _measured ? (_up, _down) : (null, null);

  void add(TrackPoint point) {
    final height = point.elevation;
    final source = (point.heightSource, point.heightReference);
    if (height == null || _source != source) endRun();
    if (height == null) return;
    final anchor = _anchor;
    if (anchor == null) {
      _anchor = height;
      _source = source;
      return;
    }
    _measured = true;
    final delta = height - anchor;
    if (delta.abs() < 3) return;
    if (delta > 0) {
      _up += delta;
    } else {
      _down -= delta;
    }
    _anchor = height;
  }

  void endRun() {
    _anchor = null;
    _source = null;
  }

  void reset() {
    endRun();
    _up = 0;
    _down = 0;
    _measured = false;
  }
}
