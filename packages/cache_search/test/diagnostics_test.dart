import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

DiagnosticLimits limits({
  int records = 64,
  int retained = 65536,
  int queue = 8192,
  Duration? timeout,
  int inFlight = 16,
}) => DiagnosticLimits(
  maxRecords: records,
  maxRetainedBytes: retained,
  maxRecordBytes: 1800,
  maxInFlight: inFlight,
  maxQueuedBytes: queue,
  maxBatchBytes: 4096,
  maxSegmentBytes: 4096,
  maxSegments: 3,
  writeTimeout: timeout ?? const Duration(seconds: 1),
);
DiagnosticResource resource([int generation = 1]) => DiagnosticResource(
  build: 65,
  platform: DiagnosticPlatform.ios,
  stream: DiagnosticStream.application,
  generation: generation,
  sourceRevision: '2737b1c2df2ce0258aa4135a8991704843ab339a',
);

class MemoryWriter implements DiagnosticRecordWriter {
  final records = <DiagnosticRecord>[];
  Completer<DiagnosticWriteReceipt>? stalled;
  int calls = 0, active = 0, maxActive = 0, closes = 0;
  bool fail = false;
  @override
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch batch) async {
    calls++;
    active++;
    if (active > maxActive) maxActive = active;
    try {
      if (fail) throw StateError('PRIVATE path/credentials/patient text');
      if (stalled != null) return await stalled!.future;
      records.addAll(batch.records);
      return DiagnosticWriteReceipt(
        persistence: DiagnosticPersistence.flushed,
        flushedThroughSequence: records.last.sequence,
        firstRetainedSequence: records.first.sequence,
        lastRetainedSequence: records.last.sequence,
      );
    } finally {
      active--;
    }
  }

  @override
  Future<DiagnosticSnapshot?> recover() async => null;
  @override
  Future<void> close() async {
    expect(active, 0);
    closes++;
  }
}

Future<void> pump() => Future<void>.delayed(Duration.zero);
DiagnosticRecorder start(
  MemoryWriter writer, {
  DiagnosticLimits? bound,
  int generation = 1,
}) {
  final recorder = DiagnosticRecorder(
    resource: resource(generation),
    limits: bound ?? limits(),
    writer: writer,
  );
  recorder.start(
    coverage: {DiagnosticComponent.core: DiagnosticCoverage.recording},
  );
  return recorder;
}

void main() {
  test(
    'reviewed firstaid settings video car catalog eighty names roundtrip',
    () async {
      final r = start(MemoryWriter());
      for (final op in <DiagnosticSuboperation>[
        DiagnosticSuboperation.apiKeyCheck,
        DiagnosticSuboperation.apiKeyRead,
        DiagnosticSuboperation.apiKeyRemove,
        DiagnosticSuboperation.apiKeyRescan,
        DiagnosticSuboperation.apiKeySave,
        DiagnosticSuboperation.apiKeyTest,
        DiagnosticSuboperation.carBridgeClose,
        DiagnosticSuboperation.carBridgeStart,
        DiagnosticSuboperation.carConnection,
        DiagnosticSuboperation.carDriveStart,
        DiagnosticSuboperation.carDriveStop,
        DiagnosticSuboperation.carNavigate,
        DiagnosticSuboperation.carPrompt,
        DiagnosticSuboperation.carPromptDone,
        DiagnosticSuboperation.carPromptStop,
        DiagnosticSuboperation.carReadyWait,
        DiagnosticSuboperation.carRequestAddStop,
        DiagnosticSuboperation.carRequestDirections,
        DiagnosticSuboperation.carRequestNavigate,
        DiagnosticSuboperation.carRequestStart,
        DiagnosticSuboperation.carRequestStop,
        DiagnosticSuboperation.carRequestUnknown,
        DiagnosticSuboperation.carSavedPlaces,
        DiagnosticSuboperation.carSearch,
        DiagnosticSuboperation.carSendFailure,
        DiagnosticSuboperation.carSpeak,
        DiagnosticSuboperation.carStyle,
        DiagnosticSuboperation.carSupportCheck,
        DiagnosticSuboperation.cprBuzzFailure,
        DiagnosticSuboperation.cprCueFailure,
        DiagnosticSuboperation.cprFeedbackBegin,
        DiagnosticSuboperation.cprFeedbackEnd,
        DiagnosticSuboperation.cprFeedbackFailure,
        DiagnosticSuboperation.cprSessionRelease,
        DiagnosticSuboperation.cprSessionStart,
        DiagnosticSuboperation.cprSessionStop,
        DiagnosticSuboperation.cprTickFailure,
        DiagnosticSuboperation.settingsInit,
        DiagnosticSuboperation.settingsParse,
        DiagnosticSuboperation.settingsRead,
        DiagnosticSuboperation.settingsReload,
        DiagnosticSuboperation.settingsUnreadablePreserve,
        DiagnosticSuboperation.settingsWrite,
        DiagnosticSuboperation.tcccDelete,
        DiagnosticSuboperation.tcccList,
        DiagnosticSuboperation.tcccPdfBuild,
        DiagnosticSuboperation.tcccPdfExport,
        DiagnosticSuboperation.tcccPublish,
        DiagnosticSuboperation.tcccRead,
        DiagnosticSuboperation.tcccSave,
        DiagnosticSuboperation.updateReleaseCheck,
        DiagnosticSuboperation.updateReleaseFetch,
        DiagnosticSuboperation.updateReleaseParse,
        DiagnosticSuboperation.videoAdoptJobs,
        DiagnosticSuboperation.videoAuthMethods,
        DiagnosticSuboperation.videoBrowseChannels,
        DiagnosticSuboperation.videoBrowseList,
        DiagnosticSuboperation.videoCaptionsFetch,
        DiagnosticSuboperation.videoCoreClose,
        DiagnosticSuboperation.videoCoreOpen,
        DiagnosticSuboperation.videoDetails,
        DiagnosticSuboperation.videoDownloadCancel,
        DiagnosticSuboperation.videoDownloadPause,
        DiagnosticSuboperation.videoDownloadRemove,
        DiagnosticSuboperation.videoDownloadStart,
        DiagnosticSuboperation.videoDownloadTerminal,
        DiagnosticSuboperation.videoInit,
        DiagnosticSuboperation.videoInstanceAdd,
        DiagnosticSuboperation.videoInstanceRemove,
        DiagnosticSuboperation.videoLogin,
        DiagnosticSuboperation.videoLoginExternal,
        DiagnosticSuboperation.videoLogout,
        DiagnosticSuboperation.videoRefresh,
        DiagnosticSuboperation.videoRepair,
        DiagnosticSuboperation.videoResolve,
        DiagnosticSuboperation.videoSavedDelete,
        DiagnosticSuboperation.videoSearch,
        DiagnosticSuboperation.videoTokenRead,
        DiagnosticSuboperation.videoTokenRefresh,
        DiagnosticSuboperation.videoTokenWrite,
      ]) {
        final span = r.begin(DiagnosticOperation.job, suboperation: op);
        span.end(DiagnosticOutcome.completedUnknown);
        final decoded = DiagnosticRecord.fromJson(
          jsonDecode(jsonEncode(r.snapshot().records.last.toJson()))
              as Map<String, dynamic>,
        );
        expect(decoded.suboperation, op);
        expect(decoded.outcome, DiagnosticOutcome.completedUnknown);
      }
      await r.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test(
    'reviewed location navigation catalog suboperations and attempt counters roundtrip',
    () async {
      final r = start(MemoryWriter());
      final measures = <DiagnosticMeasure, num>{
        DiagnosticMeasure.locationFixCount: 1,
        DiagnosticMeasure.locationStreamErrorCount: 2,
        DiagnosticMeasure.navigationProgressCount: 3,
        DiagnosticMeasure.navigationProgressErrorCount: 4,
        DiagnosticMeasure.navigationRerouteFailureCount: 5,
        DiagnosticMeasure.navigationRerouteHeldCount: 6,
      };
      for (final op in <DiagnosticSuboperation>[
        DiagnosticSuboperation.backgroundDispatch,
        DiagnosticSuboperation.backgroundTaskRun,
        DiagnosticSuboperation.locationChatPrepare,
        DiagnosticSuboperation.locationCurrentFix,
        DiagnosticSuboperation.locationInitialize,
        DiagnosticSuboperation.locationPermissionCheck,
        DiagnosticSuboperation.locationPermissionPrompt,
        DiagnosticSuboperation.locationRequest,
        DiagnosticSuboperation.locationResume,
        DiagnosticSuboperation.locationServiceCheck,
        DiagnosticSuboperation.locationStreamHealth,
        DiagnosticSuboperation.locationStreamStop,
        DiagnosticSuboperation.locationStreamSubscribe,
        DiagnosticSuboperation.navGuidanceAddStop,
        DiagnosticSuboperation.navGuidanceStart,
        DiagnosticSuboperation.navGuidanceStop,
        DiagnosticSuboperation.navGuidanceSummary,
        DiagnosticSuboperation.navPositionStreamFailure,
        DiagnosticSuboperation.navProgressFailure,
        DiagnosticSuboperation.navReroute,
        DiagnosticSuboperation.navRoutePreview,
        DiagnosticSuboperation.navSavedPlaces,
        DiagnosticSuboperation.navSearch,
        DiagnosticSuboperation.syncBackgroundAdmission,
        DiagnosticSuboperation.syncBackgroundClose,
        DiagnosticSuboperation.syncBackgroundConfigRead,
        DiagnosticSuboperation.syncBackgroundConfigWrite,
        DiagnosticSuboperation.syncBackgroundFilesRead,
        DiagnosticSuboperation.syncBackgroundLateClose,
        DiagnosticSuboperation.syncBackgroundOpen,
        DiagnosticSuboperation.syncBackgroundRefresh,
        DiagnosticSuboperation.syncBackgroundRound,
        DiagnosticSuboperation.syncBackgroundRun,
        DiagnosticSuboperation.syncBackgroundSchedule,
        DiagnosticSuboperation.weatherAlertDelivery,
        DiagnosticSuboperation.weatherAlertsCheck,
        DiagnosticSuboperation.weatherBackgroundRun,
        DiagnosticSuboperation.weatherBackgroundSchedule,
        DiagnosticSuboperation.weatherCacheBorrow,
        DiagnosticSuboperation.weatherCatalogueRefresh,
        DiagnosticSuboperation.weatherDefinitionCheck,
        DiagnosticSuboperation.weatherDueCheck,
        DiagnosticSuboperation.weatherFetch,
        DiagnosticSuboperation.weatherFetchHere,
        DiagnosticSuboperation.weatherForegroundTick,
        DiagnosticSuboperation.weatherPushPolicy,
        DiagnosticSuboperation.weatherRateWait,
        DiagnosticSuboperation.weatherRead,
        DiagnosticSuboperation.weatherRegisterSources,
        DiagnosticSuboperation.weatherStart,
        DiagnosticSuboperation.weatherUpdate,
        DiagnosticSuboperation.weatherUpdateSource,
      ]) {
        final span = r.begin(
          DiagnosticOperation.backgroundRun,
          suboperation: op,
        );
        span.end(DiagnosticOutcome.completedUnknown, measures: measures);
        final decoded = DiagnosticRecord.fromJson(
          jsonDecode(jsonEncode(r.snapshot().records.last.toJson()))
              as Map<String, dynamic>,
        );
        expect(decoded.suboperation, op);
        expect(decoded.measures, measures);
        expect(decoded.outcome, DiagnosticOutcome.completedUnknown);
      }
      await r.stop(drainBudget: const Duration(seconds: 1));
    },
  );
  test(
    'reviewed location navigation catalog exact route codes and unknown are bounded',
    () {
      final source = File(
        '../../app/lib/nav/nav_state.dart',
      ).readAsStringSync();
      final codes = <String, DiagnosticReason>{
        'no_route': DiagnosticReason.navNoRoute,
        'too_far': DiagnosticReason.navTooFar,
        'out_of_coverage': DiagnosticReason.navOutOfCoverage,
        'no_road_data': DiagnosticReason.navNoRoadData,
        'route_too_long': DiagnosticReason.navRouteTooLong,
        'upstream_timeout': DiagnosticReason.navUpstreamTimeout,
        'not_set_up': DiagnosticReason.navNotSetUp,
      };
      for (final entry in codes.entries) {
        expect(source, contains("'${entry.key}' =>"));
        expect(diagnosticRouteFailureReason(entry.key), entry.value);
      }
      expect(
        diagnosticRouteFailureReason('no_route PRIVATE route, coordinates'),
        DiagnosticReason.unknown,
      );
      expect(
        diagnosticRouteFailureReason('NO_ROUTE'),
        DiagnosticReason.unknown,
      );
      expect(diagnosticRouteFailureReason(''), DiagnosticReason.unknown);
    },
  );

  test(
    'reviewed search model suboperations roundtrip without inferring unload success',
    () async {
      final r = start(MemoryWriter());
      for (final op in <DiagnosticSuboperation>[
        DiagnosticSuboperation.searchEmbed,
        DiagnosticSuboperation.searchEmbedWarm,
        DiagnosticSuboperation.searchEmbedRelease,
        DiagnosticSuboperation.searchModelServerRefresh,
        DiagnosticSuboperation.searchModelServerEnsure,
        DiagnosticSuboperation.searchModelWarmLoad,
        DiagnosticSuboperation.searchModelVector,
        DiagnosticSuboperation.backgroundModelRelease,
        DiagnosticSuboperation.askIdleModelRelease,
      ]) {
        final span = r.begin(
          DiagnosticOperation.modelGenerate,
          suboperation: op,
        );
        span.end(DiagnosticOutcome.completedUnknown);
        final decoded = DiagnosticRecord.fromJson(
          jsonDecode(jsonEncode(r.snapshot().records.last.toJson()))
              as Map<String, dynamic>,
        );
        expect(decoded.suboperation, op);
        expect(decoded.outcome, DiagnosticOutcome.completedUnknown);
      }
      await r.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test(
    'partial callback and stop intent phases survive schema roundtrip without terminal inference',
    () async {
      final r = start(MemoryWriter());
      final span = r.begin(DiagnosticOperation.modelGenerate);
      span.event(DiagnosticPhase.firstPartial);
      span.event(DiagnosticPhase.stopRequested);
      final events = r
          .snapshot()
          .records
          .where((e) => e.kind == DiagnosticRecordKind.spanEvent)
          .toList();
      expect(
        events.map((e) => e.phase),
        orderedEquals([
          DiagnosticPhase.firstPartial,
          DiagnosticPhase.stopRequested,
        ]),
      );
      for (final event in events) {
        final decoded = DiagnosticRecord.fromJson(
          jsonDecode(jsonEncode(event.toJson())) as Map<String, dynamic>,
        );
        expect(decoded.phase, event.phase);
        expect(decoded.outcome, isNull);
      }
      expect(span.isOpen, isTrue);
      span.end(DiagnosticOutcome.completedUnknown);
      expect(
        r.snapshot().records.last.outcome,
        DiagnosticOutcome.completedUnknown,
      );
      await r.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test(
    'SDK-only entry does not activate; begin is synchronous before awaiting work',
    () async {
      final w = MemoryWriter();
      final r = DiagnosticRecorder(
        resource: resource(),
        limits: limits(),
        writer: w,
      );
      expect(r.begin(DiagnosticOperation.coreCall).context, isNull);
      expect(w.calls, 0);
      r.start(coverage: {});
      final span = r.begin(
        DiagnosticOperation.coreCall,
        suboperation: DiagnosticSuboperation.coreMapRoute,
      );
      expect(
        r.snapshot().records.any(
          (e) => e.kind == DiagnosticRecordKind.spanStart,
        ),
        isTrue,
      );
      expect(w.calls, 0, reason: 'operation ingress performs no writer IO');
      final original = Object();
      Future<Object> work() async {
        expect(r.snapshot().manifest.inFlight, hasLength(1));
        return original;
      }

      expect(identical(await work(), original), isTrue);
      span.end(DiagnosticOutcome.succeeded);
      final s = await r.stop(drainBudget: const Duration(seconds: 1));
      expect(s.manifest.inFlight, isEmpty);
      expect(w.records.last.kind, DiagnosticRecordKind.recordingStop);
      expect(w.maxActive, 1);
      expect(s.manifest.flushedThroughSequence, s.records.last.sequence);
    },
  );

  test(
    'opaque completion, active work and failure remain distinct without reading results',
    () async {
      final r = start(MemoryWriter());
      final opaque = {'private question': 'answer/patient/filename/GPS secret'};
      final completed = r.begin(
        DiagnosticOperation.toolCall,
        suboperation: DiagnosticSuboperation.toolRead,
      );
      final returned = runWithDiagnosticContext(completed, () => opaque);
      completed.end(DiagnosticOutcome.completedUnknown);
      r
          .begin(DiagnosticOperation.search)
          .end(DiagnosticOutcome.failed, reason: DiagnosticReason.transport);
      r.begin(DiagnosticOperation.job);
      final active = await r.exportSnapshot(
        drainBudget: const Duration(seconds: 1),
      );
      final export = DiagnosticExportBundle.fromSnapshots([active]);
      expect(identical(returned, opaque), isTrue);
      expect(active.manifest.recording, isTrue);
      expect(active.manifest.inFlight, hasLength(1));
      expect(export.summaryText, contains('still running at snapshot'));
      expect(export.summaryText, contains('completedUnknown'));
      expect(export.summaryText, contains('failed'));
      expect(export.recordsJsonl, isNot(contains('private question')));
      expect(export.recordsJsonl, isNot(contains('patient')));
      final stopped = await r.stop(drainBudget: const Duration(seconds: 1));
      expect(
        stopped.records.where((x) => x.outcome == DiagnosticOutcome.unfinished),
        hasLength(1),
      );
      expect(
        stopped.records.where((x) => x.outcome == DiagnosticOutcome.cancelled),
        isEmpty,
      );
    },
  );

  test(
    'context keeps future/result/error identity and explicit nested parent; no error zone',
    () async {
      final r = start(MemoryWriter());
      final span = r.begin(DiagnosticOperation.httpCall);
      final c = Completer<Object>();
      final returned = runWithDiagnosticContext(span, () {
        expect(currentDiagnosticContext, same(span.context));
        final child = r.begin(
          DiagnosticOperation.coreCall,
          suboperation: DiagnosticSuboperation.coreSearch,
        );
        child.end(DiagnosticOutcome.succeeded);
        return c.future;
      });
      expect(identical(returned, c.future), isTrue);
      final original = StateError('PRIVATE original');
      final stack = StackTrace.current;
      final observed = returned.then<Object>(
        (v) => v,
        onError: (Object error, StackTrace s) {
          expect(identical(error, original), isTrue);
          expect(identical(s, stack), isTrue);
          return original;
        },
      );
      c.completeError(original, stack);
      expect(await observed, same(original));
      final child = r.snapshot().records.firstWhere(
        (e) => e.operation == DiagnosticOperation.coreCall,
      );
      expect(child.parent?.spanId, span.context!.spanId);
      expect(child.context.traceId, span.context!.traceId);
      span.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
      await r.stop(drainBudget: const Duration(seconds: 1));
      expect(currentDiagnosticContext, isNull);
      final direct = Object();
      expect(runWithDiagnosticContext(span, () => direct), same(direct));
    },
  );

  test(
    'faulting getter and closed machine catalog never serialize labels',
    () async {
      expect(
        diagnosticBegin(
          () => throw StateError('secret'),
          DiagnosticOperation.search,
        ),
        isNull,
      );
      expect(
        diagnosticCoreSuboperation('mapRoute'),
        DiagnosticSuboperation.coreMapRoute,
      );
      expect(
        diagnosticCoreSuboperation('private input/path'),
        DiagnosticSuboperation.unknown,
      );
      expect(
        diagnosticToolSuboperation('search'),
        DiagnosticSuboperation.toolSearch,
      );
      expect(
        diagnosticToolSuboperation('web_search'),
        DiagnosticSuboperation.toolWebSearch,
      );
      expect(
        () => DiagnosticResource(
          build: 65,
          platform: DiagnosticPlatform.ios,
          stream: DiagnosticStream.application,
          generation: 1,
          sourceRevision: '/private/name',
        ),
        throwsFormatException,
      );
      final r = start(MemoryWriter());
      r.begin(DiagnosticOperation.coreCall).end(DiagnosticOutcome.succeeded);
      final s = await r.stop(drainBudget: const Duration(seconds: 1));
      final raw = s.records.first.toJson()..['secret'] = 'patient';
      expect(() => DiagnosticRecord.fromJson(raw), throwsFormatException);
      expect(
        s.manifest.coverage[DiagnosticComponent.notebooks],
        DiagnosticCoverage.notIntegrated,
      );
    },
  );

  test(
    'bounded buffers count loss and do not build an IO Future chain',
    () async {
      final w = MemoryWriter()..stalled = Completer<DiagnosticWriteReceipt>();
      final r = start(
        w,
        bound: limits(
          records: 3,
          retained: 2000,
          queue: 4096,
          timeout: const Duration(minutes: 1),
        ),
      );
      for (var i = 0; i < 100; i++) {
        r.mark(
          DiagnosticOperation.job,
          DiagnosticPhase.progress,
          measures: {DiagnosticMeasure.count: i},
        );
      }
      expect(r.snapshot().records.length, lessThanOrEqualTo(3));
      expect(
        r.snapshot().records.fold<int>(0, (n, e) => n + e.encodedBytes),
        lessThanOrEqualTo(2000),
      );
      expect(
        r.snapshot().manifest.loss[DiagnosticLoss.queueFull],
        greaterThan(0),
      );
      expect(w.calls, 0);
      await pump();
      expect(w.calls, 1);
      final stopped = await r.stop(
        drainBudget: const Duration(milliseconds: 5),
      );
      expect(stopped.manifest.persistence, DiagnosticPersistence.unknown);
      expect(stopped.manifest.unacknowledgedRecords, greaterThan(0));
      expect(w.active, 1);
      expect(w.closes, 0);
      w.stalled!.complete(
        const DiagnosticWriteReceipt(
          persistence: DiagnosticPersistence.flushed,
        ),
      );
      await pump();
      await pump();
      expect(w.maxActive, 1);
      expect(w.closes, 1);
    },
  );

  test(
    'export timeout, stop, reused writer and late receipt cannot overlap or affect a new recording',
    () async {
      final w = MemoryWriter()..stalled = Completer<DiagnosticWriteReceipt>();
      final old = start(w, bound: limits(timeout: const Duration(minutes: 1)));
      final oldSpan = old.begin(DiagnosticOperation.download);
      await pump();
      final active = await old.exportSnapshot(
        drainBudget: const Duration(milliseconds: 5),
      );
      expect(active.manifest.recording, isTrue);
      expect(active.manifest.inFlight, hasLength(1));
      expect(active.manifest.persistence, DiagnosticPersistence.unknown);
      oldSpan.end(DiagnosticOutcome.succeeded);
      await old.stop(drainBudget: const Duration(milliseconds: 5));
      final reused = start(w, generation: 2);
      reused.begin(DiagnosticOperation.search).end(DiagnosticOutcome.succeeded);
      final freshWriter = MemoryWriter();
      final fresh = start(freshWriter, generation: 3);
      final freshSpan = fresh.begin(DiagnosticOperation.search);
      freshSpan.end(DiagnosticOutcome.succeeded);
      await fresh.stop(drainBudget: const Duration(seconds: 1));
      expect(w.calls, 1);
      expect(w.closes, 0);
      w.stalled!.complete(
        const DiagnosticWriteReceipt(
          persistence: DiagnosticPersistence.flushed,
          flushedThroughSequence: 999,
        ),
      );
      await pump();
      await pump();
      expect(old.snapshot().manifest.flushedThroughSequence, isNot(999));
      expect(old.snapshot().manifest.loss[DiagnosticLoss.lateWrite], 1);
      expect(
        fresh.snapshot().manifest.recordingId,
        isNot(old.snapshot().manifest.recordingId),
      );
      expect(fresh.snapshot().manifest.loss[DiagnosticLoss.lateWrite], isNull);
      expect(w.maxActive, 1);
      expect(w.calls, 1);
      await reused.stop(drainBudget: const Duration(milliseconds: 5));
    },
  );

  test(
    'sink error stays unknown and original operation exception survives unchanged',
    () async {
      final r = start(MemoryWriter()..fail = true);
      final original = ArgumentError('PRIVATE credentials/path');
      final span = r.begin(DiagnosticOperation.ingest);
      Object? observed;
      try {
        runWithDiagnosticContext<void>(span, () => throw original);
      } catch (e) {
        observed = e;
      }
      span.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
      final s = await r.stop(drainBudget: const Duration(seconds: 1));
      expect(observed, same(original));
      expect(s.manifest.persistence, DiagnosticPersistence.unknown);
      expect(s.manifest.loss[DiagnosticLoss.writeFailed], 1);
      final b = DiagnosticExportBundle.fromSnapshots([s]);
      expect(
        b.recordsJsonl + b.manifestJson + b.summaryText,
        isNot(contains('PRIVATE')),
      );
      expect(jsonDecode(b.manifestJson)['streams'], hasLength(1));
    },
  );
  test(
    'injected clock failure in event/end cannot escape into product code',
    () async {
      var broken = false;
      final w = MemoryWriter();
      final r = DiagnosticRecorder(
        resource: resource(),
        limits: limits(),
        writer: w,
        monotonicClock: () {
          if (broken) throw StateError('PRIVATE clock');
          return const Duration(microseconds: 12);
        },
      );
      r.start(coverage: {});
      final span = r.begin(DiagnosticOperation.coreCall);
      broken = true;
      expect(() => span.event(DiagnosticPhase.progress), returnsNormally);
      expect(() => span.end(DiagnosticOutcome.succeeded), returnsNormally);
      broken = false;
      span.end(DiagnosticOutcome.succeeded);
      final s = await r.stop(drainBudget: const Duration(seconds: 1));
      expect(
        s.manifest.loss[DiagnosticLoss.invalidRecord],
        greaterThanOrEqualTo(2),
      );
      expect(
        DiagnosticExportBundle.fromSnapshots([s]).recordsJsonl,
        isNot(contains('PRIVATE')),
      );
    },
  );

  test(
    'closed terminal outcomes remain explicit; in-flight budget is bounded',
    () async {
      final r = start(MemoryWriter());
      for (final outcome in DiagnosticOutcome.values) {
        r.begin(DiagnosticOperation.job).end(outcome);
      }
      for (var i = 0; i < 20; i++) {
        r.begin(DiagnosticOperation.download);
      }
      expect(r.snapshot().manifest.inFlight, hasLength(16));
      expect(r.snapshot().manifest.loss[DiagnosticLoss.inFlightFull], 4);
      final seen = r
          .snapshot()
          .records
          .where((e) => e.kind == DiagnosticRecordKind.spanEnd)
          .map((e) => e.outcome)
          .toSet();
      expect(seen, containsAll(DiagnosticOutcome.values));
      await r.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test(
    'noop helper returns null, isOpen is side-effect free, retired parent is link only',
    () async {
      final w = MemoryWriter();
      final r = start(w, bound: limits(inFlight: 1));
      final first = diagnosticBegin(() => r, DiagnosticOperation.coreCall)!;
      for (var i = 0; i < 64; i++) {
        expect(diagnosticBegin(() => r, DiagnosticOperation.coreCall), isNull);
        expect(first.isOpen, isTrue);
      }
      final losses = Map.of(r.snapshot().manifest.loss);
      for (var i = 0; i < 64; i++) {
        expect(first.isOpen, isTrue);
      }
      expect(r.snapshot().manifest.loss, losses);
      expect(r.snapshot().manifest.inFlight, hasLength(1));
      first.end(DiagnosticOutcome.succeeded);
      expect(first.isOpen, isFalse);
      await r.stop(drainBudget: const Duration(seconds: 1));
      final next = start(MemoryWriter(), generation: 2);
      final child = next.begin(
        DiagnosticOperation.coreCall,
        parent: first.context,
      );
      final event = next.snapshot().records.firstWhere(
        (e) => e.kind == DiagnosticRecordKind.spanStart,
      );
      expect(event.parent, isNull);
      expect(event.links.single.spanId, first.context!.spanId);
      expect(event.context.traceId, isNot(first.context!.traceId));
      next.mark(
        DiagnosticOperation.coreCall,
        DiagnosticPhase.running,
        parent: first.context,
      );
      final mark = next.snapshot().records.last;
      expect(mark.parent, isNull);
      expect(mark.links.single.spanId, first.context!.spanId);
      expect(mark.context.traceId, isNot(first.context!.traceId));
      child.end(DiagnosticOutcome.succeeded);
      await next.stop(drainBudget: const Duration(seconds: 1));
    },
  );

  test('all source ErrorCode machine values have distinct finite mappings', () {
    final source = File('native/cache_search/src/error.rs').readAsStringSync();
    final values = RegExp(
      r'ErrorCode::[A-Za-z]+ => "([a-z_]+)"',
    ).allMatches(source).map((m) => m[1]!).toSet();
    expect(values, hasLength(26));
    final mapped = values.map(diagnosticCoreFailureReason).toSet();
    expect(mapped, hasLength(26));
    expect(mapped, isNot(contains(DiagnosticReason.unknown)));
    expect(
      diagnosticCoreFailureReason('unauthorized'),
      DiagnosticReason.coreUnauthorized,
    );
    expect(
      diagnosticCoreFailureReason('conflict'),
      DiagnosticReason.coreConflict,
    );
    expect(
      diagnosticCoreFailureReason('expired'),
      DiagnosticReason.coreExpired,
    );
    expect(
      diagnosticCoreFailureReason('private user exception'),
      DiagnosticReason.unknown,
    );
    expect(diagnosticCoreFailureIsCancellation('cancelled'), isTrue);
    expect(diagnosticCoreFailureIsCancellation('cancelled user text'), isFalse);
  });
}
