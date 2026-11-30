@TestOn('browser')
library;

import 'package:cache/platform/model_diagnostic_observer.dart';
import 'package:cache_llama/llama_observation.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

class _Writer implements DiagnosticRecordWriter {
  @override
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch batch) async => DiagnosticWriteReceipt(
      persistence: DiagnosticPersistence.flushed, flushedThroughSequence: batch.records.last.sequence);
  @override
  Future<DiagnosticSnapshot?> recover() async => null;
  @override
  Future<void> close() async {}
}
DiagnosticRecorder _recording({int generation = 1, int maxInFlight = 100}) => DiagnosticRecorder(
    resource: DiagnosticResource(build: 65, platform: DiagnosticPlatform.browser,
        stream: DiagnosticStream.application, generation: generation),
    limits: DiagnosticLimits(maxRecords: 1000, maxRetainedBytes: 2000000, maxRecordBytes: 8000,
        maxInFlight: maxInFlight, maxQueuedBytes: 2000000, maxBatchBytes: 64000,
        maxSegmentBytes: 100000, maxSegments: 4, writeTimeout: const Duration(seconds: 1)),
    writer: _Writer())..start(coverage: const {});
List<DiagnosticRecord> _ends(DiagnosticRecorder r) => r.snapshot().records.where((e) => e.kind == DiagnosticRecordKind.spanEnd).toList();

void main() {
  test('browser weak ticket preserves partial/intent distinction and rejects late successor work', () async {
    final first = _recording(maxInFlight: 1), second = _recording(generation: 2);
    var current = first;
    final factory = modelDiagnosticObservations(() => current);
    final ticket = beginLlamaObservation(factory, LlamaOperation.generate)!;
    expect(beginLlamaObservation(factory, LlamaOperation.load), null);
    ticket.event(LlamaPhase.firstPartial, counters: const LlamaCounters(generatedTokens: 1));
    ticket.event(LlamaPhase.stopRequested);
    expect(first.snapshot().records.where((e) => e.phase != null).map((e) => e.phase),
      [DiagnosticPhase.firstPartial, DiagnosticPhase.stopRequested]);
    expect(_ends(first), isEmpty);
    await first.stop(drainBudget: const Duration(seconds: 1));
    current = second;
    ticket.end(LlamaOutcome.cancelled);
    expect(second.snapshot().records.where((e) => e.operation != null), isEmpty);
    final next = beginLlamaObservation(factory, LlamaOperation.warmCheck)!;
    next.end(LlamaOutcome.skipped, reason: LlamaReason.unsupported);
    expect(_ends(second).single.suboperation, DiagnosticSuboperation.modelWarmCheck);
    await second.stop(drainBudget: const Duration(seconds: 1));
  });
}
