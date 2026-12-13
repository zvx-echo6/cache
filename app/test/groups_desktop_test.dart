// Groups at desktop width, the layout the Linux server's web app has (a side rail, wide pages): the module is in the rail only while it is
// on, its pages draw without errors, and a removal in a browser asks for the server's sign-in password again.

import 'dart:io';

import 'package:cache/groups/groups_env.dart';
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/layout/adaptive.dart';
import 'package:cache/layout/layout_state.dart';
import 'package:cache/layout/modules.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/platform/device_lock.dart';
import 'package:cache/platform/fresh_auth.dart';
import 'package:cache/screens/shell.dart';
import 'package:cache/settings/hub.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';
import 'support/groups_rig.dart';

void desktop(WidgetTester tester) {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

List<Map<String, Object?>> family() => [
  member('me', 'Linux box', me: true),
  member('iph', 'iPhone'),
  member('kid', 'Kids\' tablet'),
];

void main() {
  testWidgets('the rail shows Groups while the module is on, and its screen and a group page draw at desktop width', (tester) async {
    final g = await GroupsRig.create(tester);
    desktop(tester);
    g.fake.add('g1', 'Family', state: 'sharing', precision: 'exact', who: family());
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
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.light),
      home: Shell(app: r.app, chat: r.chat, sources: r.sources, location: r.location, maps: r.maps, video: r.video, browse: r.browse, nav: nav, layout: layout, hub: r.hub, railPrefs: RailPrefs(dirOverride: dir)),
    ));
    await g.settle(tester);
    final rail = find.byKey(const ValueKey('nav-rail'));
    expect(rail, findsOneWidget, reason: 'desktop width has the side rail');
    expect(find.descendant(of: rail, matching: find.text('Groups')), findsNothing, reason: 'off: not in the rail');
    layout.setOptionalOn(OptionalModule.groups, true);
    await g.settle(tester);
    expect(find.descendant(of: rail, matching: find.text('Groups')), findsOneWidget, reason: 'on: in the rail');
    await tester.tap(find.descendant(of: rail, matching: find.text('Groups')));
    await g.settle(tester);
    expect(find.text('Family'), findsOneWidget);
    expect(find.text('Create a group'), findsOneWidget);
    expect(find.text('Join a group'), findsOneWidget);
    await tester.tap(find.text('Family'));
    await g.settle(tester);
    expect(find.text('Linux box (you)'), findsOneWidget);
    expect(find.byKey(const ValueKey('invite-people')), findsOneWidget);
    expect(find.text('Leave group'), findsOneWidget);
    expect(tester.takeException(), isNull, reason: 'nothing overflowed at desktop width');
    await tester.pumpWidget(const SizedBox());
    nav.dispose();
    layout.dispose();
    await g.dispose(tester);
  });

  testWidgets('a group page, create and join pages draw wide with no overflow', (tester) async {
    final g = await GroupsRig.create(tester);
    desktop(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    Future<void> page(Widget w) async {
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: w));
      await g.settle(tester);
      expect(tester.takeException(), isNull);
    }

    await page(GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('Family'), findsWidgets);
    await page(CreateGroupPage(env: g.env));
    expect(find.byKey(const ValueKey('group-name')), findsOneWidget);
    await page(InviteCodePage(env: g.env, groupId: 'g1'));
    expect(find.byType(InviteCodePage), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('removing a device in a browser asks for the sign-in password again; with no password set it says so and removes nothing', (tester) async {
    for (final hasPassword in [true, false]) {
      final g = await GroupsRig.create(tester);
      desktop(tester);
      g.fake.add('g1', 'Family', who: family());
      await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: null, serverPassword: (p) async => hasPassword ? const FreshAuthAnswer(FreshAuthOutcome.ok, 'tok1') : const FreshAuthAnswer(FreshAuthOutcome.noPassword)));
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: GroupPage(env: g.env, groupId: 'g1')));
      await g.settle(tester);
      for (final k in ['member-kid', 'member-remove', 'remove-confirm']) {
        final f = find.byKey(ValueKey(k));
        await tester.ensureVisible(f);
        await tester.tap(f);
        await g.settle(tester);
      }
      expect(find.text('Cache Server password'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('owner-password')), 'pw');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('owner-confirm')));
      await g.settle(tester);
      if (hasPassword) {
        expect(g.fake.argsOf['group_remove']!.last, {'group': 'g1', 'dev': 'kid'});
      } else {
        expect(g.fake.argsOf['group_remove'], anyOf(isNull, isEmpty));
        expect(find.text('Set a sign-in password for Cache Server before removing a member.'), findsOneWidget);
      }
      await g.dispose(tester);
    }
  });

  testWidgets('a phone with no screen lock set removes nothing and says to set one up', (tester) async {
    final g = await GroupsRig.create(tester);
    desktop(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: (t, d) async => DeviceLockResult.none));
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: GroupPage(env: g.env, groupId: 'g1')));
    await g.settle(tester);
    for (final k in ['member-kid', 'member-remove', 'remove-confirm']) {
      final f = find.byKey(ValueKey(k));
      await tester.ensureVisible(f);
      await tester.tap(f);
      await g.settle(tester);
    }
    expect(g.fake.argsOf['group_remove'], anyOf(isNull, isEmpty));
    expect(find.text('Set up a screen lock before removing a member.'), findsOneWidget);
    await g.dispose(tester);
  });

  test('a browser cannot get a screen lock: DeviceLock answers none there, which is why a browser asks for the password', () async {
    // The test host is not the web, so this checks the answer a platform without a lock gives (here: not Android).
    expect(await DeviceLock.confirm(title: 't', description: 'd'), DeviceLockResult.none);
  });
}
