import 'dart:async';
import 'dart:io';

import 'package:cache/groups/groups_env.dart';
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/layout/adaptive.dart';
import 'package:cache/layout/layout_state.dart';
import 'package:cache/layout/modules.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/platform/backup_scope.dart';
import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/screens/shell.dart';
import 'package:cache/settings/hub.dart';
import 'package:cache/sharing/link_inbox.dart';
import 'package:cache/sharing/link_url.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';
import 'support/groups_rig.dart';

const _group = 'CACHE-AAAA-BBBB-CCCC-DDDD-EEEE';
const _device = 'CACHE-AAAA-BBBB-CCCC-DDDD-EEEE-FFFF-GGGG-HHHH-II';
final _anchor = '0123456789abcdef' * 6;
final _https = buildGroupInviteUrl(_group, groupName: 'Family', anchor: _anchor)!;
const _join = ValueKey('join-go');
const _name = ValueKey('your-name');

Future<void> _tapWritingActivation(WidgetTester tester, Key key) async {
  // The device-local marker uses the real asynchronous file worker.
  await tester.runAsync(() => tester.tap(find.byKey(key)));
}

Future<void> _waitForActivation(WidgetTester tester, bool Function() ready) async {
  final clock = Stopwatch()..start();
  while (!ready() && clock.elapsed < const Duration(seconds: 5)) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 400));
  }
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _expectActivationScreen(WidgetTester tester, Finder screen) async {
  await _waitForActivation(tester, () => screen.evaluate().isNotEmpty);
  expect(screen, findsOneWidget);
}

class _InviteRig {
  _InviteRig(this.g, this.layout, this.dir, this.nav, this.hub);

  final GroupsRig g;
  final LayoutState layout;
  final Directory dir;
  final NavState nav;
  final SettingsHub hub;
  final navigator = GlobalKey<NavigatorState>();

  static Future<_InviteRig> create(WidgetTester tester, {
    GroupsFake? fake, bool startSharing = true, Set<OptionalModule>? seed, bool corrupt = false, FakeLinkScanner? camera,
  }) async {
    linkInbox.take();
    final g = await GroupsRig.create(tester, fake: fake, startSharing: startSharing);
    await g.start(tester, makeEnv: (groups) => GroupsEnv(groups: groups, scanner: camera, ios: false));
    final r = g.r;
    final dir = Directory('${r.dir.path}/layout')..createSync();
    if (corrupt) File('${dir.path}/layout.json').writeAsStringSync('unreadable');
    PanePrefs.testDir = dir;
    addTearDown(() => PanePrefs.testDir = null);
    final layout = LayoutState(settingsDirOverride: dir);
    await tester.runAsync(layout.init);
    if (seed != null) layout.seedModules(seed);
    final nav = NavState(backend: FakeBackend(), location: r.location, speaker: FakeSpeaker(), positionSource: FakeNavPosition(), fmt: const Fmt(UnitSystem.imperial));
    final hub = SettingsHub(sharing: g.sharing, groups: g.env, settings: r.settings, policy: r.policy, webSearch: r.webSearch, storage: r.storage, weather: r.weather);
    return _InviteRig(g, layout, dir, nav, hub);
  }

  Future<void> launch(WidgetTester tester, {bool locked = false, bool firstRunMaps = false}) async {
    final r = g.r;
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigator,
      theme: buildTheme(CacheThemeId.light),
      home: locked ? const Scaffold(body: Text('Locked')) : Shell(
        app: r.app, chat: r.chat, sources: r.sources, location: r.location, maps: r.maps,
        video: r.video, browse: r.browse, nav: nav, layout: layout, hub: hub, railPrefs: RailPrefs(dirOverride: dir),
        startFirstRunOnMaps: firstRunMaps,
      ),
    ));
    await g.settle(tester);
  }

  Future<void> showSharing(WidgetTester tester, {FakeLinkScanner? camera}) async {
    unawaited(navigator.currentState!.push(MaterialPageRoute<void>(
      builder: (_) => SharingPage(sharing: g.sharing, groups: g.env, scanner: camera),
    )));
    await g.settle(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    linkInbox.take();
    nav.dispose();
    layout.dispose();
    await g.dispose(tester);
  }
}

void main() {
  testWidgets('a failed invite restores Off even if this device already has an older group', (tester) async {
    final fake = GroupsFake()..groupsOff = true;
    fake.add('old', 'Old group', state: 'sharing', precision: 'exact');
    fake.refuse['group_join_code'] = 'No device announcing that code was heard';
    final rig = await _InviteRig.create(tester, fake: fake, seed: {});
    await rig.launch(tester);
    linkInbox.offer(buildGroupInviteUrl(_group, groupName: 'Unreachable group', anchor: _anchor)!);
    await rig.g.settle(tester);
    await tester.enterText(find.byKey(_name), 'Edited Name');
    await _tapWritingActivation(tester, _join);
    await _expectActivationScreen(tester, find.textContaining('could not reach the device'));
    expect(fake.name, 'Test phone');
    expect(fake.argsOf['set_name'], isNull);
    expect(fake.groupsOff, isTrue);
    expect((fake.groups.single['location']! as Map)['state'], 'paused');
    expect(rig.layout.optionalOn(OptionalModule.groups), isFalse);
    final reopened = LayoutState(settingsDirOverride: rig.dir);
    await tester.runAsync(reopened.init);
    expect(reopened.optionalOn(OptionalModule.groups), isFalse);
    expect(reopened.inviteGroupsActivation, isNull);
    reopened.dispose();
    rig.layout.setOptionalOn(OptionalModule.groups, true);
    await tester.runAsync(() => rig.g.sharing.setGroupsEnabled(true));
    await rig.g.settle(tester);
    unawaited(rig.navigator.currentState!.push(MaterialPageRoute<void>(
      builder: (_) => GroupPage(env: rig.g.env, groupId: 'old'),
    )));
    await rig.g.settle(tester);
    expect(find.textContaining('Paused. Tap “Share again now” to resume'), findsOneWidget);
    expect(find.byKey(const ValueKey('resume')), findsOneWidget);
    expect(fake.argsOf['group_set_location'], isNull);
    await rig.close(tester);
  });

  testWidgets('Nearby discovery from Groups off holds a provisional switch until the page is closed', (tester) async {
    final fake = GroupsFake()..groupsOff = true;
    fake.add('old', 'Old group', state: 'sharing');
    final rig = await _InviteRig.create(tester, fake: fake, seed: {});
    await rig.launch(tester);
    await tester.tap(find.text('Modules').last);
    await rig.g.settle(tester);
    await tester.tap(find.byKey(const ValueKey('modules-join-group')));
    await rig.g.settle(tester);
    await _tapWritingActivation(tester, const ValueKey('join-nearby'));
    await _expectActivationScreen(tester, find.byType(JoinNearbyPage));
    expect(fake.groupsOff, isFalse);
    expect(rig.layout.inviteGroupsActivation?.groupsBefore, {'old'});
    final marker = File('${rig.dir.path}/invite-groups-activation.json');
    expect(marker.readAsStringSync(), contains('old'));
    expect(isBackedUp('invite-groups-activation.json'), isFalse);
    expect(File('${rig.dir.path}/layout.json').readAsStringSync(), isNot(contains('inviteGroupsActivation')));
    rig.navigator.currentState!.pop();
    await _waitForActivation(tester, () => fake.groupsOff == true && rig.layout.inviteGroupsActivation == null);
    expect(fake.groupsOff, isTrue);
    expect(rig.layout.optionalOn(OptionalModule.groups), isFalse);
    expect(marker.readAsStringSync(), 'null');
    await rig.close(tester);
  });

  testWidgets('the former layout marker is migrated once and removed from layout backups', (tester) async {
    final rig = await _InviteRig.create(tester, seed: {});
    final file = File('${rig.dir.path}/layout.json');
    file.writeAsStringSync('{"modulesOn":["groups"],"inviteGroupsActivation":{"groupsBefore":["old"],"requestsBefore":[]}}');
    final reopened = LayoutState(settingsDirOverride: rig.dir);
    await tester.runAsync(reopened.init);
    expect(reopened.inviteGroupsActivation?.groupsBefore, {'old'});
    expect(file.readAsStringSync(), isNot(contains('inviteGroupsActivation')));
    await tester.runAsync(() => reopened.persistOptionalOn(OptionalModule.groups, false, finishInviteActivation: true));
    expect(reopened.inviteGroupsActivation, isNull);
    reopened.dispose();
    await rig.close(tester);
  });

  for (final ending in ['cancelled', 'rejected', 'expired', 'joined']) {
    testWidgets('a provisional Groups switch follows an invite that is $ending', (tester) async {
      final fake = GroupsFake()..groupsOff = true;
      fake.add('old', 'Old group', state: 'sharing', precision: 'exact');
      final rig = await _InviteRig.create(tester, fake: fake, seed: {});
      await rig.launch(tester);
      linkInbox.offer(buildGroupInviteUrl(_group, groupName: 'Result $ending', anchor: _anchor)!);
      await rig.g.settle(tester);
      await _tapWritingActivation(tester, _join);
      await _expectActivationScreen(tester, find.byKey(const ValueKey('join-waiting')));
      final reopened = LayoutState(settingsDirOverride: rig.dir);
      await tester.runAsync(reopened.init);
      expect(reopened.inviteGroupsActivation?.groupsBefore, {'old'});
      reopened.dispose();

      if (ending == 'cancelled') {
        await _tapWritingActivation(tester, const ValueKey('join-cancel'));
      } else if (ending == 'joined') {
        fake.joinState = 'joined';
        await tester.runAsync(() => rig.g.groups.joinStatus('req1'));
      } else {
        // Closing the card leaves the request pending. The controller still restores Off when the engine settles it.
        rig.navigator.currentState!.pop();
        fake.joining.single['state'] = ending;
        fake.bump();
        await tester.runAsync(rig.g.sharing.refresh);
      }
      await _waitForActivation(tester, () => fake.groupsOff == (ending != 'joined') && rig.layout.inviteGroupsActivation == null);
      expect(fake.groupsOff, ending != 'joined');
      expect(rig.layout.optionalOn(OptionalModule.groups), ending == 'joined');
      expect(rig.layout.inviteGroupsActivation, isNull);
      expect((fake.groups.first['location']! as Map)['state'], 'paused');
      await rig.close(tester);
    });
  }

  testWidgets('cold invite waits for unlock, launches above first run, and Cancel changes nothing', (tester) async {
    final rig = await _InviteRig.create(tester, startSharing: false);
    await rig.launch(tester, locked: true);
    linkInbox.offer(_https);
    await rig.g.settle(tester);
    expect(linkInbox.pending, _https);
    expect(find.text('Join Family?'), findsNothing);
    await rig.launch(tester, firstRunMaps: true);
    expect(find.text('Join Family?'), findsOneWidget);
    expect(find.byKey(const ValueKey('join-code')), findsNothing);
    expect(find.byKey(const ValueKey('join-scan')), findsNothing);
    expect(find.byType(SharingPage), findsNothing);
    expect(linkInbox.pending, isNull);
    linkInbox.offer(_https);
    await rig.g.settle(tester);
    expect(linkInbox.pending, isNull, reason: 'immediate native duplicate');
    await tester.tap(find.byKey(const ValueKey('join-cancel')));
    await rig.g.settle(tester);
    expect(find.text('Join Family?'), findsNothing);
    expect(rig.g.sharing.enabled, isFalse);
    expect(rig.g.fake.argsOf['set_name'], isNull);
    expect(rig.g.fake.argsOf['group_join_code'], isNull);
    await rig.close(tester);
  });

  testWidgets('one Join starts Sharing, seeds only Groups on, saves the edited name and sends one anchored request', (tester) async {
    final starting = Completer<void>.sync();
    final replying = Completer<void>.sync();
    Map<String, Object?>? request;
    final fake = GroupsFake()
      ..name = 'Cache device'
      ..before = (method, args) async {
        if (method == 'status') await starting.future;
        if (method == 'group_join_code') {
          request = args;
          await replying.future;
        }
      };
    final rig = await _InviteRig.create(tester, startSharing: false, fake: fake);
    await rig.launch(tester);
    expect(rig.layout.modulesSeeded, isFalse);
    linkInbox.offer(buildGroupInviteUrl(_group, groupName: 'Trail group', anchor: _anchor)!);
    await rig.g.settle(tester);
    final name = tester.widget<TextField>(find.byKey(_name)).controller!.text;
    expect(name, matches(r'^Member [A-Z2-9]{4}$'));
    expect(rig.g.fake.argsOf['set_name'], isNull);
    await tester.enterText(find.byKey(_name), 'Trail Member');
    await tester.runAsync(() async {
      await tester.tap(find.byKey(_join));
      await tester.tap(find.byKey(_join)); // second tap before rebuilding the button
    });
    await rig.g.settle(tester);
    expect(fake.argsOf['group_join_code'], isNull);
    expect(fake.argsOf['set_name'], isNull);
    expect(rig.layout.modulesSeeded && rig.layout.optionalOn(OptionalModule.groups), isFalse);
    starting.complete();
    for (var attempt = 0; attempt < 12 && request == null; attempt++) {
      await rig.g.settle(tester, ms: 80);
    }
    expect(request, {'code': _group, 'anchor': _anchor, 'name': 'Trail Member'});
    expect(fake.name, 'Cache device');
    expect(fake.argsOf['set_name'], isNull);
    await tester.runAsync(() async => replying.complete());
    for (var attempt = 0; attempt < 12 && fake.argsOf['set_name'] == null; attempt++) {
      await rig.g.settle(tester, ms: 80);
    }
    expect(rig.layout.optionalOnCount, 1);
    expect(rig.layout.optionalOn(OptionalModule.groups), isTrue);
    expect(rig.g.fake.argsOf['groups_enable_for_join'], hasLength(1));
    expect(rig.g.fake.argsOf['set_name'], [{'name': 'Trail Member'}]);
    expect(rig.g.fake.argsOf['group_join_code']!.single, request);
    expect(fake.calls.indexOf('group_join_code'), lessThan(fake.calls.indexOf('set_name')));
    expect(rig.g.fake.argsOf['link'], isNull);
    expect(rig.g.fake.argsOf['group_set_location'], isNull);
    expect(rig.g.fake.argsOf['group_report_position'], isNull);
    final reopened = LayoutState(settingsDirOverride: rig.dir);
    await tester.runAsync(reopened.init);
    expect(reopened.optionalOnCount, 1);
    expect(reopened.optionalOn(OptionalModule.groups), isTrue);
    reopened.dispose();
    await rig.close(tester);
  });

  testWidgets('an immediate join keeps the membership when the device name cannot be saved', (tester) async {
    final fake = GroupsFake()
      ..groupsOff = true
      ..codeJoinGivesGroup = 'old'
      ..refuse['set_name'] = 'could not save';
    fake.add('old', 'Old group');
    final rig = await _InviteRig.create(tester, fake: fake, seed: {});
    await rig.launch(tester);
    linkInbox.offer(_https);
    await rig.g.settle(tester);
    await tester.enterText(find.byKey(_name), 'New Name');
    await _tapWritingActivation(tester, _join);
    await _expectActivationScreen(tester, find.text('Your device name could not be saved.'));
    // The warning is shown before the asynchronous refresh and navigation to the group.
    final groupName = find.descendant(of: find.byType(GroupPage), matching: find.text('Old group'));
    await _waitForActivation(tester, () => groupName.evaluate().isNotEmpty);
    expect(groupName, findsWidgets);
    expect(rig.layout.optionalOn(OptionalModule.groups), isTrue);
    expect(fake.name, 'Test phone');
    expect(fake.argsOf['group_join_code']!.single['name'], 'New Name');
    await rig.close(tester);
  });

  testWidgets('a failed location guard leaves Groups off and allows an explicit retry', (tester) async {
    final fake = GroupsFake()..groupsOff = true;
    fake.refuse['groups_enable_for_join'] = 'The Groups settings could not be saved. Try again.';
    final rig = await _InviteRig.create(tester, fake: fake, seed: {});
    await rig.launch(tester);
    linkInbox.offer(buildGroupInviteUrl(_group, groupName: 'Retry group', anchor: _anchor)!);
    await rig.g.settle(tester);
    await _tapWritingActivation(tester, _join);
    await _expectActivationScreen(tester, find.text('The Groups settings could not be saved. Try again.'));
    expect(rig.layout.optionalOn(OptionalModule.groups), isFalse);
    expect(fake.groupsOff, isTrue);
    expect(fake.argsOf['group_join_code'], isNull);
    fake.refuse.remove('groups_enable_for_join');
    await _tapWritingActivation(tester, _join);
    await _expectActivationScreen(tester, find.byKey(const ValueKey('join-waiting')));
    expect(rig.layout.optionalOn(OptionalModule.groups), isTrue);
    expect(fake.argsOf['group_join_code'], hasLength(1));
    await rig.close(tester);
  });

  testWidgets('a warm invite supersedes stopped Sharing and rejects a damaged legacy anchor', (tester) async {
    final rig = await _InviteRig.create(tester, startSharing: false);
    await rig.launch(tester);
    await rig.showSharing(tester);
    linkInbox.offer('cachelink://link/$_group?a=broken');
    await rig.g.settle(tester);
    expect(find.textContaining('damaged roster anchor'), findsOneWidget);
    expect(find.byKey(_join), findsNothing);
    linkInbox.offer(buildLinkUrl(_group, groupName: 'Family', anchor: _anchor));
    await rig.g.settle(tester);
    expect(find.text('Join Family?'), findsOneWidget);
    expect(rig.g.sharing.enabled, isFalse);
    await tester.tap(find.byKey(const ValueKey('join-cancel')));
    await rig.g.settle(tester);
    expect(find.byType(SharingPage), findsOneWidget);
    await rig.close(tester);
  });

  testWidgets('a scan in Sharing goes through the shell and pauses previous location before a returning user joins', (tester) async {
    final fake = GroupsFake()..groupsOff = true;
    fake.add('old', 'Old group', state: 'sharing', precision: 'exact');
    fake.pausedAll = DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch ~/ 1000;
    final cam = FakeLinkScanner('cachelink:$_group?n=Family&a=$_anchor');
    final rig = await _InviteRig.create(tester, fake: fake, seed: {}, camera: cam);
    await rig.launch(tester);
    await rig.showSharing(tester, camera: cam);
    await tester.tap(find.text('Enter a link code').last);
    await rig.g.settle(tester);
    await tester.tap(find.byKey(const ValueKey('scan-code')));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await rig.g.settle(tester);
    expect(find.text('Join Family?'), findsOneWidget);
    expect(find.textContaining('sharing stays paused'), findsOneWidget);
    expect(tester.widget<TextField>(find.byKey(_name)).controller!.text, fake.name);
    await _tapWritingActivation(tester, _join);
    await _expectActivationScreen(tester, find.byKey(const ValueKey('join-waiting')));
    expect(fake.calls.indexOf('groups_enable_for_join'), lessThan(fake.calls.indexOf('group_join_code')));
    expect(fake.argsOf['group_join_code']!.single, {'code': _group, 'anchor': _anchor});
    expect(fake.argsOf['set_name'], isNull);
    expect(fake.argsOf['group_pause_all'], isNull);
    expect(fake.argsOf['group_set_location'], isNull);
    expect((fake.groups.single['location']! as Map)['state'], 'paused');
    await rig.close(tester);
  });

  testWidgets('an already-on module accepts a pasted invite without changing location settings', (tester) async {
    final fake = GroupsFake()..groupsOff = false;
    fake.add('old', 'Old group', state: 'sharing');
    final rig = await _InviteRig.create(tester, fake: fake, seed: {OptionalModule.groups});
    await rig.launch(tester);
    await tester.tap(find.text('Modules').last);
    await rig.g.settle(tester);
    await tester.tap(find.byKey(const ValueKey('module-groups')));
    await rig.g.settle(tester);
    await tester.tap(find.byKey(const ValueKey('join-group')));
    await rig.g.settle(tester);
    await tester.enterText(find.byKey(const ValueKey('join-code')), '  $_https  ');
    await rig.g.settle(tester);
    expect(find.text('Join Family?'), findsOneWidget);
    expect(find.byKey(const ValueKey('join-code')), findsNothing);
    await tester.tap(find.byKey(_join));
    await rig.g.settle(tester);
    expect(fake.argsOf['groups_enable_for_join'], isNull);
    expect(fake.argsOf['group_join_code']!.single, {'code': _group, 'anchor': _anchor});
    expect(fake.argsOf['group_set_location'], isNull);
    await rig.close(tester);
  });

  testWidgets('unreadable layout fails closed before any name or request is sent', (tester) async {
    final rig = await _InviteRig.create(tester, corrupt: true, startSharing: false);
    await rig.launch(tester);
    linkInbox.offer(_https);
    await rig.g.settle(tester);
    await tester.tap(find.byKey(_join));
    await rig.g.settle(tester, ms: 160);
    expect(find.text('Groups settings could not be read. Try again.'), findsOneWidget);
    expect(rig.g.sharing.enabled, isFalse);
    expect(rig.layout.modulesSeeded, isFalse);
    expect(rig.g.fake.argsOf['group_join_code'], isNull);
    expect(rig.g.fake.argsOf['set_name'], isNull);
    await rig.close(tester);
  });

  testWidgets('a warm device link still opens the device code dialog', (tester) async {
    final rig = await _InviteRig.create(tester);
    await rig.launch(tester);
    linkInbox.offer(buildLinkUrl(_device));
    await rig.g.settle(tester);
    expect(find.descendant(of: find.byType(AlertDialog), matching: find.text('Enter a link code')), findsOneWidget);
    expect(find.byKey(_join), findsNothing);
    await rig.close(tester);
  });
}
