import 'dart:async';
import 'dart:io';

import 'package:cache/car/car_bridge.dart';
import 'package:cache/car/car_drive.dart';
import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/maps/maps_state.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/internal_acceptance_route.dart';
import 'package:cache/nav/route_choices.dart';
import 'package:cache/nav/speaker.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/nav/voice_guidance/voice_level.dart';
import 'package:cache/roads/road_event.dart';
import 'package:cache/roads/road_geo.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';
import 'support/test_layer_engine.dart';

class _NoSource implements PositionSource {
  @override
  Future<LocationPermissionState> permission() async => LocationPermissionState.granted;
  @override
  Future<LocationPermissionState> requestPermission() async => LocationPermissionState.granted;
  @override
  Future<bool> serviceEnabled() async => true;
  @override
  Future<Fix> current() async => throw StateError('The test supplies the position stream');
  @override
  Stream<Fix> stream() => const Stream.empty();
  @override
  Future<void> openAppSettings() async {}
  @override
  Future<void> openLocationSettings() async {}
}

MapPlace _place(String id, double east, {double north = 0}) {
  final point = choicePoint(east, north);
  return MapPlace(
    id: id,
    type: 'place',
    name: id == 'destination' ? 'Destination' : id,
    kind: '',
    address: '',
    lat: point.lat,
    lon: point.lon,
    matched: 'name',
  );
}

Future<void> _flush() => Future<void>.delayed(Duration.zero);

class _TestSpeaker extends FakeSpeaker implements TrackedSpeaker {
  Future<bool> Function(String, bool Function()?)? track;

  @override
  Future<bool> speakTracked(String text, {bool Function()? isCurrent}) async {
    final override = track;
    if (override != null) return override(text, isCurrent);
    if (isCurrent?.call() == false) return false;
    await speak(text);
    return true;
  }
}

class _Trip {
  _Trip({
    required this.dir,
    required this.location,
    required bool automatic,
    required Duration rerouteTimeout,
    required this.simulated,
    String? carPromptStyle,
  }) {
    nav = NavState(
      backend: backend,
      location: location,
      speaker: carPromptStyle == null ? speaker : CarAwareSpeaker(speaker, car: () => _car),
      positionSource: gps,
      fmt: const Fmt(UnitSystem.metric),
      clock: () => now,
      onFollow: follows.add,
      simulatedDrive: () => simulated,
      automaticRouteChoices: automatic,
      voiceLevel: (_) => voiceDetail,
      rerouteTimeout: rerouteTimeout,
      routeChoiceData: () => dataBuild,
      routeChoiceDataChanges: dataChanges,
    );
    backend.onRoute = (to, mode, from) async =>
        backend.driveChoices.last ? (probe?.call() ?? reply) : (regular?.call() ?? active);
    backend.onProgress = (r, lat, lon) async =>
        progress?.call(r, GeoPoint(lat, lon)) ?? choiceProgress(r, GeoPoint(lat, lon));
  }

  final Directory dir;
  final LocationService location;
  final bool simulated;
  late final NavState nav;
  final backend = FakeBackend();
  final gps = FakeNavPosition();
  final speaker = _TestSpeaker();
  CarBridge? _car;
  MapsState? _carMaps;
  final carPrompts = <String>[];
  static const _carChannel = MethodChannel('test/route-choice-car');
  VoiceLevel voiceDetail = VoiceLevel.landmarks;
  final follows = <FollowMode>[];
  final dataChanges = ChangeNotifier();
  String? dataBuild = 'build 1';
  DateTime now = DateTime.utc(2026, 12, 15, 23);
  MapRoute active = choiceRoute(id: 'shared-id');
  MapRoute reply = choiceRoute(id: 'probe', road: 'Bypass Road', detour: true, durationS: 650);
  FutureOr<MapRoute> Function()? probe;
  FutureOr<MapRoute> Function()? regular;
  FutureOr<MapProgress> Function(MapRoute, GeoPoint)? progress;

  static Future<_Trip> open({
    bool automatic = false,
    bool simulated = false,
    Duration rerouteTimeout = const Duration(milliseconds: 30),
    String? carPromptStyle,
  }) async {
    final dir = Directory.systemTemp.createTempSync('choice');
    final location = LocationService(source: _NoSource(), settingsDirOverride: dir);
    await location.init();
    final trip = _Trip(
      dir: dir,
      location: location,
      automatic: automatic,
      simulated: simulated,
      rerouteTimeout: rerouteTimeout,
      carPromptStyle: carPromptStyle,
    );
    if (carPromptStyle != null) await trip._attachCar(carPromptStyle);
    return trip;
  }

  Future<void> _attachCar(String style) async {
    _carMaps = MapsState(engine: TestLayerEngine(), settingsDirOverride: dir);
    _car = CarBridge(nav: nav, maps: _carMaps!, drive: CarDriveSource(gps, route: () => nav.route), channel: _carChannel,
      glyphs: () async => 'file:///test-glyphs');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_carChannel, (call) async {
      if (call.method == 'hello') return {'connected': true, 'routeChoiceAlerts': true};
      if (call.method == 'prompt') {
        carPrompts.add((call.arguments as Map)['text'] as String);
        return style;
      }
      return null;
    });
    await _car!.start();
  }

  Future<void> start({
    List<MapPlace> stops = const [],
    double east = 0,
    bool previewAlternative = false,
  }) async {
    location.publish(fix(east));
    await nav.openDirections(_place('destination', 4000));
    nav.stops = stops;
    if (previewAlternative) nav.selectRoute(1);
    await nav.start();
    if (simulated) gps.controller.add(fix(east));
    await _flush();
  }

  Fix fix(double east, {double north = 0, double? heading = 90, double accuracy = 8}) {
    final p = choicePoint(east, north);
    return Fix(lat: p.lat, lon: p.lon, time: now, accuracyM: accuracy, heading: heading);
  }

  Future<void> send(
    double east, {
    double north = 0,
    double accuracy = 8,
    Duration step = const Duration(seconds: 1),
  }) async {
    now = now.add(step);
    gps.controller.add(fix(east, north: north, accuracy: accuracy));
    await _flush();
  }

  void changeData(String? build) {
    dataBuild = build;
    // The production source is a Listenable, just like this fake.
    // ignore: invalid_use_of_protected_member
    dataChanges.notifyListeners();
  }

  RoadEvent closure({double east = 1200, String id = 'closure'}) {
    final p = choicePoint(east);
    return RoadEvent(
      id: id,
      source: RoadEventSource.event511,
      sourceId: 'test',
      kind: RoadEventKind.closure,
      fullClosure: true,
      road: 'Main Road',
      line: [for (final e in [east - 40, east + 40]) LL(p.lat, choicePoint(e).lon)],
      point: LL(p.lat, p.lon),
      fetchedAt: now,
    );
  }

  Future<RouteChoiceOffer> offer() async => (await nav.requestRouteChoice()).single;

  Future<void> close() async {
    if (_car != null) {
      _car!.dispose();
      _carMaps!.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_carChannel, null);
    }
    nav.dispose();
    await gps.controller.close();
    dataChanges.dispose();
    location.dispose();
    dir.deleteSync(recursive: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<_Trip> trip({bool automatic = false, bool simulated = false, String? carPromptStyle}) async {
    final t = await _Trip.open(automatic: automatic, simulated: simulated, carPromptStyle: carPromptStyle);
    addTearDown(t.close);
    return t;
  }

  test('Start drops old preview options, and the new primary can be the choice', () async {
    final t = await trip();
    final previousPrimary = t.reply;
    final previousAlt = t.active;
    t.regular = () => MapRoute.fromJson({
      ...previousPrimary.raw,
      'alternatives': [previousAlt.raw],
    });
    await t.start(previewAlternative: true);
    expect(t.nav.routes.map((r) => r.routeId), ['shared-id']);
    expect(t.nav.routeIndex, 0);
    final offer = await t.offer();
    expect(offer.snapshot.geometry, previousPrimary.geometry);
    expect(offer.baseRouteId, previousAlt.routeId);
    expect(t.backend.driveChoices, [false, true]);
    expect(t.backend.baseRouteIds, [null, previousAlt.routeId]);
    expect(t.backend.alternativeCounts.last, 2);
  });

  test('internal acceptance closure follows the route at 2 km or half a shorter route', () async {
    final t = await trip();
    final startedAt = t.now;
    final full = internalAcceptanceClosure(t.active, startedAt: startedAt)!;
    expect(choiceDistance(t.active.points.first, GeoPoint(full.point.lat, full.point.lon)), closeTo(2000, 3));
    expect(choiceDistance(GeoPoint(full.line.first.lat, full.line.first.lon), GeoPoint(full.line.last.lat, full.line.last.lon)), closeTo(200, 3));
    expect(full.id, 'test-closure-${startedAt.millisecondsSinceEpoch ~/ 1000}');
    expect(full.road, 'Test closure');
    expect(full.fullClosure, isTrue);
    expect(full.endUnix! - full.startUnix!, 15 * 60);

    final short = choiceRoute(id: 'short', shape: [choicePoint(0), choicePoint(500), choicePoint(1000)]);
    final halfway = internalAcceptanceClosure(short, startedAt: startedAt)!;
    expect(choiceDistance(short.points.first, GeoPoint(halfway.point.lat, halfway.point.lon)), closeTo(500, 3));
    expect(choiceDistance(GeoPoint(halfway.line.first.lat, halfway.line.first.lon), GeoPoint(halfway.line.last.lat, halfway.line.last.lon)), closeTo(200, 3));
  });

  test('internal acceptance trigger offers through the normal check and preserves real events', () async {
    final t = await trip();
    final real = t.closure(east: 12000, id: 'real-event');
    t.nav.setRoadEvents([real]);
    t.location.publish(t.fix(0));
    await t.nav.openDirections(_place('destination', 4000));
    await InternalAcceptanceRouteTrigger(enabled: true, clock: () => t.now).start(t.nav);
    expect(t.nav.roadEventsForTesting.map((e) => e.id), ['real-event', startsWith('test-closure-')]);
    await t.send(0);
    await _flush();
    expect(t.nav.routeOffers, hasLength(1));
    expect(t.nav.routeChoice!.eventId, startsWith('test-closure-'));
    expect(t.nav.routeChoice!.reason, RouteChoiceReason.fullClosure);
    expect(t.backend.driveChoices.where((check) => check), hasLength(1));
    await t.nav.end();
    expect(t.nav.roadEventsForTesting.map((e) => e.id), ['real-event']);
  });

  test('internal acceptance closure is removed when its expiry timer fires', () async {
    final t = await trip();
    final startedAt = t.now;
    final event = internalAcceptanceClosure(t.active, startedAt: startedAt)!;
    t.nav.installInternalAcceptanceEvent(event, expiresAt: startedAt.add(const Duration(milliseconds: 10)));
    expect(t.nav.roadEventsForTesting, hasLength(1));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(t.nav.roadEventsForTesting, isEmpty);
  });

  test('manual checks coalesce and reuse the same token and deadline', () async {
    final t = await trip();
    await t.start();
    final gate = Completer<MapRoute>();
    t.probe = () => gate.future;
    final a = t.nav.requestRouteChoice();
    final b = t.nav.requestRouteChoice();
    expect(t.nav.routeChoiceState, RouteChoiceState.checking);
    expect(t.nav.routing || t.nav.rerouting, isFalse);
    gate.complete(t.reply);
    final first = (await a).single;
    expect((await b).single, same(first));
    t.now = t.now.add(const Duration(seconds: 1));
    expect(await t.offer(), same(first));
    expect(t.backend.driveChoices.where((x) => x), hasLength(1));
    expect(t.nav.routeChoiceState, RouteChoiceState.ready);
  });

  test('a claimed token validates the retained snapshot and commits on the same GPS stream', () async {
    final t = await trip();
    await t.nav.setAvoid(highways: true, tolls: true);
    await t.start();
    final offer = await t.offer();
    final validating = Completer<MapProgress>();
    t.progress = (r, at) => r.routeId == offer.snapshot.routeId ? validating.future : choiceProgress(r, at);
    final applied = t.nav.acceptRouteChoice(offer.token);
    expect(t.nav.routeChoiceState, RouteChoiceState.applying);
    expect(t.nav.route, same(t.active));
    expect(await t.nav.acceptRouteChoice(offer.token), RouteChoiceAcceptance.busy);
    final request = t.backend.progressRequests.last;
    expect(request.sendRoute && request.reset, isTrue);
    expect(request.route.raw, offer.snapshot.raw);
    expect(request.route.routeId, isNot(t.reply.routeId));
    expect(t.backend.destinations.last, t.nav.selected!.toEnd());
    expect(t.backend.avoids.last, (true, true));
    expect(t.backend.froms.last!['heading_deg'], 90);
    validating.complete(choiceProgress(request.route, choicePoint(0)));
    expect(await applied, RouteChoiceAcceptance.applied);
    expect(t.nav.route, same(request.route));
    expect(t.nav.routeStart!.lon, choicePoint(0).lon);
    expect(t.nav.progress!.routeId, request.route.routeId);
    expect(t.nav.routeChoiceState, RouteChoiceState.idle);
    expect(await t.nav.acceptRouteChoice(offer.token), RouteChoiceAcceptance.stale);
    expect(t.backend.driveChoices, [false, true]);
    expect(t.gps.starts, 1);
    expect(t.gps.stops, 0);
    expect(t.follows, [FollowMode.headingUp]);

    // Losing the adopted route from the native store triggers the usual
    // full-snapshot resend on the next fix, without another route request.
    var missing = true;
    t.progress = (r, at) {
      if (missing) {
        missing = false;
        throw const CacheSearchException('not_found', 'route was evicted');
      }
      return choiceProgress(r, at);
    };
    await t.send(12);
    expect(t.backend.progressRequests.last.sendRoute, isFalse);
    await t.send(22);
    expect(t.backend.progressRequests.last.sendRoute, isTrue);
    expect(t.backend.progressRequests.last.reset, isFalse);
    expect(t.nav.progress!.distanceAlongM, closeTo(22, 1));
    expect(t.gps.starts, 1);
  });

  test('a newer fix still on the shared approach is validated before adoption', () async {
    final t = await trip();
    await t.start();
    final offered = await t.offer();
    final first = Completer<MapProgress>();
    t.progress = (r, at) =>
        r.routeId == offered.snapshot.routeId && at.lon == 0 ? first.future : choiceProgress(r, at);
    final applying = t.nav.acceptRouteChoice(offered.token);
    final original = t.backend.progressRequests.last.route;
    await t.send(18);
    expect(t.nav.route, same(t.active));
    first.complete(choiceProgress(original, choicePoint(0)));
    expect(await applying, RouteChoiceAcceptance.applied);
    final validations = t.backend.progressRequests.where((r) => r.reset).toList();
    expect(validations.map((r) => r.lon), [0, choicePoint(18).lon]);
    expect(validations.every((r) => identical(r.route, original)), isTrue);
    expect(t.nav.progress!.distanceAlongM, closeTo(18, 1));
    expect(t.gps.starts, 1);
  });

  test('acceptance waits for the old route progress of a newer fix', () async {
    final t = await trip();
    await t.start();
    final offer = await t.offer();
    final firstValidation = Completer<MapProgress>();
    final oldProgress = Completer<MapProgress>();
    final latest = choicePoint(18);
    t.progress = (route, at) {
      if (route.routeId == t.active.routeId) return oldProgress.future;
      return at.lon == 0 ? firstValidation.future : choiceProgress(route, at);
    };
    final applying = t.nav.acceptRouteChoice(offer.token);
    final candidate = t.backend.progressRequests.last.route;
    await t.send(18);
    firstValidation.complete(choiceProgress(candidate, choicePoint(0)));
    await _flush();
    expect(t.nav.routeChoiceState, RouteChoiceState.applying);
    expect(t.nav.route, same(t.active));
    expect(t.backend.progressRequests.where((r) => r.reset), hasLength(1));

    oldProgress.complete(choiceProgress(t.active, latest));
    expect(await applying, RouteChoiceAcceptance.applied);
    expect(t.backend.progressRequests.where((r) => r.reset).map((r) => r.lon), [0, latest.lon]);
    expect(t.nav.progress!.distanceAlongM, closeTo(18, 1));
  });

  test('a timestamp-only road feed refresh preserves the offer and its acceptance', () async {
    final t = await trip();
    await t.start();
    t.nav.setRoadEvents([t.closure()]);
    final offer = await t.offer();
    expect(offer.eventId, 'closure');
    await t.send(10);
    t.nav.setRoadEvents([t.closure()]);
    expect(t.nav.routeOffers.single, same(offer));

    final validating = Completer<MapProgress>();
    t.progress = (route, at) =>
        route.routeId == t.active.routeId ? choiceProgress(route, at) : validating.future;
    final applying = t.nav.acceptRouteChoice(offer.token);
    t.now = t.now.add(const Duration(seconds: 1));
    t.nav.setRoadEvents([t.closure()]);
    expect(t.nav.routeChoiceState, RouteChoiceState.applying);
    validating.complete(choiceProgress(offer.snapshot, choicePoint(10)));
    expect(await applying, RouteChoiceAcceptance.applied);
  });

  for (final (name, east, north) in [('past the fork', 650.0, 0.0), ('off the common line', 35.0, 100.0)]) {
    test('a queued fix $name preempts validation before old progress returns', () async {
      final t = await trip();
      await t.start();
      final offered = await t.offer();
      final validating = Completer<MapProgress>();
      final oldProgress = Completer<MapProgress>();
      t.progress = (r, _) => r.routeId == offered.snapshot.routeId ? validating.future : oldProgress.future;
      final applying = t.nav.acceptRouteChoice(offered.token);
      final candidate = t.backend.progressRequests.last.route;
      await t.send(east, north: north);
      expect(t.nav.routeChoiceState, RouteChoiceState.idle);
      validating.complete(choiceProgress(candidate, choicePoint(0)));
      expect(await applying, RouteChoiceAcceptance.stale);
      oldProgress.complete(choiceProgress(t.active, choicePoint(east, north), onRoute: north == 0));
      await _flush();
      expect(t.nav.route, same(t.active));
      expect(t.gps.starts, 1);
    });
  }

  test('arrival, new destination and same ID restart do not accept an old result', () async {
    final t = await trip();
    await t.start();
    final offered = await t.offer();
    final validating = Completer<MapProgress>();
    t.progress = (r, at) =>
        r.routeId == offered.snapshot.routeId ? validating.future : choiceProgress(r, at, arrived: true);
    final applying = t.nav.acceptRouteChoice(offered.token);
    final candidate = t.backend.progressRequests.last.route;
    await t.send(4000);
    expect(t.nav.arrived, isTrue);
    expect(t.nav.routeChoiceState, RouteChoiceState.idle);
    await t.nav.end();
    t.progress = null;
    await t.start();
    expect(t.nav.route!.routeId, 'shared-id');
    validating.complete(choiceProgress(candidate, choicePoint(0)));
    expect(await applying, RouteChoiceAcceptance.stale);
    expect(t.nav.route, same(t.active));
    expect(t.nav.arrived, isFalse);
    expect(t.gps.starts, 2);
  });

  test('End invalidates a probe synchronously, even when a new drive uses the same route ID', () async {
    final t = await trip();
    await t.start();
    final gate = Completer<MapRoute>();
    t.probe = () => gate.future;
    final checking = t.nav.requestRouteChoice();
    final end = t.nav.end();
    expect(t.nav.routeChoiceState, RouteChoiceState.idle);
    expect(await checking, isEmpty);
    await end;
    expect(t.backend.routerReleases, 0);
    await t.start();
    expect(await t.nav.requestRouteChoice(), isEmpty, reason: 'the old native worker is still occupied');
    gate.complete(t.reply);
    await _flush();
    expect(t.backend.routerReleases, 0);
    final offer = await t.offer();
    expect(t.nav.route!.routeId, 'shared-id');
    expect(offer.snapshot.routeId, isNot(t.reply.routeId));
  });

  for (final last in ['probe', 'reroute']) {
    test('End waits for the $last when it is the last route request to settle', () async {
      final t = await trip();
      await t.start();
      final pending = {'probe': Completer<MapRoute>(), 'reroute': Completer<MapRoute>()};
      t.probe = () => pending['probe']!.future;
      t.regular = () => pending['reroute']!.future;
      final checking = t.nav.requestRouteChoice();
      expect(t.nav.routeChoiceState, RouteChoiceState.checking);
      t.progress = (r, at) => choiceProgress(r, at, offRoute: true);
      await t.send(20);
      expect(t.nav.rerouting, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(t.nav.rerouting, isFalse);

      await t.nav.end();
      expect(await checking, isEmpty);
      expect(t.backend.routerReleases, 0);
      final first = last == 'probe' ? 'reroute' : 'probe';
      pending[first]!.complete(choiceRoute(id: 'late-$first'));
      await _flush();
      expect(t.backend.routerReleases, 0);
      pending[last]!.complete(choiceRoute(id: 'late-$last'));
      await _flush();
      expect(t.backend.routerReleases, 1);
      expect(t.nav.route, isNull);
      expect(t.nav.routeChoice, isNull);
    });
  }

  test('late active progress cannot clear the full-send flag after End and same-ID restart', () async {
    final t = await trip();
    await t.start();
    final gate = Completer<MapProgress>();
    t.progress = (_, _) => gate.future;
    await t.send(12);
    await t.nav.end();
    t.progress = null;
    await t.start();
    gate.complete(choiceProgress(t.active, choicePoint(12), arrived: true));
    await _flush();
    expect(t.backend.progressRequests.last.sendRoute, isTrue);
    expect(t.nav.arrived, isFalse);
    expect(t.nav.progress!.distanceAlongM, closeTo(0, 1));
  });

  test('Add stop preempts acceptance; its failure restores the old plan and its stops', () async {
    final t = await trip();
    await t.start();
    final offered = await t.offer();
    final validation = Completer<MapProgress>();
    final stopRoute = Completer<MapRoute>();
    t.progress = (r, at) => r.routeId == offered.snapshot.routeId ? validation.future : choiceProgress(r, at);
    t.regular = () => stopRoute.future;
    final applying = t.nav.acceptRouteChoice(offered.token);
    final adding = t.nav.addStopWhileGuiding(_place('new stop', 1600));
    expect(t.nav.routeChoiceState, RouteChoiceState.idle);
    expect(t.nav.rerouting, isTrue);
    validation.complete(choiceProgress(offered.snapshot, choicePoint(0)));
    expect(await applying, RouteChoiceAcceptance.stale);
    stopRoute.complete(
      MapRoute.fromJson({
        'ok': false,
        'errors': [
          {'code': 'no_route'},
        ],
      }),
    );
    expect(await adding, isFalse);
    expect(t.nav.stops, isEmpty);
    expect(t.nav.route, same(t.active));
    expect(t.nav.rerouting, isFalse);
  });

  for (final succeeds in [true, false]) {
    test(
      'late Add stop ${succeeds ? 'success' : 'failure'} leaves a restarted drive and its edit alone',
      () async {
        final t = await trip();
        await t.start();
        final old = Completer<MapRoute>();
        t.regular = () => old.future;
        final addingOld = t.nav.addStopWhileGuiding(_place('old stop', 1600));
        await t.nav.end();
        t.regular = null;
        await t.start();
        final fresh = Completer<MapRoute>();
        t.regular = () => fresh.future;
        final addingNew = t.nav.addStopWhileGuiding(_place('new stop', 1700));
        if (succeeds) {
          old.complete(choiceRoute(id: 'old stop route'));
        } else {
          old.completeError(StateError('failed old edit'));
        }
        expect(await addingOld, isFalse);
        expect(t.nav.rerouting, isTrue);
        expect(t.nav.stops.single.name, 'new stop');
        expect(t.nav.route, same(t.active));
        fresh.complete(choiceRoute(id: 'new stop route'));
        expect(await addingNew, isTrue);
        expect(t.nav.route!.routeId, 'new stop route');
      },
    );
  }

  test('a via reached by GPS or core wins over the offered switch', () async {
    for (final gpsFirst in [false, true]) {
      final t = await trip();
      final stop = _place('stop', 2200);
      t.active = choiceRoute(id: 'shared-id', stops: {2: stop});
      t.reply = choiceRoute(id: 'probe', road: 'Bypass Road', detour: true, durationS: 650, stops: {4: stop});
      await t.start(stops: [stop]);
      final offered = await t.offer();
      final validation = Completer<MapProgress>();
      t.progress = (r, at) => r.routeId == offered.snapshot.routeId
          ? validation.future
          : choiceProgress(r, at, stopsReached: gpsFirst ? 0 : 1);
      final applying = t.nav.acceptRouteChoice(offered.token);
      await t.send(gpsFirst ? 2180 : 20);
      validation.complete(choiceProgress(offered.snapshot, choicePoint(0)));
      expect(await applying, RouteChoiceAcceptance.stale);
      if (gpsFirst) {
        await t.send(2180, step: const Duration(seconds: 16));
        expect(await t.nav.requestRouteChoice(), isEmpty, reason: 'the core still routes to the stop GPS marked passed');
        expect(t.backend.driveChoices.where((b) => b), hasLength(1));
      }
      expect(t.nav.route, same(t.active));
    }
  });

  test('the core can pass a stop pinned 150 m from its snap and adoption keeps it passed', () async {
    final t = await trip();
    final a = _place('A', 200, north: 150), b = _place('B', 2200), c = _place('C', 3100);
    t.active = choiceRoute(
      id: 'shared-id',
      shape: [
        choicePoint(0),
        choicePoint(200),
        choicePoint(900),
        choicePoint(2200),
        choicePoint(3100),
        choicePoint(4000),
      ],
      stops: {1: a, 3: b, 4: c},
    );
    t.reply = choiceRoute(
      id: 'probe',
      road: 'Bypass Road',
      detour: true,
      durationS: 650,
      shape: [
        choicePoint(220),
        choicePoint(900),
        choicePoint(900, 100),
        choicePoint(2200, 100),
        choicePoint(2200),
        choicePoint(3100),
        choicePoint(4000),
      ],
      stops: {4: b, 5: c},
    );
    t.progress = (r, at) =>
        choiceProgress(r, at, stopsReached: r.routeId == t.active.routeId && at.lon >= a.lon ? 1 : 0);
    await t.start(stops: [a, b, c]);
    await t.send(220, step: const Duration(seconds: 22));
    expect(t.nav.stopsAhead, [b, c]);
    final offered = await t.offer();
    expect(t.backend.vias.last.map((v) => v['id']), ['B', 'C']);
    expect(await t.nav.acceptRouteChoice(offered.token), RouteChoiceAcceptance.applied);
    expect(t.nav.stops, [a, b, c]);
    expect(t.nav.stopsAhead, [b, c]);
    expect(t.nav.numberedStopsAhead, [(1, b), (2, c)]);
    expect(t.nav.routeStopsInOrder, [(1, b), (2, c)]);
    expect(t.nav.routeStart!.lon, choicePoint(220).lon);
  });

  test('first lost match withdraws the offer and the normal reroute can time out independently', () async {
    final t = await trip();
    await t.start();
    final offered = await t.offer();
    final validation = Completer<MapProgress>();
    final reroute = Completer<MapRoute>();
    t.regular = () => reroute.future;
    var confirmed = false;
    t.progress = (r, at) => r.routeId == offered.snapshot.routeId
        ? validation.future
        : choiceProgress(r, at, onRoute: false, offRoute: confirmed);
    final applying = t.nav.acceptRouteChoice(offered.token);
    await t.send(14);
    expect(t.nav.routeChoiceState, RouteChoiceState.idle);
    expect(t.nav.rerouting, isFalse);
    confirmed = true;
    await t.send(20);
    expect(t.nav.rerouting, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(t.nav.rerouting, isFalse);
    reroute.complete(choiceRoute(id: 'late reroute'));
    validation.complete(choiceProgress(offered.snapshot, choicePoint(0)));
    expect(await applying, RouteChoiceAcceptance.stale);
    expect(t.nav.route, same(t.active));
    expect(t.gps.starts, 1);
    expect(t.backend.driveChoices, [false, true, false]);
  });

  test('native validation rejection never replaces the route or the displayed progress', () async {
    final t = await trip();
    await t.start();
    final offered = await t.offer();
    final oldProgress = t.nav.progress;
    t.progress = (r, at) => choiceProgress(r, at, stopsReached: 1);
    expect(await t.nav.acceptRouteChoice(offered.token), RouteChoiceAcceptance.stale);
    expect(t.nav.route, same(t.active));
    expect(t.nav.progress, same(oldProgress));
    expect(t.nav.routeChoiceState, RouteChoiceState.idle);
  });

  test('a slow probe times out without releasing its native worker early', () async {
    final t = await trip();
    await t.start();
    final gate = Completer<MapRoute>();
    t.probe = () => gate.future;
    final checking = t.nav.requestRouteChoice();
    expect(await checking, isEmpty);
    expect(t.nav.routeChoiceState, RouteChoiceState.idle);
    await t.send(9, step: const Duration(seconds: 15));
    expect(await t.nav.requestRouteChoice(), isEmpty);
    expect(t.backend.driveChoices.where((b) => b), hasLength(1));
    t.probe = null;
    gate.complete(t.reply);
    await _flush();
    expect(t.nav.routeChoice, isNull);
    expect(await t.offer(), isNotNull);
  });

  test('ignored offers expire without switching or starting another probe', () async {
    final t = await trip();
    await t.start();
    final offered = await t.offer();
    await t.send(20, step: const Duration(seconds: 30));
    expect(t.nav.routeChoice, isNull);
    expect(await t.nav.acceptRouteChoice(offered.token), RouteChoiceAcceptance.stale);
    expect(t.nav.route, same(t.active));
    expect(t.backend.driveChoices, [false, true]);
  });

  testWidgets('expiry notifies listeners even when no more GPS fixes arrive', (tester) async {
    final t = (await tester.runAsync(() async {
      final t = await _Trip.open();
      await t.start();
      return t;
    }))!;
    addTearDown(t.close);
    final states = <RouteChoiceState>[];
    t.nav.addListener(() => states.add(t.nav.routeChoiceState));
    final offered = await t.offer();
    t.now = offered.expiresAt;
    await tester.pump(const Duration(seconds: 30));
    expect(states, [RouteChoiceState.checking, RouteChoiceState.ready, RouteChoiceState.idle]);
    expect(t.nav.route, same(t.active));
  });

  test('a data or destination change invalidates a ready token before acceptance', () async {
    final t = await trip();
    await t.start();
    final first = await t.offer();
    t.changeData(null);
    expect(t.nav.routeChoiceState, RouteChoiceState.idle);
    expect(await t.nav.acceptRouteChoice(first.token), RouteChoiceAcceptance.stale);
    t.changeData('build 2');
    await t.send(20, step: const Duration(seconds: 15));
    final second = await t.offer();
    final direction = t.nav.openDirections(_place('other', 3500));
    expect(t.nav.routeChoiceState, RouteChoiceState.idle);
    expect(await t.nav.acceptRouteChoice(second.token), RouteChoiceAcceptance.stale);
    await direction;
    expect(t.nav.selected!.id, 'other');
    expect(t.nav.phase, NavPhase.previewing);
  });

  test('automatic incident checks are suppressed when disabled or in simulation', () async {
    for (final t in [await trip(), await trip(automatic: true, simulated: true)]) {
      await t.start();
      t.nav.setRouteChoiceEnvironment(visible: true);
      t.nav.setRoadEvents([t.closure()]);
      await _flush();
      expect(t.backend.driveChoices, [false]);
      expect(t.nav.routeChoiceState, RouteChoiceState.idle);
    }
  });

  test('an enabled automatic drive checks an incident as it becomes relevant, once', () async {
    final t = await trip(automatic: true);
    await t.start();
    t.nav.setRoadEvents([t.closure()]);
    await _flush();
    expect(t.backend.driveChoices, [false]);
    t.nav.setRouteChoiceEnvironment(visible: true);
    await _flush();
    expect(t.nav.routeChoice!.origin, RouteChoiceOrigin.automatic);
    expect(t.nav.routeChoice!.reason, RouteChoiceReason.fullClosure);
    await t.send(15, step: const Duration(minutes: 1));
    expect(t.nav.routeChoiceState, RouteChoiceState.idle);
    expect(t.backend.driveChoices, [false, true]);
    expect(t.nav.route, same(t.active));
  });

  for (final discardedBy in ['timeout', 'throw', 'busy', 'event revision', 'invisible surfaces', 'stop change', 'reroute']) {
    test('the same closure can be offered after $discardedBy discards the probe', () async {
      final t = await trip(automatic: true);
      await t.start();
      final gate = Completer<MapRoute>();
      t.probe = () => gate.future;
      t.nav.setCarRouteChoiceVisible(true);
      final closure = t.closure();
      t.nav.setRoadEvents([closure]);
      expect(t.nav.routeChoiceState, RouteChoiceState.checking);
      var retryAfter = const Duration(minutes: 1, seconds: 1);
      switch (discardedBy) {
        case 'timeout':
          await Future<void>.delayed(routeChoiceJobLimit + const Duration(milliseconds: 30));
          retryAfter = const Duration(minutes: 10, seconds: 1);
        case 'throw':
          gate.completeError(StateError('probe failed'));
          retryAfter = const Duration(minutes: 10, seconds: 1);
        case 'busy':
          gate.completeError(const CacheSearchException('busy', 'The previous probe is still running'));
        case 'event revision':
          t.nav.setRoadEvents([closure, t.closure(east: 1900, id: 'other')]);
        case 'invisible surfaces':
          t.nav.setCarRouteChoiceVisible(false);
        case 'stop change':
          t.regular = () => MapRoute.fromJson({'ok': false, 'errors': [{'code': 'no_route'}]});
          expect(await t.nav.addStopWhileGuiding(_place('new stop', 2200)), isFalse);
        case 'reroute':
          final replacement = choiceRoute(id: 'replacement');
          t.regular = () => replacement;
          t.progress = (r, at) => choiceProgress(r, at, offRoute: r == t.active);
          await t.send(10);
          expect(t.nav.route, same(replacement));
      }
      if (!gate.isCompleted) gate.complete(t.reply);
      await _flush();
      expect(t.nav.routeChoice, isNull);
      t.probe = null;
      t.nav.setCarRouteChoiceVisible(true);
      await t.send(25, step: retryAfter);
      await t.send(33);
      expect(t.nav.routeChoice?.eventId, 'closure');
      expect(t.backend.driveChoices.where((b) => b), hasLength(2));
    });
  }

  test('overview can join an automatic probe without making an unsolicited offer', () async {
    final t = await trip(automatic: true);
    await t.start();
    final gate = Completer<MapRoute>();
    t.probe = () => gate.future;
    t.nav.setRouteChoiceEnvironment(visible: true);
    t.nav.setRoadEvents([t.closure()]);
    final checking = t.nav.requestRouteChoice();
    gate.complete(t.reply);
    expect((await checking).single.origin, RouteChoiceOrigin.overview);
    expect(t.backend.driveChoices, [false, true]);
  });

  test('closing one overview leaves the other surface joined to the same probe', () async {
    final t = await trip();
    await t.start();
    final gate = Completer<MapRoute>();
    t.probe = () => gate.future;
    final car = t.nav.requestRouteChoice(surface: RouteChoiceSurface.car);
    final phone = t.nav.requestRouteChoice(surface: RouteChoiceSurface.phone);
    t.nav.closeRouteChoiceOverview(RouteChoiceSurface.car);
    gate.complete(t.reply);
    expect((await car).single.token, (await phone).single.token);
    expect(t.backend.driveChoices, [false, true]);
  });

  test('the best candidate is the only action, with other viable lines in the comparison', () async {
    final t = await trip();
    final south = choiceRoute(id: 'south', road: 'South Road', durationS: 720, detour: true,
      shape: [choicePoint(0), choicePoint(600), choicePoint(600, -120), choicePoint(2200, -120), choicePoint(2200), choicePoint(4000)]);
    t.reply = MapRoute.fromJson({...t.reply.raw, 'alternatives': [south.raw]});
    await t.start();
    expect((await t.offer()).road, 'Bypass Road');
    expect(t.nav.routeOffers, hasLength(1));
    expect(t.nav.routeComparisonCandidates, hasLength(2));
    expect(await t.nav.acceptRouteChoice(t.nav.routeChoice!.token), RouteChoiceAcceptance.applied);
    expect(t.nav.routeComparisonCandidates, isEmpty);
  });

  test('a due instruction wins on acceptance and the opening is never repeated', () async {
    final t = await trip();
    await t.start();
    final offer = await t.offer();
    t.speaker.said.clear();
    expect(await t.nav.acceptRouteChoice(offer.token), RouteChoiceAcceptance.applied);
    await _flush();
    expect(t.speaker.stops, 1);
    expect(t.speaker.said, [contains('follow Bypass Road')]);
  });

  test('acceptance confirms a quiet stretch with voice on and stays silent when muted', () async {
    for (final muted in [false, true]) {
      final t = await trip();
      t.active = choiceRoute(shape: [choicePoint(0), choicePoint(1600), choicePoint(3200), choicePoint(4000)]);
      t.reply = choiceRoute(id: 'probe', road: 'Bypass Road', durationS: 650, detour: true,
        shape: [choicePoint(0), choicePoint(1600), choicePoint(1600, 100), choicePoint(3200, 100), choicePoint(3200), choicePoint(4000)]);
      await t.start();
      if (muted) t.nav.toggleVoice();
      final offer = await t.offer();
      t.speaker.said.clear();
      expect(await t.nav.acceptRouteChoice(offer.token), RouteChoiceAcceptance.applied);
      await _flush();
      expect(t.speaker.said, muted ? isEmpty : ['Now via Bypass Road.']);
    }
  });

  for (final delivery in ['played', 'interrupted', 'voice off', kPromptShort, kPromptNone]) {
    test('a shared turn carries its stage on adoption after $delivery', () async {
      final interrupted = delivery == 'interrupted';
      final muted = delivery == 'voice off';
      final carStyle = delivery == kPromptShort || delivery == kPromptNone ? delivery : null;
      final t = await trip(carPromptStyle: carStyle);
      final playback = Completer<bool>();
      if (interrupted) {
        t.speaker.track = (text, _) {
          t.speaker.said.add(text);
          return playback.future;
        };
      }
      final shared = [choicePoint(0), choicePoint(500), choicePoint(1600)];
      t.active = choiceRoute(shape: [...shared, choicePoint(3200), choicePoint(4000)]);
      final alternate = choiceRoute(id: 'probe', road: 'Bypass Road', durationS: 650, detour: true,
        shape: [...shared, choicePoint(1600, 100), choicePoint(3200, 100), choicePoint(3200), choicePoint(4000)]);
      final steps = List<Map<String, dynamic>>.from(alternate.raw['maneuvers'] as List);
      steps[1] = {...steps[1],
        'street_names': ['Main Road'], 'type': 'continue', 'instruction': 'Follow Main Road'};
      steps[2] = {...steps[2], 'type': 'left'};
      t.reply = MapRoute.fromJson({...alternate.raw, 'maneuvers': steps});
      if (muted) t.nav.toggleVoice();
      await t.start();
      final offer = await t.offer();
      final prompts = carStyle == null ? t.speaker.said : t.carPrompts;
      expect(prompts.where((line) => line.contains('follow Main Road')), hasLength(muted ? 0 : 1));
      if (muted) t.nav.toggleVoice();
      t.speaker.said.clear();
      t.carPrompts.clear();
      t.speaker.track = null;
      expect(await t.nav.acceptRouteChoice(offer.token), RouteChoiceAcceptance.applied);
      if (interrupted) playback.complete(false);
      await _flush();
      expect(prompts, interrupted ? [contains('follow Main Road')] : ['Now via Bypass Road.']);
      if (carStyle != null) expect(t.speaker.said, isEmpty);
    });
  }

  test('a car-hidden queued offer is dropped without retrying inside the cooldown', () async {
    final t = await trip(automatic: true);
    await t.start();
    await t.send(40, step: const Duration(seconds: 14));
    t.nav.setRoadEvents([t.closure()]);
    expect(t.nav.routeChoice, isNull);
    final audio = Completer<void>();
    var attempts = 0;
    t.speaker.track = (text, isCurrent) async {
      if (text.contains('Bypass Road') && ++attempts == 1) await audio.future;
      if (isCurrent?.call() == false) return false;
      await t.speaker.speak(text);
      return true;
    };
    t.nav.setCarRouteChoiceVisible(true);
    await _flush();
    final offer = t.nav.routeChoice;
    expect(offer, isNotNull);
    expect(attempts, 1);
    t.nav.setCarRouteChoiceVisible(false);
    audio.complete();
    await _flush();
    expect(t.speaker.said.where((line) => line.contains('Bypass Road')), isEmpty);
    t.nav.setCarRouteChoiceVisible(true);
    await _flush();
    expect(t.nav.routeChoice, same(offer));
    expect(attempts, 1);
    expect(t.speaker.said.where((line) => line.contains('Bypass Road')), isEmpty);
  });

  test('a newer turn supersedes a queued offer without retrying inside the cooldown', () async {
    final t = await trip(automatic: true);
    await t.start();
    await t.send(40, step: const Duration(seconds: 14));
    final audio = Completer<void>();
    bool? firstCouldPlay;
    var attempts = 0;
    t.speaker.track = (text, isCurrent) async {
      if (text.contains('Bypass Road') && ++attempts == 1) {
        await audio.future;
        firstCouldPlay = isCurrent?.call();
        if (firstCouldPlay == false) return false;
      }
      await t.speaker.speak(text);
      return true;
    };
    t.nav.setRouteChoiceEnvironment(visible: true);
    t.nav.setRoadEvents([t.closure()]);
    await _flush();
    expect(attempts, 1);
    final offer = t.nav.routeChoice;
    t.progress = (r, at) => choiceProgress(r, at, nextDistanceM: 280);
    await t.send(43);
    audio.complete();
    await _flush();
    expect(firstCouldPlay, isFalse);
    t.progress = null;
    await t.send(53, step: const Duration(seconds: 4));
    await t.send(62, step: const Duration(seconds: 4));
    expect(t.nav.routeChoice, same(offer));
    expect(attempts, 1);
    expect(t.speaker.said.where((line) => line.contains('Bypass Road')), isEmpty);
  });

  for (final style in [kPromptShort, kPromptNone]) {
    test('a car $style route offer is delivered once for its whole lifetime', () async {
      final t = await trip(automatic: true, carPromptStyle: style);
      await t.start();
      await t.send(40, step: const Duration(seconds: 14));
      t.carPrompts.clear();
      t.nav.setCarRouteChoiceVisible(true);
      t.nav.setRoadEvents([t.closure()]);
      await _flush();
      final offer = t.nav.routeChoice;
      expect(offer, isNotNull);
      for (final at in [44.0, 48.0, 52.0, 56.0, 60.0]) {
        await t.send(at);
        expect(t.nav.routeChoice, same(offer));
      }
      expect(t.carPrompts.where((line) => line.contains('Bypass Road')), hasLength(1));
      expect(t.speaker.said, isEmpty);
    });
  }

  test('a visible automatic offer speaks once at Landmarks and remains visual at Directions only or muted', () async {
    for (final (level, muted) in [(VoiceLevel.landmarks, false), (VoiceLevel.directionsOnly, false), (VoiceLevel.landmarks, true)]) {
      final t = await trip(automatic: true);
      t.voiceDetail = level;
      await t.start();
      if (muted) t.nav.toggleVoice();
      await t.send(40, step: const Duration(seconds: 14));
      t.speaker.said.clear();
      t.nav.setRouteChoiceEnvironment(visible: true);
      t.nav.setRoadEvents([t.closure()]);
      await _flush();
      expect(t.nav.routeChoice?.origin, RouteChoiceOrigin.automatic);
      await t.send(45);
      await t.send(50, step: const Duration(seconds: 20));
      expect(t.nav.routeChoice, isNull);
      final offersSaid = t.speaker.said.where((line) => line.contains('Bypass Road'));
      expect(offersSaid, !muted && level == VoiceLevel.landmarks ? [contains('avoids the reported closure')] : isEmpty);
    }
  });
}
