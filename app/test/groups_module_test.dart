// Groups as a module: turning it on puts its tile in Modules and takes the free bar spot (the bar then shows Groups); its screen holds
// what the Groups section of Sharing and sync held. Turning it off hides both.

import 'dart:async';
import 'dart:io';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:cache/layout/adaptive.dart';
import 'package:cache/layout/layout_state.dart';
import 'package:cache/layout/modules.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/screens/shell.dart';
import 'package:cache/settings/hub.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';
import 'support/groups_rig.dart';

class _PendingGroups extends GroupsFake {
  Future<Map<String, dynamic>>? pending;

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) =>
      method == 'groups' && pending != null ? pending! : super.call(method, args);
}

void main() {
  testWidgets('pending and failed membership never seed or save an empty Groups module', (tester) async {
    final read = Completer<Map<String, dynamic>>();
    final fake = _PendingGroups()..pending = read.future;
    final g = await GroupsRig.create(tester, fake: fake);
    await g.start(tester);
    final r = g.r;
    final hub = SettingsHub(
      sharing: g.sharing, groups: g.env, settings: r.settings, policy: r.policy,
      webSearch: r.webSearch, storage: r.storage, weather: r.weather,
    );
    final dir = Directory('${r.dir.path}/layout')..createSync();
    PanePrefs.testDir = dir;
    addTearDown(() => PanePrefs.testDir = null);
    final layout = LayoutState(settingsDirOverride: dir);
    await tester.runAsync(layout.init);
    final nav = NavState(backend: FakeBackend(), location: r.location, speaker: FakeSpeaker(), positionSource: FakeNavPosition(), fmt: const Fmt(UnitSystem.imperial));
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.light),
      home: Shell(app: r.app, chat: r.chat, sources: r.sources, location: r.location, maps: r.maps, video: r.video,
        browse: r.browse, nav: nav, layout: layout, hub: hub, railPrefs: RailPrefs(dirOverride: dir)),
    ));
    await g.settle(tester);
    expect(r.app.started && r.video.ready && layout.ready, isTrue);
    await tester.tap(find.text('Modules').last);
    await g.settle(tester);
    await tester.tap(find.byKey(const ValueKey('module-groups')));
    await g.settle(tester);

    void expectUnseeded() {
      expect(g.groups.loaded, isFalse);
      expect(layout.modulesSeeded, isFalse);
      expect(layout.optionalOn(OptionalModule.groups), isTrue);
      expect(File('${dir.path}/layout.json').existsSync(), isFalse);
      expect(find.byKey(const ValueKey('groups-intro')), findsNothing);
      expect(find.byKey(const ValueKey('join-group')), findsNothing);
      expect(find.byKey(const ValueKey('create-group')), findsNothing);
    }

    expectUnseeded();
    expect(find.text('Loading…'), findsOneWidget);
    read.completeError(const CacheSearchException('sync', 'The saved groups could not be read'));
    await g.settle(tester);
    expectUnseeded();
    expect(find.text('The saved groups could not be read'), findsOneWidget);

    fake
      ..pending = null
      ..add('g1', 'Family');
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(layout.modulesSeeded, isTrue);
    expect(layout.optionalOn(OptionalModule.groups), isTrue);
    expect(find.text('Family'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    nav.dispose();
    layout.dispose();
    await g.dispose(tester);
  });

  testWidgets('Groups on: a bar spot and a tile; its screen lists the groups; off: both gone', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family');
    await g.start(tester);
    final r = g.r;
    r.hub = SettingsHub(
      sharing: g.sharing,
      groups: g.env,
      settings: r.settings,
      policy: r.policy,
      webSearch: r.webSearch,
      storage: r.storage,
      weather: r.weather,
      openUrl: (u) async => r.opened.add(u),
    );
    final dir = Directory('${r.dir.path}/layout')..createSync();
    PanePrefs.testDir = dir;
    addTearDown(() => PanePrefs.testDir = null);
    final layout = LayoutState(settingsDirOverride: dir);
    await tester.runAsync(layout.init);
    layout.seedModules({});
    final nav = NavState(backend: FakeBackend(), location: r.location, speaker: FakeSpeaker(), positionSource: FakeNavPosition(), fmt: const Fmt(UnitSystem.imperial));
    tester.view.physicalSize = const Size(860, 1864);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.light),
      home: Shell(app: r.app, chat: r.chat, sources: r.sources, location: r.location, maps: r.maps, video: r.video, browse: r.browse, nav: nav, layout: layout, hub: r.hub, railPrefs: RailPrefs(dirOverride: dir)),
    ));
    await g.settle(tester);
    List<String> bar() => [for (final d in tester.widget<NavigationBar>(find.byType(NavigationBar)).destinations) (d as NavigationDestination).label];
    expect(bar(), ['Home', 'Maps', 'Library', 'Modules']);
    layout.setOptionalOn(OptionalModule.groups, true);
    await g.settle(tester);
    expect(bar(), ['Home', 'Maps', 'Library', 'Groups', 'Modules'], reason: 'Groups fills the free bar spot by itself');
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('Groups')));
    await g.settle(tester);
    expect(find.text('YOUR GROUPS'), findsOneWidget);
    expect(find.text('Family'), findsOneWidget);
    expect(find.text('Create a group'), findsOneWidget);
    // it stays in the Modules list too
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('Modules')));
    await g.settle(tester);
    expect(find.byKey(const ValueKey('module-groups')), findsOneWidget);
    layout.setOptionalOn(OptionalModule.groups, false);
    await g.settle(tester);
    expect(find.byKey(const ValueKey('module-groups')), findsNothing);
    expect(bar(), ['Home', 'Maps', 'Library', 'Modules']);
    await tester.pumpWidget(const SizedBox());
    nav.dispose();
    layout.dispose();
    await g.dispose(tester);
  });
}
