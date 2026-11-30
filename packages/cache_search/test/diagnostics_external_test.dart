import 'dart:async';
import 'dart:convert';

import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

import 'diagnostics_test.dart' show MemoryWriter, start;

Map<String, dynamic> row(
  int sequence, {
  int operation = 14,
  int phase = 4,
  int outcome = 0,
  int reason = 0,
}) => {
  'sequence': sequence,
  'monotonicNanos': sequence * 12345,
  'operationCode': operation,
  'phaseCode': phase,
  'outcomeCode': outcome,
  'reasonCode': reason,
  'span': 7,
  'links': <Object>[],
  'measures': {'verifiedBytes': 0},
  'flags': {'runtimeBindingPresent': true},
};
Map<String, dynamic> batch(
  DiagnosticExternalSource source,
  List<Map<String, dynamic>> rows, {
  int? produced,
  bool more = false,
  int dropped = 0,
  int coalesced = 0,
}) => {
  'schemaVersion': 1,
  'streamId': source.streamId,
  'generation': source.generation,
  'status': 'recording',
  'clockDomain': 'rustProcessMonotonic',
  'wallAnchorMillis': 1796053000000,
  'monotonicAnchorNanos': 0,
  'firstSequence': rows.isEmpty ? null : rows.first['sequence'],
  'lastSequence': rows.isEmpty ? null : rows.last['sequence'],
  'producedThrough': produced ?? (rows.isEmpty ? 0 : rows.last['sequence']),
  'loss': {
    'bufferFull': dropped,
    'contended': 0,
    'oversize': 0,
    'evicted': 0,
    'mappingExhausted': 0,
    'coalesced': coalesced,
  },
  'coverage': [
    {'componentCode': 3, 'stateCode': 2, 'reasonCode': 0},
  ],
  'records': rows,
  'more': more,
};
DiagnosticExternalBatch decode(
  Map<String, dynamic> json,
  DiagnosticRecorder r,
) => DiagnosticExternalBatch.fromNativeJson(json, limits: r.limits);

void main() {
  test('transport kind and appended reasons use stable source codes', () async {
    final r = start(MemoryWriter());
    final source = r.createExternalSource(
      clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
    )!;
    final rows = [
      for (var i = 0; i < 7; i++)
        row(i + 1, reason: 90 + i)..['measures'] = {'transportKindCode': i % 3},
      row(8)..['measures'] = {'transportKindCode': 3},
    ];
    final result = r.tryIngest(decode(batch(source, rows), r), source: source);
    expect(result.acceptedRecords, 7);
    expect(result.rejectedRecords, 1);
    final records = r
        .snapshot()
        .records
        .where((e) => e.kind == DiagnosticRecordKind.external)
        .toList();
    expect(
      records.map((e) => e.reason),
      orderedEquals([
        DiagnosticReason.nativeMalformedReply,
        DiagnosticReason.nativeProviderMissing,
        DiagnosticReason.nativeProviderNotReady,
        DiagnosticReason.nativeProviderRefused,
        DiagnosticReason.nativeStoreNotReady,
        DiagnosticReason.nativeNetworkDisallowed,
        DiagnosticReason.nativeWinnerSelected,
      ]),
    );
    expect(
      records.map(
        (e) => e
            .external!
            .record
            .measures[DiagnosticMeasure.nativeTransportKindCode],
      ),
      orderedEquals([0, 1, 2, 0, 1, 2, 0]),
    );
    expect(
      () => decode(
        batch(source, [
          row(9)..['measures'] = {'transportKindCode': 1.5},
        ]),
        r,
      ),
      throwsFormatException,
    );
    await r.stop(drainBudget: const Duration(seconds: 1));
  });

  test('native request kind is a closed source-local catalog', () async {
    final r = start(MemoryWriter());
    final source = r.createExternalSource(
      clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
    )!;
    final rows = [
      for (var code = 0; code <= 8; code++)
        row(code + 1, operation: 12)..['measures'] = {'requestKindCode': code},
      row(10, operation: 12)..['measures'] = {'requestKindCode': 9},
    ];
    final result = r.tryIngest(decode(batch(source, rows), r), source: source);
    expect(result.acceptedRecords, 9);
    expect(result.rejectedRecords, 1);
    expect(r.snapshot().manifest.externalSources.single.unmappedRecords, 1);
    final records = r.snapshot().records.where(
      (e) => e.kind == DiagnosticRecordKind.external,
    );
    expect(
      records.map(
        (e) => e
            .external!
            .record
            .measures[DiagnosticMeasure.nativeRequestKindCode],
      ),
      orderedEquals(List.generate(9, (i) => i)),
    );
    expect(
      () => decode(
        batch(source, [
          row(11)..['measures'] = {'requestKindCode': 1.5},
        ]),
        r,
      ),
      throwsFormatException,
    );
    await r.stop(drainBudget: const Duration(seconds: 1));
  });

  test(
    'pagination keeps attempted watermark separate; duplicate does not replay cumulative loss',
    () async {
      final r = start(MemoryWriter());
      final source = r.createExternalSource(
        clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
      )!;
      final a = decode(
        batch(
          source,
          [row(1), row(2)],
          produced: 10,
          more: true,
          dropped: 2,
          coalesced: 3,
        ),
        r,
      );
      expect(r.tryIngest(a, source: source).acceptedRecords, 2);
      var s = r.snapshot().manifest.externalSources.single;
      expect(s.producedThrough, 10);
      expect(s.drainedThrough, 2);
      expect(s.more, isTrue);
      expect(s.loss[DiagnosticExternalLoss.bufferFull], 2);
      expect(s.loss[DiagnosticExternalLoss.coalesced], 3);
      final b = decode(
        batch(
          source,
          [row(3), row(4)],
          produced: 10,
          more: true,
          dropped: 2,
          coalesced: 3,
        ),
        r,
      );
      r.tryIngest(b, source: source);
      expect(
        r.tryIngest(b, source: source).kind,
        DiagnosticExternalAdmissionKind.duplicate,
      );
      s = r.snapshot().manifest.externalSources.single;
      expect(s.drainedThrough, 4);
      expect(s.producedThrough, 10);
      expect(s.loss[DiagnosticExternalLoss.bufferFull], 2);
      expect(
        r.snapshot().records.where(
          (e) => e.kind == DiagnosticRecordKind.external,
        ),
        hasLength(4),
      );
      expect(
        s.dartRejectedRecords,
        0,
        reason:
            'more and produced watermark do not fabricate missing-record loss',
      );
      await r.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test(
    'stale minimal replies, counter reset, order and anchor changes cannot mutate current native stream',
    () async {
      final r = start(MemoryWriter());
      final source = r.createExternalSource(
        clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
      )!;
      r.tryIngest(
        decode(batch(source, [row(1)], dropped: 2), r),
        source: source,
      );
      final reset = decode(batch(source, [row(2)], dropped: 1), r);
      expect(
        r.tryIngest(reset, source: source).kind,
        DiagnosticExternalAdmissionKind.outOfOrder,
      );
      final changed = batch(source, [row(2)], dropped: 2)
        ..['wallAnchorMillis'] = 1796053000001;
      expect(
        r.tryIngest(decode(changed, r), source: source).kind,
        DiagnosticExternalAdmissionKind.invalidBatch,
      );
      final beforeStale = r.snapshot().manifest.externalSources.single.toJson();
      final recordsBeforeStale = r.snapshot().records.length;
      final stale = decode({
        'schemaVersion': 1,
        'streamId': source.streamId,
        'generation': source.generation,
        'status': 'staleGeneration',
        'records': <Object>[],
      }, r);
      expect(
        r.tryIngest(stale, source: source).kind,
        DiagnosticExternalAdmissionKind.staleGeneration,
      );
      final state = r.snapshot().manifest.externalSources.single;
      expect(state.drainedThrough, 1);
      expect(state.loss[DiagnosticExternalLoss.bufferFull], 2);
      expect(state.status, DiagnosticExternalStatus.recording);
      final afterStale = state.toJson();
      expect(
        afterStale['rejectedBatches'],
        (beforeStale['rejectedBatches'] as int) + 1,
      );
      beforeStale.remove('rejectedBatches');
      afterStale.remove('rejectedBatches');
      expect(afterStale, beforeStale);
      expect(r.snapshot().records.length, recordsBeforeStale);
      expect(
        r
            .tryIngest(
              decode(batch(source, [row(2)], dropped: 2), r),
              source: source,
            )
            .acceptedRecords,
        1,
      );
      expect(r.snapshot().manifest.externalSources.single.drainedThrough, 2);
      expect(
        () => decode(batch(source, [row(3), row(2)]), r),
        throwsFormatException,
      );
      await r.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test(
    'unknown native catalog records are accounted and never a generic operation fallback',
    () async {
      final r = start(MemoryWriter());
      final source = r.createExternalSource(
        clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
      )!;
      final result = r.tryIngest(
        decode(batch(source, [row(1, operation: 999)]), r),
        source: source,
      );
      expect(result.kind, DiagnosticExternalAdmissionKind.partial);
      expect(result.rejectedRecords, 1);
      expect(
        r.snapshot().records.where(
          (e) => e.kind == DiagnosticRecordKind.external,
        ),
        isEmpty,
      );
      expect(r.snapshot().manifest.externalSources.single.unmappedRecords, 1);
      expect(r.snapshot().manifest.externalSources.single.drainedThrough, 1);
      expect(r.snapshot().manifest.loss[DiagnosticLoss.externalUnknownCode], 1);
      await r.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test(
    'safe53 identifiers/clocks and closed numeric fields validate before retention',
    () async {
      final r = start(MemoryWriter());
      final source = r.createExternalSource(
        clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
      )!;
      expect(
        () =>
            decode(batch(source, [row(1)])..['streamId'] = 9007199254740992, r),
        throwsFormatException,
      );
      expect(
        () => decode(
          batch(source, [row(1)..['monotonicNanos'] = double.infinity]),
          r,
        ),
        throwsFormatException,
      );
      expect(
        () => decode(
          batch(source, [row(1)..['private'] = 'question/patient/path']),
          r,
        ),
        throwsFormatException,
      );
      expect(
        () => decode(
          batch(source, [
            row(1)
              ..['links'] = [
                {'streamId': 1, 'generation': 0, 'span': 1},
              ],
          ]),
          r,
        ),
        throwsFormatException,
      );
      expect(
        r.snapshot().records.where(
          (e) => e.kind == DiagnosticRecordKind.external,
        ),
        isEmpty,
      );
      await r.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test(
    'native clock/span origin is preserved and never attached to the drain caller',
    () async {
      final r = start(MemoryWriter());
      final source = r.createExternalSource(
        clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
      )!;
      final caller = r.begin(
        DiagnosticOperation.coreCall,
        suboperation: DiagnosticSuboperation.coreStatus,
      );
      runWithDiagnosticContext(
        caller,
        () => r.tryIngest(
          decode(
            batch(source, [row(1, operation: 4, phase: 6, outcome: 9)]),
            r,
          ),
          source: source,
        ),
      );
      final event = r.snapshot().records.firstWhere(
        (e) => e.kind == DiagnosticRecordKind.external,
      );
      expect(event.suboperation, DiagnosticSuboperation.nativeBleGreeting);
      expect(event.outcome, DiagnosticOutcome.completedUnknown);
      expect(event.parent, isNull);
      expect(event.context.traceId, isNot(caller.context!.traceId));
      expect(event.external!.record.monotonicNanos, 12345);
      expect(event.external!.monotonicAnchorNanos, 0);
      expect(
        event.external!.source.clockDomain,
        DiagnosticClockDomain.rustProcessMonotonic,
      );
      final restored = DiagnosticRecord.fromJson(
        (jsonDecode(event.jsonLine) as Map).cast<String, dynamic>(),
      );
      expect(restored.external!.record.span, 7);
      caller.end(DiagnosticOutcome.succeeded);
      await r.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test(
    'Dart record rejection is distinct from native cumulative loss and not replayed',
    () async {
      final bound = DiagnosticLimits(
        maxRecords: 16,
        maxRetainedBytes: 8192,
        maxRecordBytes: 500,
        maxInFlight: 4,
        maxQueuedBytes: 4096,
        maxBatchBytes: 2048,
        maxSegmentBytes: 2048,
        maxSegments: 2,
        writeTimeout: const Duration(seconds: 1),
      );
      final r = start(MemoryWriter(), bound: bound);
      final source = r.createExternalSource(
        clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
      )!;
      final b = decode(batch(source, [row(1)]), r);
      final first = r.tryIngest(b, source: source);
      expect(first.kind, DiagnosticExternalAdmissionKind.partial);
      expect(first.rejectedRecords, 1);
      expect(
        r.snapshot().manifest.externalSources.single.dartRejectedRecords,
        1,
      );
      expect(
        r.snapshot().manifest.externalSources.single.lastAcceptedSequence,
        isNull,
      );
      expect(
        r.tryIngest(b, source: source).kind,
        DiagnosticExternalAdmissionKind.duplicate,
      );
      expect(
        r.snapshot().manifest.externalSources.single.dartRejectedRecords,
        1,
      );
      expect(
        r
            .snapshot()
            .manifest
            .externalSources
            .single
            .loss[DiagnosticExternalLoss.bufferFull],
        0,
      );
      await r.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test(
    'absent/stalled native engine never blocks SDK stop or a later Dart recording',
    () async {
      final old = start(MemoryWriter());
      final source = old.createExternalSource(
        clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
      )!;
      final waiting = Completer<DiagnosticExternalBatch>();
      old.tryIngest(
        DiagnosticExternalBatch.unavailable(
          source: source,
          reason: DiagnosticReason.nativeNotRunning,
        ),
        source: source,
      );
      final unavailable = old.snapshot().manifest.externalSources.single;
      expect(unavailable.status, DiagnosticExternalStatus.unavailable);
      expect(unavailable.loss, isEmpty);
      expect(unavailable.producedThrough, isNull);
      expect(
        unavailable.coverage.every(
          (v) => v.state == DiagnosticCoverage.unavailable,
        ),
        isTrue,
      );
      await old.stop(drainBudget: const Duration(milliseconds: 20));
      final next = start(MemoryWriter(), generation: 2);
      final late = decode(batch(source, [row(1)]), old);
      waiting.complete(late);
      expect(
        next.tryIngest(await waiting.future, source: source).kind,
        DiagnosticExternalAdmissionKind.unknownSource,
      );
      next.begin(DiagnosticOperation.search).end(DiagnosticOutcome.succeeded);
      final snapshot = await next.stop(drainBudget: const Duration(seconds: 1));
      expect(
        snapshot.records.where((v) => v.outcome == DiagnosticOutcome.succeeded),
        hasLength(1),
      );
      expect(snapshot.manifest.externalSources, isEmpty);
    },
  );
}
