@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:cache/platform/app_recording.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'recording_test_support.dart';

Future<int> _heldOperation(
  DiagnosticRecorder recorder,
  Future<void> release,
) async {
  final span = recorder.begin(DiagnosticOperation.coreCall);
  await release;
  span.end(DiagnosticOutcome.succeeded);
  return recorder.snapshot().records.length;
}

void main() {
  test(
    'eviction releases stopped rings reachable from unresolved Dart operations',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'recording-retention-',
      );
      final writers = <GatedRecordingWriter>[];
      final c = createAppRecording(
        policy: recordingPolicy(),
        build: 65,
        platform: DiagnosticPlatform.linux,
        supportPath: () async => directory.path,
        writerFactory: (path, limits) {
          final writer = GatedRecordingWriter(path, limits)..gate.complete();
          writers.add(writer);
          return writer;
        },
      );
      final gates = <Completer<void>>[], operations = <Future<int>>[];
      final refs = <WeakReference<DiagnosticRecorder>>[],
          snapshots = <DiagnosticSnapshot>[];
      final rss = <int>[ProcessInfo.currentRss];
      try {
        for (var i = 0; i < 8; i++) {
          await c.start();
          expect(
            c.currentRecorder,
            isNotNull,
            reason:
                "cycle $i: ${c.status.failure.name}, sessions ${c.status.sessions}",
          );
          final r = c.currentRecorder!;
          for (var j = 0; j < 80; j++) {
            r
                .begin(DiagnosticOperation.coreCall)
                .end(DiagnosticOutcome.completedUnknown);
            if (j % 8 == 0) {
              await Future<void>.delayed(Duration.zero);
            }
          }
          final gate = Completer<void>();
          gates.add(gate);
          operations.add(_heldOperation(r, gate.future));
          refs.add(WeakReference(r));
          await c.stop();
          // Stop is bounded; scheduler turns alone do not prove real IO closed.
          // Keep the protected-session contract and wait for its actual receipt.
          await writers.last.closed.future;
          await recordingSettled();
          snapshots.add(r.snapshot());
          rss.add(ProcessInfo.currentRss);
        }
        final sizes = refs
            .map((ref) => ref.target?.snapshot().records.length ?? 0)
            .toList();
        final bytes = refs
            .map(
              (ref) =>
                  ref.target?.snapshot().records.fold<int>(
                    0,
                    (n, record) =>
                        n + utf8.encode(jsonEncode(record.toJson())).length,
                  ) ??
                  0,
            )
            .toList();
        final evidence = <String, Object?>{
          'cycles': 8,
          'unresolvedDartOperations': operations.length,
          'retainedRecordCounts': sizes,
          'retainedEncodedBytes': bytes,
          'rssSamplesBytes': rss,
          'platform': 'builder4 Linux Flutter test, no model loaded',
          'immutableSnapshotRecordCounts': snapshots
              .map((s) => s.records.length)
              .toList(),
        };
        const path = String.fromEnvironment('RECORDING_RETENTION_OUTPUT');
        if (path.isNotEmpty) {
          File(path).writeAsStringSync(jsonEncode(evidence));
        }
        expect(sizes.take(6), everyElement(0));
        expect(snapshots.every((s) => s.records.isNotEmpty), isTrue);
        for (final gate in gates) {
          gate.complete();
        }
        await Future.wait(operations);
        expect(
          refs.take(6).map((ref) => ref.target?.snapshot().records.length ?? 0),
          everyElement(0),
        );
      } finally {
        for (final gate in gates) {
          if (!gate.isCompleted) {
            gate.complete();
          }
        }
        await Future.wait(operations);
        await c.stop();
        await Future.wait(writers.map((writer) => writer.closed.future));
        c.dispose();
        await recordingSettled();
        await directory.delete(recursive: true);
      }
    },
  );
}
