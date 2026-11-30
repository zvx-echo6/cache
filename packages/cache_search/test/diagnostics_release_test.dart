import 'dart:async';
import 'dart:convert';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'diagnostics_external_test.dart' show batch, row, decode;

class _Writer implements DiagnosticRecordWriter {
  Completer<void>? appendGate, closeGate;
  bool failClose = false;
  final closeEntered = Completer<void>();
  final closed = Completer<void>();
  @override
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch batch) async {
    await appendGate?.future;
    return DiagnosticWriteReceipt(
      persistence: DiagnosticPersistence.flushed,
      flushedThroughSequence: batch.records.last.sequence,
    );
  }

  @override
  Future<DiagnosticSnapshot?> recover() async => null;
  @override
  Future<void> close() async {
    closeEntered.complete();
    if (failClose) {
      throw StateError('fixture close failure');
    }
    await closeGate?.future;
    closed.complete();
  }
}

DiagnosticRecorder _record(_Writer writer) => DiagnosticRecorder(
  resource: DiagnosticResource(
    build: 65,
    platform: DiagnosticPlatform.linux,
    stream: DiagnosticStream.application,
    generation: 1,
  ),
  limits: DiagnosticLimits(
    maxRecords: 100,
    maxRetainedBytes: 200000,
    maxRecordBytes: 4096,
    maxInFlight: 16,
    maxQueuedBytes: 65536,
    maxBatchBytes: 16384,
    maxSegmentBytes: 100000,
    maxSegments: 2,
    writeTimeout: const Duration(seconds: 1),
  ),
  writer: writer,
)..start(coverage: {});
Future<void> _settle(_Writer writer) async {
  await writer.closed.future;
  for (var i = 0; i < 3; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  test(
    'refuses active, compacts stopped, preserves prior snapshot and late fences',
    () async {
      final w = _Writer();
      final own = _record(w), span = own.begin(DiagnosticOperation.coreCall);
      expect(own.releaseStoppedBuffers(), isFalse);
      await own.stop(drainBudget: const Duration(seconds: 1));
      await _settle(w);
      final snapshot = own.snapshot();
      final before = jsonEncode(
        snapshot.records.map((r) => r.toJson()).toList(),
      );
      final count = snapshot.records.length;
      expect(own.releaseStoppedBuffers(), isTrue);
      expect(own.snapshot().records, isEmpty);
      expect(own.snapshot().manifest.loss[DiagnosticLoss.bufferEvicted], count);
      expect(own.releaseStoppedBuffers(), isTrue);
      expect(own.snapshot().manifest.loss[DiagnosticLoss.bufferEvicted], count);
      span.end(DiagnosticOutcome.succeeded);
      expect(own.snapshot().records, isEmpty);
      expect(
        jsonEncode(snapshot.records.map((r) => r.toJson()).toList()),
        before,
      );
    },
  );
  test(
    'actual unresolved append refuses release despite caller stop timeout',
    () async {
      final w = _Writer()..appendGate = Completer<void>();
      final r = _record(w);
      await r.exportSnapshot(drainBudget: const Duration(milliseconds: 5));
      await r.stop(drainBudget: const Duration(milliseconds: 5));
      expect(r.releaseStoppedBuffers(), isFalse);
      w.appendGate!.complete();
      await _settle(w);
      expect(r.releaseStoppedBuffers(), isTrue);
    },
  );
  test('actual unresolved close refuses release', () async {
    final w = _Writer()..closeGate = Completer<void>();
    final r = _record(w);
    await r.stop(drainBudget: const Duration(seconds: 1));
    await w.closeEntered.future;
    expect(r.releaseStoppedBuffers(), isFalse);
    w.closeGate!.complete();
    await _settle(w);
    expect(r.releaseStoppedBuffers(), isTrue);
  });
  test(
    'compaction preserves native source metadata and refuses future ingestion',
    () async {
      final w = _Writer();
      final r = _record(w);
      final source = r.createExternalSource(
        clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
      )!;
      final nativeBatch = decode(
        batch(source, [for (var i = 1; i <= 32; i++) row(i)]),
        r,
      );
      expect(r.tryIngest(nativeBatch, source: source).acceptedRecords, 32);
      await r.stop(drainBudget: const Duration(seconds: 1));
      await _settle(w);
      final snapshot = r.snapshot();
      final before = jsonEncode(snapshot.manifest.toJson());
      final nativeBefore = jsonEncode(
        snapshot.manifest.externalSources.single.toJson(),
      );
      final bundle = DiagnosticExportBundle.fromSnapshots([snapshot]);
      final recordsBefore = bundle.recordsJsonl;
      expect(r.releaseStoppedBuffers(), isTrue);
      expect(r.snapshot().records, isEmpty);
      expect(
        jsonEncode(r.snapshot().manifest.externalSources.single.toJson()),
        nativeBefore,
      );
      expect(r.tryIngest(nativeBatch, source: source).acceptedRecords, 0);
      expect(jsonEncode(snapshot.manifest.toJson()), before);
      expect(bundle.recordsJsonl, recordsBefore);
    },
  );
  test('failed close never establishes a release receipt', () async {
    final w = _Writer()..failClose = true;
    final r = _record(w);
    await r.stop(drainBudget: const Duration(seconds: 1));
    await w.closeEntered.future;
    for (var i = 0; i < 3; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(r.releaseStoppedBuffers(), isFalse);
    expect(r.snapshot().records, isNotEmpty);
  });
}
