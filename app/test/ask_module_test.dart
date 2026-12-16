// Ask as a module (Settings > More modules): turning it on with no model shows the confirm (the model's size and the free space) and
// downloads it with the progress in the row; turning it off says its data is kept, with a separate red row that deletes that data
// after its own confirm; with Ask off every way into Ask is hidden (Home's search box, the Modules list, the bar, a shortcut), while
// search itself stays.

import 'dart:io';

import 'package:cache/layout/adaptive.dart';
import 'package:cache/layout/layout_state.dart';
import 'package:cache/layout/modules.dart';
import 'package:cache/models/hf_hub.dart';
import 'package:cache/models/model_downloads.dart';
import 'package:cache/models/recommendations.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/screens/settings/more_modules_page.dart';
import 'package:cache/screens/shell.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';
import 'support/settings_rig.dart';

const _file = 'gemma-4-E2B-it-Q4_K_M.gguf';

/// Records what is asked to download instead of downloading it.
class _Recording extends ModelDownloads {
  _Recording({required super.app, super.policy, super.hub});

  final List<(HfFile, bool)> started = [];

  @override
  Future<void> start(HfFile f, {bool anyway = false}) async => started.add((f, anyway));
}

void main() {
  late SettingsRig r;
  late LayoutState layout;
  late _Recording downloads;

  Future<void> setUpRig(WidgetTester tester) async {
    r = await SettingsRig.create(tester);
    final dir = Directory('${r.dir.path}/layout')..createSync();
    PanePrefs.testDir = dir;
    addTearDown(() => PanePrefs.testDir = null);
    layout = LayoutState(settingsDirOverride: dir);
    await tester.runAsync(layout.init);
    layout.seedModules({});
    r.layout = layout;
    downloads = _Recording(app: r.app, policy: r.policy, hub: HfHub());
    ModelDownloads.shared = downloads;
    RecommendedModels.shared = RecommendedModels(
      builtIn: () async => File('assets/models/recommended.json').readAsStringSync(),
      fetch: () async => throw const SocketException('offline'),
    );
    addTearDown(() {
      ModelDownloads.shared = null;
      RecommendedModels.shared = RecommendedModels();
    });
  }

  Future<void> tearDownRig(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    downloads.dispose();
    layout.dispose();
    await r.dispose(tester);
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> showModules(WidgetTester tester) async {
    await r.show(tester, buildSettingsMoreModules(r.deps, layout));
    await settle(tester);
  }

  Future<void> addModel(WidgetTester tester) => tester.runAsync(() async {
    File('${r.modelsDir.path}/$_file').writeAsBytesSync(List.filled(16, 0));
    await r.app.refreshModels();
  });

  Finder switchOf(String name) => find.byKey(ValueKey('module-switch-$name'));

  testWidgets('turning Ask on with no model: the confirm names the model, its size and the free space; Cancel leaves Ask off', (tester) async {
    await setUpRig(tester);
    await showModules(tester);
    expect(layout.optionalOn(OptionalModule.ask), isFalse);
    await tester.tap(switchOf('ask'));
    await settle(tester);
    expect(find.text('Turn on Ask?'), findsOneWidget);
    expect(find.byKey(const ValueKey('confirm-download')), findsOneWidget);
    expect(find.textContaining('free'), findsWidgets, reason: 'the free space on the device');
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(layout.optionalOn(OptionalModule.ask), isFalse);
    expect(downloads.started, isEmpty);
    await tearDownRig(tester);
  });

  testWidgets('Download turns Ask on and starts the recommended model; the row then shows the progress', (tester) async {
    await setUpRig(tester);
    await showModules(tester);
    await tester.tap(switchOf('ask'));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('confirm-download')));
    await settle(tester);
    expect(layout.optionalOn(OptionalModule.ask), isTrue);
    expect(downloads.started, hasLength(1));
    // the download runs: the row says so, with the bytes done and the bar
    downloads
      ..current = downloads.started.single.$1
      ..done = 200 << 20
      ..total = 3400 << 20;
    downloads.notifyListeners();
    await settle(tester);
    expect(find.text('Downloading the model'), findsOneWidget);
    expect(find.byKey(const ValueKey('ask-download-line')), findsOneWidget);
    expect(find.textContaining('200 MB of 3.3 GB'), findsOneWidget);
    expect(find.byKey(const ValueKey('ask-download-bar')), findsOneWidget);
    await tearDownRig(tester);
  });

  testWidgets('with a model already on the device, turning Ask on asks nothing and downloads nothing', (tester) async {
    await setUpRig(tester);
    await addModel(tester);
    await showModules(tester);
    await tester.tap(switchOf('ask'));
    await settle(tester);
    expect(find.text('Turn on Ask?'), findsNothing);
    expect(layout.optionalOn(OptionalModule.ask), isTrue);
    expect(downloads.started, isEmpty);
    expect(find.textContaining('model ready'), findsOneWidget);
    await tearDownRig(tester);
  });

  testWidgets('turning Ask off says its data is kept; the red row deletes it after its own confirm', (tester) async {
    await setUpRig(tester);
    await addModel(tester);
    layout.setOptionalOn(OptionalModule.ask, true);
    final c = r.store.create(title: 'Treating burns');
    r.store.addMessage(c.id, role: 'user', content: 'How do I treat a burn?', message: {'role': 'user', 'content': 'How do I treat a burn?'});
    await showModules(tester);
    expect(find.byKey(const ValueKey('delete-ask-data')), findsNothing, reason: 'only while Ask is off');
    await tester.tap(switchOf('ask'));
    await settle(tester);
    expect(find.text('Turn off Ask?'), findsOneWidget);
    expect(find.textContaining('stay on this device'), findsOneWidget);
    expect(find.byKey(const ValueKey('ask-off-kept')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ask-off-go')));
    await settle(tester);
    expect(layout.optionalOn(OptionalModule.ask), isFalse);
    expect(find.textContaining('its data is kept'), findsOneWidget);
    expect(find.text("Delete Ask's data"), findsOneWidget);
    expect(find.textContaining('Model and 1 conversation'), findsOneWidget);
    expect(r.app.models, isNotEmpty, reason: 'turning off deletes nothing');
    // its own confirm: Cancel changes nothing
    await tester.tap(find.byKey(const ValueKey('delete-ask-data')));
    await settle(tester);
    expect(find.text("Delete Ask's data?"), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ask-delete-cancel')));
    await settle(tester);
    expect(r.app.models, isNotEmpty);
    expect(r.store.list(), isNotEmpty);
    await tester.tap(find.byKey(const ValueKey('delete-ask-data')));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('ask-delete-go')));
    await settle(tester);
    expect(r.app.models, isEmpty);
    expect(r.store.list(), isEmpty);
    expect(layout.optionalOn(OptionalModule.ask), isFalse, reason: 'Ask stays off');
    expect(find.byKey(const ValueKey('delete-ask-data')), findsNothing);
    await tearDownRig(tester);
  });

  testWidgets('Delete Ask data identifies an active model it cannot remove and still deletes the promised chats', (tester) async {
    await setUpRig(tester);
    await addModel(tester);
    final model = r.app.models.single;
    r.app.active = model; // Ask can be switched off while its model remains loaded.
    final c = r.store.create(title: 'Treating burns');
    r.store.addMessage(c.id, role: 'user', content: 'How do I treat a burn?', message: {'role': 'user', 'content': 'How do I treat a burn?'});
    await showModules(tester);
    expect(layout.optionalOn(OptionalModule.ask), isFalse);
    await tester.tap(find.byKey(const ValueKey('delete-ask-data')));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('ask-delete-go')));
    await settle(tester);
    expect(r.app.models, contains(model));
    expect(r.store.list(), isEmpty, reason: 'the confirmation promised to delete the chats too');
    final shownName = r.app.displayName(model);
    expect(find.text("Couldn't delete $shownName: it's in use."), findsOneWidget);
    expect(find.textContaining('Could not delete the file'), findsNothing);
    await tearDownRig(tester);
  });

  testWidgets('held chats alone enable the permanent Ask wipe', (tester) async {
    await setUpRig(tester);
    final c = r.store.create(title: 'Held');
    await r.store.delete(c.id);
    expect(r.store.list(), isEmpty);
    await showModules(tester);
    await tester.tap(find.byKey(const ValueKey('delete-ask-data')));
    await settle(tester);
    expect(find.textContaining('Recently deleted chats are deleted too.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ask-delete-go')));
    await settle(tester);
    expect(r.store.conversationCountForWipe, 0);
    expect(find.byKey(const ValueKey('delete-ask-data')), findsNothing);
    await tearDownRig(tester);
  });

  testWidgets('Delete Ask data hides raw model file errors and gives a plain reason', (tester) async {
    await setUpRig(tester);
    await addModel(tester);
    final model = r.app.models.single;
    final shownName = r.app.displayName(model);
    void chmod(String mode) {
      final result = Process.runSync('chmod', [mode, r.modelsDir.path]);
      if (result.exitCode != 0) {
        throw FileSystemException('could not change test directory permissions', r.modelsDir.path);
      }
    }

    addTearDown(() {
      if (Directory(r.modelsDir.path).existsSync()) chmod('0755');
    });
    chmod('0555');
    await showModules(tester);
    await tester.tap(find.byKey(const ValueKey('delete-ask-data')));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('ask-delete-go')));
    await settle(tester);
    expect(find.text("Couldn't delete $shownName: its file couldn't be removed."), findsOneWidget);
    expect(find.textContaining('Could not delete the file'), findsNothing);
    expect(find.textContaining(r.modelsDir.path), findsNothing);
    chmod('0755');
    await tearDownRig(tester);
  });

  testWidgets('the page says turning a module off hides it and keeps what it saved', (tester) async {
    await setUpRig(tester);
    await showModules(tester);
    expect(find.byKey(const ValueKey('off-keeps-note')), findsOneWidget);
    expect(find.text(kOffKeepsNote), findsOneWidget);
    await tearDownRig(tester);
  });

  group('with Ask off, search offers explicit first-use setup', () {
    late NavState nav;

    Future<void> shell(WidgetTester tester) async {
      tester.view.physicalSize = const Size(860, 1864);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      nav = NavState(backend: FakeBackend(), location: r.location, speaker: FakeSpeaker(), positionSource: FakeNavPosition(), fmt: const Fmt(UnitSystem.imperial));
      await tester.pumpWidget(MaterialApp(
        key: UniqueKey(),
        theme: buildTheme(CacheThemeId.light),
        home: Shell(app: r.app, chat: r.chat, sources: r.sources, location: r.location, maps: r.maps, video: r.video, browse: r.browse, nav: nav, layout: layout, hub: r.hub, railPrefs: RailPrefs(dirOverride: Directory('${r.dir.path}/layout'))),
      ));
      await settle(tester);
    }

    List<String> barLabels(WidgetTester tester) => [for (final d in tester.widget<NavigationBar>(find.byType(NavigationBar)).destinations) (d as NavigationDestination).label];

    testWidgets('an installed model leaves Ask off until explicitly requested from Home', (tester) async {
      await setUpRig(tester);
      await addModel(tester);
      expect(r.app.askAvailable, isTrue, reason: 'a chat model is on the device');
      layout.addShortcut(Shortcut.module(ModuleId.ask));
      await shell(tester);
      expect(barLabels(tester), ['Home', 'Maps', 'Library', 'Modules']);
      final box = tester.widget<TextField>(find.byKey(const ValueKey('home-search')));
      expect(box.decoration!.hintText, 'Search Cache', reason: 'search stays; asking does not');
      await tester.enterText(find.byKey(const ValueKey('home-search')), 'zzqx');
      await tester.pump(const Duration(milliseconds: 300));
      await settle(tester);
      expect(find.byKey(const ValueKey('search-ask')), findsNothing);
      expect(find.byKey(const ValueKey('search-setup-ask')), findsOneWidget);
      expect(find.text('Nothing found on this device.'), findsOneWidget);
      expect(find.byKey(const ValueKey('shortcut-module:ask')), findsNothing);
      await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('Modules')));
      await settle(tester);
      expect(find.byKey(const ValueKey('module-ask')), findsNothing);
      expect(find.byKey(const ValueKey('module-maps')), findsOneWidget);
      nav.dispose();
      await tearDownRig(tester);
    });

    testWidgets('switching Ask on brings the bar item and Home\'s Ask row back', (tester) async {
      await setUpRig(tester);
      await addModel(tester);
      await shell(tester);
      expect(barLabels(tester), ['Home', 'Maps', 'Library', 'Modules']);
      layout.setOptionalOn(OptionalModule.ask, true);
      await settle(tester);
      expect(barLabels(tester), ['Home', 'Maps', 'Library', 'Ask', 'Modules'], reason: 'Ask takes the free bar spot');
      await tester.enterText(find.byKey(const ValueKey('home-search')), 'zzqx');
      await tester.pump(const Duration(milliseconds: 300));
      await settle(tester);
      expect(find.byKey(const ValueKey('search-ask')), findsOneWidget);
      nav.dispose();
      await tearDownRig(tester);
    });
  });
}
