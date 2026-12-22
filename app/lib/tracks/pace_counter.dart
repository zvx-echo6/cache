import 'dart:async';

import 'package:flutter/foundation.dart';

import 'pace_model.dart';
import 'track_recorder.dart';

/// Owns optional walking sensors and their local calibration. It has no path
/// that publishes a location fix or changes a track's geometry or GPS totals.
class PaceCounter extends ChangeNotifier {
  PaceCounter({
    required this.recorder,
    required this.source,
    required this.android,
    DateTime Function()? now,
    Future<void> Function(Duration)? wait,
  }) : _now = now ?? DateTime.now, _wait = wait ?? Future<void>.delayed;

  final TrackRecorder recorder;
  final StepSource source;
  final bool android;
  final DateTime Function() _now;
  final Future<void> Function(Duration) _wait;
  final gap = PaceGap();

  Future<void> _tail = Future.value();
  Future<void>? _load;
  StreamSubscription<StepReading>? _readings;
  int? _lastStepCheckpoint;
  bool _checkpointQueued = false, _checkpointAgain = false;
  StepInterval? _interval;
  String? _track;
  String? _intervalTrack;
  int _epoch = 0, _previousSteps = 0, _manualPrior = 0;
  bool _approximate = false, _disposed = false, _attached = false, _processing = false;
  bool _finishingCalibration = false;
  DateTime? _calibrationStarted, _calibrationEnd;
  DateTime? _stepCutoff;
  int? _calibrationBase, _calibrationLast, _calibrationResets;
  double? _course;
  PaceCalibration? calibration, candidate;
  StepAccess? access;
  String? problem;

  bool get counting => recorder.walking;
  bool get automatic => _interval != null && _intervalTrack != null;
  bool get approximate => _approximate || (_interval?.approximate ?? false);
  bool get calibrating => _calibrationStarted != null;
  bool get calibrationReady => _calibrationBase != null;
  bool get finishingCalibration => _finishingCalibration;
  bool get busy => _processing;
  int get sessionSteps => _previousSteps + (automatic ? _interval!.steps : 0) + _manualPrior + (gap.manualSteps ?? 0);

  void attach() {
    if (_attached) return;
    _attached = true;
    recorder.addListener(_trackChanged);
    _trackChanged();
  }

  Future<void> load() => _load ??= _run(() async {
    try {
      final row = await recorder.backend.call('track_calibration');
      calibration = PaceCalibration.checked((row['metres'] as num?)?.toDouble(), row['steps'] as int?);
    } catch (_) {
      problem = 'Pace calibration could not be read.';
      _load = null;
    }
    _notify();
  });

  Future<T> _run<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> _user(Future<void> Function() action) async {
    if (_processing || _disposed) return;
    _processing = true;
    _notify();
    try {
      await load();
      await _run(action);
    } catch (_) {
      problem = 'Pace counting could not complete. Try again or use a hand count.';
    } finally {
      _processing = false;
      _notify();
    }
  }

  Future<bool> _authorize() async {
    access = await source.status();
    if (access == StepAccess.ask || android && access == StepAccess.denied) {
      access = await source.authorize();
    }
    if (access != StepAccess.allowed) {
      problem = access == StepAccess.denied ? 'Motion access was declined. You can enter a hand count.' :
        'This phone has no available step counter. You can enter a hand count.';
      return false;
    }
    return true;
  }

  Future<void> enable(bool on) => _user(() async {
    if (recorder.summary == null) return;
    problem = null;
    if (!on) {
      await _closeInterval(_now());
      recorder.setWalking(false);
      gap.reset();
      return;
    }
    recorder.setWalking(true);
    if (await _authorize() && recorder.recording) {
      await _startInterval(recorder.summary!.id);
    }
    _updateGap();
  });

  void _trackChanged() {
    if (_disposed) return;
    _updateGap();
    final current = recorder.summary?.id;
    final stopped = !recorder.recording && _intervalTrack != null;
    final shouldRestart = recorder.recording && counting && access == StepAccess.allowed && !automatic && !calibrating;
    if (current == _track && !stopped && !shouldRestart) return;
    final cutoff = recorder.pauseCutoff ?? recorder.summary?.checkpoint ?? _now();
    unawaited(_run(() async {
      try {
        if (_disposed) return;
        if (stopped && _intervalTrack != null) {
          if (calibrating) _rejectCalibration('Calibration was interrupted. Your saved calibration is unchanged.');
          await _closeInterval(cutoff);
        }
        final track = recorder.summary?.id;
        if (track != _track) {
          _track = track;
          gap.reset();
          _manualPrior = 0;
          _previousSteps = 0;
          _approximate = false;
          if (track != null) {
            final rows = await recorder.backend.call('track_walk', {'id': track});
            _previousSteps = (rows['steps'] as int?) ?? 0;
            _approximate = rows['approximate'] == true;
          }
        }
        if (recorder.recording && counting && access == StepAccess.allowed && !automatic && !calibrating) {
          await _startInterval(recorder.summary!.id);
        }
      } catch (_) {
        problem = 'Walking totals could not be saved just now.';
      }
      _notify();
    }));
  }

  void _updateGap() {
    final old = gap.manualSteps;
    final wasOpen = gap.open;
    gap.update(weak: counting && recorder.recording && recorder.weakGps,
      lastGood: recorder.lastReliableFix, now: _now());
    if (wasOpen && !gap.open && old != null) _manualPrior += old;
    if (wasOpen != gap.open) _notify();
  }

  Future<void> _startInterval(String? track) async {
    if (_interval != null) return;
    final interval = StepInterval(++_epoch, _now(), approximate: android);
    _interval = interval;
    _intervalTrack = track;
    _readings ??= source.readings.listen(_sample, onError: (Object _) => _sensorError());
    try {
      _lastStepCheckpoint = track == null ? null : await recorder.bootMilliseconds();
      await source.start(interval.epoch);
    } catch (_) {
      _interval = null;
      _intervalTrack = null;
      access = StepAccess.unavailable;
      problem = 'The step counter could not start. You can enter a hand count.';
    }
  }

  void _sample(StepReading sample) {
    final interval = _interval;
    if (_disposed || interval == null || sample.epoch != interval.epoch) return;
    if (_stepCutoff case final cutoff? when sample.at.isAfter(cutoff)) return;
    if (sample.error != null) {
      _sensorError();
      return;
    }
    final previous = interval.steps;
    final previousAt = interval.latest;
    if (!interval.add(sample)) return;
    final track = _intervalTrack;
    if (track != null) {
      gap.add((steps: _previousSteps + interval.steps, at: sample.at));
      if (previousAt != null && interval.steps > previous) {
        recorder.noteWalkingSteps(interval.steps - previous, from: previousAt, at: sample.at);
      }
      _checkpointFromSample(track, interval);
    }
    final start = _calibrationStarted, end = _calibrationEnd;
    if (start != null && !sample.at.isBefore(start) && (end == null || !sample.at.isAfter(end))) {
      _calibrationBase ??= interval.steps;
      _calibrationResets ??= interval.resets;
      _calibrationLast = interval.steps;
    }
    _notify();
  }

  void _checkpointFromSample(String track, StepInterval interval) {
    if (_checkpointQueued) {
      _checkpointAgain = true;
      return;
    }
    _checkpointQueued = true;
    unawaited(_run(() async {
      try {
        final writtenAt = _lastStepCheckpoint;
        if (_disposed || _interval != interval || writtenAt == null) return;
        final boot = await recorder.bootMilliseconds();
        if (_disposed || _interval != interval || boot - writtenAt < TrackRecorder.checkpointEvery.inMilliseconds) return;
        _lastStepCheckpoint = boot;
        await _writeInterval(track, interval, interval.latest ?? _now());
      } catch (_) {
        problem = 'Walking totals could not be saved just now.';
        _notify();
      } finally {
        final again = _checkpointAgain;
        _checkpointQueued = false;
        _checkpointAgain = false;
        final current = _interval, currentTrack = _intervalTrack;
        if (again && !_disposed && current != null && currentTrack != null) {
          _checkpointFromSample(currentTrack, current);
        }
      }
    }));
  }

  void _sensorError() {
    access = StepAccess.unavailable;
    problem = 'Automatic steps stopped. You can enter a hand count.';
    if (calibrating) _rejectCalibration('The step sensor stopped. Your saved calibration is unchanged.');
    gap.shiftToManual(gap.latest?.at ?? _now());
    unawaited(_run(() => _closeInterval(_now())));
    _notify();
  }

  Future<void> _writeInterval(String id, StepInterval interval, DateTime cutoff) async {
    try {
      final end = cutoff.isBefore(interval.started) ? interval.started : cutoff;
      await recorder.backend.call('track_walk', {
        'id': id, 'interval': 'sensor-${interval.started.microsecondsSinceEpoch}',
        'from_ms': interval.started.millisecondsSinceEpoch, 'to_ms': end.millisecondsSinceEpoch,
        'steps': interval.steps, 'approximate': interval.approximate,
      });
    } catch (_) {
      problem = 'Walking totals could not be saved just now.';
      _notify();
    }
  }

  Future<void> _closeInterval(DateTime cutoff) async {
    final interval = _interval, track = _intervalTrack;
    if (interval == null || _stepCutoff != null) return;
    _stepCutoff = cutoff;
    _lastStepCheckpoint = null;
    try {
      final total = await source.stop(cutoff).timeout(const Duration(seconds: 5));
      if (total != null && !total.at.isAfter(cutoff)) {
        if (android) {
          interval.add(total);
        } else {
          interval.reconcile(total, cutoff);
        }
      }
    } catch (_) {
      interval.approximate = true;
    }
    interval.clip(cutoff);
    _interval = null;
    _intervalTrack = null;
    _stepCutoff = null;
    await _readings?.cancel();
    _readings = null;
    if (track != null) {
      await _writeInterval(track, interval, cutoff);
      _previousSteps += interval.steps;
      _approximate |= interval.approximate;
    } else if (_finishingCalibration && interval.hasBaseline) {
      _calibrationLast = interval.steps;
    }
    _notify();
  }

  Future<void> manualGap(int count, {required bool paces}) => _user(() async {
    final track = recorder.summary?.id, since = gap.since;
    if (track == null || since == null || count < 0 || count > 100000) return;
    final steps = paces ? count * 2 : count;
    await recorder.backend.call('track_walk', {
      'id': track, 'interval': 'manual-${since.microsecondsSinceEpoch}',
      'from_ms': since.millisecondsSinceEpoch, 'to_ms': _now().millisecondsSinceEpoch,
      'steps': steps, 'approximate': true,
    });
    gap.manualSteps = steps;
  });

  Future<void> beginCalibration(double? metres) => _user(() async {
    final valid = PaceCalibration.checked(metres, 1);
    if (valid == null) {
      problem = 'Enter a measured distance greater than zero.';
      return;
    }
    problem = null;
    candidate = null;
    if (!await _authorize()) return;
    _course = valid.metres;
    _calibrationStarted = _now();
    if (_interval == null) await _startInterval(null);
    if (_interval == null) _rejectCalibration('Automatic counting is unavailable. You can enter your measured count.');
  });

  Future<void> endCalibration() => _user(() async {
    if (!calibrationReady || _finishingCalibration) return;
    final interval = _interval;
    if (interval == null) return;
    final cutoff = _now();
    _calibrationEnd = cutoff;
    _finishingCalibration = true;
    _notify();
    await _wait(android ? const Duration(seconds: 11) : const Duration(seconds: 3));
    if (_intervalTrack == null) await _closeInterval(cutoff);
    final steps = (_calibrationLast ?? 0) - (_calibrationBase ?? 0);
    candidate = _calibrationResets == interval.resets ? PaceCalibration.checked(_course, steps) : null;
    _clearCalibration();
    if (candidate == null) problem = 'No valid step count. Repeat the course or enter the count.';
  });

  Future<void> cancelCalibration() => _user(() async {
    _clearCalibration();
    if (_intervalTrack == null) await _closeInterval(_now());
  });

  Future<void> manualCalibration(double? metres, int? count, {required bool paces}) => _user(() async {
    if (_intervalTrack == null) await _closeInterval(_now());
    _clearCalibration();
    candidate = PaceCalibration.checked(metres, count == null ? null : (paces ? count * 2 : count));
    problem = candidate == null ? 'Enter a measured distance and a positive count.' : null;
  });

  Future<void> saveCalibration() => _user(() async {
    final next = candidate;
    if (next == null) return;
    await recorder.backend.call('track_calibration', {'metres': next.metres, 'steps': next.steps});
    calibration = next;
    candidate = null;
    problem = null;
  });

  void _rejectCalibration(String message) {
    candidate = null;
    _clearCalibration();
    problem = message;
  }

  void _clearCalibration() {
    _finishingCalibration = false;
    _calibrationStarted = null;
    _calibrationEnd = null;
    _calibrationBase = null;
    _calibrationLast = null;
    _calibrationResets = null;
    _course = null;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    if (_attached) recorder.removeListener(_trackChanged);
    _disposed = true;
    unawaited(_closeInterval(_now()).whenComplete(() => _readings?.cancel()));
    super.dispose();
  }
}
