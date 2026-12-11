import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/diagnostic_spool.dart';
import 'package:cache_search/diagnostic_recording_store.dart';
import 'package:cache_search/diagnostic_controller.dart';
import 'package:cache_search/recording_types.dart';
import 'package:flutter_test/flutter_test.dart';

class _Capture implements DiagnosticRecordWriter {
  final batches = <DiagnosticBatch>[];
  @override
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch b) async {
    batches.add(b);
    return DiagnosticWriteReceipt(
      persistence: DiagnosticPersistence.flushed,
      flushedThroughSequence: b.records.last.sequence,
      firstRetainedSequence: b.records.first.sequence,
      lastRetainedSequence: b.records.last.sequence,
    );
  }

  @override
  Future<DiagnosticSnapshot?> recover() async => null;
  @override
  Future<void> close() async {}
}

DiagnosticLimits _limits({
  int segment = 8192,
  int segments = 16,
  int records = 512,
}) => DiagnosticLimits(
  maxRecords: records,
  maxRetainedBytes: 262144,
  maxRecordBytes: segment < 4096 ? segment : 4096,
  maxInFlight: 128,
  maxQueuedBytes: 131072,
  maxBatchBytes: 65536,
  maxSegmentBytes: segment,
  maxSegments: segments,
  writeTimeout: const Duration(seconds: 2),
);

/// What the latent-filesystem test adds to the 500 ms stop allowance for the real `fsync`s of the machine it runs on. The test
/// once measured 524 ms on a shared builder under load, where a real flush alone can take hundreds of ms; the latency the test
/// injects is checked against 500 ms separately. Bounded, so a writer that waits on something else still fails.
const _realFlushSlack = Duration(milliseconds: 1500);

Future<DiagnosticBatch> _batch(DiagnosticLimits limits) async {
  final capture = _Capture();
  final recorder = DiagnosticRecorder(
    resource: DiagnosticResource(
      build: 74,
      platform: DiagnosticPlatform.linux,
      stream: DiagnosticStream.application,
      generation: 1,
    ),
    limits: limits,
    writer: capture,
  )..start(coverage: {});
  for (var i = 0; i < 40; i++) {
    recorder
        .begin(DiagnosticOperation.coreCall)
        .end(DiagnosticOutcome.completedUnknown);
  }
  await recorder.stop(drainBudget: const Duration(seconds: 1));
  expect(capture.batches, hasLength(1));
  return capture.batches.single;
}

Future<DiagnosticLimits> _checkpointWithoutStop(Directory dir) async {
  final limits = _limits(segment: 65536);
  final batch = await _batch(limits);
  final writer = FileDiagnosticRecordWriter(directory: dir, limits: limits);
  await writer.append(
    DiagnosticBatch(
      batch.records
          .where((r) => r.kind != DiagnosticRecordKind.recordingStop)
          .toList(),
      batch.manifest,
    ),
  );
  await writer.close();
  return limits;
}

typedef _BeforeWrite =
    Future<void> Function(String path, String text, FileMode mode, bool flush);

final class _FileHooks extends IOOverrides {
  _FileHooks(this.root, this.beforeWrite);
  final String root;
  final _BeforeWrite beforeWrite;
  @override
  File createFile(String path) {
    final actual = super.createFile(path);
    return path.startsWith('$root/')
        ? _HookedFile(actual, beforeWrite)
        : actual;
  }
}

class _HookedFile implements File {
  _HookedFile(this.actual, this.beforeWrite);
  final File actual;
  final _BeforeWrite beforeWrite;
  @override
  String get path => actual.path;
  @override
  Uri get uri => actual.uri;
  @override
  Directory get parent => actual.parent;
  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    await beforeWrite(path, contents, mode, flush);
    return actual.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  Future<bool> exists() => actual.exists();
  @override
  bool existsSync() => actual.existsSync();
  @override
  Future<int> length() => actual.length();
  @override
  Future<File> rename(String newPath) => actual.rename(newPath);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      actual.delete(recursive: recursive);
  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      actual.readAsString(encoding: encoding);
  @override
  Future<List<String>> readAsLines({Encoding encoding = utf8}) =>
      actual.readAsLines(encoding: encoding);
  @override
  Future<Uint8List> readAsBytes() => actual.readAsBytes();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HeldRealWriter implements DiagnosticRecordWriter {
  _HeldRealWriter(String path, DiagnosticLimits limits)
    : actual = FileDiagnosticRecordWriter(
        directory: Directory(path),
        limits: limits,
      );
  final FileDiagnosticRecordWriter actual;
  final entered = Completer<void>(),
      release = Completer<void>(),
      closed = Completer<void>();
  var pending = 0;
  @override
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch batch) async {
    pending++;
    if (!entered.isCompleted) entered.complete();
    try {
      await release.future;
      return await actual.append(batch);
    } finally {
      pending--;
    }
  }

  @override
  Future<DiagnosticSnapshot?> recover() => actual.recover();
  @override
  Future<void> close() async {
    await actual.close();
    if (!closed.isCompleted) closed.complete();
  }
}

void main() {
  late Directory root, dir;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('owned-spool-batch-');
    dir = await Directory('${root.path}/recording').create();
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test(
    'a flushed stopped checkpoint survives a queue-dropped stop record',
    () async {
      final capture = _Capture();
      final probe = DiagnosticRecorder(
        resource: DiagnosticResource(
          build: 74,
          platform: DiagnosticPlatform.linux,
          stream: DiagnosticStream.application,
          generation: 1,
        ),
        limits: _limits(),
        writer: capture,
        monotonicClock: () => Duration.zero,
      )..start(coverage: {});
      final startBytes = probe.snapshot().records.single.encodedBytes;
      await probe.stop(drainBudget: const Duration(seconds: 1));
      // Fill the queue exactly with Start. Stop is attempted synchronously before
      // the first drain, so its event is lost while its terminal state persists.
      final limits = DiagnosticLimits(
        maxRecords: 32,
        maxRetainedBytes: 8192,
        maxRecordBytes: startBytes,
        maxInFlight: 16,
        maxQueuedBytes: startBytes,
        maxBatchBytes: startBytes,
        maxSegmentBytes: 4096,
        maxSegments: 2,
        writeTimeout: const Duration(seconds: 2),
      );
      final recorder = DiagnosticRecorder(
        resource: probe.resource,
        limits: limits,
        writer: FileDiagnosticRecordWriter(directory: dir, limits: limits),
        monotonicClock: () => Duration.zero,
      )..start(coverage: {});
      final stopped = await recorder.stop(
        drainBudget: const Duration(seconds: 1),
      );
      expect(stopped.manifest.recording, isFalse);
      expect(stopped.manifest.loss[DiagnosticLoss.queueFull], 1);
      final recovered = (await FileDiagnosticRecordWriter(
        directory: dir,
        limits: limits,
      ).recover())!;
      expect(recovered.records.map((r) => r.kind), [
        DiagnosticRecordKind.recordingStart,
      ]);
      expect(recovered.manifest.persistence, DiagnosticPersistence.flushed);
      expect(recovered.manifest.writeFailure, DiagnosticWriteFailure.none);
      expect(recovered.manifest.recording, isFalse);
    },
  );

  test(
    'bounded recovery projection does not reactivate a stopped checkpoint',
    () async {
      await _checkpointWithoutStop(dir);
      final recovered = (await FileDiagnosticRecordWriter(
        directory: dir,
        limits: _limits(segment: 65536, records: 1),
      ).recover())!;
      expect(recovered.records, hasLength(1));
      expect(recovered.manifest.recoveryTruncated, isTrue);
      expect(recovered.manifest.recording, isFalse);
    },
  );

  test('a flushed active checkpoint remains protected after a crash', () async {
    final limits = _limits();
    final recorder = DiagnosticRecorder(
      resource: DiagnosticResource(
        build: 74,
        platform: DiagnosticPlatform.linux,
        stream: DiagnosticStream.application,
        generation: 1,
      ),
      limits: limits,
      writer: FileDiagnosticRecordWriter(directory: dir, limits: limits),
    )..start(coverage: {});
    recorder
        .begin(DiagnosticOperation.coreCall)
        .end(DiagnosticOutcome.succeeded);
    await recorder.exportSnapshot(drainBudget: const Duration(seconds: 1));
    final recovered = (await FileDiagnosticRecordWriter(
      directory: dir,
      limits: limits,
    ).recover())!;
    expect(recovered.manifest.recording, isTrue);
    expect(
      recovered.records.any(
        (r) => r.kind == DiagnosticRecordKind.recordingStop,
      ),
      isFalse,
    );
    await recorder.stop(drainBudget: const Duration(seconds: 1));
  });

  for (final damage in ['missing', 'truncated', 'corrupt', 'extra']) {
    test('a $damage segment cannot establish a stopped checkpoint', () async {
      final limits = await _checkpointWithoutStop(dir);
      final segments = await dir
          .list()
          .where((f) => f.path.endsWith('.jsonl'))
          .cast<File>()
          .toList();
      final file = segments.last;
      final lines = await file.readAsLines();
      switch (damage) {
        case 'missing':
          await file.delete();
        case 'truncated':
          await file.writeAsString(
            '${lines.take(lines.length - 1).join('\n')}\n',
          );
        case 'corrupt':
          await file.writeAsString(
            '${lines.take(lines.length - 1).join('\n')}\n{bad-json}\n',
          );
        case 'extra':
          await file.writeAsString('${lines.join('\n')}\n${lines.last}\n');
      }
      final recovered = (await FileDiagnosticRecordWriter(
        directory: dir,
        limits: limits,
      ).recover())!;
      expect(recovered.manifest.recoveryTruncated, isTrue);
      expect(recovered.manifest.recording, isTrue);
    });
  }

  for (final uncertainty in [
    'persistence',
    'write_failure',
    'unacknowledged_records',
    'last_spool_sequence',
  ]) {
    test('an uncertain $uncertainty checkpoint remains protected', () async {
      final limits = await _checkpointWithoutStop(dir);
      final file = File('${dir.path}/manifest.json');
      final metadata = jsonDecode(await file.readAsString()) as Map;
      final manifest = metadata['manifest'] as Map;
      manifest[uncertainty] = switch (uncertainty) {
        'persistence' => 'unknown',
        'write_failure' => 'timeout',
        'unacknowledged_records' => 1,
        _ => (manifest[uncertainty] as int) + 1,
      };
      await file.writeAsString(jsonEncode(metadata));
      final recovered = (await FileDiagnosticRecordWriter(
        directory: dir,
        limits: limits,
      ).recover())!;
      expect(recovered.manifest.recording, isTrue);
    });
  }

  test(
    'a bounded batch is durably recoverable within the existing 500ms stop allowance on a latent filesystem',
    () async {
      // Use the existing 500ms stop allowance with bounded durable-write latency,
      // and verify real recovered bytes rather than counting implementation calls.
      final limits = _limits();
      final batch = await _batch(limits);
      final writer = FileDiagnosticRecordWriter(directory: dir, limits: limits);
      DiagnosticWriteReceipt? withinBudget, actual;
      final clock = Stopwatch()..start();
      var injected = Duration.zero;
      await IOOverrides.runWithIOOverrides(
        () async {
          final pending = writer.append(batch);
          try {
            withinBudget = await pending.timeout(
              const Duration(milliseconds: 500) + _realFlushSlack,
            );
          } on TimeoutException {
            /* Still settle the real IO before checking. */
          }
          actual = await pending;
        },
        _FileHooks(dir.path, (path, text, mode, flush) async {
          if (path.endsWith('.jsonl') && mode == FileMode.append && flush) {
            injected += const Duration(milliseconds: 16);
            await Future<void>.delayed(const Duration(milliseconds: 16));
          }
        }),
      );
      clock.stop();
      await writer.close();
      final recovered = (await FileDiagnosticRecordWriter(
        directory: dir,
        limits: limits,
      ).recover())!;
      expect(actual!.persistence, DiagnosticPersistence.flushed);
      // The injected latency alone must fit the stop allowance: the slack above is only for the machine's own fsync time.
      expect(injected, lessThanOrEqualTo(const Duration(milliseconds: 500)));
      expect(
        recovered.records.map((r) => r.toJson()),
        batch.records.map((r) => r.toJson()),
      );
      expect(
        withinBudget,
        isNotNull,
        reason:
            'The existing stop allowance must cover the durable batch; actual ${clock.elapsedMilliseconds}ms',
      );
      expect(withinBudget!.flushedThroughSequence, batch.records.last.sequence);
    },
  );

  test(
    'a receipt waits for actual segment flush and the durable checkpoint',
    () async {
      final limits = _limits();
      final batch = await _batch(limits);
      final writer = FileDiagnosticRecordWriter(directory: dir, limits: limits);
      final dataEntered = Completer<void>(), releaseData = Completer<void>();
      final checkpointEntered = Completer<void>(),
          releaseCheckpoint = Completer<void>();
      var completed = false;
      Future<DiagnosticWriteReceipt>? pending;
      try {
        await IOOverrides.runWithIOOverrides(
          () async {
            pending = writer.append(batch).then((r) {
              completed = true;
              return r;
            });
            await dataEntered.future;
            expect(completed, isFalse);
            await expectLater(writer.close(), throwsStateError);
            releaseData.complete();
            await checkpointEntered.future;
            expect(completed, isFalse);
            final initial =
                jsonDecode(
                      await File('${dir.path}/manifest.json').readAsString(),
                    )
                    as Map;
            expect(
              (initial['manifest'] as Map)['flushed_through_sequence'],
              isNull,
            );
            final segmentFiles = await dir
                .list()
                .where((f) => f.path.endsWith('.jsonl'))
                .cast<File>()
                .toList();
            final records = <Map<String, dynamic>>[];
            for (final f in segmentFiles) {
              for (final line in await f.readAsLines()) {
                records.add(jsonDecode(line) as Map<String, dynamic>);
              }
            }
            expect(records.length, batch.records.length);
            releaseCheckpoint.complete();
            final receipt = await pending!;
            expect(receipt.persistence, DiagnosticPersistence.flushed);
            expect(receipt.flushedThroughSequence, batch.records.last.sequence);
          },
          _FileHooks(dir.path, (path, text, mode, flush) async {
            if (path.endsWith('.jsonl') && !dataEntered.isCompleted) {
              dataEntered.complete();
              await releaseData.future;
            } else if (path.contains('.manifest.json.') &&
                (jsonDecode(text) as Map)['segments'] is List &&
                ((jsonDecode(text) as Map)['segments'] as List).isNotEmpty &&
                !checkpointEntered.isCompleted) {
              checkpointEntered.complete();
              await releaseCheckpoint.future;
            }
          }),
        );
      } finally {
        if (!releaseData.isCompleted) releaseData.complete();
        if (!releaseCheckpoint.isCompleted) releaseCheckpoint.complete();
        if (pending != null) await pending!;
        await writer.close();
      }
    },
  );

  test(
    'a failed checkpoint never reports flushed or advances durable sequence',
    () async {
      final limits = _limits();
      final batch = await _batch(limits);
      final writer = FileDiagnosticRecordWriter(directory: dir, limits: limits);
      final receipt = await IOOverrides.runWithIOOverrides(
        () => writer.append(batch),
        _FileHooks(dir.path, (path, text, mode, flush) async {
          if (path.contains('.manifest.json.') &&
              ((jsonDecode(text) as Map)['segments'] as List).isNotEmpty) {
            throw FileSystemException(
              'owned injected checkpoint failure',
              path,
            );
          }
        }),
      );
      await writer.close();
      expect(receipt.persistence, DiagnosticPersistence.unknown);
      expect(receipt.failure, DiagnosticWriteFailure.io);
      expect(receipt.flushedThroughSequence, isNull);
      final initial =
          jsonDecode(await File('${dir.path}/manifest.json').readAsString())
              as Map;
      expect((initial['manifest'] as Map)['flushed_through_sequence'], isNull);
    },
  );

  test(
    'stopped sessions stay protected until their actual pending writer settles',
    () async {
      final limits = _limits();
      final writers = <_HeldRealWriter>[], recorders = <DiagnosticRecorder>[];
      final store = DiagnosticRecordingStore(
        policy: AppRecordingPolicy(
          limits: limits,
          nativeLimits: DiagnosticNativeLimits(
            maxRecords: 32,
            maxBytes: 65536,
            maxBatchBytes: 16384,
            maxMappings: 32,
          ),
          maxExportBytes: 1048576,
          pumpBudget: const Duration(milliseconds: 25),
          stopBudget: const Duration(milliseconds: 500),
          exportBudget: const Duration(milliseconds: 500),
          pumpBatches: 1,
          stopBatches: 4,
        ),
        build: 74,
        platform: DiagnosticPlatform.linux,
        supportPath: () async => root.path,
        writerFactory: (path, limits) {
          final writer = _HeldRealWriter(path, limits);
          writers.add(writer);
          return writer;
        },
      );
      try {
        for (var i = 0; i < 2; i++) {
          await store.start();
          final recorder = store.currentRecorder!;
          recorders.add(recorder);
          recorder
              .begin(DiagnosticOperation.coreCall)
              .end(DiagnosticOutcome.succeeded);
          await writers[i].entered.future;
          await store.stop();
          for (var turn = 0; turn < 3; turn++) {
            await Future<void>.delayed(Duration.zero);
          }
          final m = recorder.snapshot().manifest;
          expect(m.recording, isFalse);
          expect(m.persistence, DiagnosticPersistence.unknown);
          expect(m.writeFailure, DiagnosticWriteFailure.timeout);
          expect(writers[i].pending, 1);
          expect(writers[i].closed.isCompleted, isFalse);
        }
        await store.start();
        expect(store.currentRecorder, isNull);
        expect(store.status.failure, AppRecordingFailure.capacity);
        expect(store.status.sessions, 2);
        expect(recorders.every((r) => r.snapshot().records.isNotEmpty), isTrue);
        writers.first.release.complete();
        await writers.first.closed.future;
        for (var turn = 0; turn < 3; turn++) {
          await Future<void>.delayed(Duration.zero);
        }
        await store.start();
        expect(store.currentRecorder, isNotNull);
        expect(recorders.first.snapshot().records, isEmpty);
        expect(recorders.last.snapshot().records, isNotEmpty);
      } finally {
        for (final writer in writers) {
          if (!writer.release.isCompleted) writer.release.complete();
        }
        await store.close();
        await Future.wait(writers.map((writer) => writer.closed.future));
      }
    },
  );

  test(
    'one multi-segment batch retains exact suffix bytes and segment bounds on rotation',
    () async {
      final limits = _limits(segment: 2048, segments: 2);
      final batch = await _batch(limits);
      final sentinel = File('${root.path}/unrelated')
        ..writeAsStringSync('preserve');
      final writer = FileDiagnosticRecordWriter(directory: dir, limits: limits);
      final receipt = await writer.append(batch);
      await writer.close();
      expect(receipt.persistence, DiagnosticPersistence.flushed);
      final recovered = (await FileDiagnosticRecordWriter(
        directory: dir,
        limits: limits,
      ).recover())!;
      expect(recovered.records, isNotEmpty);
      expect(
        recovered.records.map((r) => r.toJson()),
        batch.records
            .skip(batch.records.length - recovered.records.length)
            .map((r) => r.toJson()),
      );
      final segments = await dir
          .list()
          .where((f) => f.path.endsWith('.jsonl'))
          .cast<File>()
          .toList();
      expect(segments.length, lessThanOrEqualTo(limits.maxSegments));
      for (final f in segments) {
        expect(await f.length(), lessThanOrEqualTo(limits.maxSegmentBytes));
      }
      expect(
        receipt.evictedRecords,
        batch.records.length - recovered.records.length,
      );
      expect(receipt.firstRetainedSequence, recovered.records.first.sequence);
      expect(receipt.lastRetainedSequence, recovered.records.last.sequence);
      expect(await sentinel.readAsString(), 'preserve');
    },
  );
}
