import 'dart:async';
import 'dart:io';

import 'package:cache/car/car_trip.dart';
import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/ui/guidance_panels.dart';
import 'package:cache/nav/units.dart';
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

Future<void> settle([int ms = 30]) => Future<void>.delayed(Duration(milliseconds: ms));

MapPlace place() => MapPlace(id: 'place:4', type: 'place', name: 'Cassia Regional Hospital', kind: 'Hospital', address: '1501 Hiland Ave', lat: 42.5, lon: -113.5, matched: 'name');

/// Phases 2 and 3 through the real guidance: a fake core hands over canned notes, and the position moves at 15 m/s on the fake clock.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const fmt = Fmt(UnitSystem.imperial);
  late Directory dir;
  late LocationService location;
  late FakeBackend backend;
  late FakeSpeaker speaker;
  late FakeNavPosition gps;
  late NavState nav;
  var level = VoiceLevel.callouts;
  var mode = 'drive';
  var clock = DateTime(2026, 12, 12, 12);
  var routeJson = fakeRouteJson();
  var total = (routeJson['distance_m'] as num).toDouble();

  VoiceNote n(Map<String, dynamic> j) => VoiceNote.tryParse(j)!;
  final notes = [
    n({'id': 'sc', 'kind': 'scenery', 'priority': 6, 'from_m': 1500, 'to_m': 3000, 'subtype': 'pass', 'at_m': 3000, 'name': 'Mores Creek Summit', 'elevation_m': 1864, 'place_id': 'pl:1'}),
    n({'id': 'sec', 'kind': 'section', 'priority': 3, 'from_m': 1000, 'to_m': 4000, 'subtype': 'hairpins', 'at_m': 4000, 'end_m': 6000, 'count': 4}),
    n({'id': 'cv', 'kind': 'curve', 'priority': 3, 'from_m': 5000, 'to_m': 5600, 'at_m': 5600, 'direction': 'left', 'min_radius_m': 40, 'length_m': 100, 'hairpin': false, 'rally': 2, 'tightens': true}),
  ];

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('vgr');
    location = LocationService(source: _NoSource(), settingsDirOverride: dir);
    await location.init();
    backend = FakeBackend();
    speaker = FakeSpeaker();
    gps = FakeNavPosition();
    level = VoiceLevel.callouts;
    mode = 'drive';
    clock = DateTime(2026, 12, 12, 12);
    routeJson = fakeRouteJson();
    total = (routeJson['distance_m'] as num).toDouble();
    nav = NavState(
      backend: backend,
      location: location,
      speaker: speaker,
      positionSource: gps,
      fmt: fmt,
      searchDebounce: const Duration(milliseconds: 5),
      meaningDebounce: const Duration(milliseconds: 25),
      voiceLevel: (m) => level,
      clock: () => clock,
    );
  });

  tearDown(() {
    nav.dispose();
    location.dispose();
    dir.deleteSync(recursive: true);
  });

  Future<void> startGuiding(List<VoiceNote> canned) async {
    backend.voiceNotesToReturn = canned;
    location.publish(fixAt(42.5, -113.8));
    backend.onRoute = (to, m, from) async => MapRoute.fromJson(routeJson);
    await nav.openDirections(place());
    await nav.start();
    await settle();
  }

  /// One position update [seconds] later at [alongM] (the speed the guidance sees is the difference over the fake clock).
  Future<void> at(double alongM, {int seconds = 3}) async {
    clock = clock.add(Duration(seconds: seconds));
    backend.progressQueue.add(MapProgress.fromJson(fakeProgressJson(routeJson, alongM / total)));
    gps.controller.add(fixAt(42.5, -113.8 + 0.3 * alongM / total, heading: 90));
    await settle();
  }

  Future<void> driveTo(double toM, {double fromM = 0}) async {
    for (var m = fromM; m <= toM; m += 45) {
      await at(m);
    }
  }

  test('Landmarks and callouts: the scenery line is spoken before the pass, the card shows about 10 s, then goes; the section is said and the chip shows inside it', () async {
    await startGuiding(notes);
    await driveTo(2700);
    expect(speaker.said, contains('Mores Creek Summit ahead, 6,120 feet.'));
    expect(speaker.said.where((s) => s.startsWith('Hairpins')), isEmpty, reason: 'not yet: said just before the first curve');
    expect(nav.sectionChip, isNull);
    await driveTo(3800, fromM: 2745);
    expect(speaker.said, contains('Hairpins for the next 1 mile.'));
    expect(nav.callout, isNull, reason: 'the card was for about 10 seconds after the scenery line');
    await driveTo(4500, fromM: 3845);
    expect(nav.sectionChip!.text, startsWith('Hairpins · '));
    expect(carTrip(nav)['section'], isA<Map>().having((m) => m['text'], 'text', startsWith('Hairpins · ')));
    expect(speaker.said.where((s) => s.contains('left') || s.contains('right')), isEmpty, reason: 'no curve calls at the default step');
    await driveTo(6200, fromM: 4545);
    expect(nav.sectionChip, isNull, reason: 'past the last curve');
  });

  test('the card is on the phone and the car right after a line is said, and it is the line that was said', () async {
    await startGuiding(notes);
    var said = 0;
    for (var m = 0.0; m <= 3000; m += 45) {
      await at(m);
      if (speaker.said.length > said && speaker.said.last.startsWith('Mores')) {
        expect(nav.callout!.text, speaker.said.last);
        expect(nav.callout!.kind, 'scenery');
        expect((carTrip(nav)['callout'] as Map)['text'], speaker.said.last);
        expect((carTrip(nav)['callout'] as Map)['subtype'], 'pass');
        return;
      }
      said = speaker.said.length;
    }
    fail('the scenery line was never said');
  });

  test('Co-pilot says the curve before it, in plain words', () async {
    level = VoiceLevel.copilot;
    await startGuiding(notes);
    await driveTo(5700);
    expect(speaker.said.where((s) => s.contains('left')).toList(), ['Very sharp left, tightens.']);
  });

  test('Rally says the number, not the section; the chip still shows', () async {
    level = VoiceLevel.rally;
    mode = 'offroad_4w';
    await startGuiding(notes);
    await driveTo(4500);
    expect(nav.sectionChip, isNotNull, reason: 'the chip shows at Rally, though the line is not said');
    await driveTo(5700, fromM: 4545);
    expect(speaker.said.where((s) => s.toLowerCase().contains('left')).toList(), ['Left 2 tightens.']);
    expect(speaker.said.where((s) => s.startsWith('Hairpins')), isEmpty, reason: 'the section line is not said at Rally');
  });

  test('voice off says nothing and shows nothing', () async {
    level = VoiceLevel.rally;
    await startGuiding(notes);
    nav.toggleVoice();
    await driveTo(5700);
    expect(speaker.said, isEmpty);
    expect(nav.callout, isNull);
    expect(nav.sectionChip, isNull);
  });

  test('walking ignores the curve and the section and the speed notes at every step', () async {
    mode = 'walk';
    routeJson = fakeRouteJson(mode: 'walk');
    level = VoiceLevel.rally;
    await startGuiding(notes);
    await driveTo(5700);
    expect(speaker.said.where((s) => s.contains('left') || s.startsWith('Hairpins')), isEmpty);
    expect(nav.sectionChip, isNull);
  });

  testWidgets('the banner shows the section chip and the card, one under the other, and nothing when no note was said', (tester) async {
    await tester.runAsync(() async {
      await startGuiding(notes);
      for (var m = 0.0; m <= 3000 && !speaker.said.any((l) => l.startsWith('Mores')); m += 45) {
        await at(m);
      }
    });
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: Scaffold(body: ListenableBuilder(listenable: nav, builder: (_, _) => GuidanceBanner(nav: nav, fmt: fmt)))));
    expect(find.byKey(const ValueKey('banner-callout-card')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('banner-callout-text'))).data, 'Mores Creek Summit ahead, 6,120 feet');
    expect(find.byKey(const ValueKey('banner-section-chip')), findsNothing);
    await tester.runAsync(() => driveTo(4500, fromM: 2745));
    await tester.pump();
    expect(find.byKey(const ValueKey('banner-callout-card')), findsNothing, reason: 'the card is over after about ten seconds');
    expect(tester.widget<Text>(find.byKey(const ValueKey('banner-section-chip-text'))).data, startsWith('Hairpins · '));
    expect(tester.getTopLeft(find.byKey(const ValueKey('banner-section-chip'))).dy, greaterThan(tester.getTopLeft(find.byKey(const ValueKey('banner-distance'))).dy));
    expect(tester.takeException(), isNull);
  });
}
