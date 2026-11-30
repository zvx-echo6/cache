@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'package:cache/platform/app_recording.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'recording_test_support.dart';

void main() {
  test(
    'candidate profile volume, disk, RSS and synchronous-ingress measurement',
    () async {
      final dir = Directory.systemTemp.createTempSync('recording-volume-');
      final policy = AppRecordingPolicy.candidate();
      final c = createAppRecording(
        policy: policy,
        build: 65,
        platform: DiagnosticPlatform.linux,
        supportPath: () async => dir.path,
      );
      const count = 10000;
      final rssBefore = ProcessInfo.currentRss;
      final off = Stopwatch()..start();
      for (var i = 0; i < count; i++) {
        diagnosticBegin(() => c.currentRecorder, DiagnosticOperation.coreCall);
      }
      off.stop();
      try {
        await c.start();
        final r = c.currentRecorder!;
        final ingress = Stopwatch(), wall = Stopwatch()..start();
        for (var i = 0; i < count; i++) {
          ingress.start();
          diagnosticBegin(
            () => c.currentRecorder,
            DiagnosticOperation.coreCall,
            suboperation: DiagnosticSuboperation.coreStatus,
          )?.end(DiagnosticOutcome.completedUnknown);
          ingress.stop();
          if (i % 32 == 0) {
            await r.exportSnapshot(drainBudget: const Duration(seconds: 1));
          }
        }
        await c.stop();
        await recordingSettled();
        wall.stop();
        final rssAfterRecording = ProcessInfo.currentRss;
        final snap = r.snapshot();
        final retainedBytes = snap.records.fold<int>(
          0,
          (sum, row) => sum + utf8.encode(jsonEncode(row.toJson())).length,
        );
        final exportClock = Stopwatch()..start();
        final bundle = (await c.export())!;
        exportClock.stop();
        final exportBytes =
            utf8.encode(bundle.recordsJsonl).length +
            utf8.encode(bundle.manifestJson).length +
            utf8.encode(bundle.summaryText).length;
        var disk = 0;
        await for (final file in dir.list(
          recursive: true,
          followLinks: false,
        )) {
          if (file is File) {
            disk += await file.length();
          }
        }
        final result = <String, Object?>{
          'candidateNotShippingDefault': true,
          'operations': count,
          'offIngressMicros': off.elapsedMicroseconds,
          'onIngressMicros': ingress.elapsedMicroseconds,
          'recordingWallMicros': wall.elapsedMicroseconds,
          'exportMicros': exportClock.elapsedMicroseconds,
          'rssBeforeBytes': rssBefore,
          'rssAfterRecordingBytes': rssAfterRecording,
          'rssAfterExportBytes': ProcessInfo.currentRss,
          'processMaxRssBytes': ProcessInfo.maxRss,
          'retainedRecords': snap.records.length,
          'retainedEncodedBytes': retainedBytes,
          'ownedDiskBytes': disk,
          'exportEncodedBytes': exportBytes,
          'loss': snap.manifest.loss.map((k, v) => MapEntry(k.name, v)),
          'limitations':
              'Linux Flutter fixture; no loaded model, physical devices, native producers or OS share copies. RSS includes VM/GC/test allocations; not a hard bound or phone latency proof.',
        };
        const output = String.fromEnvironment('RECORDING_VOLUME_OUTPUT');
        if (output.isNotEmpty) {
          File(output).writeAsStringSync(jsonEncode(result));
        }
        expect(
          retainedBytes,
          lessThanOrEqualTo(policy.limits.maxRetainedBytes),
        );
        expect(
          snap.records.length,
          lessThanOrEqualTo(policy.limits.maxRecords),
        );
        expect(exportBytes, lessThanOrEqualTo(policy.maxExportBytes));
        expect(
          disk,
          lessThanOrEqualTo(
            policy.limits.maxSegments * policy.limits.maxSegmentBytes +
                policy.limits.maxRetainedBytes,
          ),
        );
      } finally {
        await c.stop();
        c.dispose();
        await recordingSettled();
        await dir.delete(recursive: true);
      }
    },
  );
}
