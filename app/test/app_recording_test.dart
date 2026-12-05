@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/platform/app_recording.dart';
import 'package:cache/platform/diagnostic_spool.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

import 'recording_test_support.dart';

void main() {
  late Directory directory;
  final facades = <AppRecording>[];
  final recorders = <DiagnosticRecorder>[];
  final gates = <GatedRecordingWriter>[];
  AppRecording make({
    AppRecordingPolicy? policy,
    RecordingEndpoint? endpoint,
    DiagnosticRecordWriter Function(String, DiagnosticLimits)? writerFactory,
    Future<String> Function()? supportPath,
    Future<String> Function()? tempPath,
  }) {
    final recording = createAppRecording(
      policy: policy ?? recordingPolicy(),
      build: 65,
      platform: DiagnosticPlatform.ios,
      nativeEndpoint: () => endpoint,
      supportPath: supportPath ?? () async => directory.path,
      tempPath: tempPath ?? () async => '${directory.path}/tmp',
      writerFactory: writerFactory,
    );
    facades.add(recording);
    return recording;
  }

  Future<DiagnosticRecorder> start(AppRecording c) async {
    await c.start();
    final r = c.currentRecorder!;
    recorders.add(r);
    return r;
  }

  List<Directory> slots() => Directory(
    '${directory.path}/technical-recordings',
  ).listSync(followLinks: false).whereType<Directory>().toList();
  setUp(() {
    directory = Directory.systemTemp.createTempSync('recording-facade-');
  });
  tearDown(() async {
    for (final gate in gates) {
      if (!gate.gate.isCompleted) gate.gate.complete();
    }
    for (final r in recorders) {
      await r.stop(drainBudget: const Duration(milliseconds: 100));
    }
    for (final c in facades) {
      c.dispose();
    }
    if (gates.isNotEmpty) {
      await Future.wait(
        gates.map((g) => g.closed.future),
      ).timeout(const Duration(seconds: 2));
    }
    await recordingSettled();
    if (directory.existsSync()) await directory.delete(recursive: true);
    facades.clear();
    recorders.clear();
    gates.clear();
  });

  test(
    'default off constructs no writer, path, endpoint or recording',
    () async {
      var paths = 0, writes = 0;
      final c = make(
        supportPath: () async {
          paths++;
          return directory.path;
        },
        writerFactory: (p, l) {
          writes++;
          return FileDiagnosticRecordWriter(directory: Directory(p), limits: l);
        },
      );
      expect(c.currentRecorder, isNull);
      expect(c.status.phase, AppRecordingPhase.off);
      expect(
        diagnosticBegin(() => c.currentRecorder, DiagnosticOperation.coreCall),
        isNull,
      );
      expect(paths, 0);
      expect(writes, 0);
      expect(directory.listSync(), isEmpty);
    },
  );
  test(
    'real schema spool persists starts, final records and stop then exports',
    () async {
      final c = make(
        writerFactory: (path, limits) {
          final writer = GatedRecordingWriter(path, limits);
          gates.add(writer);
          return writer;
        },
      );
      final r = await start(c);
      final writer = gates.single;
      await writer.entered.future;
      // Starting enables capture; it does not await the initial disk append.
      // Establish a durable start before testing the final-record stop budget.
      var baselineReady = false;
      final baselineFuture = r
          .exportSnapshot(drainBudget: recordingPolicy().limits.writeTimeout)
          .then((snapshot) {
            baselineReady = true;
            return snapshot;
          });
      await recordingSettled();
      expect(baselineReady, isFalse);
      writer.gate.complete();
      final baseline = await baselineFuture;
      expect(baseline.manifest.writeFailure, DiagnosticWriteFailure.none);
      expect(
        baseline.manifest.flushedThroughSequence,
        baseline.manifest.attemptedSequence,
      );
      r
          .begin(
            DiagnosticOperation.coreCall,
            suboperation: DiagnosticSuboperation.coreStatus,
          )
          .end(DiagnosticOutcome.succeeded);
      await c.stop();
      await recordingSettled();
      expect(c.currentRecorder, isNull);
      expect(c.status.phase, AppRecordingPhase.off);
      final bundle = (await c.export())!;
      final rows = const LineSplitter()
          .convert(bundle.recordsJsonl)
          .map((line) => (jsonDecode(line) as Map)['record'] as Map)
          .toList();
      expect(rows.any((m) => m['kind'] == 'recordingStart'), isTrue);
      expect(rows.last['kind'], 'recordingStop');
      expect(r.snapshot().manifest.writeFailure, DiagnosticWriteFailure.none);
      expect(
        r.snapshot().manifest.flushedThroughSequence,
        r.snapshot().manifest.attemptedSequence,
      );
      expect(slots(), hasLength(1));
      expect(File('${slots().single.path}/manifest.json').existsSync(), isTrue);
    },
  );
  test(
    'stopping before the initial real append settles reports a truthful timeout',
    () async {
      final c = make(
        writerFactory: (path, limits) {
          final writer = GatedRecordingWriter(path, limits);
          gates.add(writer);
          return writer;
        },
      );
      final r = await start(c);
      final writer = gates.single;
      await writer.entered.future;
      expect(writer.closed.isCompleted, isFalse);
      await c.stop();
      final stopped = r.snapshot().manifest;
      expect(c.currentRecorder, isNull);
      expect(c.status.phase, AppRecordingPhase.off);
      expect(stopped.recording, isFalse);
      expect(stopped.writeFailure, DiagnosticWriteFailure.timeout);
      expect(stopped.persistence, DiagnosticPersistence.unknown);
      expect(stopped.unacknowledgedRecords, greaterThan(0));
      expect(stopped.flushedThroughSequence, isNull);
      expect(writer.closed.isCompleted, isFalse);
      writer.gate.complete();
      await writer.closed.future;
    },
  );
  test(
    'one stable getter sees replacement without rebuilding owners; old span stays old',
    () async {
      final c = make();
      DiagnosticRecorder? get() => c.currentRecorder;
      final first = await start(c);
      final oldSpan = diagnosticBegin(get, DiagnosticOperation.coreCall)!;
      final pending = Completer<Object>();
      final returned = runWithDiagnosticContext(oldSpan, () => pending.future);
      expect(identical(returned, pending.future), isTrue);
      await c.stop();
      await recordingSettled();
      final second = await start(c);
      final next = diagnosticBegin(get, DiagnosticOperation.coreCall)!;
      expect(next.context!.recordingId, isNot(oldSpan.context!.recordingId));
      pending.complete(Object());
      await returned;
      oldSpan.end(DiagnosticOutcome.succeeded);
      expect(
        first.snapshot().records.any(
          (r) =>
              r.kind == DiagnosticRecordKind.spanEnd &&
              r.outcome == DiagnosticOutcome.succeeded,
        ),
        isFalse,
      );
      next.end(DiagnosticOutcome.succeeded);
      expect(
        second.snapshot().records.any(
          (r) => r.outcome == DiagnosticOutcome.succeeded,
        ),
        isTrue,
      );
      await c.stop();
    },
  );
  test(
    'retention keeps at most two closed owned sessions and evicts oldest only',
    () async {
      final c = make();
      await start(c);
      await c.stop();
      await recordingSettled();
      final first = slots().single.path;
      await start(c);
      await c.stop();
      await recordingSettled();
      expect(slots(), hasLength(2));
      await start(c);
      expect(slots(), hasLength(2));
      expect(Directory(first).existsSync(), isFalse);
      await c.stop();
    },
  );
  test(
    'actual stalled writer futures protect both slots even after bounded SDK stop',
    () async {
      var creations = 0;
      final c = make(
        writerFactory: (path, limits) {
          creations++;
          if (creations <= 2) {
            final gate = GatedRecordingWriter(path, limits);
            gates.add(gate);
            return gate;
          }
          return FileDiagnosticRecordWriter(
            directory: Directory(path),
            limits: limits,
          );
        },
      );
      await start(c);
      await gates.first.entered.future;
      await c.stop();
      await start(c);
      await gates.last.entered.future;
      await c.stop();
      final before = slots().map((d) => d.path).toSet();
      expect(c.canStart, isFalse);
      await c.start();
      expect(c.currentRecorder, isNull);
      expect(creations, 2);
      expect(c.status.failure, AppRecordingFailure.capacity);
      expect(slots().map((d) => d.path).toSet(), before);
      for (final gate in gates) {
        gate.gate.complete();
      }
      await Future.wait(gates.map((g) => g.closed.future));
      await start(c);
      expect(creations, 3);
      expect(slots(), hasLength(2));
      await c.stop();
    },
  );
  test(
    'native retirement slot survives replacement and late batch never enters successor',
    () async {
      final endpoint = RecordingEndpoint();
      final pending = Completer<Map<String, dynamic>>();
      endpoint.handler = (a) async => a['action'] == 'start'
          ? recordingAck(a, 'recording')
          : pending.future;
      final c = make(endpoint: endpoint);
      final old = await start(c);
      await c.stop();
      expect(c.status.phase, AppRecordingPhase.stillStopping);
      final oldDirectory = slots().single.path;
      final second = await start(c);
      await c.stop();
      await recordingSettled();
      expect(old.snapshot().manifest.recording, isTrue);
      final third = await start(c);
      expect(slots(), hasLength(2));
      expect(Directory(oldDirectory).existsSync(), isTrue);
      expect(second.snapshot().manifest.recording, isFalse);
      pending.complete(
        recordingFrame(endpoint.calls.last, stopped: true, sequence: 1),
      );
      await recordingSettled();
      expect(
        old.snapshot().records.any(
          (r) => r.kind == DiagnosticRecordKind.external,
        ),
        isTrue,
      );
      expect(
        third.snapshot().records.any(
          (r) => r.kind == DiagnosticRecordKind.external,
        ),
        isFalse,
      );
      expect(endpoint.maxActive, 1);
      await c.stop();
    },
  );
  test(
    'owned recovery exports old namespace and protects unknown active recording',
    () async {
      final parent = Directory(
        '${directory.path}/technical-recordings/recording-recovered',
      )..createSync(recursive: true);
      final policy = recordingPolicy();
      final writer = FileDiagnosticRecordWriter(
        directory: parent,
        limits: policy.limits,
      );
      final old = DiagnosticRecorder(
        resource: DiagnosticResource(
          build: 65,
          platform: DiagnosticPlatform.ios,
          stream: DiagnosticStream.application,
          generation: 7,
        ),
        limits: policy.limits,
        writer: writer,
      )..start(coverage: {});
      old.begin(DiagnosticOperation.download);
      await old.exportSnapshot(drainBudget: const Duration(seconds: 1));
      await writer.close();
      recorders.add(old);
      final c = make();
      await c.prepare();
      final recovered = (await c.export())!;
      expect(recovered.summaryText, contains('current liveness unknown'));
      expect(
        recovered.recordsJsonl,
        contains(old.snapshot().manifest.recordingId),
      );
      await start(c);
      await c.stop();
      await recordingSettled();
      await start(c);
      expect(parent.existsSync(), isTrue);
      expect(slots(), hasLength(2));
      await c.stop();
    },
  );
  test(
    'foreign root file is neither read into recording nor removed',
    () async {
      final parent = Directory('${directory.path}/technical-recordings')
        ..createSync();
      final foreign = File('${parent.path}/cache.log')
        ..writeAsStringSync('PRIVATE patient credentials');
      final c = make();
      await c.start();
      expect(c.currentRecorder, isNull);
      expect(c.status.failure, AppRecordingFailure.invalidData);
      expect(foreign.readAsStringSync(), 'PRIVATE patient credentials');
      expect(parent.listSync(), hasLength(1));
    },
  );
  test(
    'foreign fragment added after closure blocks recursive eviction',
    () async {
      final c = make();
      await start(c);
      await c.stop();
      await recordingSettled();
      final old = slots().single;
      await start(c);
      await c.stop();
      await recordingSettled();
      final foreign = File('${old.path}/segment-99999999.jsonl')
        ..writeAsStringSync('PRIVATE outside schema');
      await c.start();
      expect(c.currentRecorder, isNull);
      expect(c.status.failure, AppRecordingFailure.invalidData);
      expect(foreign.readAsStringSync(), 'PRIVATE outside schema');
      expect(slots(), hasLength(2));
    },
  );
  test(
    'export cap rejects schema bundle without scratch or native fallback',
    () async {
      var tempReads = 0;
      final c = make(
        policy: recordingPolicy(exportBytes: 100),
        tempPath: () async {
          tempReads++;
          return '${directory.path}/tmp';
        },
      );
      await start(c);
      expect(await c.export(), isNull);
      expect(c.status.failure, AppRecordingFailure.capacity);
      expect(tempReads, 0);
      await c.stop();
    },
  );
  test(
    'existing Sharing signal dedup does not query status or add a timer',
    () async {
      final endpoint = RecordingEndpoint();
      final c = make(endpoint: endpoint);
      await start(c);
      final before = endpoint.calls.length;
      final status = <String, dynamic>{};
      c.onSharingSignal(status);
      await recordingSettled();
      final once = endpoint.calls.length;
      expect(once, greaterThan(before));
      c.onSharingSignal(status);
      await recordingSettled();
      expect(endpoint.calls.length, once);
      c.onSharingSignal(<String, dynamic>{});
      await recordingSettled();
      expect(endpoint.calls.length, greaterThan(once));
      expect(
        endpoint.calls.every(
          (a) => ['start', 'stop', 'drain'].contains(a['action']),
        ),
        isTrue,
      );
      expect(endpoint.maxActive, 1);
      await c.stop();
    },
  );
  test(
    'dispose while support path pending cannot activate a late recording',
    () async {
      final pending = Completer<String>();
      final c = make(supportPath: () => pending.future);
      final starting = c.start();
      c.dispose();
      facades.remove(c);
      pending.complete(directory.path);
      await starting;
      expect(c.currentRecorder, isNull);
      expect(directory.listSync(), isEmpty);
    },
  );
  test(
    'disposing an active facade fences getter and closes its actual writer',
    () async {
      final c = make(
        writerFactory: (path, limits) {
          final writer = GatedRecordingWriter(path, limits);
          gates.add(writer);
          writer.gate.complete();
          return writer;
        },
      );
      final recorder = await start(c);
      c.dispose();
      facades.remove(c);
      expect(c.currentRecorder, isNull);
      expect(c.canStart, isFalse);
      await gates.single.closed.future.timeout(const Duration(seconds: 2));
      expect(recorder.snapshot().manifest.recording, isFalse);
    },
  );
}
