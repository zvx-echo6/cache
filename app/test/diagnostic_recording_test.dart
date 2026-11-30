import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/platform/diagnostic_recording.dart';
import 'package:cache/platform/diagnostic_spool.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';

DiagnosticLimits bounds({
  int segment = 4096,
  int segments = 3,
  int inFlight = 16,
}) => DiagnosticLimits(
  maxRecords: 64,
  maxRetainedBytes: 65536,
  maxRecordBytes: 1800,
  maxInFlight: inFlight,
  maxQueuedBytes: 8192,
  maxBatchBytes: 4096,
  maxSegmentBytes: segment,
  maxSegments: segments,
  writeTimeout: const Duration(seconds: 1),
);
DiagnosticResource resource() => DiagnosticResource(
  build: 65,
  platform: DiagnosticPlatform.ios,
  stream: DiagnosticStream.application,
  generation: 1,
  sourceRevision: '2737b1c2df2ce0258aa4135a8991704843ab339a',
);

class DelayedRecoveryDirectory implements Directory {
  DelayedRecoveryDirectory(this.delegate);
  final Directory delegate;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  String get path => delegate.path;
  @override
  Future<bool> exists() async {
    entered.complete();
    await release.future;
    return delegate.exists();
  }

  @override
  Future<Directory> create({bool recursive = false}) =>
      delegate.create(recursive: recursive);
  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => delegate.list(recursive: recursive, followLinks: followLinks);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('spool logical disk bounds include manifest and atomic replacement', () {
    final l = bounds(segment: 1800, segments: 2);
    expect(l.maxSpoolRetainedBytes, 3600 + l.maxRetainedBytes);
    expect(l.maxSpoolWriteBytes, 3600 + 2 * l.maxRetainedBytes);
    expect(
      () => bounds(segment: 9007199254740991, segments: 2),
      throwsArgumentError,
    );
  });

  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('diagnostic-foundation-');
  });
  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test(
    'recovery replay caps open spans and records explicit truncation loss',
    () async {
      final l = bounds();
      final r = DiagnosticRecorder(
        resource: resource(),
        limits: l,
        writer: FileDiagnosticRecordWriter(directory: dir, limits: l),
      )..start(coverage: {});
      for (var i = 0; i < 3; i++) {
        r.begin(DiagnosticOperation.download);
      }
      await r.stop(drainBudget: const Duration(seconds: 1));
      final manifestFile = File('${dir.path}/manifest.json');
      final metadata =
          jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
      (metadata['manifest'] as Map)['in_flight'] = [];
      await manifestFile.writeAsString(jsonEncode(metadata));
      for (final f
          in await dir
              .list()
              .where((f) => f.path.endsWith('.jsonl'))
              .cast<File>()
              .toList()) {
        final lines = (await f.readAsLines()).where((line) {
          final kind = (jsonDecode(line) as Map)['kind'];
          return kind != 'spanEnd' && kind != 'recordingStop';
        });
        await f.writeAsString('${lines.join('\n')}\n');
      }
      final recovered = (await FileDiagnosticRecordWriter(
        directory: dir,
        limits: bounds(inFlight: 1),
      ).recover())!;
      expect(recovered.manifest.inFlight, hasLength(1));
      expect(recovered.manifest.recoveryTruncated, isTrue);
      expect(recovered.manifest.loss[DiagnosticLoss.recoveryInFlightFull], 2);
    },
  );

  test(
    'recovery holds exclusive lease through caller timeout until actual settlement',
    () async {
      final l = bounds();
      final writer = FileDiagnosticRecordWriter(directory: dir, limits: l);
      final r = DiagnosticRecorder(
        resource: resource(),
        limits: l,
        writer: writer,
      )..start(coverage: {});
      final snapshot = await r.stop(drainBudget: const Duration(seconds: 1));
      final delayed = DelayedRecoveryDirectory(dir);
      final reader = FileDiagnosticRecordWriter(directory: delayed, limits: l);
      final recovery = reader.recover();
      await delayed.entered.future;
      await expectLater(
        recovery.timeout(Duration.zero),
        throwsA(isA<TimeoutException>()),
      );
      await expectLater(reader.recover(), throwsStateError);
      await expectLater(reader.close(), throwsStateError);
      final receipt = await reader.append(
        DiagnosticBatch(snapshot.records, snapshot.manifest),
      );
      expect(receipt.persistence, DiagnosticPersistence.unknown);
      expect(receipt.failure, DiagnosticWriteFailure.closed);
      delayed.release.complete();
      expect(await recovery, isNotNull);
      await reader.close();
      await expectLater(reader.recover(), throwsStateError);
    },
  );

  test(
    'incremental start is on schema spool before stop; recovery makes no liveness/crash claim',
    () async {
      final limits = bounds();
      final writer = FileDiagnosticRecordWriter(directory: dir, limits: limits);
      final recorder = DiagnosticRecorder(
        resource: resource(),
        limits: limits,
        writer: writer,
      )..start(coverage: {});
      recorder.begin(DiagnosticOperation.download);
      await recorder.exportSnapshot(drainBudget: const Duration(seconds: 1));
      final reader = FileDiagnosticRecordWriter(directory: dir, limits: limits);
      final recovered = (await reader.recover())!;
      expect(
        recovered.records.any((r) => r.kind == DiagnosticRecordKind.spanStart),
        isTrue,
      );
      expect(recovered.manifest.inFlight, hasLength(1));
      expect(recovered.manifest.recovered, isTrue);
      expect(recovered.manifest.recording, isTrue);
      final text = DiagnosticExportBundle.fromSnapshots([
        recovered,
      ]).summaryText;
      expect(text, contains('current liveness unknown'));
      expect(text, isNot(contains('failed')));
      await recorder.stop(drainBudget: const Duration(seconds: 1));
      final stopped = (await reader.recover())!;
      expect(stopped.manifest.recording, isFalse);
      expect(stopped.manifest.inFlight, isEmpty);
      expect(
        stopped.records.where((r) => r.outcome == DiagnosticOutcome.unfinished),
        hasLength(1),
      );
    },
  );

  test(
    'spool quotas evict only own records and recovered ranges match actual retained records',
    () async {
      final limits = bounds(segment: 1800, segments: 2);
      final writer = FileDiagnosticRecordWriter(directory: dir, limits: limits);
      final recorder = DiagnosticRecorder(
        resource: resource(),
        limits: limits,
        writer: writer,
      )..start(coverage: {});
      for (var i = 0; i < 16; i++) {
        recorder.mark(
          DiagnosticOperation.job,
          DiagnosticPhase.progress,
          measures: {DiagnosticMeasure.count: i},
        );
        await recorder.exportSnapshot(drainBudget: const Duration(seconds: 1));
      }
      final stopped = await recorder.stop(
        drainBudget: const Duration(seconds: 1),
      );
      final recovered = (await FileDiagnosticRecordWriter(
        directory: dir,
        limits: limits,
      ).recover())!;
      final segments = await dir
          .list()
          .where((f) => f.path.endsWith('.jsonl'))
          .cast<File>()
          .toList();
      expect(segments.length, lessThanOrEqualTo(2));
      for (final f in segments) {
        expect(await f.length(), lessThanOrEqualTo(limits.maxSegmentBytes));
      }
      expect(stopped.manifest.spoolEvictedRecords, greaterThan(0));
      expect(recovered.records.first.sequence, greaterThan(1));
      expect(
        recovered.manifest.firstRetainedSequence,
        recovered.records.first.sequence,
      );
      expect(
        recovered.manifest.lastRetainedSequence,
        recovered.records.last.sequence,
      );
      expect(recovered.records.last.kind, DiagnosticRecordKind.recordingStop);
    },
  );

  test(
    'recovery refuses unrelated/mixed log directory and never exports seeded content',
    () async {
      final secret = File('${dir.path}/cache.log');
      await secret.writeAsString(
        'PRIVATE question answer filename GPS patient credentials link-code',
      );
      final writer = FileDiagnosticRecordWriter(
        directory: dir,
        limits: bounds(),
      );
      await expectLater(writer.recover(), throwsFormatException);
      expect(
        await secret.exists(),
        isTrue,
        reason: 'foreign content is not read or removed',
      );
      final own = Directory('${dir.path}/owned');
      final limits = bounds();
      final r = DiagnosticRecorder(
        resource: resource(),
        limits: limits,
        writer: FileDiagnosticRecordWriter(directory: own, limits: limits),
      )..start(coverage: {});
      r
          .begin(DiagnosticOperation.tcccWrite)
          .end(DiagnosticOutcome.failed, reason: DiagnosticReason.io);
      final exported = DiagnosticExportBundle.fromSnapshots([
        await r.stop(drainBudget: const Duration(seconds: 1)),
      ]);
      final prepared = await prepareDiagnosticExportFiles(
        Directory('${dir.path}/export'),
        exported,
      );
      expect(prepared, hasLength(3));
      final text = (await Future.wait(
        prepared.map((f) => f.readAsString()),
      )).join();
      expect(text, isNot(contains('PRIVATE')));
      expect(text, isNot(contains('link-code')));
      expect(jsonDecode(exported.manifestJson)['streams'], hasLength(1));
    },
  );

  test(
    'missing directory writes fail diagnostically without changing successful operation',
    () async {
      final impossible = Directory('${dir.path}/parent/child');
      await File('${dir.path}/parent').writeAsString('not a directory');
      final writer = FileDiagnosticRecordWriter(
        directory: impossible,
        limits: bounds(),
      );
      final r = DiagnosticRecorder(
        resource: resource(),
        limits: bounds(),
        writer: writer,
      )..start(coverage: {});
      final object = Object();
      final span = r.begin(DiagnosticOperation.settingsWrite);
      final returned = runWithDiagnosticContext(span, () => object);
      span.end(DiagnosticOutcome.succeeded);
      final result = await r.stop(drainBudget: const Duration(seconds: 1));
      expect(returned, same(object));
      expect(result.manifest.persistence, DiagnosticPersistence.unknown);
      expect(result.manifest.writeFailure, DiagnosticWriteFailure.io);
      expect(
        result.records.where((e) => e.outcome == DiagnosticOutcome.succeeded),
        hasLength(1),
      );
      expect(result.manifest.loss[DiagnosticLoss.writeFailed], 1);
    },
  );

  test(
    'bounded recovery reports malformed tail rather than manufacturing success',
    () async {
      final limits = bounds();
      final w = FileDiagnosticRecordWriter(directory: dir, limits: limits);
      final r = DiagnosticRecorder(
        resource: resource(),
        limits: limits,
        writer: w,
      )..start(coverage: {});
      r
          .begin(DiagnosticOperation.search)
          .end(DiagnosticOutcome.completedUnknown);
      await r.stop(drainBudget: const Duration(seconds: 1));
      final segment =
          (await dir
                  .list()
                  .where((f) => f.path.endsWith('.jsonl'))
                  .cast<File>()
                  .toList())
              .last;
      await segment.writeAsString('{broken PRIVATE', mode: FileMode.append);
      final recovered = (await FileDiagnosticRecordWriter(
        directory: dir,
        limits: limits,
      ).recover())!;
      expect(recovered.manifest.recoveryTruncated, isTrue);
      expect(
        DiagnosticExportBundle.fromSnapshots([recovered]).recordsJsonl,
        isNot(contains('PRIVATE')),
      );
    },
  );
  test(
    'native origin and source counters survive schema-owned spool recovery',
    () async {
      final limits = bounds();
      final writer = FileDiagnosticRecordWriter(directory: dir, limits: limits);
      final r = DiagnosticRecorder(
        resource: resource(),
        limits: limits,
        writer: writer,
      )..start(coverage: {});
      final source = r.createExternalSource(
        clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
      )!;
      final batch = DiagnosticExternalBatch.fromNativeJson({
        'schemaVersion': 1,
        'status': 'recording',
        'streamId': source.streamId,
        'generation': source.generation,
        'clockDomain': 'rustProcessMonotonic',
        'wallAnchorMillis': 1796053000000,
        'monotonicAnchorNanos': 0,
        'firstSequence': 1,
        'lastSequence': 1,
        'producedThrough': 3,
        'loss': {
          'bufferFull': 2,
          'contended': 0,
          'oversize': 0,
          'evicted': 0,
          'mappingExhausted': 0,
          'coalesced': 0,
        },
        'coverage': [
          {'componentCode': 3, 'stateCode': 2, 'reasonCode': 0},
        ],
        'more': true,
        'records': [
          {
            'sequence': 1,
            'monotonicNanos': 12345,
            'operationCode': 14,
            'phaseCode': 6,
            'outcomeCode': 3,
            'reasonCode': 68,
            'span': 7,
            'links': <Object>[],
            'measures': {'verifiedBytes': 0},
            'flags': <String, bool>{},
          },
        ],
      }, limits: limits);
      expect(r.tryIngest(batch, source: source).acceptedRecords, 1);
      await r.stop(drainBudget: const Duration(seconds: 1));
      final recovered = (await FileDiagnosticRecordWriter(
        directory: dir,
        limits: limits,
      ).recover())!;
      final state = recovered.manifest.externalSources.single;
      expect(state.producedThrough, 3);
      expect(state.drainedThrough, 1);
      expect(state.more, isTrue);
      expect(state.loss[DiagnosticExternalLoss.bufferFull], 2);
      final record = recovered.records.singleWhere(
        (e) => e.kind == DiagnosticRecordKind.external,
      );
      expect(record.suboperation, DiagnosticSuboperation.nativeBlobWindow);
      expect(record.parent, isNull);
      expect(record.external!.record.monotonicNanos, 12345);
      expect(record.external!.record.span, 7);
    },
  );

  testWidgets('failed share removes only its own prepared scratch files', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      Builder(
        builder: (c) {
          context = c;
          return const SizedBox();
        },
      ),
    );
    const channel = MethodChannel('dev.fluttercommunity.plus/share');
    var invoked = false;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      invoked = true;
      expect(call.method, 'share');
      throw PlatformException(code: 'fixture');
    });
    try {
      await tester.runAsync(() async {
        final r = DiagnosticRecorder(
          resource: resource(),
          limits: bounds(),
          writer: FileDiagnosticRecordWriter(
            directory: Directory('${dir.path}/spool'),
            limits: bounds(),
          ),
        )..start(coverage: {});
        final bundle = DiagnosticExportBundle.fromSnapshots([
          await r.stop(drainBudget: const Duration(seconds: 1)),
        ]);
        final share = Directory('${dir.path}/share');
        await expectLater(
          sharePreparedDiagnosticExport(context, bundle, directory: share),
          throwsA(isA<PlatformException>()),
        );
        expect(invoked, isTrue);
        expect(await share.list().toList(), isEmpty);
        expect(await Directory('${dir.path}/spool').exists(), isTrue);
      });
    } finally {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      );
    }
  });
}
