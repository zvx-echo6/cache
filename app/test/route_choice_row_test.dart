import 'dart:io';
import 'dart:ui' as ui;

import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/maps/palette/map_palette.dart';
import 'package:cache/nav/elevation/elevation_profile.dart';
import 'package:cache/nav/elevation/route_elevation.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/ui/drive_screen.dart';
import 'package:cache/nav/ui/elevation_dock.dart';
import 'package:cache/nav/ui/guidance_panels.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/roads/road_event.dart';
import 'package:cache/roads/road_geo.dart';
import 'package:cache/theme.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';

import '../test_shots/shot_kit.dart';
import 'location_service_test.dart' show FakeSource;
import 'nav_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late LocationService location;
  late NavState nav;
  late FakeNavPosition gps;
  late FakeSpeaker speaker;
  late FakeBackend backend;
  late RouteElevation elevation;
  late DateTime now;
  const captureKey = ValueKey('route-choice-capture');
  final row = find.byKey(const ValueKey('route-choice-row'));

  setUpAll(loadShotFonts);
  setUp(() async {
    dir = Directory.systemTemp.createTempSync('choice-row-');
    location = LocationService(source: FakeSource(), settingsDirOverride: dir);
    await location.init();
    now = DateTime.utc(2026, 12, 16, 16);
    gps = FakeNavPosition();
    speaker = FakeSpeaker();
    backend = FakeBackend();
    elevation = RouteElevation(loader: (r) async => ElevationProfile.none(r.distanceM));
    nav = NavState(backend: backend, location: location, speaker: speaker, positionSource: gps,
      fmt: const Fmt(UnitSystem.metric), clock: () => now);
  });
  tearDown(() async {
    nav.dispose();
    await gps.controller.close();
    elevation.dispose();
    location.dispose();
    dir.deleteSync(recursive: true);
  });

  Future<void> offer(WidgetTester tester, {required bool closure}) async {
    final active = choiceRoute();
    final bypass = choiceRoute(id: 'probe', road: 'Bypass Road', detour: true, durationS: closure ? 1240 : 700);
    backend.onRoute = (_, _, _) async => backend.driveChoices.last ? bypass : active;
    backend.onProgress = (r, lat, lon) async => choiceProgress(r, GeoPoint(lat, lon), eta: now.add(Duration(seconds: r.durationS)));
    location.publish(Fix(lat: 0, lon: 0, time: now, accuracyM: 8, heading: 90));
    final end = active.points.last;
    await nav.openDirections(MapPlace.pin(end.lat, end.lon, name: 'Destination'));
    await nav.start(quietOpening: true);
    await tester.pump();
    if (closure) {
      final p = choicePoint(1200);
      nav.setRoadEvents([RoadEvent(id: 'closed', source: RoadEventSource.event511, sourceId: 'test',
        kind: RoadEventKind.closure, fullClosure: true, road: 'Main Road',
        line: [for (final east in [1160.0, 1240.0]) LL(p.lat, choicePoint(east).lon)],
        point: LL(p.lat, p.lon), fetchedAt: now)]);
    }
    expect(await nav.requestRouteChoice(), hasLength(1));
  }

  Future<void> pumpSurface(WidgetTester tester, {required CacheThemeId theme, bool large = false}) async {
    phone(tester, size: large ? const Size(740, 360) : const Size(390, 340), ratio: 2);
    final palette = mapPaletteFor(theme);
    final surface = large
        ? DriveScreen(nav: nav, elevation: elevation, palette: palette, themeId: theme, onMap: () {})
        : Align(alignment: Alignment.bottomCenter, child: RepaintBoundary(key: captureKey,
            child: Padding(padding: const EdgeInsets.all(12), child: GuidanceDock(nav: nav, elevation: elevation, palette: palette))));
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: shotTheme(theme),
      home: MediaQuery(
        data: MediaQueryData.fromView(tester.view).copyWith(textScaler: TextScaler.linear(large ? 2 : 1)),
        child: Scaffold(body: large ? RepaintBoundary(key: captureKey, child: surface) : surface),
      ),
    ));
    await tester.pump();
  }

  Future<void> capture(WidgetTester tester, String name) async {
    final folder = Platform.environment['ROUTE_CHOICE_SCREENSHOTS'];
    if (folder == null) return;
    final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(captureKey));
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 2);
      try {
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('$folder/$name.png').writeAsBytes(png!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  }

  testWidgets('day guidance shows the full closure tradeoff and a tap anywhere takes that route', (tester) async {
    final semantics = tester.ensureSemantics();
    await offer(tester, closure: true);
    await pumpSurface(tester, theme: CacheThemeId.light);
    const subtitle = 'Avoids the reported closure · 4 min longer';
    expect(find.text(subtitle), findsOneWidget);
    expect(find.bySemanticsLabel('Take Bypass Road, $subtitle'), findsOneWidget);
    expect(find.descendant(of: row, matching: find.byIcon(Icons.chevron_right)), findsNothing);
    semantics.dispose();
    expect(tester.getRect(row).width, tester.getRect(find.byType(GuidanceBar)).width);
    await capture(tester, 'Day - closure');
    final candidate = nav.routeChoice!.snapshot.routeId;
    await tester.tap(find.text(subtitle));
    await tester.pump();
    expect(nav.route?.routeId, candidate);
    expect(row, findsNothing);
    expect(gps.starts, 1);
  });

  testWidgets('night guidance expires a faster offer without a fix, a route change or speech', (tester) async {
    await offer(tester, closure: false);
    await pumpSurface(tester, theme: CacheThemeId.dark);
    expect(find.text('5 min faster'), findsOneWidget);
    await capture(tester, 'Night - faster');
    final active = nav.route;
    final spoken = speaker.said.toList();
    final timeLeft = nav.routeChoice!.expiresAt.difference(now);
    now = now.add(timeLeft);
    await tester.pump(timeLeft);
    expect(row, findsNothing);
    expect(nav.route, same(active));
    expect(speaker.said, spoken);
  });

  testWidgets('the connected phone layout keeps the row readable in landscape at 200 percent', (tester) async {
    await offer(tester, closure: true);
    await pumpSurface(tester, theme: CacheThemeId.dark, large: true);
    final title = find.text('Take Bypass Road'), sub = find.textContaining('Avoids the reported closure');
    expect(row, findsOneWidget);
    expect(tester.renderObject<RenderParagraph>(title).didExceedMaxLines, isFalse);
    expect(tester.renderObject<RenderParagraph>(sub).didExceedMaxLines, isFalse);
    expect(tester.getRect(row).bottom, lessThanOrEqualTo(tester.getRect(find.byType(GuidanceBar)).top));
    await capture(tester, 'Large text - connected phone landscape');
    await tester.tap(title);
    await tester.pump();
    expect(row, findsNothing);
  });
}
