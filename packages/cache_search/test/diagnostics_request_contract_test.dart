import 'dart:convert';

import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

import 'diagnostics_external_test.dart' show batch, decode, row;
import 'diagnostics_test.dart' show MemoryWriter, start;

const requestCodes = [
  0,
  1,
  2,
  3,
  10,
  11,
  12,
  13,
  14,
  15,
  16,
  17,
  20,
  21,
  22,
  23,
  24,
  25,
  26,
  27,
  28,
  29,
  30,
  40,
  41,
  42,
  43,
  44,
  45,
  50,
  51,
  52,
  53,
  54,
  55,
];

DiagnosticLimits contractLimits() => DiagnosticLimits(
  maxRecords: 128,
  maxRetainedBytes: 262144,
  maxRecordBytes: 2048,
  maxInFlight: 16,
  maxQueuedBytes: 262144,
  maxBatchBytes: 65536,
  maxSegmentBytes: 65536,
  maxSegments: 4,
  writeTimeout: const Duration(seconds: 1),
);

Map<String, dynamic> versionedBatch(
  DiagnosticExternalSource source,
  List<Map<String, dynamic>> rows,
) => batch(source, rows)..['schemaVersion'] = 2;

void main() {
  test('Apple CONTROL cause and selected lifetimes survive export unchanged', () async {
    final recorder = start(MemoryWriter(), bound: contractLimits());
    final source = recorder.createExternalSource(
      clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
    )!;
    final rows = [
      for (final code in [1101, 1102])
        row(code - 1100, operation: 5, phase: 6, outcome: 2, reason: 43)
          ..['parent'] = 3
          ..['measures'] = {
            'nativeStatusCode': code,
            'requestSubscriptionId': 17,
            'selectedSessionId': 23,
            'sessionSubscriptionId': 17,
          }
          ..['flags'] = {'inbound': true, 'nativeDataOpen': true},
    ];
    final admission = recorder.tryIngest(
      decode(versionedBatch(source, rows), recorder), source: source,
    );
    expect(admission.acceptedRecords, 2);
    expect(admission.rejectedRecords, 0);
    final snapshot = await recorder.stop(drainBudget: const Duration(seconds: 1));
    final exported = DiagnosticExportBundle.fromSnapshots([snapshot]);
    final records = exported.recordsJsonl.split('\n').where((s) => s.isNotEmpty)
        .map((s) => jsonDecode(s) as Map<String, dynamic>)
        .map((w) => w['record'] as Map<String, dynamic>)
        .where((r) => r['kind'] == 'external').toList();
    expect(records, hasLength(2));
    for (var i = 0; i < records.length; i++) {
      final origin = records[i]['external'] as Map<String, dynamic>;
      final native = origin['record'] as Map<String, dynamic>;
      expect(origin['schemaVersion'], 2);
      expect((origin['source'] as Map)['streamId'], source.streamId);
      expect((origin['source'] as Map)['generation'], source.generation);
      expect(native['reasonCode'], 43);
      expect(native['measures'], rows[i]['measures']);
      expect(native['flags'], rows[i]['flags']);
      expect(native['span'], 7);
      expect(native['parent'], 3);
      expect(DiagnosticRecord.fromJson(records[i]).toJson(), records[i]);
    }
  });

  test('Apple CONTROL lifetime IDs reject noninteger and negative values', () {
    for (final key in ['requestSubscriptionId', 'selectedSessionId', 'sessionSubscriptionId']) {
      for (final value in [-1, 1.5, 9007199254740992]) {
        final native = row(1, operation: 5, phase: 6, outcome: 2, reason: 43)
          ..['measures'] = {key: value};
        expect(() => DiagnosticExternalRecord.fromNativeJson(native, schemaVersion: 2),
            throwsFormatException);
      }
      final unknown = row(1, operation: 5, phase: 6, outcome: 2, reason: 43)
        ..['measures'] = {key: 0};
      expect(DiagnosticExternalRecord.fromNativeJson(unknown, schemaVersion: 2), isNotNull);
    }
  });

  test(
    'typed request catalogs survive unchanged origin and schema export',
    () async {
      final recorder = start(MemoryWriter(), bound: contractLimits());
      final source = recorder.createExternalSource(
        clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
      )!;
      final rows = <Map<String, dynamic>>[];
      for (final code in requestCodes) {
        rows.add(
          row(rows.length + 1, operation: 11, phase: 6, outcome: 2, reason: 69)
            ..['parent'] = 3
            ..['measures'] = {'requestFailureCode': code, 'rnsLinkAlias': 17},
        );
      }
      for (var verdict = 0; verdict <= 8; verdict++) {
        rows.add(
          row(rows.length + 1, operation: 11, phase: 5)
            ..['parent'] = 3
            ..['flags'] = {'inbound': true}
            ..['measures'] = {
              'providerVerdictCode': verdict,
              'responseSubmissionCode': verdict % 3,
              'rnsLinkAlias': 17,
            },
        );
      }
      rows.add(
        row(rows.length + 1, operation: 11, phase: 6, outcome: 3, reason: 68)
          ..['parent'] = 3
          ..['measures'] = {'rnsLinkAlias': 17},
      );
      final admission = recorder.tryIngest(
        decode(versionedBatch(source, rows), recorder),
        source: source,
      );
      expect(admission.acceptedRecords, rows.length);
      expect(admission.rejectedRecords, 0);
      final snapshot = await recorder.stop(
        drainBudget: const Duration(seconds: 1),
      );
      final exported = DiagnosticExportBundle.fromSnapshots([snapshot]);
      final external = exported.recordsJsonl
          .split('\n')
          .where((s) => s.isNotEmpty)
          .map((s) => jsonDecode(s) as Map<String, dynamic>)
          .map((w) => w['record'] as Map<String, dynamic>)
          .where((r) => r['kind'] == 'external')
          .toList();
      expect(external, hasLength(rows.length));
      for (var i = 0; i < rows.length; i++) {
        final origin = external[i]['external'] as Map<String, dynamic>;
        expect(origin['schemaVersion'], 2);
        expect((origin['source'] as Map)['streamId'], source.streamId);
        expect((origin['source'] as Map)['generation'], source.generation);
        final native = origin['record'] as Map<String, dynamic>;
        expect(native['span'], 7);
        expect(native['parent'], 3);
        expect(native['measures'], rows[i]['measures']);
        expect(DiagnosticRecord.fromJson(external[i]).toJson(), external[i]);
      }
      final inner = external.firstWhere(
        (r) =>
            ((r['external'] as Map)['record']
                as Map)['measures']['requestFailureCode'] ==
            14,
      );
      expect(inner['reason'], 'nativeNativeRequestFailed');
      expect(inner['outcome'], 'failed');
      expect(external.last['reason'], 'nativeRequestDeadline');
      expect(external.last['outcome'], 'timedOut');
    },
  );

  test(
    'unknown closed codes are explicitly unmapped rather than broadened',
    () async {
      final recorder = start(MemoryWriter(), bound: contractLimits());
      final source = recorder.createExternalSource(
        clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
      )!;
      final rows = <Map<String, dynamic>>[
        for (final code in [4, 9, 18, 19, 31, 39, 46, 49, 56])
          row(code + 1)..['measures'] = {'requestFailureCode': code},
        row(100)..['measures'] = {'providerVerdictCode': 9},
        row(101)..['measures'] = {'responseSubmissionCode': 3},
      ];
      final result = recorder.tryIngest(
        decode(versionedBatch(source, rows), recorder),
        source: source,
      );
      expect(result.acceptedRecords, 0);
      expect(result.rejectedRecords, rows.length);
      expect(
        recorder.snapshot().manifest.externalSources.single.unmappedRecords,
        rows.length,
      );
      await recorder.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test(
    'legacy schema remains readable and extensions require explicit version',
    () async {
      final recorder = start(MemoryWriter(), bound: contractLimits());
      final source = recorder.createExternalSource(
        clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
      )!;
      final legacy = decode(batch(source, [row(1)]), recorder);
      expect(legacy.records.single.toJson(), row(1));
      expect(
        () => decode(
          batch(source, [
            row(1)..['measures'] = {'requestFailureCode': 14},
          ]),
          recorder,
        ),
        throwsFormatException,
      );
      expect(
        () => decode(batch(source, [row(1)])..['schemaVersion'] = 3, recorder),
        throwsFormatException,
      );
      await recorder.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test('codes and aliases reject malformed or private values', () async {
    final recorder = start(MemoryWriter(), bound: contractLimits());
    final source = recorder.createExternalSource(
      clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
    )!;
    for (final measures in <Map<String, dynamic>>[
      {'requestFailureCode': 14.5},
      {'providerVerdictCode': 'PRIVATE_ERROR'},
      {'responseSubmissionCode': true},
      {'rnsLinkAlias': 0},
      {'rnsLinkAlias': -1},
      {'rnsLinkAlias': 1.5},
      {'rnsLinkAlias': 9007199254740992},
      {'rnsLinkToken': 123},
      {'rawPeerAddress': 'PRIVATE_PEER'},
      {'error': 'PRIVATE_UNRESTRICTED_ERROR'},
    ]) {
      expect(
        () => decode(
          versionedBatch(source, [row(1)..['measures'] = measures]),
          recorder,
        ),
        throwsFormatException,
      );
    }
    final exported = DiagnosticExportBundle.fromSnapshots([
      await recorder.stop(drainBudget: const Duration(seconds: 1)),
    ]);
    expect(exported.recordsJsonl, isNot(contains('PRIVATE_')));
  });
}
