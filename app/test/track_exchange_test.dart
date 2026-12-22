import 'dart:async';
import 'dart:io';

import 'package:cache/location/android_background_positions.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/notebook/notebook_state.dart';
import 'package:cache/tracks/pace_counter.dart';
import 'package:cache/tracks/pace_model.dart';
import 'package:cache/tracks/track_recorder.dart';
import 'package:cache/tracks/track_model.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';

class _Permission implements PositionSource {
  _Permission({this.onPrompt});
  final void Function()? onPrompt;
  int prompts = 0;
  @override
  Future<LocationPermissionState> permission() async =>
      onPrompt == null || prompts > 0 ? LocationPermissionState.granted : LocationPermissionState.notAsked;
  @override
  Future<LocationPermissionState> requestPermission() async {
    prompts++;
    onPrompt?.call();
    return LocationPermissionState.granted;
  }

  @override
  Future<bool> serviceEnabled() async => true;
  @override
  Future<Fix> current() =>
      throw StateError('Recording must not await a first fix');
  @override
  Stream<Fix> stream() => const Stream.empty();
  @override
  Future<void> openAppSettings() async {}
  @override
  Future<void> openLocationSettings() async {}
}

class _StepSource implements StepSource {
  final controller = StreamController<StepReading>.broadcast(sync: true);
  late int epoch;
  StepReading? finalReading;
  @override
  Stream<StepReading> get readings => controller.stream;
  @override
  Future<StepAccess> status() async => StepAccess.allowed;
  @override
  Future<StepAccess> authorize() async => StepAccess.allowed;
  @override
  Future<void> start(int epoch) async => this.epoch = epoch;
  @override
  Future<StepReading?> stop(DateTime until) async => finalReading;
}

void main() {
  test('walking through complete GPS silence opens a step estimate and pauses partial', () async {
    final storage = await Directory.systemTemp.createTemp('cache-track-silence-');
    addTearDown(() => storage.delete(recursive: true));
    final core = await SearchCore.open(const [], extra: {
      'notebook': {'db_path': '${storage.path}/notebook.sqlite', 'media_dir': '${storage.path}/media'},
    });
    addTearDown(core.close);
    final gps = StreamController<Position>.broadcast();
    addTearDown(gps.close);
    final origin = DateTime.utc(2026, 12, 21, 22);
    var elapsed = 0;
    DateTime now() => origin.add(Duration(seconds: elapsed));
    final backend = _ObservedBackend(CoreNotebookBackend(() async => core));
    final recorder = TrackRecorder(backend: backend,
      position: _Permission(), stream: (_) => gps.stream, serviceChanges: () => const Stream.empty(),
      foreground: () => true, android: true, ios: false, now: now, elapsedMs: () async => elapsed * 1000);
    addTearDown(recorder.dispose);
    final steps = _StepSource();
    addTearDown(steps.controller.close);
    final paces = PaceCounter(recorder: recorder, source: steps, android: true, now: now)..attach();
    addTearDown(paces.dispose);
    final gap = Completer<void>();
    paces.addListener(() {
      if (paces.gap.open && !gap.isCompleted) gap.complete();
    });
    Future<void> fix(double lon, int seconds) async {
      elapsed = seconds;
      gps.add(Position(latitude: 0, longitude: lon, timestamp: now(), accuracy: 4,
        altitude: 0, altitudeAccuracy: 4, heading: 0, headingAccuracy: 0, speed: 0, speedAccuracy: 1));
      await Future<void>.delayed(Duration.zero);
    }

    await recorder.start();
    await paces.enable(true);
    await fix(0, 1);
    elapsed = 2;
    steps.controller.add(StepReading(epoch: steps.epoch, count: 1000, at: now(), bootMs: 2000));
    await fix(.001, 7);
    backend.startedWalk = Completer<void>();
    backend.resumeWalk = Completer<void>();
    addTearDown(() {
      if (!backend.resumeWalk!.isCompleted) backend.resumeWalk!.complete();
    });
    elapsed = 15;
    steps.controller.add(StepReading(epoch: steps.epoch, count: 1005, at: now(), bootMs: 15000));
    await backend.startedWalk!.future.timeout(const Duration(seconds: 2), onTimeout: () {
      fail('The first walking checkpoint never entered storage: ${paces.problem}');
    });
    elapsed = 42;
    backend.walkCheckpoint = Completer<Map<String, dynamic>>();
    steps.controller.add(StepReading(epoch: steps.epoch, count: 1040, at: now(), bootMs: 42000));
    await gap.future.timeout(const Duration(seconds: 2), onTimeout: () {
      fail('Weak GPS did not open the estimate: weak=${recorder.weakGps}, active=${recorder.active}, '
        'lastFix=${recorder.lastReliableFix}, steps=${paces.sessionSteps}, recording=${recorder.recording}');
    });
    expect(recorder.weakGps, isTrue);
    expect(paces.gap.steps, 40);
    backend.resumeWalk!.complete();
    final walking = await backend.walkCheckpoint!.future.timeout(const Duration(seconds: 2), onTimeout: () {
      fail('Walking checkpoint missing: ${paces.problem}');
    });
    expect(walking['steps'], 40, reason: 'a delivered sample checkpoints before any Dart timer fires');
    elapsed = 43;
    steps.finalReading = StepReading(epoch: steps.epoch, count: 1045,
      at: origin.add(const Duration(milliseconds: 42500)), bootMs: 42500);
    await recorder.pause();
    expect(recorder.summary?.partial, isTrue);
    await paces.enable(false);
    expect(backend.lastWalk?['steps'], 45, reason: 'the final sensor reading is cumulative, not an interval total');
  }, skip: Platform.environment['CACHE_CORE_LIB'] == null ? 'CACHE_CORE_LIB is not set' : null);

  test(
    'record, pause, resume and export the actual stored activity',
    () async {
      final storage = await Directory.systemTemp.createTemp(
        'cache-track-exchange-',
      );
      addTearDown(() => storage.delete(recursive: true));
      final core = await SearchCore.open(
        const [],
        extra: {
          'notebook': {
            'db_path': '${storage.path}/notebook.sqlite',
            'media_dir': '${storage.path}/media',
          },
          'user': {'db_path': '${storage.path}/user.sqlite'},
        },
      );
      addTearDown(core.close);
      final gps = StreamController<Position>.broadcast();
      var at = DateTime.utc(2026, 12, 21, 22);
      var boot = 0;
      var inFront = true;
      final permission = _Permission(onPrompt: () {
        inFront = false;
        Timer(const Duration(milliseconds: 80), () => inFront = true);
      });
      final backend = _ObservedBackend(CoreNotebookBackend(() async => core));
      final recorder = TrackRecorder(
        backend: backend,
        position: permission,
        stream: (_) => gps.stream,
        serviceChanges: () => const Stream.empty(),
        foreground: () => inFront,
        android: true,
        ios: false,
        now: () => at,
        elapsedMs: () async => boot,
      );
      addTearDown(recorder.dispose);
      addTearDown(gps.close);
      Future<void> move(double lon, int seconds) async {
        at = at.add(Duration(seconds: seconds));
        boot += seconds * 1000;
        gps.add(
          AndroidBackgroundPositions.decode({
            'latitude': 0.0, 'longitude': lon, 'timestamp': at.millisecondsSinceEpoch,
            'accuracy': 4.0, 'altitude': 50.0, 'altitude_accuracy': 3.0,
            'speed': 4.0, 'speed_accuracy': 1.0,
            'height_reference': lon == 0 ? 'ellipsoid' : 'msl',
          }),
        );
        await Future<void>.delayed(Duration.zero);
      }

      var explanations = 0;
      await recorder.start(explain: () async { explanations++; return true; });
      expect(inFront, isTrue);
      expect(recorder.recording, isTrue);
      expect(recorder.summary!.count, 0);
      final id = recorder.summary!.id;
      await move(0, 1);
      inFront = false;
      final checkpoint = backend.checkpoint = Completer<Map<String, dynamic>>();
      await move(.0009, 15);
      expect((await checkpoint.future.timeout(const Duration(seconds: 2)))['count'], 2);
      inFront = true;
      await recorder.chooseSampling(TrackSampling.detail);
      expect(recorder.recording, isTrue);
      expect(recorder.summary!.epoch, 0);
      expect(recorder.summary!.sampling, TrackSampling.detail);
      await recorder.pause();
      expect(recorder.recording, isFalse);
      expect(recorder.summary!.count, 2);
      expect(await recorder.visible(), isEmpty);
      await move(.0045, 90);
      await recorder.resume();
      await move(.0045, 1);
      await move(.0054, 15);
      await recorder.stop();
      expect(recorder.lastSaved?.id, id);
      expect(recorder.lastSaved?.track?.lineCount, 2);
      expect(recorder.lastSaved?.track?.metres, closeTo(200.15, .2));
      expect(recorder.lastSaved?.track?.active.inSeconds, 32);
      expect(permission.prompts, 1);
      expect(explanations, 1);

      final exported = await core.notebook('track_export', {'id': id});
      final file = exported['gpx'] as String;
      expect(exported['all_points_timed'], isTrue);
      expect('<trkseg>'.allMatches(file), hasLength(2));
      expect('<time>'.allMatches(file), hasLength(4));
      expect('<ele>50.000</ele>'.allMatches(file), hasLength(3));
      expect((await recorder.readGeometry(id)).segments.first.points.first.heightReference, 'ellipsoid');
      expect(file, contains('reason="resume"'));
      expect(file, isNot(contains(id)));
      expect((await recorder.visible()).single.id, id);
    },
    skip: Platform.environment['CACHE_CORE_LIB'] == null
        ? 'CACHE_CORE_LIB is not set'
        : null,
  );

  for (final invalidTerrain in [false, true]) {
    test('drop a rejected batch and save when terrain ${invalidTerrain ? 'is rejected' : 'throws'}', () async {
      final storage = await Directory.systemTemp.createTemp('cache-track-rejected-');
      addTearDown(() => storage.delete(recursive: true));
      final core = await SearchCore.open(const [], extra: {
        'notebook': {'db_path': '${storage.path}/notebook.sqlite', 'media_dir': '${storage.path}/media'},
      });
      addTearDown(core.close);
      final backend = _ObservedBackend(CoreNotebookBackend(() async => core));
      final gps = StreamController<Position>.broadcast();
      addTearDown(gps.close);
      var now = DateTime.utc(2026, 12, 21, 22);
      var boot = 0;
      final recorder = TrackRecorder(
        backend: backend, position: _Permission(), stream: (_) => gps.stream,
        serviceChanges: () => const Stream.empty(), foreground: () => true, android: false, ios: true,
        now: () => now, elapsedMs: () async => boot,
        elevation: (_) async {
          if (!invalidTerrain) throw StateError('Terrain tiles failed');
          return (terrain: [(seq: 99, metres: 600.0)], ascent: 50.0, descent: 10.0, partial: false);
        },
      );
      addTearDown(recorder.dispose);
      Future<void> fix(double lon, int seconds) async {
        now = now.add(Duration(seconds: seconds));
        boot += seconds * 1000;
        gps.add(Position(latitude: 0, longitude: lon, timestamp: now, accuracy: 4,
          altitude: 50, altitudeAccuracy: 3, heading: 0, headingAccuracy: 0, speed: 3, speedAccuracy: 1));
        await Future<void>.delayed(Duration.zero);
      }

      await recorder.start();
      final checkpoint = backend.checkpoint = Completer<Map<String, dynamic>>();
      await fix(0, 1);
      await fix(.0003, 6);
      expect((await checkpoint.future.timeout(const Duration(seconds: 2)))['count'], 2);
      backend.rejectNext = true;
      await fix(.0006, 3);
      await recorder.pause();
      expect(recorder.summary?.partial, isTrue);
      expect(recorder.summary?.count, 2);
      expect(recorder.recording, isFalse);
      await recorder.resume();
      expect(recorder.recording, isTrue);
      await fix(.0009, 1);
      await fix(.0012, 6);
      await recorder.stop();
      final track = recorder.lastSaved?.track;
      expect(track?.count, 4);
      expect(track?.lineCount, 2);
      expect(track?.partial, isTrue);
      expect(track?.heightPartial, isTrue);
      expect(track?.ascent, isNull);
      expect(track?.descent, isNull);
    }, skip: Platform.environment['CACHE_CORE_LIB'] == null ? 'CACHE_CORE_LIB is not set' : null);
  }
}

class _ObservedBackend implements NotebookBackend {
  _ObservedBackend(this.inner);
  final NotebookBackend inner;
  Completer<Map<String, dynamic>>? checkpoint;
  Completer<Map<String, dynamic>>? walkCheckpoint;
  Completer<void>? startedWalk, resumeWalk;
  Map<String, dynamic>? lastWalk;
  bool rejectNext = false;

  @override
  Future<Map<String, dynamic>> call(String op, [Map<String, dynamic> args = const {}]) async {
    if (op == 'track_walk' && args['steps'] == 5 && startedWalk != null) {
      startedWalk!.complete();
      await resumeWalk!.future;
    }
    if (rejectNext && (op == 'track_checkpoint' || op == 'track_pause') && (args['points'] as List).isNotEmpty) {
      rejectNext = false;
      return inner.call(op, {...args, 'count': -1});
    }
    final result = await inner.call(op, args);
    if (checkpoint case final waiting? when op == 'track_checkpoint' && !waiting.isCompleted) {
      waiting.complete(result);
    }
    if (walkCheckpoint case final waiting? when op == 'track_walk' && args['steps'] == 40 && !waiting.isCompleted) {
      waiting.complete(args);
    }
    if (op == 'track_walk' && args.containsKey('steps')) lastWalk = args;
    return result;
  }
}
