import 'dart:async';
import 'dart:io';

import 'package:cache/location/position_source.dart';
import 'package:cache/notebook/notebook_state.dart';
import 'package:cache/tracks/track_recorder.dart';
import 'package:cache/tracks/track_model.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';

class _Permission implements PositionSource {
  int prompts = 0;
  @override
  Future<LocationPermissionState> permission() async =>
      LocationPermissionState.granted;
  @override
  Future<LocationPermissionState> requestPermission() async {
    prompts++;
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

void main() {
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
      final permission = _Permission();
      var at = DateTime.utc(2026, 12, 21, 22);
      var boot = 0;
      var inFront = true;
      final backend = _ObservedBackend(CoreNotebookBackend(() async => core));
      final recorder = TrackRecorder(
        backend: backend,
        position: permission,
        stream: (_) => gps.stream,
        serviceChanges: () => const Stream.empty(),
        foreground: () => inFront,
        android: false,
        ios: true,
        now: () => at,
        elapsedMs: () async => boot,
      );
      addTearDown(recorder.dispose);
      addTearDown(gps.close);
      Future<void> move(double lon, int seconds) async {
        at = at.add(Duration(seconds: seconds));
        boot += seconds * 1000;
        gps.add(
          Position(
            latitude: 0,
            longitude: lon,
            timestamp: at,
            accuracy: 4,
            altitude: 50,
            altitudeAccuracy: 3,
            heading: 0,
            headingAccuracy: 0,
            speed: 4,
            speedAccuracy: 1,
          ),
        );
        await Future<void>.delayed(Duration.zero);
      }

      await recorder.start();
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
      expect(permission.prompts, 0);

      final exported = await core.notebook('track_export', {'id': id});
      final file = exported['gpx'] as String;
      expect(exported['all_points_timed'], isTrue);
      expect('<trkseg>'.allMatches(file), hasLength(2));
      expect('<time>'.allMatches(file), hasLength(4));
      expect('<ele>50.000</ele>'.allMatches(file), hasLength(4));
      expect(file, contains('reason="resume"'));
      expect(file, isNot(contains(id)));
      expect((await recorder.visible()).single.id, id);
    },
    skip: Platform.environment['CACHE_CORE_LIB'] == null
        ? 'CACHE_CORE_LIB is not set'
        : null,
  );
}


class _ObservedBackend implements NotebookBackend {
  _ObservedBackend(this.inner);
  final NotebookBackend inner;
  Completer<Map<String, dynamic>>? checkpoint;

  @override
  Future<Map<String, dynamic>> call(String op, [Map<String, dynamic> args = const {}]) async {
    final result = await inner.call(op, args);
    if (checkpoint case final waiting? when op == 'track_checkpoint' && !waiting.isCompleted) {
      waiting.complete(result);
    }
    return result;
  }
}
