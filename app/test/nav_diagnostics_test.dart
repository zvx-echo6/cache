import 'dart:async';
import 'dart:io';

import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/units.dart';
import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../packages/cache_search/test/component_recording_fixture.dart';
import 'location_service_test.dart' show FakeSource;
import 'nav_fakes.dart';

class _SavedFailure extends FakeBackend {
  @override
  Future<List<SavedPlaceRecord>> savedPlaces() async =>
      throw const CacheSearchException('io', 'PRIVATE ERROR /secret/route');
}

class _HeldStop extends FakeNavPosition {
  final completion = Completer<void>();
  @override
  Future<void> stop() async { stops++; await completion.future; }
}

class _FailSpeaker extends FakeSpeaker {
  @override
  Future<void> stop() async => throw StateError('PRIVATE SPEAKER ERROR');
}

List<DiagnosticRecord> _ends(DiagnosticRecorder r, DiagnosticSuboperation sub) =>
    componentEnds(r).where((e) => e.suboperation == sub).toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late LocationService location;
  late FakeSource source;
  late FakeBackend backend;
  late FakeNavPosition gps;
  late FakeSpeaker speaker;
  late NavState nav;
  var now = DateTime(2026, 11, 30, 12);
  final json = fakeRouteJson(id: 'PRIVATE-ROUTE-ID', name: 'PRIVATE DESTINATION');
  const dest = MapPlace(id: 'PRIVATE-PLACE-ID', type: 'place', name: 'PRIVATE DESTINATION',
      kind: '', address: 'PRIVATE ADDRESS', lat: 42.125678, lon: -113.987654, matched: 'name');
  Fix fix() => Fix(lat: 42.125678, lon: -113.987654, accuracyM: 8, time: now);
  MapProgress progress({bool off = false}) => MapProgress.fromJson(fakeProgressJson(json, 0.1, offRoute: off));

  Future<void> setup({DiagnosticRecorderGetter? diagnostics, FakeBackend? core,
      FakeNavPosition? position, FakeSpeaker? voice, bool simulated = false,
      Duration timeout = const Duration(seconds: 25)}) async {
    source = FakeSource()..state = LocationPermissionState.granted..next = fix();
    location = LocationService(source: source, settingsDirOverride: dir, diagnostics: diagnostics);
    await location.init();
    backend = core ?? FakeBackend(); gps = position ?? FakeNavPosition(); speaker = voice ?? FakeSpeaker();
    backend.onRoute = (_, mode, from) async => MapRoute.fromJson(json);
    backend.onProgress = (r, lat, lon) async => progress();
    nav = NavState(backend: backend, location: location, speaker: speaker, positionSource: gps,
        fmt: const Fmt(UnitSystem.metric), clock: () => now, diagnostics: diagnostics,
        simulatedDrive: () => simulated, rerouteTimeout: timeout);
    location.publish(fix());
    addTearDown(() { nav.dispose(); location.dispose(); });
  }
  Future<void> start() async {
    await nav.openDirections(dest); await nav.start(); await pumpEventQueue();
  }
  setUp(() { dir = Directory.systemTemp.createTempSync('nav-diagnostics'); now = DateTime(2026, 11, 30, 12); });
  tearDown(() => dir.deleteSync(recursive: true));

  test('default-off preserves core, GPS, speaker and hold calls', () async {
    await setup(); await start(); await nav.end();
    expect(backend.calls, ['route:drive:PRIVATE DESTINATION:from', 'progress:send']);
    expect((gps.starts, gps.stops, speaker.stops, source.streamStarts), (1, 1, 1, 2));
    expect(nav.phase, NavPhase.browsing); expect(location.streamHeld, isFalse);
  });

  test('throwing getter preserves original successful behavior', () async {
    await setup(diagnostics: () => throw StateError('observer')); await start(); await nav.end();
    expect(backend.calls, ['route:drive:PRIVATE DESTINATION:from', 'progress:send']);
    expect((gps.starts, gps.stops, speaker.stops, source.streamStarts), (1, 1, 1, 2));
  });

  test('saved and core search errors are recorded before saved-only fallback', () async {
    final r = componentRecording();
    await setup(diagnostics: () => r, core: _SavedFailure());
    backend.onSearch = (query, {near, meaning}) async =>
        throw const CacheSearchException('no_space', 'PRIVATE ERROR /secret/route');
    nav.query = 'PRIVATE QUERY'; await nav.submitSearch();
    expect(nav.results, isEmpty); expect(nav.searchError, 'PRIVATE ERROR /secret/route');
    expect(_ends(r, DiagnosticSuboperation.navSavedPlaces).single.reason, DiagnosticReason.coreIo);
    expect(_ends(r, DiagnosticSuboperation.navSearch).single.reason, DiagnosticReason.coreNoSpace);
    final exported = componentExport(r);
    for (final secret in ['PRIVATE QUERY','PRIVATE ERROR','/secret/route','42.125678','PRIVATE DESTINATION']) {
      expect(exported, isNot(contains(secret)));
    }
  });

  test('actual empty search succeeds and superseded result is stale', () async {
    final r = componentRecording(); await setup(diagnostics: () => r);
    final first = Completer<MapSearchResponse>();
    backend.onSearch = (query, {near, meaning}) => query == 'first' ? first.future
        : Future.value(MapSearchResponse(query: query, kind: 'text', meaning: 'off', results: const []));
    nav.query = 'first'; final a = nav.submitSearch(); await pumpEventQueue();
    nav.query = 'second'; await nav.submitSearch();
    first.complete(MapSearchResponse(query: 'first', kind: 'text', meaning: 'off', results: const []));
    await a;
    expect(_ends(r, DiagnosticSuboperation.navSearch).map((e) => e.outcome),
        [DiagnosticOutcome.succeeded, DiagnosticOutcome.staleResult]);
  });

  test('route typed refusal and unknown route code remain distinct from valid preview', () async {
    final r = componentRecording(); await setup(diagnostics: () => r);
    backend.onRoute = (_, mode, from) async => MapRoute.fromJson({'ok': false,
      'errors': [{'code': 'no_route', 'message': 'PRIVATE ERROR'}]});
    await nav.openDirections(dest);
    expect(_ends(r, DiagnosticSuboperation.navRoutePreview).last.reason, DiagnosticReason.navNoRoute);
    backend.onRoute = (_, mode, from) async => MapRoute.fromJson({'ok': false,
      'errors': [{'code': 'PRIVATE-UNKNOWN-CODE', 'message': 'PRIVATE ERROR'}]});
    await nav.openDirections(dest);
    expect(_ends(r, DiagnosticSuboperation.navRoutePreview).last.reason, DiagnosticReason.unknown);
    backend.onRoute = (_, mode, from) async => MapRoute.fromJson(json);
    await nav.openDirections(dest);
    expect(_ends(r, DiagnosticSuboperation.navRoutePreview).last.outcome, DiagnosticOutcome.succeeded);
    expect(componentExport(r), isNot(contains('PRIVATE')));
  });

  test('pending preview cannot enter successor and cancelled directions stay stale', () async {
    final a = componentRecording(), b = componentRecording(generation: 2); var current = a;
    await setup(diagnostics: () => current);
    final route = Completer<MapRoute>(); backend.onRoute = (_, mode, from) => route.future;
    final run = nav.openDirections(dest); await pumpEventQueue();
    nav.cancelDirections(); a.stop(drainBudget: Duration.zero); current = b;
    route.complete(MapRoute.fromJson(json)); await run;
    expect(nav.routes, isEmpty);
    expect(b.snapshot().records.where((e) => e.kind == DiagnosticRecordKind.spanStart), isEmpty);
  });

  test('successful progress is silent and minute counters report attempts without invented success', () async {
    final r = componentRecording(); await setup(diagnostics: () => r); await start();
    final before = r.snapshot().records.length;
    for (var i = 0; i < 50; i++) { gps.controller.add(fix()); await pumpEventQueue(); }
    expect(r.snapshot().records.length, before);
    nav.logGuidanceMinute();
    final summary = _ends(r, DiagnosticSuboperation.navGuidanceSummary).single;
    expect(summary.measures[DiagnosticMeasure.locationFixCount], 50);
    expect(summary.measures[DiagnosticMeasure.navigationProgressCount], 51);
    expect(summary.measures[DiagnosticMeasure.navigationProgressErrorCount], 0);
    expect(summary.measures.containsKey(DiagnosticMeasure.completed), isFalse);
  });

  test('repeated progress and stream failures emit first error once per existing window', () async {
    final r = componentRecording(); await setup(diagnostics: () => r);
    backend.onProgress = (_, lat, lon) async => throw const CacheSearchException('busy', 'PRIVATE ERROR');
    await start();
    for (var i = 0; i < 30; i++) { gps.controller.add(fix()); await pumpEventQueue(); }
    for (var i = 0; i < 30; i++) { gps.controller.addError(StateError('PRIVATE GPS ERROR')); }
    await pumpEventQueue();
    expect(_ends(r, DiagnosticSuboperation.navProgressFailure), hasLength(1));
    expect(_ends(r, DiagnosticSuboperation.navPositionStreamFailure), hasLength(1));
    nav.logGuidanceMinute();
    final summary = _ends(r, DiagnosticSuboperation.navGuidanceSummary).single;
    expect(summary.measures[DiagnosticMeasure.navigationProgressErrorCount], 31);
    expect(summary.measures[DiagnosticMeasure.locationStreamErrorCount], 30);
    expect(_ends(r, DiagnosticSuboperation.navProgressFailure).single.reason, DiagnosticReason.coreBusy);
  });

  test('old guidance window, including a late progress failure, never adopts successor', () async {
    final a = componentRecording(), b = componentRecording(generation: 2); var current = a;
    await setup(diagnostics: () => current);
    final pending = Completer<MapProgress>(); backend.onProgress = (_, lat, lon) => pending.future;
    await start();
    a.stop(drainBudget: Duration.zero); current = b;
    pending.completeError(const CacheSearchException('io', 'PRIVATE ERROR'));
    await pumpEventQueue(); nav.logGuidanceMinute();
    expect(b.snapshot().records.where((e) => e.kind == DiagnosticRecordKind.spanStart), isEmpty);
  });

  test('minute boundary captures successor once; pending old progress cannot record into it', () async {
    final a = componentRecording(), b = componentRecording(generation: 2); var current = a;
    var getterCalls = 0;
    await setup(diagnostics: () { getterCalls++; return current; });
    final pending = Completer<MapProgress>(); backend.onProgress = (_, lat, lon) => pending.future;
    await start();
    a.stop(drainBudget: Duration.zero); current = b;
    final before = getterCalls;
    now = now.add(const Duration(minutes: 1)); nav.logGuidanceMinute();
    expect(getterCalls - before, 1);
    expect(b.snapshot().records.where((e) => e.kind == DiagnosticRecordKind.spanStart), isEmpty,
        reason: 'the old window must not be reported into the successor');
    final count = b.snapshot().records.length;
    pending.completeError(const CacheSearchException('io', 'PRIVATE OLD ERROR'));
    await pumpEventQueue();
    expect(b.snapshot().records.length, count, reason: 'pending old request kept its originating recorder');
    backend.onProgress = (_, lat, lon) async => throw const CacheSearchException('busy', 'PRIVATE NEW ERROR');
    gps.controller.add(fix()); await pumpEventQueue();
    expect(_ends(b, DiagnosticSuboperation.navProgressFailure).single.reason, DiagnosticReason.coreBusy);
    now = now.add(const Duration(minutes: 1)); nav.logGuidanceMinute();
    expect(_ends(b, DiagnosticSuboperation.navGuidanceSummary), hasLength(1));
    expect(_ends(b, DiagnosticSuboperation.navGuidanceSummary).single.measures[
        DiagnosticMeasure.navigationProgressErrorCount], 2,
        reason: 'original callback-time counters include late A failure; individual A event stays excluded');
  });

  test('same recorder old-window failure cannot consume next-window diagnostic gate', () async {
    final r = componentRecording(); await setup(diagnostics: () => r);
    final pending = Completer<MapProgress>(); backend.onProgress = (_, lat, lon) => pending.future;
    await start();
    now = now.add(const Duration(minutes: 1)); nav.logGuidanceMinute();
    pending.completeError(const CacheSearchException('io', 'PRIVATE OLD ERROR'));
    await pumpEventQueue();
    expect(_ends(r, DiagnosticSuboperation.navProgressFailure), isEmpty);
    backend.onProgress = (_, lat, lon) async => throw const CacheSearchException('busy', 'PRIVATE NEW ERROR');
    gps.controller.add(fix()); await pumpEventQueue();
    expect(_ends(r, DiagnosticSuboperation.navProgressFailure).single.reason, DiagnosticReason.coreBusy);
    now = now.add(const Duration(minutes: 1)); nav.logGuidanceMinute();
    expect(_ends(r, DiagnosticSuboperation.navGuidanceSummary).last.measures[
        DiagnosticMeasure.navigationProgressErrorCount], 2);
  });

  test('trip started disabled begins reporting only after next existing window boundary', () async {
    final b = componentRecording(generation: 2);
    DiagnosticRecorder? current;
    await setup(diagnostics: () => current); await start();
    current = b;
    final count = b.snapshot().records.length;
    now = now.add(const Duration(minutes: 1)); nav.logGuidanceMinute();
    expect(b.snapshot().records.length, count, reason: 'no retroactive disabled-window adoption');
    backend.onProgress = (_, lat, lon) async => throw const CacheSearchException('io', 'PRIVATE ERROR');
    gps.controller.add(fix()); await pumpEventQueue();
    expect(_ends(b, DiagnosticSuboperation.navProgressFailure).single.reason, DiagnosticReason.coreIo);
    now = now.add(const Duration(minutes: 1)); nav.logGuidanceMinute();
    expect(_ends(b, DiagnosticSuboperation.navGuidanceSummary).single.measures[
        DiagnosticMeasure.navigationProgressErrorCount], 1);
  });

  test('actual reroute timeout leaves original route and emits no false completion', () async {
    final r = componentRecording(); await setup(diagnostics: () => r, timeout: const Duration(milliseconds: 20));
    await start();
    final route = Completer<MapRoute>(); backend.onRoute = (_, mode, from) => route.future;
    backend.onProgress = (_, lat, lon) async => progress(off: true);
    final notice = nav.events.firstWhere((event) => event is NavNotice);
    gps.controller.add(fix());
    await notice;
    expect(_ends(r, DiagnosticSuboperation.navReroute).single.outcome, DiagnosticOutcome.timedOut);
    expect(nav.rerouting, isFalse); expect(nav.route!.routeId, 'PRIVATE-ROUTE-ID');
    route.complete(MapRoute.fromJson(fakeRouteJson(id: 'late'))); await pumpEventQueue();
    expect(nav.route!.routeId, 'PRIVATE-ROUTE-ID');
  });

  test('late nav stop forwards captured recorder to location hold and simulated request', () async {
    final a = componentRecording(), b = componentRecording(generation: 2); var current = a;
    final position = _HeldStop(); await setup(diagnostics: () => current, position: position, simulated: true);
    await start();
    final beforeReads = source.permissionReads;
    final ending = nav.end(); await pumpEventQueue();
    a.stop(drainBudget: Duration.zero); current = b;
    position.completion.complete(); await ending; await pumpEventQueue();
    expect(nav.guiding, isFalse); expect(location.streamHeld, isFalse);
    expect((source.permissionReads - beforeReads, source.currentCalls, source.streamStarts), (1, 1, 2));
    expect(b.snapshot().records.where((e) => e.kind == DiagnosticRecordKind.spanStart), isEmpty);
    expect(await location.request(explain: () async => false), isTrue);
    expect(_ends(b, DiagnosticSuboperation.locationRequest).single.outcome, DiagnosticOutcome.succeeded);
  });

  test('speaker stop failure keeps original exception and navigation state', () async {
    final r = componentRecording(); await setup(diagnostics: () => r, voice: _FailSpeaker()); await start();
    await expectLater(nav.end(), throwsA(isA<StateError>()));
    expect(nav.guiding, isTrue); expect(location.streamHeld, isFalse);
    expect(_ends(r, DiagnosticSuboperation.navGuidanceStop).last.outcome, DiagnosticOutcome.failed);
  });
}
