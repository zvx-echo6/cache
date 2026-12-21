import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:cache/app_state.dart';
import 'package:cache/brand.dart';
import 'package:cache/layout/adaptive.dart';
import 'package:cache/layout/layout_state.dart';
import 'package:cache/maps/layers/core_layer_engine.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/ui/place_card.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/platform/file_worker.dart';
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

Future<String?> _holdInventory(SendPort started) async {
  final release = ReceivePort();
  started.send(release.sendPort);
  await release.first;
  return Isolate.current.debugName;
}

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
  test('startup reads preferences while the directory worker is occupied', () async {
    final root = await Directory.systemTemp.createTemp('cache-startup-worker-');
    final models = await Directory('${root.path}/models').create();
    await File('${models.path}/test.gguf').writeAsString('model fixture');
    final app = AppState(settingsDirOverride: root, modelsDirOverride: models);
    final workerStarted = ReceivePort();
    final worker = inventoryFileWorker.run(workerStarted.sendPort, _holdInventory);
    final release = await workerStarted.first as SendPort;
    final preferencesRead = Completer<void>();
    final startup = app.init(onPreferencesRead: preferencesRead.complete);
    try {
      await preferencesRead.future.timeout(const Duration(seconds: 5));
      expect(app.started, isFalse);
      expect(app.models, isEmpty);
    } finally {
      release.send(null);
      final workerName = await worker;
      await startup;
      expect(workerName, isNot(Isolate.current.debugName));
      expect(app.models.map((model) => model.fileName), ['test.gguf']);
      app.dispose();
      await root.delete(recursive: true);
    }
  });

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

  testWidgets('the offline place card shows route readiness and disables core actions', (tester) async {
    final r = await SettingsRig.create(tester);
    final sources = OpeningSources();
    final backend = FakeBackend(available: false);
    const units = Fmt(UnitSystem.imperial);
    final nav = NavState(
      backend: backend, location: r.location, speaker: FakeSpeaker(),
      positionSource: FakeNavPosition(), fmt: units,
      coreMessage: () => sources.coreOpening ? 'Loading places and directions…' : 'Places and directions could not open',
      coreChanges: sources,
    );
    final place = MapPlace.pin(42.5, -113.8);
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: Scaffold(
      body: ListenableBuilder(listenable: nav, builder: (_, _) => PlaceCard(nav: nav, place: place, fmt: units, onClose: () {})),
    )));
    expect(find.text('Loading places and directions…'), findsOneWidget);
    final directions = find.byKey(const ValueKey('place-directions'));
    final save = find.byKey(const ValueKey('place-save'));
    expect(tester.widget<FilledButton>(directions).onPressed, isNull);
    expect(tester.widget<OutlinedButton>(save).onPressed, isNull);
    await tester.tap(directions);
    await tester.tap(save);
    expect(backend.calls, isEmpty);
    sources.fail();
    await tester.pump();
    expect(find.text('Places and directions could not open'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    nav.dispose();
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
