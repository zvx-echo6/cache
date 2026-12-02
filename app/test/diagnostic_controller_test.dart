import 'dart:async';
import 'dart:convert';

import 'package:cache/platform/diagnostic_controller.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

DiagnosticLimits limits() => DiagnosticLimits(
  maxRecords: 64,
  maxRetainedBytes: 65536,
  maxRecordBytes: 1800,
  maxInFlight: 16,
  maxQueuedBytes: 8192,
  maxBatchBytes: 4096,
  maxSegmentBytes: 4096,
  maxSegments: 3,
  writeTimeout: const Duration(seconds: 1),
);
DiagnosticNativeLimits nativeLimits() => DiagnosticNativeLimits(
  maxRecords: 16,
  maxBytes: 16384,
  maxBatchBytes: 4096,
  maxMappings: 16,
);
DiagnosticResource resource(int generation) => DiagnosticResource(
  build: 65,
  platform: DiagnosticPlatform.ios,
  stream: DiagnosticStream.application,
  generation: generation,
);
const budget = Duration(seconds: 1);
const short = Duration(milliseconds: 5);

class MemoryWriter implements DiagnosticRecordWriter {
  final records = <DiagnosticRecord>[];
  Future<void>? pause;
  int closes = 0;
  @override
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch batch) async {
    final gate = pause;
    if (gate != null) {
      await gate;
    }
    records.addAll(batch.records);
    return DiagnosticWriteReceipt(
      persistence: DiagnosticPersistence.flushed,
      flushedThroughSequence: records.last.sequence,
      firstRetainedSequence: records.first.sequence,
      lastRetainedSequence: records.last.sequence,
    );
  }

  @override
  Future<DiagnosticSnapshot?> recover() async => null;
  @override
  Future<void> close() async {
    closes++;
  }
}

Map<String, dynamic> ack(Map<String, Object?> args, String status) => {
  'schemaVersion': 1,
  'streamId': args['streamId'],
  'generation': args['generation'] ?? args['expectedGeneration'],
  'status': status,
  'coverage': [
    {'componentCode': 3, 'stateCode': 2, 'reasonCode': 0},
  ],
  'clockDomain': 'rustProcessMonotonic',
  'wallAnchorMillis': 1796112000000,
  'monotonicAnchorNanos': 0,
};
Map<String, dynamic> frame(
  Map<String, Object?> args, {
  bool stopped = false,
  bool more = false,
  int sequence = 0,
  int produced = 0,
}) => {
  ...ack(args, stopped ? 'stopped' : 'recording'),
  'firstSequence': sequence == 0 ? null : sequence,
  'lastSequence': sequence == 0 ? null : sequence,
  'producedThrough': produced == 0 ? sequence : produced,
  'loss': {
    for (final key in [
      'bufferFull',
      'contended',
      'oversize',
      'evicted',
      'mappingExhausted',
      'coalesced',
    ])
      key: 0,
  },
  'more': more,
  'records': [
    if (sequence != 0)
      {
        'sequence': sequence,
        'monotonicNanos': sequence * 1000,
        'operationCode': 12,
        'phaseCode': 6,
        'outcomeCode': 1,
        'reasonCode': 0,
        'span': sequence,
        'links': <Object>[],
        'measures': {'requestKindCode': 1, 'transportKindCode': 1},
        'flags': <String, bool>{},
      },
  ],
};

class Endpoint implements DiagnosticNativeEndpoint {
  final calls = <Map<String, Object?>>[];
  Future<Map<String, dynamic>> Function(Map<String, Object?>)? handler;
  int active = 0, maxActive = 0;
  bool frozen = false;
  @override
  Future<Map<String, dynamic>> callDiagnostics(
    Map<String, Object?> args,
  ) async {
    calls.add(Map.of(args));
    active++;
    if (active > maxActive) {
      maxActive = active;
    }
    try {
      if (handler != null) {
        return await handler!(args);
      }
      if (args['action'] == 'start') {
        return ack(args, 'recording');
      }
      if (args['action'] == 'stop') {
        frozen = true;
        return ack(args, 'stopped');
      }
      return frame(args, stopped: frozen);
    } finally {
      active--;
    }
  }
}

DiagnosticController make({
  Endpoint? endpoint,
  bool supported = true,
  DiagnosticNativeEndpoint? Function()? getter,
  DiagnosticRecordWriter Function(DiagnosticResource)? factory,
}) => DiagnosticController(
  limits: limits(),
  nativeLimits: nativeLimits(),
  nativeSupported: supported,
  writerFactory: factory ?? (_) => MemoryWriter(),
  nativeEndpoint: getter ?? () => endpoint,
);
void begin(DiagnosticController c, int generation) =>
    c.start(resource: resource(generation), coverage: {});
List<DiagnosticRecord> external(DiagnosticRecorder r) => r
    .snapshot()
    .records
    .where((r) => r.kind == DiagnosticRecordKind.external)
    .toList();
Future<void> settle() async {
  for (var i = 0; i < 3; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  test('version 2 typed drain survives real pump stop and export', () async {
    final endpoint = Endpoint();
    var sequence = 0;
    endpoint.handler = (args) async {
      if (args['action'] == 'start') return ack(args, 'recording');
      if (args['action'] == 'stop') {
        endpoint.frozen = true;
        return ack(args, 'stopped');
      }
      final reply = frame(args, stopped: endpoint.frozen, sequence: ++sequence)
        ..['schemaVersion'] = 2;
      final row = (reply['records'] as List).single as Map<String, dynamic>;
      row['operationCode'] = 11;
      row['outcomeCode'] = 2;
      row['reasonCode'] = 69;
      row['parent'] = 8;
      row['measures'] = {'requestFailureCode': 14, 'rnsLinkAlias': 17};
      return reply;
    };
    final c = make(endpoint: endpoint);
    begin(c, 1);
    final recorder = c.currentRecorder!;
    final pumping = await c.pumpNative(budget: budget, maxBatches: 1);
    expect(pumping.state, DiagnosticNativeState.recording);
    expect(external(recorder), hasLength(1));
    final stopped = await c.stop(budget: budget, maxNativeBatches: 2);
    expect(stopped.fullyStopped, isTrue);
    final rows = stopped.bundle!.recordsJsonl
        .split('\n')
        .where((line) => line.isNotEmpty)
        .map((line) => jsonDecode(line) as Map<String, dynamic>)
        .map((wrapper) => wrapper['record'] as Map<String, dynamic>)
        .where((record) => record['kind'] == 'external')
        .toList();
    expect(rows, hasLength(2));
    for (var i = 0; i < rows.length; i++) {
      final origin = rows[i]['external'] as Map<String, dynamic>;
      expect(origin['schemaVersion'], 2);
      expect(
        (origin['source'] as Map)['streamId'],
        endpoint.calls.first['streamId'],
      );
      expect(
        (origin['source'] as Map)['generation'],
        endpoint.calls.first['generation'],
      );
      final native = origin['record'] as Map<String, dynamic>;
      expect(native['sequence'], i + 1);
      expect(native['span'], i + 1);
      expect(native['parent'], 8);
      expect(native['reasonCode'], 69);
      expect(native['measures'], {
        'requestFailureCode': 14,
        'rnsLinkAlias': 17,
      });
      expect(rows[i]['reason'], 'nativeNativeRequestFailed');
      expect(rows[i]['outcome'], 'failed');
    }
    expect(endpoint.calls.map((call) => call['action']), [
      'start',
      'drain',
      'stop',
      'drain',
    ]);
  });

  test('start acknowledgements retain version 1 contract', () async {
    for (final version in [2, 3]) {
      final endpoint = Endpoint();
      endpoint.handler = (args) async =>
          ack(args, 'recording')..['schemaVersion'] = version;
      final c = make(endpoint: endpoint);
      begin(c, 1);
      final recorder = c.currentRecorder!;
      final report = await c.pumpNative(budget: budget, maxBatches: 1);
      expect(report.state, DiagnosticNativeState.invalidReply);
      expect(external(recorder), isEmpty);
      endpoint.handler = null;
      await c.pumpNative(budget: budget, maxBatches: 1);
      expect(
        (await c.stop(budget: budget, maxNativeBatches: 2)).fullyStopped,
        isTrue,
      );
    }
  });

  test(
    'stop acknowledgements retain version 1 contract without false freeze',
    () async {
      for (final version in [2, 3]) {
        final endpoint = Endpoint();
        final c = make(endpoint: endpoint);
        begin(c, 1);
        await c.pumpNative(budget: budget, maxBatches: 1);
        endpoint.handler = (args) async =>
            ack(args, 'stopped')..['schemaVersion'] = version;
        final result = await c.stop(budget: budget, maxNativeBatches: 1);
        expect(result.native.state, DiagnosticNativeState.invalidReply);
        expect(result.native.nativeFrozen, isFalse);
        expect(result.fullyStopped, isFalse);
        endpoint.handler = null;
        await c.pumpNative(budget: budget, maxBatches: 2);
        expect((await c.export(budget: budget)).fullyStopped, isTrue);
      }
    },
  );

  test('version 3 drain remains rejected before collection', () async {
    final endpoint = Endpoint();
    endpoint.handler = (args) async {
      if (args['action'] == 'start') return ack(args, 'recording');
      return frame(args, sequence: 1)..['schemaVersion'] = 3;
    };
    final c = make(endpoint: endpoint);
    begin(c, 1);
    final recorder = c.currentRecorder!;
    final report = await c.pumpNative(budget: budget, maxBatches: 1);
    expect(report.state, DiagnosticNativeState.invalidReply);
    expect(external(recorder), isEmpty);
    endpoint.handler = null;
    expect(
      (await c.stop(budget: budget, maxNativeBatches: 2)).fullyStopped,
      isTrue,
    );
  });

  test(
    'flush deadline explicit later joined pump waits for its own authorized flush',
    () async {
      final endpoint = Endpoint();
      final writer = MemoryWriter();
      final entered = Completer<void>();
      final pending = Completer<Map<String, dynamic>>();
      endpoint.handler = (a) async {
        if (a['action'] == 'start') return ack(a, 'recording');
        entered.complete();
        return pending.future;
      };
      final c = make(endpoint: endpoint, factory: (_) => writer);
      begin(c, 1);
      final old = c.currentRecorder!;
      final originalPump = c.pumpNative(
        budget: const Duration(milliseconds: 50),
        maxBatches: 1,
      );
      await entered.future.timeout(budget);
      await settle();
      await c.stop(budget: short, maxNativeBatches: 1);
      final writeGate = Completer<void>();
      writer.pause = writeGate.future;
      var returned = false;
      final freshPump = c.pumpNative(budget: budget, maxBatches: 1).then((
        value,
      ) {
        returned = true;
        return value;
      });
      pending.complete(frame(endpoint.calls.last, stopped: true, sequence: 1));
      await Future<void>.delayed(const Duration(milliseconds: 70));
      expect(
        returned,
        isFalse,
        reason: 'fresh pump waits for its flush, not just old pump expiry',
      );
      writeGate.complete();
      await freshPump;
      await originalPump;
      await settle();
      expect(old.snapshot().manifest.recording, isFalse);
      expect(old.snapshot().manifest.writeFailure, DiagnosticWriteFailure.none);
      expect(
        old.snapshot().manifest.flushedThroughSequence,
        old.snapshot().manifest.attemptedSequence,
      );
      expect(writer.records.last.kind, DiagnosticRecordKind.recordingStop);
      expect(endpoint.calls.map((a) => a['action']), ['start', 'drain']);
    },
  );

  test(
    'flush deadline responsive writer persists final native records and SDK stop',
    () async {
      final endpoint = Endpoint();
      final writer = MemoryWriter();
      endpoint.handler = (a) async {
        if (a['action'] == 'start') return ack(a, 'recording');
        if (a['action'] == 'stop') {
          endpoint.frozen = true;
          return ack(a, 'stopped');
        }
        return frame(
          a,
          stopped: endpoint.frozen,
          sequence: endpoint.frozen ? 2 : 1,
        );
      };
      final c = make(endpoint: endpoint, factory: (_) => writer);
      begin(c, 1);
      final old = c.currentRecorder!;
      old.begin(DiagnosticOperation.sharing);
      await c.pumpNative(budget: budget, maxBatches: 1);
      final result = await c.stop(budget: budget, maxNativeBatches: 1);
      final manifest = old.snapshot().manifest;
      expect(result.fullyStopped, isTrue);
      expect(manifest.writeFailure, DiagnosticWriteFailure.none);
      expect(manifest.loss[DiagnosticLoss.writeTimedOut] ?? 0, 0);
      expect(manifest.flushedThroughSequence, manifest.attemptedSequence);
      expect(writer.records.last.kind, DiagnosticRecordKind.recordingStop);
      expect(
        writer.records.where((r) => r.kind == DiagnosticRecordKind.external),
        hasLength(2),
      );
    },
  );
  test(
    'flush deadline expired passive export does not seal an active writer',
    () async {
      final c = make();
      begin(c, 1);
      final recorder = c.currentRecorder!;
      await settle();
      await c.export(budget: Duration.zero);
      expect(
        recorder.snapshot().manifest.writeFailure,
        DiagnosticWriteFailure.none,
      );
      expect(recorder.snapshot().manifest.recording, isTrue);
      await c.stop(budget: budget, maxNativeBatches: 1);
    },
  );
  test(
    'flush deadline late drain cannot borrow an older long pump budget',
    () async {
      final endpoint = Endpoint();
      final entered = Completer<void>();
      final pending = Completer<Map<String, dynamic>>();
      endpoint.handler = (a) async {
        if (a['action'] == 'start') return ack(a, 'recording');
        entered.complete();
        return pending.future;
      };
      final c = make(endpoint: endpoint);
      begin(c, 1);
      final old = c.currentRecorder!;
      final pumping = c.pumpNative(budget: budget, maxBatches: 1);
      await entered.future.timeout(budget);
      await settle();
      final result = await c.stop(budget: short, maxNativeBatches: 1);
      expect(result.stillStopping, isTrue);
      expect(
        old.snapshot().manifest.writeFailure,
        DiagnosticWriteFailure.none,
        reason: 'a passive deadline snapshot is not a flush timeout',
      );
      pending.complete(frame(endpoint.calls.last, stopped: true, sequence: 1));
      await pumping;
      await settle();
      expect(old.snapshot().manifest.recording, isFalse);
      expect(
        old.snapshot().manifest.writeFailure,
        DiagnosticWriteFailure.timeout,
        reason: 'old pump still had time but retiring stop deadline expired',
      );
      expect(endpoint.calls.map((a) => a['action']), ['start', 'drain']);
    },
  );

  test(
    'existing engine disappearing retains old owner without blocking new Dart stops',
    () async {
      final endpoint = Endpoint();
      DiagnosticNativeEndpoint? available = endpoint;
      final c = make(getter: () => available);
      begin(c, 1);
      final old = c.currentRecorder!;
      await c.pumpNative(budget: budget, maxBatches: 1);
      final calls = endpoint.calls.length;
      available = null;
      final result = await c.stop(budget: short, maxNativeBatches: 1);
      expect(result.stillStopping, isTrue);
      expect(result.native.state, DiagnosticNativeState.retainedUnknown);
      expect(endpoint.calls.length, calls);
      expect(old.snapshot().manifest.recording, isTrue);
      begin(c, 2);
      final next = c.currentRecorder!;
      await c.stop(budget: short, maxNativeBatches: 1);
      expect(next.snapshot().manifest.recording, isFalse);
      expect(old.snapshot().manifest.recording, isTrue);
      available = endpoint;
      await c.pumpNative(budget: budget, maxBatches: 1);
      await settle();
      expect(old.snapshot().manifest.recording, isFalse);
    },
  );
  test(
    'unreviewed native reply fields fail closed without exporting private text',
    () async {
      final endpoint = Endpoint();
      endpoint.handler = (a) async =>
          ack(a, a['action'] == 'stop' ? 'stopped' : 'recording')
            ..['rawError'] = 'PRIVATE patient path identity';
      final c = make(endpoint: endpoint);
      begin(c, 1);
      await c.pumpNative(budget: budget, maxBatches: 1);
      expect(c.nativeReport.state, DiagnosticNativeState.invalidReply);
      final result = await c.export(budget: budget);
      final bundle = result.bundle!;
      expect(
        bundle.recordsJsonl + bundle.manifestJson + bundle.summaryText,
        isNot(contains('PRIVATE')),
      );
      endpoint.handler = null;
      await c.stop(budget: budget, maxNativeBatches: 1);
    },
  );

  test('retirement edge duplicate metadata cannot prove final drain', () async {
    final endpoint = Endpoint();
    var duplicate = true;
    endpoint.handler = (a) async {
      if (a['action'] == 'start') {
        return ack(a, 'recording');
      }
      if (a['action'] == 'stop') {
        endpoint.frozen = true;
        return ack(a, 'stopped');
      }
      if (!endpoint.frozen) {
        return frame(a, sequence: 1, produced: 2, more: true);
      }
      return frame(a, stopped: true, sequence: duplicate ? 1 : 2, produced: 2);
    };
    final c = make(endpoint: endpoint);
    begin(c, 1);
    final old = c.currentRecorder!;
    await c.pumpNative(budget: budget, maxBatches: 1);
    final result = await c.stop(budget: budget, maxNativeBatches: 1);
    expect(result.stillStopping, isTrue);
    expect(old.snapshot().manifest.recording, isTrue);
    duplicate = false;
    await c.pumpNative(budget: budget, maxBatches: 1);
    await settle();
    expect(old.snapshot().manifest.recording, isFalse);
    expect(external(old), hasLength(2));
  });

  test(
    'retirement edge old long pump cannot retry beyond a later stop deadline',
    () async {
      final endpoint = Endpoint();
      final entered = Completer<void>();
      final pending = Completer<Map<String, dynamic>>();
      endpoint.handler = (a) async {
        if (a['action'] == 'start') {
          return ack(a, 'recording');
        }
        if (a['action'] == 'stop') {
          endpoint.frozen = true;
          return ack(a, 'stopped');
        }
        if (!endpoint.frozen) {
          entered.complete();
          return pending.future;
        }
        return frame(a, stopped: true, sequence: 2);
      };
      final c = make(endpoint: endpoint);
      begin(c, 1);
      final pumping = c.pumpNative(budget: budget, maxBatches: 3);
      await entered.future.timeout(budget);
      final result = await c.stop(budget: short, maxNativeBatches: 1);
      expect(result.stillStopping, isTrue);
      final before = endpoint.calls.length;
      pending.complete(frame(endpoint.calls.last, sequence: 1));
      await pumping;
      await settle();
      expect(
        endpoint.calls.length,
        before,
        reason: 'late completion only; explicit next pump required',
      );
      await c.pumpNative(budget: budget, maxBatches: 1);
      await settle();
    },
  );

  test(
    'unsupported never calls getter; absent engine stays unavailable and Dart works',
    () async {
      var gets = 0;
      final web = make(
        supported: false,
        getter: () {
          gets++;
          throw StateError('must not call');
        },
      );
      begin(web, 1);
      expect(
        (await web.pumpNative(budget: budget, maxBatches: 1)).state,
        DiagnosticNativeState.unsupported,
      );
      expect(gets, 0);
      expect(
        (await web.stop(budget: budget, maxNativeBatches: 1)).fullyStopped,
        isTrue,
      );
      final absent = make(getter: () => null);
      begin(absent, 2);
      expect(
        (await absent.pumpNative(budget: budget, maxBatches: 1)).state,
        DiagnosticNativeState.unavailable,
      );
      expect((await absent.export(budget: budget)).bundle, isNotNull);
      expect(
        (await absent.stop(budget: budget, maxNativeBatches: 1)).fullyStopped,
        isTrue,
      );
    },
  );

  test(
    'exact controls freeze then drain before SDK stop; ACK adds no fabricated stats',
    () async {
      final endpoint = Endpoint();
      final pending = Completer<Map<String, dynamic>>();
      final entered = Completer<void>();
      endpoint.handler = (args) async {
        if (args['action'] == 'start') {
          return ack(args, 'recording');
        }
        if (args['action'] == 'stop') {
          endpoint.frozen = true;
          return ack(args, 'stopped');
        }
        if (!endpoint.frozen) {
          entered.complete();
          return pending.future;
        }
        return frame(args, stopped: true, sequence: 2);
      };
      final c = make(endpoint: endpoint);
      begin(c, 1);
      final old = c.currentRecorder!;
      final span = old.begin(DiagnosticOperation.sharing);
      final pumping = c.pumpNative(budget: budget, maxBatches: 1);
      await entered.future.timeout(budget);
      expect(
        old.snapshot().manifest.externalSources.single.producedThrough,
        isNull,
      );
      pending.complete(frame(endpoint.calls.last, sequence: 1));
      await pumping;
      await settle();
      expect(external(old), hasLength(1));
      final stop = await c.stop(budget: budget, maxNativeBatches: 1);
      expect(endpoint.calls.map((a) => a['action']), [
        'start',
        'drain',
        'stop',
        'drain',
      ]);
      final start = endpoint.calls.first;
      expect(start.keys.toSet(), {
        'action',
        'schemaVersion',
        'streamId',
        'generation',
        'maxRecords',
        'maxBytes',
        'maxBatchBytes',
        'maxMappings',
      });
      expect(endpoint.calls[2].keys.toSet(), {
        'action',
        'schemaVersion',
        'streamId',
        'expectedGeneration',
      });
      expect(stop.fullyStopped, isTrue);
      expect(stop.stillStopping, isFalse);
      expect(old.snapshot().manifest.recording, isFalse);
      expect(span.isOpen, isFalse);
      expect(external(old).last.external!.record.monotonicNanos, 2000);
      expect(endpoint.maxActive, 1);
    },
  );

  test(
    'timed-out drain retains lease and old SDK; successor cannot receive late batch',
    () async {
      final endpoint = Endpoint();
      final pending = Completer<Map<String, dynamic>>();
      endpoint.handler = (a) async {
        if (a['action'] == 'start') {
          return ack(a, 'recording');
        }
        if (a['action'] == 'stop') {
          endpoint.frozen = true;
          return ack(a, 'stopped');
        }
        return endpoint.frozen
            ? frame(a, stopped: true, sequence: 2)
            : pending.future;
      };
      final c = make(endpoint: endpoint);
      begin(c, 1);
      final old = c.currentRecorder!;
      await c.pumpNative(budget: short, maxBatches: 1);
      final first = c.stop(budget: short, maxNativeBatches: 1);
      expect(
        identical(first, c.stop(budget: short, maxNativeBatches: 1)),
        isTrue,
      );
      expect(c.currentRecorder, isNull);
      final stopped = await first;
      expect(stopped.fullyStopped, isFalse);
      expect(stopped.stillStopping, isTrue);
      begin(c, 2);
      final successor = c.currentRecorder!;
      expect(
        successor.snapshot().manifest.coverage[DiagnosticComponent.native],
        DiagnosticCoverage.unavailable,
      );
      await c.pumpNative(budget: short, maxBatches: 1);
      expect(endpoint.calls, hasLength(2));
      pending.complete(frame(endpoint.calls.last, sequence: 1));
      await settle();
      expect(external(old), hasLength(1));
      expect(external(successor), isEmpty);
      expect(old.snapshot().manifest.recording, isTrue);
      final n = endpoint.calls.length;
      await c.pumpNative(budget: budget, maxBatches: 1);
      await settle();
      expect(endpoint.calls.skip(n).map((a) => a['action']), ['stop', 'drain']);
      expect(old.snapshot().manifest.recording, isFalse);
      expect(successor.snapshot().manifest.recording, isTrue);
      expect(external(successor), isEmpty);
      expect(endpoint.maxActive, 1);
      await c.stop(budget: budget, maxNativeBatches: 1);
    },
  );

  test(
    'more pages keep SDK active until explicit next pump finishes retirement',
    () async {
      final endpoint = Endpoint();
      var pages = 0;
      endpoint.handler = (a) async {
        if (a['action'] == 'start') {
          return ack(a, 'recording');
        }
        if (a['action'] == 'stop') {
          endpoint.frozen = true;
          return ack(a, 'stopped');
        }
        if (!endpoint.frozen) {
          return frame(a);
        }
        pages++;
        return frame(
          a,
          stopped: true,
          sequence: pages,
          produced: 2,
          more: pages == 1,
        );
      };
      final c = make(endpoint: endpoint);
      begin(c, 1);
      final old = c.currentRecorder!;
      await c.pumpNative(budget: budget, maxBatches: 1);
      final result = await c.stop(budget: budget, maxNativeBatches: 1);
      expect(result.stillStopping, isTrue);
      expect(result.fullyStopped, isFalse);
      expect(old.snapshot().manifest.recording, isTrue);
      final before = endpoint.calls.length;
      await c.stop(budget: short, maxNativeBatches: 1);
      expect(
        endpoint.calls.length,
        before,
        reason: 'repeated stop is not a retry',
      );
      await c.pumpNative(budget: budget, maxBatches: 1);
      await settle();
      expect(old.snapshot().manifest.recording, isFalse);
      expect(external(old), hasLength(2));
      expect(old.snapshot().manifest.writeFailure, DiagnosticWriteFailure.none);
      expect(
        old.snapshot().manifest.flushedThroughSequence,
        old.snapshot().manifest.attemptedSequence,
      );
      expect((await c.export(budget: budget)).fullyStopped, isTrue);
    },
  );

  test(
    'late final stopped batch auto-finalizes only old owner with no new native call',
    () async {
      final endpoint = Endpoint();
      final pending = Completer<Map<String, dynamic>>();
      endpoint.handler = (a) async {
        if (a['action'] == 'start') {
          return ack(a, 'recording');
        }
        if (a['action'] == 'stop') {
          endpoint.frozen = true;
          return ack(a, 'stopped');
        }
        return endpoint.frozen ? pending.future : frame(a);
      };
      final c = make(endpoint: endpoint);
      begin(c, 1);
      final old = c.currentRecorder!;
      await c.pumpNative(budget: budget, maxBatches: 1);
      final result = await c.stop(budget: short, maxNativeBatches: 1);
      expect(result.stillStopping, isTrue);
      expect(result.native.nativeFrozen, isTrue);
      begin(c, 2);
      final next = c.currentRecorder!;
      final calls = endpoint.calls.length;
      pending.complete(frame(endpoint.calls.last, stopped: true, sequence: 1));
      await settle();
      expect(endpoint.calls.length, calls);
      expect(old.snapshot().manifest.recording, isFalse);
      expect(next.snapshot().manifest.recording, isTrue);
      expect(external(old), hasLength(1));
      expect(external(next), isEmpty);
      await c.stop(budget: budget, maxNativeBatches: 1);
    },
  );

  test(
    'many new Dart stops do not replace one stalled native retirement owner',
    () async {
      final endpoint = Endpoint();
      final pending = Completer<Map<String, dynamic>>();
      endpoint.handler = (a) async {
        if (a['action'] == 'start') {
          return pending.future;
        }
        if (a['action'] == 'stop') {
          return ack(a, 'stopped');
        }
        return frame(a, stopped: true);
      };
      final c = make(endpoint: endpoint);
      begin(c, 1);
      final old = c.currentRecorder!;
      await c.pumpNative(budget: short, maxBatches: 1);
      await c.stop(budget: short, maxNativeBatches: 1);
      for (var i = 2; i <= 10; i++) {
        begin(c, i);
        final next = c.currentRecorder!;
        final result = await c.stop(budget: short, maxNativeBatches: 1);
        expect(result.stillStopping, isTrue);
        expect(next.snapshot().manifest.recording, isFalse);
        expect(old.snapshot().manifest.recording, isTrue);
        expect(endpoint.calls, hasLength(1));
      }
      pending.complete(ack(endpoint.calls.first, 'recording'));
      await settle();
      await c.pumpNative(budget: budget, maxBatches: 1);
      await settle();
      expect(old.snapshot().manifest.recording, isFalse);
      expect(endpoint.maxActive, 1);
    },
  );

  test(
    'native failures are consumed; repeated pump never overlaps real future',
    () async {
      final endpoint = Endpoint();
      final pending = Completer<Map<String, dynamic>>();
      endpoint.handler = (_) => pending.future;
      final c = make(endpoint: endpoint);
      begin(c, 1);
      final first = c.pumpNative(budget: short, maxBatches: 1);
      final second = c.pumpNative(budget: short, maxBatches: 1);
      await Future.wait([first, second]);
      expect(endpoint.calls, hasLength(1));
      pending.completeError(StateError('PRIVATE path/token'));
      await settle();
      expect(c.nativeReport.state, DiagnosticNativeState.callFailed);
      expect(endpoint.maxActive, 1);
      endpoint.handler = (a) async =>
          a['action'] == 'stop' ? ack(a, 'stopped') : frame(a, stopped: true);
      await c.stop(budget: budget, maxNativeBatches: 1);
      expect(endpoint.maxActive, 1);
    },
  );

  test(
    'wrong source and stale reply cannot contaminate valid source statistics',
    () async {
      final endpoint = Endpoint();
      var stale = true;
      endpoint.handler = (a) async {
        if (a['action'] == 'start') {
          return ack(a, 'recording');
        }
        if (a['action'] == 'stop') {
          return ack(a, 'stopped');
        }
        if (stale) {
          return {
            'schemaVersion': 1,
            'streamId': a['streamId'],
            'generation': a['expectedGeneration'],
            'status': 'staleGeneration',
            'records': <Object>[],
          };
        }
        return frame(a, stopped: true);
      };
      final c = make(endpoint: endpoint);
      begin(c, 1);
      final old = c.currentRecorder!;
      await c.pumpNative(budget: budget, maxBatches: 1);
      expect(external(old), isEmpty);
      expect(
        old.snapshot().manifest.externalSources.single.producedThrough,
        isNull,
      );
      expect(c.nativeReport.state, DiagnosticNativeState.retainedUnknown);
      stale = false;
      endpoint.handler = (a) async => a['action'] == 'stop'
          ? (ack(a, 'stopped')..['generation'] = 999)
          : frame(a, stopped: true);
      final result = await c.stop(budget: budget, maxNativeBatches: 1);
      expect(result.stillStopping, isTrue);
      expect(result.native.state, DiagnosticNativeState.invalidReply);
      expect(old.snapshot().manifest.recording, isTrue);
      endpoint.handler = (a) async =>
          a['action'] == 'stop' ? ack(a, 'stopped') : frame(a, stopped: true);
      await c.pumpNative(budget: budget, maxBatches: 1);
      await settle();
    },
  );

  test(
    'getter and factory faults do not manufacture native engines or expose private text',
    () async {
      final original = StateError('PRIVATE factory');
      final failed = make(factory: (_) => throw original);
      expect(() => begin(failed, 1), throwsA(same(original)));
      expect(failed.currentRecorder, isNull);
      final c = make(getter: () => throw StateError('PRIVATE getter'));
      begin(c, 2);
      await c.pumpNative(budget: budget, maxBatches: 1);
      final result = await c.stop(budget: budget, maxNativeBatches: 1);
      expect(result.fullyStopped, isTrue);
      expect(
        jsonEncode(result.bundle!.manifestJson),
        isNot(contains('PRIVATE')),
      );
      expect(result.bundle!.recordsJsonl, isNot(contains('PRIVATE')));
    },
  );

  test(
    'aggregate stop deadline stays bounded despite stalled native operation',
    () async {
      final endpoint = Endpoint();
      final pending = Completer<Map<String, dynamic>>();
      endpoint.handler = (_) => pending.future;
      final c = make(endpoint: endpoint);
      begin(c, 1);
      await c.pumpNative(budget: short, maxBatches: 1);
      final clock = Stopwatch()..start();
      final result = await c.stop(budget: short, maxNativeBatches: 20);
      expect(clock.elapsed, lessThan(const Duration(milliseconds: 250)));
      expect(result.fullyStopped, isFalse);
      expect(result.native.callInFlight, isTrue);
      expect(endpoint.calls, hasLength(1));
      pending.complete(ack(endpoint.calls.first, 'recording'));
      await settle();
      endpoint.handler = (a) async =>
          a['action'] == 'stop' ? ack(a, 'stopped') : frame(a, stopped: true);
      await c.pumpNative(budget: budget, maxBatches: 1);
      await settle();
    },
  );
}
