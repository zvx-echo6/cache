// Maps' own settings open from a gear: the top round map button, above Layers. Without a way to open them (the browser, tests with no
// Settings) the gear is not drawn.

import 'dart:io';

import 'package:cache/location/location_service.dart';
import 'package:cache/maps/maps_state.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/screens/maps_screen.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

import 'location_service_test.dart' show FakeSource;
import 'nav_fakes.dart';
import 'navigation_camera_test.dart' show CameraController, NoSurface;
import 'support/test_layer_engine.dart';

Future<void> _onMaps(WidgetTester tester, {VoidCallback? onOpenSettings, required Future<void> Function() body}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  rootBundle.clear();
  final dir = Directory.systemTemp.createTempSync('maps-gear-');
  final platform = MapLibrePlatform.createInstance;
  MapLibrePlatform.createInstance = () => NoSurface();
  final location = LocationService(source: FakeSource(), settingsDirOverride: dir);
  final engine = TestLayerEngine();
  final maps = MapsState(engine: engine, settingsDirOverride: dir);
  final nav = NavState(backend: FakeBackend(), location: location, speaker: FakeSpeaker(), positionSource: FakeNavPosition(), fmt: const Fmt(UnitSystem.imperial));
  final camera = CameraController();
  try {
    await tester.runAsync(() async {
      await location.init();
      await engine.start();
    });
    maps.setOn('basemap', true);
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.dark),
      home: MapsScreen(
        location: location,
        maps: maps,
        nav: nav,
        themeId: CacheThemeId.dark,
        glyphsLoader: () async => 'file:///test/fonts/{fontstack}/{range}.pbf',
        onOpenSettings: onOpenSettings,
      ),
    ));
    for (var i = 0; i < 100 && find.byType(MapLibreMap).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    final map = tester.widget<MapLibreMap>(find.byType(MapLibreMap));
    map.onMapCreated!(camera);
    map.onStyleLoadedCallback!();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await body();
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    MapLibrePlatform.createInstance = platform;
    camera.dispose();
    nav.dispose();
    maps.dispose();
    location.dispose();
    await tester.runAsync(() => dir.delete(recursive: true));
  }
}

void main() {
  testWidgets('the gear is the top round map button, above Layers, and opens Maps settings', (tester) async {
    var opened = 0;
    await _onMaps(tester, onOpenSettings: () => opened++, body: () async {
      final gear = find.byKey(const ValueKey('maps-settings'));
      expect(gear, findsOneWidget);
      expect(find.byTooltip('Maps settings'), findsOneWidget);
      expect(tester.getTopLeft(gear).dy, lessThan(tester.getTopLeft(find.byTooltip('Layers')).dy), reason: 'the gear is above Layers');
      expect(tester.getTopLeft(gear).dx, tester.getTopLeft(find.byTooltip('Layers')).dx, reason: 'one column');
      await tester.tap(gear);
      expect(opened, 1);
    });
  });

  testWidgets('with no way to open settings there is no gear, and Layers is as before', (tester) async {
    await _onMaps(tester, body: () async {
      expect(find.byKey(const ValueKey('maps-settings')), findsNothing);
      expect(find.byTooltip('Layers'), findsOneWidget);
    });
  });
}
