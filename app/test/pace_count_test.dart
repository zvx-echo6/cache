import 'dart:async';

import 'package:cache/location/position_source.dart';
import 'package:cache/notebook/notebook_state.dart';
import 'package:cache/tracks/pace_counter.dart';
import 'package:cache/tracks/pace_model.dart';
import 'package:cache/tracks/track_recorder.dart';
import 'package:flutter_test/flutter_test.dart';

final t0 = DateTime.utc(2026, 12, 21, 22);

StepReading reading(int epoch, int count, int seconds, {int? bootMs}) =>
    StepReading(epoch: epoch, count: count, at: t0.add(Duration(seconds: seconds)), bootMs: bootMs);

class _Store implements NotebookBackend {
  Map<String, dynamic> calibration = {'metres': 100, 'steps': 130};

  @override
  Future<Map<String, dynamic>> call(String op, [Map<String, dynamic> args = const {}]) async {
    if (op != 'track_calibration') return {};
    if (args.isNotEmpty) calibration = args;
    return calibration;
  }
}

class _Steps implements StepSource {
  _Steps(this.access);
  StepAccess access;
  final stream = StreamController<StepReading>.broadcast(sync: true);
  int starts = 0, prompts = 0, stops = 0;
  int? epoch;

  @override
  Future<StepAccess> status() async => access;
  @override
  Future<StepAccess> authorize() async {
    prompts++;
    return access;
  }
  @override
  Stream<StepReading> get readings => stream.stream;
  @override
  Future<void> start(int epoch) async {
    starts++;
    this.epoch = epoch;
  }
  @override
  Future<StepReading?> stop(DateTime until) async {
    stops++;
    return null;
  }
}

void main() {
  test('two steps make a pace, with odd steps and no stride rounding', () {
    final c = PaceCalibration.checked(100, 130)!;
    expect(c.pacesPer100, 65);
    expect(c.estimate(78), 60);
    expect(c.estimate(79), closeTo(60.7692307, 1e-6));
    expect(PaceCalibration.checked(100, 131)!.pacesPer100, 65.5);
    expect(PaceCalibration.checked(double.nan, 130), isNull);
    expect(PaceCalibration.checked(100, 0), isNull);
  });

  test('dropout uses a timestamped baseline and one cumulative hand count', () {
    final gap = PaceGap()..add((steps: 10, at: t0));
    final good = t0.add(const Duration(seconds: 5));
    gap.add((steps: 12, at: good));
    gap.add((steps: 25, at: t0.add(const Duration(seconds: 15))));
    gap.update(weak: true, lastGood: good, now: t0.add(const Duration(seconds: 30)));
    gap.add((steps: 90, at: t0.add(const Duration(seconds: 42))));
    expect(gap.steps, 78);
    expect(gap.sinceLastFix, isTrue);
    gap.manualSteps = 79;
    gap.manualSteps = 80;
    expect(gap.steps, 80);
    gap.update(weak: false, lastGood: t0.add(const Duration(seconds: 50)), now: t0);
    expect(gap.steps, isNull);
  });

  test('timestamped steps cannot bridge resets or paused intervals', () {
    final first = StepInterval(1, t0, approximate: true);
    expect(first.add(reading(1, 1051, 1, bootMs: 1000)), isTrue);
    expect(first.add(reading(1, 1057, 3, bootMs: 3000)), isTrue);
    expect(first.add(reading(1, 1059, 2, bootMs: 2000)), isFalse);
    expect(first.add(reading(1, 2, 5, bootMs: 5000)), isTrue);
    expect(first.steps, 6);
    expect(first.resets, 1);
    first.add(reading(1, 10, 8, bootMs: 8000));
    first.clip(t0.add(const Duration(seconds: 6)));
    expect(first.steps, 6);
    final resumed = StepInterval(2, t0.add(const Duration(seconds: 12)), approximate: true);
    expect(resumed.add(reading(1, 2000, 11)), isFalse);
    expect(resumed.add(reading(2, 15, 13)), isTrue);
    expect(resumed.steps, 0);
    resumed.add(reading(2, 18, 14));
    expect(resumed.steps, 3);
  });

  test('a cumulative Android reading catches up after a gap in callbacks', () {
    final interval = StepInterval(1, t0, approximate: true);
    expect(interval.add(reading(1, 430, 0, bootMs: 1000)), isTrue);
    expect(interval.add(reading(1, 782, 180, bootMs: 181000)), isTrue);
    expect(interval.steps, 352);
    expect(interval.add(reading(1, 783, 181, bootMs: 182000)), isTrue);
    expect(interval.steps, 353);
  });

  test('the iPhone interval query replaces overlapping callbacks once', () {
    final interval = StepInterval(1, t0, approximate: false);
    interval.add(reading(1, 0, 0));
    interval.add(reading(1, 76, 15));
    final stop = t0.add(const Duration(seconds: 20));
    interval.reconcile(reading(1, 78, 20), stop);
    interval.reconcile(reading(1, 78, 20), stop);
    interval.reconcile(reading(2, 500, 20), stop);
    expect(interval.steps, 78);
    expect(interval.approximate, isFalse);
  });

  test('motion denial leaves manual calibration usable and requires acceptance', () async {
    final backend = _Store();
    final gps = TrackRecorder(backend: backend, position: GeolocatorSource(),
      stream: (_) => const Stream.empty(), serviceChanges: () => const Stream.empty(),
      foreground: () => true, android: true, ios: false);
    final steps = _Steps(StepAccess.denied);
    final pace = PaceCounter(recorder: gps, source: steps, android: true);
    await pace.beginCalibration(100);
    expect(steps.prompts, 1);
    expect(steps.starts, 0);
    expect(pace.calibration!.steps, 130);
    await pace.manualCalibration(100, 65, paces: true);
    expect(pace.candidate!.steps, 130);
    await pace.manualCalibration(75, 81, paces: false);
    expect(backend.calibration['steps'], 130);
    await pace.saveCalibration();
    expect(backend.calibration, {'metres': 75.0, 'steps': 81});
    pace.dispose();
    gps.dispose();
    await steps.stream.close();
  });

  test('standalone iPhone calibration settles before its historical query', () async {
    final gps = TrackRecorder(backend: _Store(), position: GeolocatorSource(),
      stream: (_) => const Stream.empty(), serviceChanges: () => const Stream.empty(),
      foreground: () => true, android: false, ios: true);
    final steps = _Steps(StepAccess.allowed);
    final settle = Completer<void>();
    final waiting = Completer<Duration>();
    var now = t0;
    final pace = PaceCounter(recorder: gps, source: steps, android: false,
      now: () => now, wait: (duration) { waiting.complete(duration); return settle.future; });
    await pace.beginCalibration(100);
    steps.stream.add(reading(steps.epoch!, 0, 0));
    steps.stream.add(reading(steps.epoch!, 100, 60));
    now = t0.add(const Duration(seconds: 60));
    final finish = pace.endCalibration();
    expect(await waiting.future, const Duration(seconds: 3));
    expect(steps.stops, 0);
    settle.complete();
    await finish;
    expect(steps.stops, 1);
    expect(pace.candidate?.steps, 100);
    pace.dispose();
    gps.dispose();
    await steps.stream.close();
  });

  test('calibration waits for a baseline and rejects a reset without replacing a good value', () async {
    final backend = _Store();
    final gps = TrackRecorder(backend: backend, position: GeolocatorSource(),
      stream: (_) => const Stream.empty(), serviceChanges: () => const Stream.empty(),
      foreground: () => true, android: true, ios: false);
    final steps = _Steps(StepAccess.allowed);
    final pace = PaceCounter(recorder: gps, source: steps, android: true,
      now: () => t0.add(const Duration(seconds: 10)), wait: (_) async {});
    await pace.beginCalibration(100);
    expect(pace.calibrationReady, isFalse);
    steps.stream.add(reading(steps.epoch!, 201, 10));
    expect(pace.calibrationReady, isTrue);
    steps.stream.add(reading(steps.epoch!, 3, 11));
    await pace.endCalibration();
    expect(pace.candidate, isNull);
    expect(backend.calibration['steps'], 130);
    expect(steps.stops, 1);
    pace.dispose();
    gps.dispose();
    await steps.stream.close();
  });
}
