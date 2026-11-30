import 'dart:async';
import 'dart:io';

import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../packages/cache_search/test/component_recording_fixture.dart';
import 'location_service_test.dart' show FakeSource;

class _PermissionFailure extends FakeSource {
  @override
  Future<LocationPermissionState> permission() async {
    permissionReads++;
    throw StateError('PRIVATE GPS ERROR /secret/location');
  }
}

class _CancelSource extends FakeSource {
  _CancelSource(this.cancelled);
  final Completer<void> cancelled;
  late final streamController = StreamController<Fix>(onCancel: () => cancelled.future);
  @override
  Stream<Fix> stream() {
    streamStarts++;
    return streamController.stream;
  }
}

List<DiagnosticRecord> ends(DiagnosticRecorder r, DiagnosticSuboperation sub) =>
    componentEnds(r).where((e) => e.suboperation == sub).toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('location-diagnostics'));
  tearDown(() => dir.deleteSync(recursive: true));
  Fix fresh() => Fix(lat: 42.125678, lon: -113.987654, accuracyM: 9.25, time: DateTime.now());
  Future<LocationService> service(FakeSource source, {DiagnosticRecorderGetter? diagnostics}) async {
    final s = LocationService(source: source, settingsDirOverride: dir, diagnostics: diagnostics);
    await s.init();
    addTearDown(s.dispose);
    return s;
  }

  test('disabled and throwing observer preserve request probes, callbacks and prompt order', () async {
    for (final getter in <DiagnosticRecorderGetter?>[null, () => throw StateError('observer')]) {
      final source = FakeSource()..next = fresh();
      final s = await service(source, diagnostics: getter);
      final log = <String>[];
      s.addListener(() => log.add(s.busy ? 'busy' : 'idle'));
      expect(await s.request(explain: () async { log.add('explain'); return true; }), isTrue);
      expect((source.permissionReads, source.prompts, source.serviceReads, source.currentCalls, source.streamStarts), (2, 1, 1, 1, 1));
      expect(log, ['busy', 'explain', 'busy', 'idle']);
      s.holdStream(true);
      s.holdStream(false);
      expect(source.streamStarts, 2);
      s.dispose();
    }
  });

  test('explanation refusal and denied permission are observed without extra prompts', () async {
    final r = componentRecording();
    final source = FakeSource();
    final s = await service(source, diagnostics: () => r);
    expect(await s.request(explain: () async => false), isFalse);
    expect(source.prompts, 0);
    expect(ends(r, DiagnosticSuboperation.locationRequest).last.outcome, DiagnosticOutcome.skipped);
    source.afterPrompt = LocationPermissionState.deniedForever;
    expect(await s.request(explain: () async => true), isFalse);
    expect(source.prompts, 1);
    expect(s.problem, LocationProblem.permissionBlocked);
    expect(ends(r, DiagnosticSuboperation.locationRequest).last.reason, DiagnosticReason.denied);
  });

  test('service denial and current exception stay distinct before false fallback', () async {
    final r = componentRecording();
    final source = FakeSource()..state = LocationPermissionState.granted..service = false;
    final s = await service(source, diagnostics: () => r);
    expect(await s.request(explain: () async => true), isFalse);
    expect(source.currentCalls, 0);
    expect(ends(r, DiagnosticSuboperation.locationRequest).last.reason, DiagnosticReason.unavailable);
    source.service = true;
    final fix = Completer<Fix>(); source.pendingFix = fix.future;
    final run = s.request(explain: () async => true);
    await pumpEventQueue();
    fix.completeError(StateError('PRIVATE GPS ERROR /secret/location'));
    expect(await run, isFalse);
    expect(ends(r, DiagnosticSuboperation.locationCurrentFix).last.outcome, DiagnosticOutcome.failed);
    expect(ends(r, DiagnosticSuboperation.locationRequest).last.outcome, DiagnosticOutcome.failed);
    expect(s.problem, LocationProblem.noFix);
  });

  test('pending request and later stream admission stay out of successor recording', () async {
    final a = componentRecording(), b = componentRecording(generation: 2);
    var current = a;
    final source = FakeSource()..next = fresh();
    final s = await service(source, diagnostics: () => current);
    final permission = Completer<LocationPermissionState>(); source.pendingPermission = permission.future;
    final run = s.request(explain: () async => true);
    await pumpEventQueue();
    a.stop(drainBudget: Duration.zero); current = b;
    permission.complete(LocationPermissionState.granted);
    expect(await run, isTrue);
    expect(source.streamStarts, 1);
    expect(b.snapshot().records.where((e) => e.kind == DiagnosticRecordKind.spanStart), isEmpty);
    source.controller.addError(StateError('PRIVATE GPS ERROR'));
    await pumpEventQueue();
    expect(ends(b, DiagnosticSuboperation.locationStreamHealth).single.outcome, DiagnosticOutcome.failed,
        reason: 'an unsolicited fault starts an independent observation at callback ingress');
  });

  test('prepare current fix timeout preserves a fresh stream fallback and ignores late completion', () async {
    final r = componentRecording();
    final source = FakeSource()..state = LocationPermissionState.granted;
    final s = await service(source, diagnostics: () => r);
    final fix = Completer<Fix>(); source.pendingFix = fix.future;
    final run = s.prepareForChat(isCancelled: () => false, timeout: const Duration(milliseconds: 30));
    await pumpEventQueue();
    final streamFix = fresh(); source.controller.add(streamFix);
    expect(await run, same(streamFix));
    final count = componentEnds(r).length;
    expect(ends(r, DiagnosticSuboperation.locationChatPrepare).single.outcome, DiagnosticOutcome.timedOut);
    fix.complete(fresh()); await pumpEventQueue();
    expect(componentEnds(r).length, count);
    expect(s.fix, same(streamFix));
  });

  test('prepare cancellation after permission await calls predicate only in original positions', () async {
    final r = componentRecording();
    final source = FakeSource();
    final s = await service(source, diagnostics: () => r);
    final permission = Completer<LocationPermissionState>(); source.pendingPermission = permission.future;
    var cancelled = false, calls = 0;
    final run = s.prepareForChat(isCancelled: () { calls++; return cancelled; });
    await pumpEventQueue(); cancelled = true;
    permission.complete(LocationPermissionState.granted);
    expect(await run, isNull);
    expect(calls, 2); expect(source.serviceReads, 0); expect(source.currentCalls, 0);
    expect(ends(r, DiagnosticSuboperation.locationChatPrepare).single.outcome, DiagnosticOutcome.cancelled);
  });

  test('recent cached fix and guidance hold do not acquire an extra stream or fix', () async {
    final r = componentRecording();
    final source = FakeSource()..state = LocationPermissionState.granted;
    final s = await service(source, diagnostics: () => r);
    s.publish(fresh()); s.holdStream(true);
    expect(await s.prepareForChat(isCancelled: () => false), same(s.fix));
    expect(source.currentCalls, 0); expect(source.streamStarts, 1);
    expect(ends(r, DiagnosticSuboperation.locationChatPrepare).single.flags[DiagnosticFlag.cached], isTrue);
    expect(ends(r, DiagnosticSuboperation.locationStreamStop).last.outcome, DiagnosticOutcome.completedUnknown);
  });

  test('pending resume freezes nested subscription to originating recorder', () async {
    final a = componentRecording(), b = componentRecording(generation: 2);
    var current = a;
    final source = FakeSource()..state = LocationPermissionState.granted..next = fresh();
    final s = await service(source, diagnostics: () => current);
    s.didChangeAppLifecycleState(AppLifecycleState.paused);
    final permission = Completer<LocationPermissionState>(); source.pendingPermission = permission.future;
    s.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await pumpEventQueue();
    a.stop(drainBudget: Duration.zero); current = b;
    permission.complete(LocationPermissionState.granted);
    await pumpEventQueue();
    expect(source.currentCalls, 1); expect(source.streamStarts, 2);
    expect(b.snapshot().records.where((e) => e.kind == DiagnosticRecordKind.spanStart), isEmpty);
  });

  test('older resume is stale without applying old permission or a new stream', () async {
    final r = componentRecording();
    final source = FakeSource();
    final s = await service(source, diagnostics: () => r);
    final first = Completer<LocationPermissionState>(); source.pendingPermission = first.future;
    s.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await pumpEventQueue();
    s.didChangeAppLifecycleState(AppLifecycleState.paused);
    source.pendingPermission = null;
    source.state = LocationPermissionState.deniedForever;
    s.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await pumpEventQueue();
    first.complete(LocationPermissionState.granted);
    await pumpEventQueue();
    expect(s.permission, LocationPermissionState.deniedForever); expect(source.streamStarts, 0);
    expect(ends(r, DiagnosticSuboperation.locationResume).map((e) => e.outcome),
        contains(DiagnosticOutcome.staleResult));
  });

  test('ordinary fixes and repeated identical errors do not flood records; health recovery is bounded', () async {
    final r = componentRecording();
    final source = FakeSource()..state = LocationPermissionState.granted;
    final s = await service(source, diagnostics: () => r);
    final before = r.snapshot().records.length;
    for (var i = 0; i < 1000; i++) { source.controller.add(fresh()); }
    await pumpEventQueue();
    expect(r.snapshot().records.length, before);
    for (var i = 0; i < 100; i++) { source.controller.addError(StateError('PRIVATE GPS ERROR')); }
    await pumpEventQueue();
    expect(ends(r, DiagnosticSuboperation.locationStreamHealth), hasLength(1));
    for (var i = 0; i < 1000; i++) { source.controller.add(fresh()); }
    await pumpEventQueue();
    expect(ends(r, DiagnosticSuboperation.locationStreamHealth).map((e) => e.outcome),
        [DiagnosticOutcome.failed, DiagnosticOutcome.succeeded]);
    final exported = componentExport(r);
    for (final secret in ['42.125678','-113.987654','PRIVATE GPS ERROR','/secret/location']) {
      expect(exported, isNot(contains(secret)));
    }
    expect(s.fix, isNotNull);
  });

  test('init permission failure is recorded before notAsked fallback without prompting', () async {
    final r = componentRecording();
    final source = _PermissionFailure();
    final s = await service(source, diagnostics: () => r);
    expect(s.permission, LocationPermissionState.notAsked); expect(source.prompts, 0);
    expect(ends(r, DiagnosticSuboperation.locationPermissionCheck).single.outcome, DiagnosticOutcome.failed);
  });

  test('stream cancellation error keeps its original unawaited propagation', () async {
    final r = componentRecording();
    final observed = Completer<Object>();
    final failure = StateError('original cancel failure');
    runZonedGuarded(() async {
      final cancel = Completer<void>();
      final source = _CancelSource(cancel)..state = LocationPermissionState.granted;
      final s = LocationService(source: source, settingsDirOverride: dir, diagnostics: () => r);
      await s.init(); s.holdStream(true); s.dispose();
      cancel.completeError(failure);
    }, (error, stack) { observed.complete(error); });
    expect(await observed.future, same(failure));
    expect(ends(r, DiagnosticSuboperation.locationStreamStop).first.outcome, DiagnosticOutcome.completedUnknown);
  });
}
