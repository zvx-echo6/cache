import 'dart:async';
import 'dart:io';

import 'package:cache/car/car_trip.dart';
import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/ui/guidance_panels.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/nav/voice_guidance/voice_callouts.dart';
import 'package:cache/nav/voice_guidance/voice_level.dart';
import 'package:cache/nav/voice_guidance/voice_note.dart';
import 'package:cache/nav/voice_guidance/voice_scheduler.dart';
import 'package:cache/roads/road_event.dart';
import 'package:cache/roads/road_geo.dart';
import 'package:cache/roads/road_route_match.dart';
import 'package:cache/theme.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';

class _NoSource implements PositionSource {
  @override
  Future<LocationPermissionState> permission() async => LocationPermissionState.granted;
  @override
  Future<LocationPermissionState> requestPermission() async => LocationPermissionState.granted;
  @override
  Future<bool> serviceEnabled() async => true;
  @override
  Future<Fix> current() async => fixAt(42.5, -113.8);
  @override
  Stream<Fix> stream() => const Stream.empty();
  @override
  Future<void> openAppSettings() async {}
  @override
  Future<void> openLocationSettings() async {}
}

Future<void> settle([int ms = 30]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const imperial = Fmt(UnitSystem.imperial);
  final now = DateTime(2026, 12, 12, 12);

  // A route due east along lat 43.6, one point every 0.001 degree of longitude (about 80 m).
  final route = [for (var i = 0; i <= 300; i++) GeoPoint(43.6, -116.0 + 0.001 * i)];
  const mPerDegLon = 80.5; // at 43.6 N: 111320 * cos(43.6 deg) m a degree is about 80.5 km
  double lonAt(double alongM) => -116.0 + alongM / (mPerDegLon * 1000);

  RoadEvent event({String id = 'e1', RoadEventKind kind = RoadEventKind.closure, double alongM = 12000, double northM = 0, Heading? heading, bool stale = false, DateTime? fetched, bool noFetched = false, int? end, double lengthM = 0}) {
    final lat = 43.6 + northM / 111320;
    final pt = LL(lat, lonAt(alongM));
    return RoadEvent(
      id: id,
      source: RoadEventSource.event511,
      sourceId: 'idaho511-events',
      kind: kind,
      road: 'US 20',
      line: lengthM == 0 ? const [] : [pt, LL(lat, lonAt(alongM + lengthM))],
      point: pt,
      heading: heading,
      credit: 'Road events: Idaho 511',
      stale: stale,
      age: '40 minutes old',
      fetchedAt: noFetched ? null : (fetched ?? now.subtract(const Duration(minutes: 40))),
      endUnix: end,
    );
  }

  test('a due hazard wins over a choice and its spoken event survives a route change', () {
    final voice = VoiceScheduler();
    const warning = VoiceExtra(id: 'hz:closure:near', rank: rankHazard, text: 'Road closure reported.',
      startM: 0, latestM: 100, hazardId: 'closure');
    final choice = VoiceExtra(id: 'offer', rank: 3, text: 'US 20 avoids the reported closure.',
      startM: 0, latestM: 100, expiresAt: now.add(const Duration(seconds: 10)));
    expect(voice.nextExtra([choice, warning], now: now, alongM: 0), warning.text);
    expect(voice.nextExtra([choice], now: now.add(const Duration(seconds: 1)), alongM: 0), isNull);
    voice.replaceRoute();
    expect(voice.hazardWasAnnounced('closure'), isTrue);
    voice.reset();
    expect(voice.hazardWasAnnounced('closure'), isFalse);
  });

  group('which stored events are on the route', () {
    List<RouteHazard> match(List<RoadEvent> e) => hazardsOnRoute(route, e, now);

    test('on the route (10 m beside it), found at its place along the route', () {
      final h = match([event(northM: 10)]).single;
      expect(h.atM, closeTo(12000, 120));
    });

    test('40 m off the route is not on it; 25 m is', () {
      expect(match([event(northM: 40)]), isEmpty);
      expect(match([event(northM: 25)]), hasLength(1));
    });

    test('direction of travel: a westbound event is not on an eastbound route; eastbound and none given are', () {
      expect(match([event(heading: Heading.west)]), isEmpty);
      expect(match([event(heading: Heading.east)]), hasLength(1));
      expect(match([event(heading: null)]), hasLength(1));
    });

    test('stale events are not used; a stored copy of 7 hours is not; 5 hours is; an unknown fetch time is not', () {
      expect(match([event(stale: true)]), isEmpty);
      expect(match([event(fetched: now.subtract(const Duration(hours: 7)))]), isEmpty);
      expect(match([event(fetched: now.subtract(const Duration(hours: 5)))]), hasLength(1));
      expect(match([event(noFetched: true)]), isEmpty);
    });

    test('an event that has ended is not used; a stretch gives where it starts and ends along the route', () {
      expect(match([event(end: now.millisecondsSinceEpoch ~/ 1000 - 60)]), isEmpty);
      final h = match([event(lengthM: 800)]).single;
      expect(h.endM - h.atM, closeTo(800, 60));
    });

    test('in the order they come along the route', () {
      final h = match([event(id: 'b', alongM: 15000), event(id: 'a', alongM: 9000)]);
      expect(h.map((e) => e.event.id), ['a', 'b']);
    });
  });

  group('what is said, and when', () {
    List<VoiceNote> notes(RoadEvent e) => hazardNotesFrom(hazardsOnRoute(route, [e], now), now: now);
    VoiceScheduler sched(VoiceLevel l, List<VoiceNote> n) => VoiceScheduler(level: l)..setHazardNotes(n);
    List<(double, String)> drive(VoiceScheduler v, {double from = 8000, double to = 12100, double speed = 20}) {
      final out = <(double, String)>[];
      var t = 0;
      for (var m = from; m <= to; m += speed) {
        final c = v.calloutsFor(fmt: imperial, alongM: m, speedMps: speed);
        final line = v.nextExtra(c, now: DateTime(2026, 12, 12, 12).add(Duration(seconds: t++)), alongM: m);
        if (line != null) out.add((m, line));
      }
      return out;
    }

    test('a closure: "on your route" at about 2 km, then the distance at about 300 m', () {
      final t = drive(sched(VoiceLevel.landmarks, notes(event())));
      expect(t.map((e) => e.$2).toList(), ['Road closure reported ahead on your route.', 'Road closure reported ahead, in a quarter mile.']);
      expect(12000 - t[0].$1, inInclusiveRange(1200, 2400), reason: 'about 2 km out');
      expect(12000 - t[1].$1, inInclusiveRange(300, 480), reason: 'about 300 m out');
    });

    test('a crash says the distance both times; a work zone once, with its length', () {
      final c = drive(sched(VoiceLevel.landmarks, notes(event(kind: RoadEventKind.crash)))).map((e) => e.$2).toList();
      expect(c, hasLength(2));
      expect(c.every((s) => s.startsWith('Crash reported ahead, in ')), isTrue, reason: '$c');
      final w = drive(sched(VoiceLevel.landmarks, notes(event(kind: RoadEventKind.work, lengthM: 800))), from: 7000).map((e) => e.$2).toList();
      expect(w, hasLength(1));
      expect(w.single, matches(RegExp(r'^Road work reported ahead, in [0-9.]+ miles, for (half a mile|three quarters of a mile|[0-9.]+ miles?)\.$')));
    });

    test('closures and crashes are said at every step, Directions only included; a work zone from Landmarks up; voice off says nothing', () {
      for (final l in VoiceLevel.values) {
        expect(drive(sched(l, notes(event()))), hasLength(2), reason: '${l.title}: closure');
        expect(drive(sched(l, notes(event(kind: RoadEventKind.crash)))), hasLength(2), reason: '${l.title}: crash');
        expect(drive(sched(l, notes(event(kind: RoadEventKind.work))), from: 7000), l == VoiceLevel.directionsOnly ? isEmpty : hasLength(1), reason: '${l.title}: work');
      }
      expect(drive(sched(VoiceLevel.rally, notes(event()))..voiceOn = false), isEmpty);
    });

    test('a hazard outranks scenery waiting at the same time, and is not held by the pace budget', () {
      final pass = VoiceNote.tryParse({'id': 'sc', 'kind': 'scenery', 'from_m': 9000, 'to_m': 11500, 'subtype': 'pass', 'at_m': 11500, 'name': 'High Pass', 'place_id': 'p'})!;
      final v = sched(VoiceLevel.callouts, notes(event(alongM: 11500)))..setNotes([pass]);
      final t = drive(v, from: 9300, to: 11600).map((e) => e.$2).toList();
      expect(t.first, 'Road closure reported ahead on your route.');
      expect(t, contains('High Pass ahead.'));
    });

    test('once per drive, across a re-route: the same events keep their ids', () {
      final v = sched(VoiceLevel.landmarks, notes(event()));
      drive(v);
      v.setNotes(const []);
      v.setHazardNotes(notes(event()));
      expect(drive(v), isEmpty);
    });

    test('the pavement ending: said from Landmarks up; a bridge is silent', () {
      final pe = VoiceNote.tryParse({'id': 'r1', 'kind': 'road', 'from_m': 9000, 'to_m': 12000, 'at_m': 12000, 'end_m': 12600, 'subtype': 'pavement_ends'})!;
      final bridge = VoiceNote.tryParse({'id': 'r2', 'kind': 'road', 'from_m': 9000, 'to_m': 12000, 'at_m': 11000, 'subtype': 'bridge'})!;
      for (final l in [VoiceLevel.landmarks, VoiceLevel.callouts, VoiceLevel.copilot, VoiceLevel.rally]) {
        final v = VoiceScheduler(level: l)..setNotes([pe, bridge]);
        expect(drive(v).map((e) => e.$2).toList(), ['Pavement ends ahead.'], reason: l.title);
      }
      expect(drive(VoiceScheduler(level: VoiceLevel.directionsOnly)..setNotes([pe])), isEmpty);
    });

    test('curve limits come from limit_kph; the drops and 80 km/h are used only when it is null', () {
      VoiceNote c(Object? limit) => VoiceNote.tryParse({'id': 'v', 'kind': 'curve', 'from_m': 0, 'to_m': 1, 'at_m': 1, 'direction': 'left', 'min_radius_m': 80, 'length_m': 120, 'angle_deg': 86, 'hairpin': false, 'rally': 4, 'limit_kph': limit, 'limit_posted': false})!;
      expect(c(56).postedKph, 56);
      expect(c(null).postedKph, isNull);
      expect(c(56).limitPosted, isFalse);
      expect(copilotCalls(c(56), c(56).postedKph!), isFalse);
      expect(copilotCalls(c(100), 100), isTrue);
      expect(curveAngleDeg(c(56)), 86, reason: 'the core\'s angle_deg is used');
      expect(postedKphAt(const [], 10), 80);
    });
  });

  group('at a turn and on the screens', () {
    final routeJson = fakeRouteJson();
    final total = (routeJson['distance_m'] as num).toDouble();
    final turn1 = ((routeJson['maneuvers'] as List)[1]['begin_index'] as int) / 40 * total;
    MapProgress progressAt(double m) => MapProgress.fromJson(fakeProgressJson(routeJson, m / total));
    VoiceNote shell() => VoiceNote.tryParse({
          'id': 'lm:1', 'kind': 'turn_landmark', 'maneuver_index': 1, 'priority': 1, 'from_m': turn1 - 1000, 'to_m': turn1, 'phrase': 'the Shell', 'relation': 'after',
          'place': {'id': 'p1', 'name': 'Shell', 'kind_id': 'fuel'},
        })!;
    VoiceNote closureNear(double at) => VoiceNote(id: 'hz:e9:near', kind: VoiceNote.hazard, priority: 2, fromM: at - 700, toM: at - 300, atM: at, endM: at + 50, subtype: 'closure', name: 'Road 1');

    test('a hazard just past the turn takes the near prompt\'s one clause, and the landmark goes in the at-turn prompt', () {
      final v = VoiceScheduler(level: VoiceLevel.landmarks)
        ..maneuverAlong = {1: turn1}
        ..setNotes([shell()])
        ..setHazardNotes([closureNear(turn1 + 120)]);
      final p = progressAt(turn1 - 300);
      final near = v.promptLine(next: p.next!, stage: PromptStage.near, alongM: turn1 - 300, clause: 'turn left onto Road 1', distance: '800 feet', plain: 'In 800 feet, turn left onto Road 1.', now: now);
      expect(near, 'In 800 feet, turn left onto Road 1, road closure reported just past the turn.');
      final at = v.promptLine(next: progressAt(turn1 - 80).next!, stage: PromptStage.at, alongM: turn1 - 80, clause: 'turn left onto Road 1', distance: '', plain: 'Turn left onto Road 1.', now: now.add(const Duration(seconds: 20)));
      expect(at, 'After the Shell, turn left onto Road 1.');
      // The hazard was said in the clause: not said again as a line of its own.
      expect(v.calloutsFor(fmt: imperial, alongM: turn1 - 600, speedMps: 20), isEmpty);
    });

    test('a hazard far from the turn leaves the prompt to the landmark', () {
      final v = VoiceScheduler(level: VoiceLevel.landmarks)
        ..maneuverAlong = {1: turn1}
        ..setNotes([shell()])
        ..setHazardNotes([closureNear(turn1 + 2000)]);
      final near = v.promptLine(next: progressAt(turn1 - 300).next!, stage: PromptStage.near, alongM: turn1 - 300, clause: 'turn left onto Road 1', distance: '800 feet', plain: 'In 800 feet, turn left onto Road 1.', now: now);
      expect(near, 'In 800 feet, turn left onto Road 1, after the Shell.');
    });

    late Directory dir;
    late LocationService location;
    late FakeBackend backend;
    late FakeSpeaker speaker;
    late FakeNavPosition gps;
    late NavState nav;
    var clock = DateTime(2026, 12, 12, 12);

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('vgh');
      location = LocationService(source: _NoSource(), settingsDirOverride: dir);
      await location.init();
      backend = FakeBackend();
      speaker = FakeSpeaker();
      gps = FakeNavPosition();
      clock = DateTime(2026, 12, 12, 12);
      nav = NavState(
        backend: backend,
        location: location,
        speaker: speaker,
        positionSource: gps,
        fmt: imperial,
        searchDebounce: const Duration(milliseconds: 5),
        meaningDebounce: const Duration(milliseconds: 25),
        voiceLevel: (m) => VoiceLevel.directionsOnly,
        clock: () => clock,
      );
    });

    tearDown(() {
      nav.dispose();
      location.dispose();
      dir.deleteSync(recursive: true);
    });

    // The fake route runs east along lat 42.5 from lon -113.8 to -113.5 (24.6 km).
    RoadEvent onFakeRoute({double fraction = 0.3}) => RoadEvent(
          id: 'idaho511-events/42',
          source: RoadEventSource.event511,
          sourceId: 'idaho511-events',
          kind: RoadEventKind.closure,
          road: 'US 20',
          line: const [],
          point: LL(42.50015, -113.8 + 0.3 * fraction),
          credit: 'Road events: Idaho 511',
          age: '40 minutes old',
          fetchedAt: clock.subtract(const Duration(minutes: 40)),
        );

    Future<void> start() async {
      location.publish(fixAt(42.5, -113.8));
      backend.onRoute = (to, m, from) async => MapRoute.fromJson(routeJson);
      await nav.openDirections(MapPlace(id: 'place:4', type: 'place', name: 'Cassia Regional Hospital', kind: 'Hospital', address: '1501 Hiland Ave', lat: 42.5, lon: -113.5, matched: 'name'));
      await nav.start();
      await settle();
    }

    Future<void> at(double alongM) async {
      clock = clock.add(const Duration(seconds: 3));
      backend.progressQueue.add(MapProgress.fromJson(fakeProgressJson(routeJson, alongM / total)));
      gps.controller.add(fixAt(42.5, -113.8 + 0.3 * alongM / total, heading: 90));
      await settle();
    }

    test('through guidance at Directions only: the closure is said, its card and the car block carry the road-event words', () async {
      await start();
      nav.setRoadEvents([onFakeRoute()]);
      var carBlock = false;
      for (var m = 3000.0; m <= 7400 && !carBlock; m += 45) {
        await at(m);
        if (speaker.said.any((s) => s.startsWith('Road closure'))) {
          expect(nav.callout!.kind, 'hazard');
          expect(nav.callout!.title, 'Road closure · US 20');
          expect(nav.callout!.detail, 'Idaho 511, 40 minutes old');
          expect(carTrip(nav)['hazard'], {'subtype': 'closure', 'title': 'Road closure · US 20', 'text': speaker.said.last, 'source': 'Idaho 511, 40 minutes old'});
          expect(carTrip(nav).containsKey('callout'), isFalse);
          carBlock = true;
        }
      }
      expect(carBlock, isTrue);
      expect(speaker.said.where((s) => s.startsWith('Road closure')).first, 'Road closure reported ahead on your route.');
    });

    testWidgets('the banner shows the hazard card: kind and road, the line said, the source and its age', (tester) async {
      await tester.runAsync(() async {
        await start();
        nav.setRoadEvents([onFakeRoute()]);
        for (var m = 3000.0; m <= 7400 && !speaker.said.any((s) => s.startsWith('Road closure')); m += 45) {
          await at(m);
        }
      });
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: Scaffold(body: ListenableBuilder(listenable: nav, builder: (_, _) => GuidanceBanner(nav: nav, fmt: imperial)))));
      expect(tester.widget<Text>(find.byKey(const ValueKey('banner-hazard-title'))).data, 'Road closure · US 20');
      expect(tester.widget<Text>(find.byKey(const ValueKey('banner-callout-text'))).data, 'Road closure reported ahead on your route');
      expect(tester.widget<Text>(find.byKey(const ValueKey('banner-hazard-source'))).data, 'Idaho 511, 40 minutes old');
      expect(tester.takeException(), isNull);
    });

    test('an event not on the route, or off by the stale copy, is never said', () async {
      await start();
      nav.setRoadEvents([
        RoadEvent(id: 'far', source: RoadEventSource.event511, sourceId: 's', kind: RoadEventKind.closure, road: 'US 20', line: const [], point: LL(42.51, -113.7), fetchedAt: clock),
        RoadEvent(id: 'old', source: RoadEventSource.event511, sourceId: 's', kind: RoadEventKind.crash, road: 'US 20', line: const [], point: LL(42.50015, -113.7), fetchedAt: clock.subtract(const Duration(hours: 7))),
      ]);
      for (var m = 3000.0; m <= 7400; m += 45) {
        await at(m);
      }
      expect(speaker.said.where((s) => s.contains('reported ahead')), isEmpty);
    });
  });
}
