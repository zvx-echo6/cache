import 'dart:async';
import 'dart:io';

import 'package:cache/car/car_trip.dart';
import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/ui/guidance_panels.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/nav/voice_guidance/voice_hidden_places.dart';
import 'package:cache/nav/voice_guidance/voice_icons.dart';
import 'package:cache/nav/voice_guidance/voice_level.dart';
import 'package:cache/nav/voice_guidance/voice_note.dart';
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

Future<void> settle([int ms = 40]) => Future<void>.delayed(Duration(milliseconds: ms));

MapPlace place() => MapPlace(id: 'place:4', type: 'place', name: 'Cassia Regional Hospital', kind: 'Hospital', address: '1501 Hiland Ave', lat: 42.5, lon: -113.5, matched: 'name');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const fmt = Fmt(UnitSystem.imperial);
  late Directory dir;
  late LocationService location;
  late FakeBackend backend;
  late FakeSpeaker speaker;
  late FakeNavPosition gps;
  late NavState nav;
  late VoiceHiddenPlaces hidden;
  late String? build;
  var level = VoiceLevel.landmarks;
  final departure = DateTime.utc(2026, 12, 13, 15);
  late DateTime clock;
  final routeJson = fakeRouteJson();
  final total = (routeJson['distance_m'] as num).toDouble();
  final turn1 = ((routeJson['maneuvers'] as List)[1]['begin_index'] as int) / 40 * total;

  VoiceNote shell({String id = 'lm:1', String placeId = 'p1'}) => VoiceNote.tryParse({
        'id': id,
        'kind': 'turn_landmark',
        'maneuver_index': 1,
        'priority': 1,
        'from_m': turn1 - 1000,
        'to_m': turn1,
        'phrase': 'the Shell',
        'relation': 'after',
        'side': null,
        'daylight': true,
        'place': {'id': placeId, 'name': 'Shell', 'kind_id': 'fuel', 'brand': 'Shell', 'lat': 42.5, 'lon': -113.7},
      })!;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('vgs');
    location = LocationService(source: _NoSource(), settingsDirOverride: dir);
    await location.init();
    backend = FakeBackend();
    speaker = FakeSpeaker();
    gps = FakeNavPosition();
    hidden = VoiceHiddenPlaces(dirOverride: dir);
    build = 'places-2026-12';
    level = VoiceLevel.landmarks;
    clock = departure;
    nav = NavState(
      backend: backend,
      location: location,
      speaker: speaker,
      positionSource: gps,
      fmt: fmt,
      searchDebounce: const Duration(milliseconds: 5),
      meaningDebounce: const Duration(milliseconds: 25),
      voiceLevel: (mode) => level,
      clock: () => clock,
      hiddenPlaces: hidden,
      placesBuild: () => build,
    );
  });

  tearDown(() {
    nav.dispose();
    location.dispose();
    dir.deleteSync(recursive: true);
  });

  Future<void> startGuiding() async {
    location.publish(fixAt(42.5, -113.8));
    backend.onRoute = (to, mode, from) async => MapRoute.fromJson(routeJson);
    await nav.openDirections(place());
    await nav.start();
    await settle();
  }

  Future<void> at(double alongM) async {
    // Drive the fixture at 5 m/s regardless of how long the widget takes to render.
    clock = departure.add(Duration(milliseconds: (alongM / 5 * 1000).round()));
    backend.progressQueue.add(MapProgress.fromJson(fakeProgressJson(routeJson, alongM / total)));
    gps.controller.add(fixAt(42.5, -113.8 + 0.3 * alongM / total, heading: 90));
    await settle();
  }

  group('the voice layer in guidance', () {
    test('the core\'s notes are asked for with the contract\'s options, and a landmark is folded into the near and at-turn prompts', () async {
      backend.voiceNotesToReturn = [shell()];
      await startGuiding();
      expect(backend.voiceNoteOptions.single['travel'], 'drive');
      expect(backend.voiceNoteOptions.single['hidden_place_ids'], isEmpty);
      expect(backend.voiceNoteOptions.single['depart_epoch_s'], isA<int>());
      await at(turn1 - 700);
      await at(turn1 - 325);
      await at(turn1 - 250);
      await at(turn1 - 60);
      expect(speaker.said.where((s) => s.contains('Shell')).toList(), ['In 800 feet, turn left onto Road 1, after the Shell.', 'After the Shell, turn left onto Road 1, then, in 5.5 miles, turn right.']);
      expect(nav.landmark!.text, 'After the Shell');
      expect(nav.spokenLandmarks.map((n) => n.id), ['lm:1']);
    });

    test('no notes (the real backend before vg-core, or nothing on the route): the prompts are the plain ones and nothing is shown', () async {
      await startGuiding();
      await at(turn1 - 250);
      expect(speaker.said.last, 'In 800 feet, turn left onto Road 1.');
      expect(nav.landmark, isNull);
    });

    test('Directions only sends no landmark', () async {
      level = VoiceLevel.directionsOnly;
      backend.voiceNotesToReturn = [shell()];
      await startGuiding();
      await at(turn1 - 250);
      expect(speaker.said.last, 'In 800 feet, turn left onto Road 1.');
      expect(nav.landmark, isNull);
    });

    test('voice off: silence, and the banner shows no landmark', () async {
      backend.voiceNotesToReturn = [shell()];
      await startGuiding();
      speaker.said.clear();
      nav.toggleVoice();
      await at(turn1 - 250);
      expect(speaker.said, isEmpty);
      expect(nav.landmark, isNull);
      expect(nav.spokenLandmarks, isEmpty);
    });

    test('"Landmark was wrong" hides the place, sends it to the core with the next route, and the new places build forgets it', () async {
      backend.voiceNotesToReturn = [shell()];
      await startGuiding();
      await at(turn1 - 250);
      await nav.wrongLandmark(nav.spokenLandmarks.single);
      expect((await hidden.idsFor('places-2026-12')), {'p1'});
      await nav.end();
      await startGuiding();
      expect(backend.voiceNoteOptions.last['hidden_place_ids'], ['p1']);
      // Another phone's data: the places were updated.
      expect(await hidden.idsFor('places-2027-03'), isEmpty);
      expect(VoiceHiddenPlaces(dirOverride: dir).isHidden('p1'), isFalse);
    });
  });

  group('screens', () {
    testWidgets('the banner shows the landmark line from the near prompt, under the instruction and above Then', (tester) async {
      backend.voiceNotesToReturn = [shell()];
      await tester.runAsync(() async {
        await startGuiding();
        await at(turn1 - 700);
      });
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: Scaffold(body: ListenableBuilder(listenable: nav, builder: (_, _) => GuidanceBanner(nav: nav, fmt: fmt)))));
      expect(find.byKey(const ValueKey('banner-landmark')), findsNothing, reason: 'the far prompt shows nothing');
      await tester.runAsync(() => at(turn1 - 325));
      await tester.runAsync(() => at(turn1 - 250));
      await tester.pump();
      expect(tester.widget<Text>(find.byKey(const ValueKey('banner-landmark-text'))).data, 'After the Shell');
      expect(tester.getTopLeft(find.byKey(const ValueKey('banner-landmark'))).dy, greaterThan(tester.getTopLeft(find.byKey(const ValueKey('banner-distance'))).dy));
      expect(tester.getTopLeft(find.byKey(const ValueKey('banner-landmark'))).dy, lessThan(tester.getTopLeft(find.byKey(const ValueKey('banner-then'))).dy));
      expect(tester.takeException(), isNull);
    });

    testWidgets('the drive summary at arrival lists the landmarks said, and Landmark was wrong hides the place on this phone', (tester) async {
      backend.voiceNotesToReturn = [shell()];
      await tester.runAsync(() async {
        await startGuiding();
        await at(turn1 - 250);
        backend.progressQueue.add(MapProgress.fromJson(fakeProgressJson(routeJson, 1.0, arrived: true)));
        gps.controller.add(fixAt(42.5, -113.5));
        await settle();
      });
      expect(nav.arrived, isTrue);
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: Scaffold(body: ListenableBuilder(listenable: nav, builder: (_, _) => GuidanceBar(nav: nav, fmt: fmt)))));
      expect(find.text('1 landmark said on this drive'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('landmark-review-open')));
      await tester.pumpAndSettle();
      expect(find.text('After the Shell'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('landmark-wrong-lm:1')));
      await tester.pump();
      await tester.runAsync(() => settle());
      await tester.pump();
      expect(find.byKey(const ValueKey('landmark-hidden-lm:1')), findsOneWidget);
      expect(await tester.runAsync(() => hidden.idsFor('places-2026-12')), {'p1'});
      expect(tester.takeException(), isNull);
    });

    testWidgets('no landmark said: the arrival bar is as it was', (tester) async {
      await tester.runAsync(() async {
        await startGuiding();
        backend.progressQueue.add(MapProgress.fromJson(fakeProgressJson(routeJson, 1.0, arrived: true)));
        gps.controller.add(fixAt(42.5, -113.5));
        await settle();
      });
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: Scaffold(body: ListenableBuilder(listenable: nav, builder: (_, _) => GuidanceBar(nav: nav, fmt: fmt)))));
      expect(find.text('You have arrived'), findsOneWidget);
      expect(find.byKey(const ValueKey('landmark-review-open')), findsNothing);
    });

    test('the car step carries variants, longest first, with today\'s cue last; no variants without a landmark', () async {
      backend.voiceNotesToReturn = [shell()];
      await startGuiding();
      await at(turn1 - 250);
      final next = nav.progress!.next!;
      final withLm = carStep(next, fmt, landmark: nav.landmark);
      expect(withLm['cueVariants'], ['Turn left onto Road 1 after the Shell', 'Turn left onto Road 1.']);
      expect(withLm['cue'], 'Turn left onto Road 1.');
      expect(carStep(next, fmt).containsKey('cueVariants'), isFalse);
      expect((carTrip(nav)['step'] as Map)['cueVariants'], ['Turn left onto Road 1 after the Shell', 'Turn left onto Road 1.']);
    });

    test('the map icon of a landmark: the place chips\' icon where there is one, else a plain place glyph', () {
      expect(landmarkIcon('fuel'), isNot(landmarkIcon('church')));
      expect(landmarkIcon('church'), landmarkIcon(''));
      expect(landmarkIcon('fast_food_restaurant'), landmarkIcon('restaurant'));
      expect(landmarkIcon('grocery_store'), isNot(landmarkIcon('church')));
    });
  });
}
