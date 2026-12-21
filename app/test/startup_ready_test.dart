import 'dart:async';
import 'dart:io';

import 'package:cache/brand.dart';
import 'package:cache/layout/adaptive.dart';
import 'package:cache/layout/layout_state.dart';
import 'package:cache/maps/layers/core_layer_engine.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/platform/startup_maintenance.dart';
import 'package:cache/screens/shell.dart';
import 'package:cache/sources/sources_state.dart';
import 'package:cache/theme.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';
import 'support/layers_native_fake.dart';
import 'support/settings_rig.dart';

class OpeningSources extends SourcesState {
  OpeningSources({super.coreExtras, super.nativeFactory});

  final opening = Completer<SearchCore?>();

  @override
  bool get coreOpening => !opening.isCompleted;

  @override
  Future<SearchCore?> whenCoreReady() => opening.future;

  void fail() {
    unavailable = 'Search could not open';
    opening.complete(null);
    notifyListeners();
  }
}

void main() {
  testWidgets('maintenance gives the first usable frame time to handle input', (tester) async {
    final maintenance = StartupMaintenance();
    bool? ready;
    unawaited(maintenance.ready.then((value) => ready = value));
    await tester.pump(const Duration(seconds: 10));
    expect(ready, isNull);
    maintenance.shellDrawn();
    await tester.pump(const Duration(milliseconds: 749));
    expect(ready, isNull);
    await tester.pump(const Duration(milliseconds: 1));
    expect(ready, isTrue);
    maintenance.dispose();
  });

  testWidgets('Home accepts taps when UI preferences and PIN are read while search still opens', (tester) async {
    final r = await SettingsRig.create(tester);
    final sources = OpeningSources();
    final backend = FakeBackend();
    final nav = NavState(
      backend: backend, location: r.location, speaker: FakeSpeaker(),
      positionSource: FakeNavPosition(), fmt: const Fmt(UnitSystem.imperial),
      coreMessage: () => sources.coreOpening ? 'Loading places and directions…' : 'Places and directions could not open',
      coreChanges: sources,
    );
    final layoutDir = Directory('${r.dir.path}/startup-layout')..createSync();
    PanePrefs.testDir = layoutDir;
    addTearDown(() => PanePrefs.testDir = null);
    final layout = LayoutState(settingsDirOverride: layoutDir);
    await tester.runAsync(layout.init);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = Shell(
      app: r.app, chat: r.chat, sources: sources, location: r.location,
      maps: r.maps, video: r.video, browse: r.browse, layout: layout,
      nav: nav, hub: r.hub, railPrefs: RailPrefs(dirOverride: layoutDir),
    );
    Future<void> show({required bool pinRead}) => tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.light),
      builder: (_, child) => StartupCover(themeRead: true, layoutRead: true, pinRead: pinRead, child: child!),
      home: shell,
    ));

    await show(pinRead: false);
    expect(find.byKey(const ValueKey('home-search')).hitTestable(), findsNothing);
    await show(pinRead: true);
    expect(sources.opening.isCompleted, isFalse);
    final search = find.byKey(const ValueKey('home-search'));
    expect(search.hitTestable(), findsOneWidget);
    await tester.enterText(search, 'Trailhead');
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Loading places and library search…'), findsOneWidget);
    expect(backend.calls, isEmpty);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    await nav.openDirections(MapPlace.pin(42.5, -113.8));
    expect(backend.calls, isEmpty);

    await tester.tap(find.text('Library').last);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Loading library…'), findsOneWidget);
    sources.fail();
    await tester.pump();
    expect(find.text('Library could not open'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    nav.dispose();
    layout.dispose();
    sources.dispose();
    await r.dispose(tester);
  });

  test('the offline layer handle starts while full search is pending', () async {
    final sources = OpeningSources(
      coreExtras: {'layers': {'dir': 'fixture-layers'}},
      nativeFactory: makeLayersNative,
    );
    final engine = CoreLayerEngine(
      openCore: sources.openMapLayers,
      layersConfig: () => sources.layersSection,
      connected: () async => false,
      ownsCore: true,
    );
    addTearDown(() {
      engine.dispose();
      sources.dispose();
    });
    await engine.start();
    expect(sources.opening.isCompleted, isFalse);
    expect(engine.ready, isTrue);
    expect(engine.online, isFalse);
    expect(engine.layer('basemap'), isNotNull);
  });
}
