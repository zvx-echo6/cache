import 'dart:math' as math;

import 'package:cache/location/position_source.dart';
import 'package:cache/nav/route_choices.dart';
import 'package:cache/nav/internal_acceptance_route.dart';
import 'package:cache/roads/road_event.dart';
import 'package:cache/roads/road_geo.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';

void main() {
  late DateTime now;
  late RouteChoices choices;
  late MapRoute active;

  setUp(() {
    now = DateTime.utc(2026, 12, 15, 23);
    choices = RouteChoices(clock: () => now);
    active = choiceRoute();
  });

  RouteChoicePosition position({
    double east = 0,
    double north = 0,
    int? plan,
    int? eta,
    double? speed = 10,
    double? heading = 90,
    double accuracy = 8,
    Duration age = Duration.zero,
    double? along,
  }) {
    final point = choicePoint(east, north);
    final p = choiceProgress(active, point, remainingS: plan, alongM: along);
    return RouteChoicePosition(
      Fix(lat: point.lat, lon: point.lon, accuracyM: accuracy, time: now.subtract(age), heading: heading),
      p,
      eta ?? p.remainingS,
      speed,
    );
  }

  MapRoute bypass({int time = 700, int? approachS, String road = 'Bypass Road'}) =>
      choiceRoute(id: 'probe', durationS: time, approachS: approachS, road: road, detour: true);

  List<RouteChoiceOffer> evaluate(
    MapRoute reply, {
    RouteChoicePosition? latest,
    RouteChoicePosition? originPosition,
    RouteChoiceTrigger? trigger = (incidents: const {}, periodic: true),
  }) => choices.evaluate(
    active: active,
    reply: reply,
    originPosition: originPosition ?? position(),
    latest: latest ?? position(),
    origin: trigger == null ? RouteChoiceOrigin.overview : RouteChoiceOrigin.automatic,
    requestKey: 'drive:1',
    trigger: trigger,
  );

  RoadEvent event(
    String id,
    double east, {
    double north = 0,
    RoadEventKind kind = RoadEventKind.closure,
    bool full = false,
    Heading? heading = Heading.east,
    bool stale = false,
    Duration fetchedAgo = Duration.zero,
    int? startUnix,
    int? endUnix,
    List<GeoPoint>? geometry,
  }) {
    final point = choicePoint(east, north);
    final line = geometry ?? (kind == RoadEventKind.closure || full
        ? [choicePoint(east - 40, north), choicePoint(east + 40, north)] : const []);
    return RoadEvent(
      id: id,
      source: RoadEventSource.event511,
      sourceId: 'test',
      kind: kind,
      road: 'Main Road',
      line: [for (final p in line) LL(p.lat, p.lon)],
      point: LL(point.lat, point.lon),
      heading: heading,
      fullClosure: full,
      fetchedAt: now.subtract(fetchedAgo),
      stale: stale,
      startUnix: startUnix,
      endUnix: endUnix,
    );
  }

  test('a fix up to two seconds ahead of the phone clock can yield an offer', () {
    final accepted = position(age: const Duration(seconds: -2));
    expect(evaluate(bypass(), originPosition: accepted, latest: accepted), hasLength(1));
    final tooFarAhead = position(age: const Duration(milliseconds: -2001));
    expect(evaluate(bypass(), originPosition: tooFarAhead, latest: tooFarAhead), isEmpty);
  });

  test('internal acceptance closure follows a quarter-circle route and matches through choice hazards', () {
    const arcStartM = 1882.2;
    const radiusM = 150.0;
    const arcEndM = arcStartM + radiusM;
    final activeShape = <GeoPoint>[
      choicePoint(0),
      choicePoint(600),
      choicePoint(arcStartM),
      for (var i = 1; i <= 8; i++)
        choicePoint(
          arcStartM + radiusM * math.cos(-math.pi / 2 + math.pi / 2 * i / 8),
          radiusM + radiusM * math.sin(-math.pi / 2 + math.pi / 2 * i / 8),
        ),
      choicePoint(arcEndM, 2000),
    ];
    active = choiceRoute(shape: activeShape);
    final candidate = choiceRoute(
      id: 'curved-bypass',
      road: 'Bypass Road',
      durationS: 1200,
      detour: true,
      shape: [
        choicePoint(0),
        choicePoint(600),
        choicePoint(600, 500),
        choicePoint(arcEndM, 500),
        choicePoint(arcEndM, 2000),
      ],
    );
    final closure = internalAcceptanceClosure(active, startedAt: now)!;
    final centerAlong = choiceProgress(active, GeoPoint(closure.point.lat, closure.point.lon)).distanceAlongM;
    expect(centerAlong, closeTo(2000, 25));
    expect(closure.line.length, greaterThan(2));

    choices.replaceEvents([closure]);
    final origin = position();
    final offers = choices.evaluate(
      active: active,
      reply: candidate,
      originPosition: origin,
      latest: origin,
      origin: RouteChoiceOrigin.overview,
      requestKey: 'curved-test-closure',
    );
    expect(offers, hasLength(1));
    expect(offers.single.eventId, closure.id);
    expect(offers.single.reason, RouteChoiceReason.fullClosure);
  });

  test('a feed refresh changes the revision for hazards that change, go stale or expire', () {
    final end = now.add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/ 1000;
    List<RoadEvent> events({double east = 1200, bool stale = false}) => [
      event('closure', east, endUnix: end, stale: stale),
    ];
    expect(choices.replaceEvents(events()), isTrue);
    final revision = choices.eventRevision;
    now = now.add(const Duration(minutes: 1));
    expect(choices.replaceEvents(events()), isFalse);
    expect(choices.eventRevision, revision);
    expect(choices.replaceEvents(events(east: 1300)), isTrue);
    expect(choices.replaceEvents(events(east: 1300, stale: true)), isTrue);
    expect(choices.replaceEvents(events(east: 1300, stale: true)), isFalse);
    expect(choices.replaceEvents(events(east: 1300)), isTrue);
    now = now.add(const Duration(minutes: 5));
    expect(choices.replaceEvents(events(east: 1300)), isTrue);
    expect(choices.replaceEvents(events(east: 1300)), isFalse);
  });

  test('an unchanged hazard ages out using the latest fetch time', () {
    final fetched = now;
    final initial = event('closure', 1200, full: true);
    expect(choices.replaceEvents([initial]), isTrue);
    final first = evaluate(bypass(), trigger: null).single;
    expect(first.eventId, 'closure');
    now = fetched.add(const Duration(hours: 5));
    final refreshed = event('closure', 1200, full: true);
    expect(choices.replaceEvents([refreshed]), isFalse);
    now = fetched.add(const Duration(hours: 7));
    expect(evaluate(bypass(), trigger: null).single.eventId, 'closure');
    now = fetched.add(const Duration(hours: 12));
    expect(choices.replaceEvents([refreshed]), isTrue);
    expect(evaluate(bypass(), trigger: null).single.eventId, isNull);
  });

  test('the smaller saving must satisfy both 180 seconds and 10 percent', () {
    expect(evaluate(bypass(time: 820)).single.deltaS, -180);
    expect(evaluate(bypass(time: 821)), isEmpty);
    expect(evaluate(bypass(time: 820), latest: position(eta: 999)), isEmpty);
    final conservative = evaluate(bypass(time: 700), latest: position(eta: 905)).single;
    expect(conservative.deltaS, -300);
    expect(conservative.displayDeltaS, -205);
    expect(evaluate(bypass(time: 1800), latest: position(plan: 2000)), hasLength(1));
    expect(evaluate(bypass(time: 1801), latest: position(plan: 2000)), isEmpty);
  });

  test('partial maneuver time is subtracted at the latest fix on both routes', () {
    final latest = position(east: 150, plan: 900);
    final candidate = bypass(time: 800, approachS: 120);
    expect(evaluate(candidate, latest: latest), isEmpty);
    final manual = evaluate(candidate, latest: latest, trigger: null).single;
    expect(manual.remainingS, closeTo(770, 1));
    expect(manual.deltaS, closeTo(-130, 1));
    expect(manual.displayDeltaMinutes, -2);
    expect(manual.expiresAt.difference(now).inMilliseconds, closeTo(25000, 10));
    expect(evaluate(bypass(time: 1001), trigger: null), isEmpty);
  });

  test('evaluate the newly computed primary and return the configured number of roads', () {
    final north = bypass();
    final south = choiceRoute(
      id: 'south',
      road: 'South Road',
      durationS: 760,
      detour: true,
      shape: [
        choicePoint(0),
        choicePoint(600),
        choicePoint(600, -120),
        choicePoint(2200, -120),
        choicePoint(2200),
        choicePoint(4000),
      ],
    );
    final reply = MapRoute.fromJson({
      ...north.raw,
      'alternatives': [active.raw, south.raw, north.raw],
    });
    expect(evaluate(reply).single.road, 'Bypass Road');
    choices = RouteChoices(clock: () => now, policy: const RouteChoicePolicy(maxOffered: 2));
    final offers = evaluate(reply);
    expect(offers.map((o) => o.road), ['Bypass Road', 'South Road']);
    expect(offers.map((o) => o.token).toSet(), hasLength(2));
    expect(offers.first.snapshot.alternatives, isEmpty);
    offers.first.snapshot.maneuvers.clear();
    expect(offers.first.snapshot.maneuvers, isNotEmpty);
    expect(() => offers.first.snapshot.raw['geometry'] = '', throwsUnsupportedError);
  });

  test('identical line, long overlap, brief separation, reversal and loop', () {
    expect(evaluate(active, trigger: null), isEmpty);
    final parallel = choiceRoute(
      road: 'Close Road',
      detour: true,
      shape: [
        choicePoint(0),
        choicePoint(600),
        choicePoint(600, 39),
        choicePoint(2200, 39),
        choicePoint(2200),
        choicePoint(4000),
      ],
    );
    final short = choiceRoute(
      road: 'Connector',
      detour: true,
      shape: [
        choicePoint(0),
        choicePoint(600),
        choicePoint(680, 45),
        choicePoint(760),
        choicePoint(2200),
        choicePoint(4000),
      ],
    );
    final reverse = choiceRoute(
      road: 'Backtrack',
      detour: true,
      shape: [
        choicePoint(0),
        choicePoint(-600),
        choicePoint(-600, 200),
        choicePoint(2200, 200),
        choicePoint(2200),
        choicePoint(4000),
      ],
    );
    final loop = choiceRoute(
      road: 'Loop',
      detour: true,
      shape: [
        choicePoint(0),
        choicePoint(600),
        choicePoint(600, 100),
        choicePoint(0, 100),
        choicePoint(0),
        choicePoint(2200, -100),
        choicePoint(2200),
        choicePoint(4000),
      ],
    );
    for (final route in [parallel, short, reverse, loop]) {
      expect(evaluate(route, trigger: null), isEmpty, reason: route.maneuvers[1].instruction);
    }
    expect(evaluate(bypass(road: 'Main Road'), trigger: null), isEmpty);
  });

  test('offer lead requires 300 m and 35 s; acceptance requires 150 m and 20 s', () {
    final candidate = bypass(approachS: 90);
    final original = evaluate(candidate, trigger: null).single;
    final fork = original.forkM;
    expect(evaluate(candidate, trigger: null, latest: position(east: fork - 301, speed: 8)), hasLength(1));
    expect(evaluate(candidate, trigger: null, latest: position(east: fork - 299, speed: 8)), isEmpty);
    expect(evaluate(candidate, trigger: null, latest: position(speed: (fork - 0.5) / 35)), hasLength(1));
    expect(evaluate(candidate, trigger: null, latest: position(speed: (fork + 0.5) / 34.9)), isEmpty);
    expect(choices.current(original, position(east: fork - 151, speed: 7)), isTrue);
    expect(choices.current(original, position(east: fork - 149, speed: 7)), isFalse);
    expect(choices.current(original, position(speed: (fork + 0.5) / 19.9)), isFalse);
    final untimed = bypass(approachS: 0);
    expect(evaluate(untimed, trigger: null, latest: position(speed: null)), isEmpty);
  });

  test('fix age, accuracy, heading and expiry are checked even for manual offers', () {
    final candidate = bypass();
    final offer = evaluate(
      candidate,
      trigger: null,
      latest: position(accuracy: 30, age: const Duration(seconds: 5)),
    ).single;
    expect(evaluate(candidate, trigger: null, latest: position(accuracy: 30.01)), isEmpty);
    expect(
      evaluate(candidate, trigger: null, latest: position(age: const Duration(milliseconds: 5001))),
      isEmpty,
    );
    expect(choices.current(offer, position(heading: 270)), isFalse);
    expect(choices.current(offer, position(north: 31)), isFalse);
    now = offer.expiresAt.subtract(const Duration(milliseconds: 1));
    expect(choices.current(offer, position()), isTrue);
    now = offer.expiresAt;
    expect(choices.current(offer, position()), isFalse);
  });

  test('time offers suppress the same fork for the leg and others for ten minutes', () {
    final candidate = bypass();
    final offer = evaluate(candidate).single;
    expect(offer.expiresAt.difference(now), const Duration(seconds: 15));
    choices.offered([offer]);
    now = now.add(const Duration(minutes: 9, seconds: 59));
    expect(evaluate(candidate), isEmpty);
    expect(evaluate(candidate, trigger: null), hasLength(1));
    now = now.add(const Duration(seconds: 1));
    expect(evaluate(candidate), isEmpty, reason: 'same fork for this leg');
    choices.nextLeg();
    expect(evaluate(candidate), hasLength(1));
    choices.adopted();
    expect(evaluate(candidate), isEmpty);
  });

  test('ignore behind, future, stale, ended and opposite-direction incidents', () {
    choices.replaceEvents([
      event('behind', 150),
      event('future', 1200, startUnix: now.millisecondsSinceEpoch ~/ 1000 + 1),
      event('stale', 1200, stale: true),
      event('too old', 1200, fetchedAgo: const Duration(hours: 6, seconds: 1)),
      event('ended', 1200, endUnix: now.millisecondsSinceEpoch ~/ 1000 - 1),
      event('opposite', 1200, heading: Heading.west),
      event('work', 1200, kind: RoadEventKind.work),
    ]);
    final candidate = choiceRoute(
      id: 'probe',
      durationS: 700,
      detour: true,
      road: 'Bypass Road',
      shape: [
        choicePoint(200),
        choicePoint(600),
        choicePoint(600, 100),
        choicePoint(2200, 100),
        choicePoint(2200),
        choicePoint(4000),
      ],
    );
    var current = position(east: 200);
    expect(
      evaluate(candidate, originPosition: current, latest: current).single.reason,
      RouteChoiceReason.faster,
    );
    now = now.add(const Duration(seconds: 1));
    current = position(east: 200);
    final trigger = (incidents: {'future': 'event'}, periodic: false);
    expect(
      evaluate(candidate, trigger: trigger, originPosition: current, latest: current).single.eventId,
      'future',
    );
  });

  test('incidents on both routes, events before the fork and new comparable hazards prevent the bypass', () {
    final candidate = bypass();
    choices.replaceEvents([event('both', 2600)]);
    expect(evaluate(candidate, trigger: null), isEmpty);
    choices.replaceEvents([event('before', 350)]);
    expect(evaluate(candidate, trigger: null), isEmpty);
    choices.replaceEvents([event('old', 1200), event('new', 1200, north: 100)]);
    expect(evaluate(candidate, trigger: null), isEmpty);
    choices.replaceEvents([event('old', 1200), event('lower', 1200, north: 100, kind: RoadEventKind.crash)]);
    expect(evaluate(candidate, trigger: null).single.reason, RouteChoiceReason.closure);
  });

  test('closure and crash ranking and the detour time caps', () {
    final trigger = (incidents: {'closed': 'event', 'partial': 'event', 'crash': 'event'}, periodic: false);
    final closure = event('closed', 1200, full: true);
    final partial = event('partial', 1500);
    final crash = event('crash', 1800, kind: RoadEventKind.crash);
    choices.replaceEvents([crash, partial, closure]);
    expect(evaluate(bypass(time: 1500), trigger: trigger).single.reason, RouteChoiceReason.fullClosure);
    choices.replaceEvents([crash, partial]);
    expect(evaluate(bypass(time: 1500), trigger: trigger), isEmpty);
    expect(evaluate(bypass(time: 1000), trigger: trigger).single.reason, RouteChoiceReason.closure);
    choices.replaceEvents([crash]);
    expect(evaluate(bypass(time: 999), trigger: trigger).single.reason, RouteChoiceReason.crash);
    expect(evaluate(bypass(time: 1001), trigger: trigger), isEmpty);
    expect(evaluate(bypass(time: 1001), trigger: null), isEmpty);
    choices.replaceEvents([event('crash', 1800, kind: RoadEventKind.crash, full: true)]);
    expect(evaluate(bypass(time: 1500), trigger: trigger).single.reason, RouteChoiceReason.fullClosure);
    choices = RouteChoices(
      clock: () => now,
      policy: const RouteChoicePolicy(closureExtraLimit: Duration(minutes: 2)),
    );
    choices.replaceEvents([closure]);
    expect(evaluate(bypass(time: 1120), trigger: trigger), hasLength(1));
    expect(evaluate(bypass(time: 1121), trigger: trigger), isEmpty);
    final offered = evaluate(bypass(), trigger: trigger).single;
    choices.replaceEvents([]);
    expect(choices.current(offered, position()), isFalse);
  });

  test('only a closure that runs along the route justifies an unlimited detour', () {
    final long = bypass(time: 10000);
    final crossStreet = event('crossing', 1200, full: true, heading: null,
        geometry: [choicePoint(1200, -80), choicePoint(1200, 80)]);
    final overpass = event('underpass', 1200, full: true, heading: null,
        geometry: [choicePoint(1160, -40), choicePoint(1240, 40)]);
    final shallowCrossing = event('shallow crossing', 1200, full: true, heading: null,
        geometry: [choicePoint(1080, -50), choicePoint(1320, 50)]);
    final along = event('along', 1200, full: true, heading: Heading.east,
        geometry: [choicePoint(1250, 15), choicePoint(1150, 15)]);
    final short = event('short', 1200, full: true, heading: null,
        geometry: [choicePoint(1180), choicePoint(1220)]);
    final point = event('point', 1200, full: true, heading: null, geometry: const []);
    for (final unrelated in [crossStreet, overpass, shallowCrossing]) {
      choices.replaceEvents([unrelated]);
      final trigger = choices.beginAutomatic(active, position(), visible: true, simulated: false, powerLimited: false);
      expect(trigger, isNull, reason: unrelated.id);
      expect(evaluate(long, trigger: null), isEmpty, reason: unrelated.id);
    }
    for (final closure in [along, short, point]) {
      choices.replaceEvents([closure]);
      expect(evaluate(long, trigger: null).single.eventId, closure.id);
    }
  });

  test('a closure split by a via is matched against the whole route', () {
    active = choiceRoute(
      shape: [choicePoint(0), choicePoint(600), choicePoint(1200), choicePoint(2200), choicePoint(4000)],
      stops: {2: MapPlace(id: 'via', type: 'place', name: 'Stop', kind: '', address: '',
        lat: choicePoint(1200).lat, lon: choicePoint(1200).lon, matched: 'name')},
    );
    choices.replaceEvents([event('via closure', 1200, full: true,
      geometry: [choicePoint(1160), choicePoint(1240)])]);
    final trigger = choices.beginAutomatic(active, position(), visible: true, simulated: false, powerLimited: false);
    expect(trigger?.incidents.keys, ['via closure']);
  });

  test('manual admission, outstanding worker and the 15 second boundary', () {
    expect(choices.beginManual(), isTrue);
    now = now.add(const Duration(seconds: 20));
    expect(choices.beginManual(), isFalse, reason: 'a timed-out request may still occupy the worker');
    choices.workerBusy = false;
    expect(choices.beginManual(), isTrue);
    choices.workerBusy = false;
    now = now.add(const Duration(milliseconds: 14999));
    expect(choices.beginManual(), isFalse);
    now = now.add(const Duration(milliseconds: 1));
    expect(choices.beginManual(), isTrue);
  });

  test('automatic incident admission coalesces material updates and respects the minute and backoff', () {
    RouteChoiceTrigger? begin({bool visible = true, bool simulated = false, RouteChoicePosition? p}) =>
        choices.beginAutomatic(
          active,
          p ?? position(),
          visible: visible,
          simulated: simulated,
          powerLimited: false,
        );
    choices.replaceEvents([event('report', 1200)]);
    expect(begin(visible: false), isNull);
    expect(begin(simulated: true), isNull);
    expect(begin(p: position(heading: null)), isNull);
    expect(begin(p: position(speed: 0)), isNull);
    expect(begin(p: position(age: const Duration(seconds: 6))), isNull);
    final checked = begin()!.incidents;
    expect(checked.keys, ['report']);
    choices.finishCheck(origin: RouteChoiceOrigin.automatic, success: true, incidents: checked);
    choices.workerBusy = false;
    now = now.add(const Duration(seconds: 59));
    choices.replaceEvents([event('report', 1300)]);
    expect(begin(), isNull, reason: 'even a material change shares the automatic minute limit');
    now = now.add(const Duration(seconds: 1));
    choices.replaceEvents([event('report', 1200)]);
    expect(begin(), isNull, reason: 'a new fetch alone does not change the incident');
    choices.replaceEvents([event('report', 1300)]);
    expect(begin()!.incidents.keys, ['report']);
    choices.finishCheck(origin: RouteChoiceOrigin.automatic, success: false);
    choices.workerBusy = false;
    choices.replaceEvents([event('report', 1400)]);
    now = now.add(const Duration(minutes: 9, seconds: 59));
    expect(begin(), isNull);
    now = now.add(const Duration(seconds: 1));
    expect(begin(), isNotNull);
    choices.finishCheck(origin: RouteChoiceOrigin.automatic, success: false);
    choices.workerBusy = false;
    choices.replaceEvents([event('report', 1500)]);
    now = now.add(const Duration(minutes: 19, seconds: 59));
    expect(begin(), isNull);
    now = now.add(const Duration(seconds: 1));
    expect(begin(), isNotNull);
    choices.finishCheck(origin: RouteChoiceOrigin.automatic, success: false);
    choices.workerBusy = false;
    now = now.add(const Duration(minutes: 1));
    choices.coverageChanged();
    expect(begin(), isNotNull);
  });

  test('periodic admission needs both five minutes and 3 km, ETA and power headroom', () {
    active = choiceRoute(shape: [choicePoint(0), choicePoint(6000), choicePoint(20000)], durationS: 1800);
    RouteChoiceTrigger? begin(RouteChoicePosition p, {bool pressure = false}) =>
        choices.beginAutomatic(active, p, visible: true, simulated: false, powerLimited: pressure);
    var p = position();
    choices.observe(p);
    for (var seconds = 5; seconds <= 300; seconds += 5) {
      now = now.add(const Duration(seconds: 5));
      p = position(east: seconds * 9.9);
      choices.observe(p);
    }
    expect(begin(p), isNull);
    now = now.add(const Duration(seconds: 5));
    p = position(east: 3001);
    choices.observe(p);
    expect(begin(position(east: 3001, plan: 299)), isNull);
    expect(begin(p, pressure: true), isNull);
    expect(begin(p)!.periodic, isTrue);
  });

  test('an incident triggers as it comes within 10 km, even under power pressure', () {
    active = choiceRoute(shape: [choicePoint(0), choicePoint(5000), choicePoint(20000)], durationS: 1800);
    choices.replaceEvents([event('far', 11040)]);
    RouteChoiceTrigger? begin(double east) => choices.beginAutomatic(
      active,
      position(east: east),
      visible: true,
      simulated: false,
      powerLimited: true,
    );
    expect(begin(999), isNull);
    expect(begin(1001)!.incidents.keys, ['far']);
  });

  test('an imminent turn defers automatic checks', () {
    active = bypass(time: 1000);
    choices.replaceEvents([event('on the detour', 650, north: 100)]);
    expect(
      choices.beginAutomatic(
        active,
        position(east: 475),
        visible: true,
        simulated: false,
        powerLimited: false,
      ),
      isNull,
    );
    expect(
      choices
          .beginAutomatic(active, position(east: 325), visible: true, simulated: false, powerLimited: false)!
          .incidents.keys,
      ['on the detour'],
    );
  });

  test('automatic time choices recheck the displayed ETA at acceptance', () {
    final offered = evaluate(bypass(time: 820)).single;
    expect(choices.current(offered, position(eta: 999)), isFalse);
    expect(choices.current(offered, position(eta: 1000)), isTrue);
  });
}
