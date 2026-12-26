import 'dart:async';

import 'package:cache/groups/groups_env.dart';
import 'package:cache/groups/group_requests.dart' show ActivityPage;
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/location/location_service.dart';
import 'package:cache/layout/modules.dart';
import 'package:cache/layout/layout_state.dart';
import 'package:cache/layout/modules_screen.dart';
import 'package:cache/location/position_source.dart' show LocationPermissionState;
import 'package:cache/platform/device_lock.dart';
import 'package:cache/platform/owner_check.dart';
import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/screens/settings/storage_page.dart' show openRecentlyDeleted;
import 'package:cache/settings/location_access.dart';
import 'package:cache/sharing/group_share_choices.dart';
import 'package:cache/sharing/groups_models.dart';
import 'package:cache/sharing/nearby.dart';
import 'package:cache/sharing/settings_sync.dart';
import 'package:cache/theme.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/file_recovery_fake.dart';
import 'support/event_loop.dart' show pumpWidgetsUntil;
import 'support/groups_rig.dart';
import 'support/settings_rig.dart';

Future<void> show(WidgetTester tester, GroupsRig g, Widget page) async {
  await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: page));
  await g.settle(tester);
}

Future<void> tapKey(WidgetTester tester, GroupsRig g, String key) async {
  final f = find.byKey(ValueKey(key));
  await tester.ensureVisible(f);
  await tester.tap(f);
  await g.settle(tester);
}

/// The member's yes reaches the waiting phone: the next look at the request finds it joined.
Future<void> letIn(WidgetTester tester, GroupsRig g) async {
  g.fake.joinState = 'joined';
  await tester.pump(const Duration(seconds: 4));
  await g.settle(tester);
}

List<Map<String, Object?>> family() => [
  member('me', 'Matt\'s Pixel', admin: true, me: true),
  member('iph', 'iPhone'),
  member('kid', 'Kids\' tablet'),
];

void main() {
  _always();
  _extra();
  _sharingChoices();
  testWidgets('the Groups screen lists the groups with what the location is doing, and Join and Create', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', state: 'sharing', precision: 'exact', who: family())
      ..add('g2', 'Hunting camp');
    await g.start(tester);
    await show(tester, g, GroupsScreen(env: g.env));
    expect(find.text('Family'), findsOneWidget);
    expect(find.text('3 members · Sharing your location'), findsOneWidget);
    expect(find.text("1 member · You're not sharing your location"), findsOneWidget);
    expect(find.text('Join a group'), findsOneWidget);
    expect(find.text('Create a group'), findsOneWidget);
    expect(find.byKey(const ValueKey('groups-intro')), findsNothing, reason: 'the note on what Groups is for shows only while there are none');
    await g.dispose(tester);
  });

  testWidgets('a group can be created: name, Create, then the page with the Invite people button', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    await show(tester, g, GroupsScreen(env: g.env));
    await tapKey(tester, g, 'create-group');
    expect(find.text('Create'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('group-create'))).onPressed, isNull, reason: 'no name yet');
    await tester.enterText(find.byKey(const ValueKey('group-name')), 'Family');
    await tester.pump();
    await tapKey(tester, g, 'group-create');
    expect(g.fake.argsOf['group_create']!.last, {'name': 'Family'});
    expect(find.byKey(const ValueKey('invite-people')), findsOneWidget, reason: 'the prominent action, for every member');
    expect(find.text("Off. You're not sending your location to Family."), findsOneWidget);
    expect(find.text('Matt\'s Pixel (you)').evaluate().isEmpty, isTrue, reason: 'this device is called what the engine calls it');
    expect(find.text('Test phone (you)'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('a refused create says why and stays on the page', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    g.fake.refuse['group_create'] = 'Reticulum is not running';
    await show(tester, g, CreateGroupPage(env: g.env));
    await tester.enterText(find.byKey(const ValueKey('group-name')), 'Family');
    await tester.pump();
    await tapKey(tester, g, 'group-create');
    expect(find.text('Reticulum is not running'), findsOneWidget);
    expect(find.byKey(const ValueKey('group-name')), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('the group page: your location on top, Invite people for every member, members with one vocabulary, Leave', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', state: 'sharing', precision: 'exact', who: family())
      ..positions['g1'] = [
        position('iph', 'iPhone', at: g.clock.subtract(const Duration(minutes: 2, seconds: 10))),
        position('kid', 'Kids\' tablet', state: 'last_known', at: DateTime(2026, 12, 9, 13, 5)),
      ];
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('YOUR LOCATION'), findsOneWidget);
    expect(find.text('Exact'), findsOneWidget);
    expect(find.text('Approximate'), findsOneWidget);
    expect(find.text('1 hour'), findsOneWidget);
    expect(find.text('Until 8 AM tomorrow'), findsOneWidget);
    expect(find.text('Stop'), findsOneWidget);
    expect(find.text('Pause or stop'), findsOneWidget);
    expect(find.text('Matt\'s Pixel (you)'), findsOneWidget);
    expect(find.text('Sharing location · No location from this device yet'), findsOneWidget, reason: 'never "now" before a location went');
    expect(find.textContaining('Sharing location · 2 min ago'), findsOneWidget);
    expect(find.textContaining('Last shared '), findsOneWidget);
    expect(find.byKey(const ValueKey('invite-people')), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('invite-people'))).onPressed, isNotNull);
    expect(find.text('Invite people'), findsOneWidget);
    expect(find.text('Add a device nearby'), findsNothing, reason: 'one way in: Invite people');
    expect(find.byKey(const ValueKey('add-devices-small')), findsNothing, reason: 'the small + Add is gone');
    expect(find.byKey(const ValueKey('add-devices-big')), findsNothing, reason: 'so is the big Add devices button');
    expect(find.textContaining('Admin'), findsNothing, reason: 'no admins from the person\'s point of view');
    expect(find.text('Notebooks, places, library and more are coming.'), findsOneWidget);
    expect(find.text('Leave group'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('an older member status stays on the existing member row on narrow and desktop layouts', (tester) async {
    final g = await GroupsRig.create(tester, groupExchange: true);
    g.fake
      ..add('g1', 'Weekend', state: 'sharing', precision: 'exact', who: family())
      ..memberCompatibility['iph'] = 'update_required'
      ..positions['g1'] = [position('iph', 'iPhone', at: DateTime.now())];
    await g.start(tester);
    await tester.runAsync(g.sharing.refreshGroupSync);
    expect(g.sharing.groupSync?.groups['g1']?.on, isTrue);
    expect(g.sharing.groupMemberCompatibility('g1', 'iph'), GroupMemberCompatibility.updateRequired);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('Update Cache to sync with Weekend'), findsOneWidget);
    expect(find.textContaining('Sharing location · now'), findsOneWidget, reason: 'location remains visible on the same row');
    expect(find.byKey(const ValueKey('member-iph')), findsOneWidget);
    expect(find.byKey(const ValueKey('invite-people')), findsOneWidget, reason: 'the status adds no navigation or action');

    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: GroupPage(env: g.env, groupId: 'g1')));
    await g.settle(tester);
    expect(find.text('Update Cache to sync with Weekend'), findsOneWidget);
    expect(find.byKey(const ValueKey('member-iph')), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('a compatibility timeout clears an earlier old-member label without changing the member row', (tester) async {
    final g = await GroupsRig.create(tester, groupExchange: true);
    g.fake
      ..add('g1', 'Weekend', who: family())
      ..memberCompatibility['iph'] = 'unknown';
    await g.start(tester);
    await tester.runAsync(g.sharing.refreshGroupSync);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.textContaining('Update Cache to sync with'), findsNothing, reason: 'unknown compatibility is not an older-build result');
    g.fake.memberCompatibility['iph'] = 'update_required';
    g.fake.bump();
    g.fake.syncCursor++;
    await tester.runAsync(g.sharing.refreshGroupSync);
    await tester.pump();
    expect(find.text('Update Cache to sync with Weekend'), findsOneWidget);
    g.fake.refuse['group_sync_status'] = 'timeout';
    g.fake.bump();
    g.fake.syncCursor++;
    await tester.runAsync(g.sharing.refreshGroupSync);
    await tester.pump();
    expect(find.textContaining('Update Cache to sync with'), findsNothing);
    expect(find.byKey(const ValueKey('member-iph')), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('a member that is not sharing reads "Not sharing location"; one not heard from yet reads "No location update received yet"', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', state: 'off', precision: 'exact', who: family())
      ..positions['g1'] = [position('iph', 'iPhone', state: 'off', lat: null, lon: null, at: DateTime.now().subtract(const Duration(minutes: 2)))];
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('Not sharing location'), findsNWidgets(2), reason: 'iPhone sent its off record, and this device uses the same words');
    expect(find.text('No location update received yet'), findsOneWidget, reason: 'Kids\' tablet: nothing heard yet');
    await g.dispose(tester);
  });

  testWidgets('every member sees Invite people, and no mention of admins', (tester) async {
    final g = await GroupsRig.create(tester);
    // An older group, as an engine that has not made everyone equal yet lists it: the other member is an admin, this device is not.
    g.fake.add('g1', 'Family', admin: false, who: [member('adm', 'Matt\'s Pixel', admin: true), member('me', 'Jake\'s phone', me: true)]);
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.byKey(const ValueKey('invite-people')), findsOneWidget);
    expect(find.byKey(const ValueKey('add-device-nearby')), findsNothing);
    expect(find.textContaining('Only admins'), findsNothing);
    expect(find.textContaining('Admin'), findsNothing);
    expect(find.text('Not sharing location'), findsWidgets, reason: 'this device: off by default');
    // Invite people opens one short page with the ways in, each named for what it does.
    await tapKey(tester, g, 'invite-people');
    expect(find.byType(InvitePeoplePage), findsOneWidget);
    expect(find.text('Show a code or QR'), findsOneWidget);
    expect(find.text('Send a link'), findsOneWidget);
    expect(find.text('Invite a phone next to you'), findsOneWidget);
    expect(find.text('ADD YOUR OWN DEVICES'), findsNothing, reason: 'no linked devices');
    await g.dispose(tester);
  });

  testWidgets('Invite people: a code, a link, a phone nearby, and the person\'s own linked devices apart', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.peers.add({'id': 'truck', 'name': 'Truck tablet', 'linked': 1, 'last_seen': DateTime.now().millisecondsSinceEpoch, 'via': 'wifi'});
    await g.start(tester, nearby: () => NearbyController(g.sharing.callQuiet, every: const Duration(days: 1)));
    await g.sharing.refresh();
    await show(tester, g, InvitePeoplePage(env: g.env, groupId: 'g1'));
    expect(find.text('ADD YOUR OWN DEVICES'), findsOneWidget);
    await tapKey(tester, g, 'invite-nearby');
    expect(find.byType(AddDevicesPage), findsOneWidget);
    expect(find.text('Ask them to open Groups > Join a group > Find a phone nearby on their phone, and keep it open.'), findsOneWidget);
    expect(find.byKey(const ValueKey('linked-truck')), findsNothing, reason: 'the phones nearby only: linked devices are their own page');
    Navigator.of(tester.element(find.byType(AddDevicesPage))).pop();
    await g.settle(tester);
    await tapKey(tester, g, 'invite-linked');
    expect(find.byKey(const ValueKey('linked-truck')), findsOneWidget);
    Navigator.of(tester.element(find.byType(AddDevicesPage))).pop();
    await g.settle(tester);
    await tapKey(tester, g, 'invite-show-code');
    expect(find.byType(InviteCodePage), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('pause for 1 hour, until tomorrow and stop send the engine the right thing', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', state: 'sharing', precision: 'exact', who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));

    final before = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await tapKey(tester, g, 'pause-hour');
    final secs = g.fake.argsOf['group_set_location']!.last['paused_until']! as int;
    expect(secs - before, inInclusiveRange(3598, 3604));
    expect(find.textContaining('Paused until'), findsWidgets);
    expect(find.byKey(const ValueKey('resume')), findsOneWidget);
    expect(find.text('1 hour'), findsNothing, reason: 'while paused the buttons give way to "Share again now"');

    await tapKey(tester, g, 'resume');
    expect(g.fake.argsOf['group_set_location']!.last['on'], true);
    expect(g.fake.argsOf['group_set_location']!.last['paused_until'], isNull);
    await g.settle(tester);

    await tapKey(tester, g, 'pause-tomorrow');
    final tomorrow = DateTime.fromMillisecondsSinceEpoch((g.fake.argsOf['group_set_location']!.last['paused_until']! as int) * 1000);
    final now = DateTime.now();
    expect(tomorrow.hour, 8);
    expect(DateTime(tomorrow.year, tomorrow.month, tomorrow.day).difference(DateTime(now.year, now.month, now.day)).inDays, 1);
    await tapKey(tester, g, 'resume');

    await tapKey(tester, g, 'stop');
    expect(g.fake.argsOf['group_set_location']!.last['on'], false);
    expect(find.text("Off. You're not sending your location to Family."), findsOneWidget);
    expect(find.text("You've stopped sending your location. Offline members may still see your last shared location."), findsOneWidget);
    expect(find.text('1 hour'), findsNothing, reason: 'the controls show only while sharing');
    await g.dispose(tester);
  });

  testWidgets('Exact and Approximate change the precision', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', state: 'sharing', precision: 'exact', who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tester.tap(find.text('Approximate'));
    await g.settle(tester);
    expect(g.fake.argsOf['group_set_location']!.last['precision'], 'approx');
    expect(find.text('Approximate shows you as a circle about 1 mile across.'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('the switch turns sharing on (after the phone says yes) and off', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'share-switch');
    expect(g.fake.argsOf['group_set_location']!.last['on'], true);
    expect(find.text('Only people in Family see it.'), findsOneWidget);
    await tapKey(tester, g, 'share-switch');
    expect(g.fake.argsOf['group_set_location']!.last['on'], false);
    await g.dispose(tester);
  });

  testWidgets('the Join page talks of a member, not the admin', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    await show(tester, g, JoinGroupPage(env: g.env));
    expect(find.textContaining('admin'), findsNothing);
    expect(find.textContaining(RegExp('(Scan the QR code on a member\'s phone, or type the invite code\\.|Type the invite code a member shows you\\.)')), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('the Create page says everyone in the group can add people', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    await show(tester, g, CreateGroupPage(env: g.env));
    expect(find.textContaining('admin'), findsNothing);
    expect(find.text('Everyone in the group is equal. Anyone can invite or remove someone. When there is someone else in the group, another member says yes first. Anyone can leave.'), findsOneWidget);
    expect(find.text('Your name in groups'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('Modules offers a focused invite, enables Groups on submit and leaves location off on admission', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final layout = LayoutState(settingsDirOverride: g.r.dir);
    await tester.runAsync(layout.init);
    layout.seedModules({});
    await show(tester, g, ModulesScreen(layout: layout, groups: g.env, app: g.r.app, onOpen: (_) {}));
    await tapKey(tester, g, 'modules-join-group');
    expect(tester.testTextInput.isVisible, isTrue);
    expect(find.text('Find a phone nearby'), findsOneWidget);
    expect(layout.optionalOn(OptionalModule.groups), isFalse);
    expect(find.byKey(const ValueKey('join-confirm')), findsNothing, reason: 'no code yet');
    await tester.enterText(find.byKey(const ValueKey('join-code')), 'CACHE-AAAA-BBBB-CCCC-DDDD');
    await tester.pump();
    expect(find.text('Join this group?'), findsOneWidget);
    expect(find.text('Joining turns on Groups. Your location stays off for this group.'), findsOneWidget);
    await tester.runAsync(() => tester.tap(find.byKey(const ValueKey('join-go'))));
    final waiting = find.byKey(const ValueKey('join-waiting'));
    await pumpWidgetsUntil(tester, () => waiting.evaluate().isNotEmpty, what: 'the join request sent after Groups activates');
    expect(waiting, findsOneWidget, reason: 'the members are asked first');
    expect(find.textContaining('Ask someone in Family to open Cache and tap Approve. You can close this page'), findsOneWidget);
    expect(find.byKey(const ValueKey('share-prompt-title')), findsNothing, reason: 'not in yet');
    // Deliver approval in the real I/O zone before the card's fake-clock poll.
    g.fake.joinState = 'joined';
    await tester.runAsync(() => g.groups.joinStatus('req1'));
    await letIn(tester, g);
    final group = find.byKey(const ValueKey('invite-people'));
    await pumpWidgetsUntil(tester, () => group.evaluate().isNotEmpty, what: 'the admitted member’s group page');
    expect(g.fake.argsOf['group_join_code']!.last, {'code': 'CACHE-AAAA-BBBB-CCCC-DDDD'});
    expect(layout.optionalOn(OptionalModule.groups), isTrue);
    expect(g.fake.calls, isNot(contains('group_set_location')));
    expect(group, findsOneWidget);
    await tapKey(tester, g, 'share-switch');
    expect(g.fake.argsOf['group_set_location']!.last, containsPair('precision', 'approx'));
    expect(g.fake.argsOf['group_set_location']!.last['on'], true);
    await g.dispose(tester);
  });

  testWidgets('Joining through an invite link leaves location off without a prompt', (tester) async {
    final g = await GroupsRig.create(tester);
    final source = RigPositionSource(permissionState: LocationPermissionState.notAsked);
    final loc = LocationService(source: source, settingsDirOverride: g.r.dir);
    final access = FakeAccess(LocationAccess.denied);
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, location: loc, access: access));
    await show(tester, g, JoinGroupPage(env: g.env, initialCode: 'CACHE-AAAA-BBBB-CCCC-DDDD'));
    await tapKey(tester, g, 'join-go');
    await letIn(tester, g);
    expect(find.text('Keep sharing when Cache is closed?'), findsNothing);
    expect(g.fake.calls, isNot(contains('group_set_location')));
    expect(source.asked, 0);
    expect(access.upgrades, 0);
    expect(find.text('Not sharing location'), findsOneWidget, reason: 'this device: off');
    expect(find.text('No location update received yet'), findsOneWidget, reason: 'the other member: nothing heard yet');
    loc.dispose();
    await g.dispose(tester);
  });

  testWidgets('foreground sharing starts approximate even after a previous exact choice', (tester) async {
    final g = await GroupsRig.create(tester);
    var asked = 0;
    g.fake.add('g1', 'Family', who: family(), precision: 'exact');
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, askNotifications: () async => asked++));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1', justJoined: true));
    expect(asked, 0);
    await tapKey(tester, g, 'share-switch');
    expect(asked, 1);
    expect(g.fake.argsOf['group_set_location']!.last, containsPair('precision', 'approx'));
    expect(g.fake.argsOf['group_set_location']!.last, containsPair('background', false));
    expect(g.fake.argsOf['group_set_location']!.last, containsPair('on', true));
    await g.dispose(tester);
  });

  testWidgets('the confirm names the group when the invite said, and says "this group" when it did not', (tester) async {
    for (final (name, title) in [(null, 'Join this group?'), ('Family', 'Join Family?')]) {
      final g = await GroupsRig.create(tester);
      await g.start(tester);
      await show(tester, g, JoinGroupPage(env: g.env, initialCode: 'CACHE-AAAA-BBBB-CCCC-DDDD', groupName: name));
      expect(find.text(title), findsOneWidget);
      expect(find.byKey(const ValueKey('join-confirm-title')), findsOneWidget);
      await g.dispose(tester);
    }
  });

  testWidgets('the activity list tells the device\'s own story: it made the group, or asked, was let in and joined', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.activity.addAll([
      activityRow(1, 'join_requested', {'name': 'Matt\'s Pixel', 'self': true, 'you': true}),
      activityRow(2, 'join_approved', {'name': 'Matt\'s Pixel', 'by_name': 'Mom', 'you': true}),
      activityRow(3, 'joined', {'name': 'Matt\'s Pixel', 'self': true, 'you': true}),
      activityRow(4, 'created', {'name': 'Matt\'s Pixel', 'self': true, 'you': true}),
    ]);
    await g.start(tester);
    await show(tester, g, ActivityPage(groups: g.groups, groupId: 'g1', groupName: 'Family'));
    expect(find.text('You asked to join'), findsOneWidget);
    expect(find.text('Mom let you in'), findsOneWidget);
    expect(find.text('You joined'), findsOneWidget);
    expect(find.text('You created the group'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('a request this device made is shown again after a restart: waiting, then let in; a refused one can be closed', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.joining.addAll([
      {'request': 'r1', 'group_name': 'Family', 'state': 'waiting', 'group': null},
      {'request': 'r2', 'group_name': 'Club', 'state': 'rejected', 'group': null},
    ]);
    await g.start(tester);
    await show(tester, g, Scaffold(body: SingleChildScrollView(child: GroupsSection(env: g.env))));
    expect(find.byKey(const ValueKey('joining-r1')), findsOneWidget);
    expect(find.textContaining('Ask someone in Family to open Cache and tap Approve. You can close this page'), findsOneWidget);
    expect(find.text('Not accepted'), findsOneWidget, reason: 'the refusal is there, not lost');
    expect(find.textContaining('A member of Club said no'), findsOneWidget);
    await tapKey(tester, g, 'join-again');
    expect(g.fake.argsOf['group_join_dismiss']!.last, {'request': 'r2'});
    expect(find.byKey(const ValueKey('joining-r2')), findsNothing);
    // The member says yes: the card goes and the group is listed.
    g.fake.joining.removeWhere((r) => r['request'] == 'r1');
    await letIn(tester, g);
    await g.dispose(tester);
  });

  testWidgets('a waiting request has a Cancel: it is closed in the engine and the card goes', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.joining.add({'request': 'r1', 'group_name': 'Family', 'state': 'waiting', 'group': null});
    await g.start(tester);
    await show(tester, g, Scaffold(body: SingleChildScrollView(child: GroupsSection(env: g.env))));
    expect(find.byKey(const ValueKey('join-cancel')), findsOneWidget);
    await tapKey(tester, g, 'join-cancel');
    expect(g.fake.argsOf['group_join_dismiss']!.last, {'request': 'r1'});
    expect(find.byKey(const ValueKey('joining-r1')), findsNothing);
    await g.dispose(tester);
  });

  testWidgets('a code that is not a group code is not offered for joining; a refused join says why', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    await show(tester, g, JoinGroupPage(env: g.env));
    await tester.enterText(find.byKey(const ValueKey('join-code')), 'hello');
    await tester.pump();
    expect(find.byKey(const ValueKey('join-confirm')), findsNothing);
    await tester.enterText(find.byKey(const ValueKey('join-code')), 'CACHE-AAAA-BBBB-CCCC-DDDD');
    await tester.pump();
    g.fake.refuse['group_join_code'] = 'no device was heard';
    await tapKey(tester, g, 'join-go');
    expect(find.text('no device was heard'), findsOneWidget);
    expect(find.byKey(const ValueKey('join-code')), findsOneWidget, reason: 'still on the page');
    await g.dispose(tester);
  });

  testWidgets('the invite code page shows the code, the QR, until when it works and that a member says yes', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    await show(tester, g, InviteCodePage(env: g.env, groupId: 'g1'));
    expect(g.fake.argsOf['group_invite_code']!.last, {'group': 'g1'});
    expect(find.text('CACHE-AAAA-BBBB-CCCC-DDDD'), findsOneWidget);
    expect(find.textContaining('Anyone with this code can ask to join until '), findsOneWidget);
    expect(find.textContaining('Someone in the group says yes to each one.'), findsOneWidget);
    expect(find.byType(LinkQr), findsOneWidget);
    expect(find.text('Copy code'), findsOneWidget);
    expect(find.text('Send a link'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('add your own devices: each is asked on its own screen; the count is on the button', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: [member('me', 'Matt\'s Pixel', admin: true, me: true), member('kid', 'Kids\' tablet')]);
    g.fake.peers
      ..add({'id': 'kid', 'name': 'Kids\' tablet', 'linked': 1, 'last_seen': DateTime.now().millisecondsSinceEpoch, 'via': 'wifi'})
      ..add({'id': 'truck', 'name': 'Truck tablet', 'linked': 1, 'last_seen': DateTime.now().millisecondsSinceEpoch, 'via': 'wifi'});
    await g.start(tester);
    await g.sharing.refresh();
    await show(tester, g, AddDevicesPage(env: g.env, groupId: 'g1', linked: true));
    expect(find.text('Truck tablet'), findsOneWidget);
    expect(find.text('Kids\' tablet'), findsNothing, reason: 'already in the group');
    expect(find.text('Each device is asked on its own screen first. Then someone else in the group says yes.'), findsOneWidget);
    expect(find.text('Add devices'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('linked-truck')));
    await tester.pump();
    expect(find.text('Add 1 device'), findsOneWidget);
    await tapKey(tester, g, 'add-picked');
    expect(g.fake.argsOf['group_add_linked']!.last, {'group': 'g1', 'peer': 'truck'});
    await g.dispose(tester);
  });

  testWidgets('a Nearby invite: Invite, the three words on the inviting phone, then Invite again confirms', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.nearby.add({'id': 'n1', 'name': 'Jake\'s phone', 'via': 'wifi', 'kind': 'phone'});
    await g.start(tester, nearby: () => NearbyController(g.sharing.callQuiet, every: const Duration(days: 1)));
    await show(tester, g, AddDevicesPage(env: g.env, groupId: 'g1'));
    await g.settle(tester);
    expect(find.text('Jake\'s phone'), findsOneWidget);
    expect(find.text('Nearby, over Wi-Fi'), findsOneWidget);
    await tapKey(tester, g, 'invite-n1');
    expect(g.fake.argsOf['group_invite_nearby']!.last, {'group': 'g1', 'nearby_id': 'n1'});
    expect(find.text('Invite Jake\'s phone to Family?'), findsOneWidget);
    expect(find.text('Check that Jake\'s phone shows the same three words.'), findsOneWidget);
    expect(find.byKey(const ValueKey('group-words')), findsOneWidget);
    expect(find.text('maple · river · lamp'), findsOneWidget);
    expect(g.fake.calls, isNot(contains('group_invite_confirm')), reason: 'nothing is confirmed until the person says the words match');
    await tapKey(tester, g, 'words-ok');
    expect(g.fake.argsOf['group_invite_confirm']!.last, {'invite': 'inv1'});
    await g.dispose(tester);
  });

  testWidgets('Cancel on the words confirms nothing', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.nearby.add({'id': 'n1', 'name': 'Jake\'s phone', 'via': 'wifi'});
    await g.start(tester, nearby: () => NearbyController(g.sharing.callQuiet, every: const Duration(days: 1)));
    await show(tester, g, AddDevicesPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'invite-n1');
    await tapKey(tester, g, 'words-cancel');
    expect(g.fake.calls, isNot(contains('group_invite_confirm')));
    await g.dispose(tester);
  });

  testWidgets('the invited phone sees the words and answers: Join opens the group with location off', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.invites.add({'invite': 'inv1', 'group': 'g9', 'name': 'Family', 'members': 4, 'from': 'Matt\'s Pixel', 'words': ['maple', 'river', 'lamp'], 'expires': DateTime.now().millisecondsSinceEpoch + 100000});
    final source = RigPositionSource(permissionState: LocationPermissionState.notAsked);
    final loc = LocationService(source: source, settingsDirOverride: g.r.dir);
    final access = FakeAccess(LocationAccess.denied);
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, location: loc, access: access));
    await show(tester, g, GroupInviteGate(env: g.env, child: SharingPage(sharing: g.sharing, groups: g.env)));
    await g.settle(tester);
    expect(find.text('Matt\'s Pixel invites you to Family'), findsOneWidget);
    expect(find.text('Check that Matt\'s Pixel shows the same three words.'), findsOneWidget);
    expect(find.text('No thanks'), findsOneWidget);
    await tapKey(tester, g, 'words-ok');
    await g.settle(tester);
    expect(g.fake.argsOf['group_answer']!.last, {'invite': 'inv1', 'join': true});
    expect(find.byKey(const ValueKey('share-switch')), findsOneWidget);
    expect(find.text('Keep sharing when Cache is closed?'), findsNothing);
    expect(g.fake.calls, isNot(contains('group_set_location')));
    expect(source.asked, 0);
    expect(access.upgrades, 0);
    loc.dispose();
    await g.dispose(tester);
  });

  testWidgets('Not now on an invite answers no and shows nothing more', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.invites.add({'invite': 'inv1', 'group': 'g9', 'name': 'Family', 'members': 4, 'from': 'Matt\'s Pixel', 'words': ['maple', 'river', 'lamp'], 'expires': DateTime.now().millisecondsSinceEpoch + 100000});
    await g.start(tester);
    await show(tester, g, GroupInviteGate(env: g.env, child: SharingPage(sharing: g.sharing, groups: g.env)));
    await g.settle(tester);
    await tapKey(tester, g, 'words-cancel');
    expect(g.fake.argsOf['group_answer']!.last, {'invite': 'inv1', 'join': false});
    expect(find.text('Matt\'s Pixel invites you to Family'), findsNothing);
    await g.dispose(tester);
  });

  testWidgets('removing a device: the sheet, the screen lock, then the engine', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    var asked = 0;
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: (t, d) async {
      asked++;
      return DeviceLockResult.ok;
    }));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'member-kid');
    await tapKey(tester, g, 'member-remove');
    expect(find.text('Remove Kids\' tablet from Family?'), findsOneWidget);
    expect(find.text('Confirm with your screen lock'), findsOneWidget);
    expect(g.fake.calls, isNot(contains('group_remove')));
    await tapKey(tester, g, 'remove-confirm');
    expect(asked, 1);
    expect(g.fake.argsOf['group_remove']!.last, {'group': 'g1', 'dev': 'kid'});
    expect(find.text('Kids\' tablet'), findsNothing);
    await g.dispose(tester);
  });

  testWidgets('a cancelled screen lock removes nothing', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: (t, d) async => DeviceLockResult.cancelled));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'member-kid');
    await tapKey(tester, g, 'member-remove');
    await tapKey(tester, g, 'remove-confirm');
    expect(g.fake.calls, isNot(contains('group_remove')));
    await g.dispose(tester);
  });

  testWidgets('tapping a member offers Remove only: no Make admin, and every member can remove', (tester) async {
    final g = await GroupsRig.create(tester);
    // This device is not an admin underneath (an older group not yet made equal): the member row still opens.
    g.fake.add('g1', 'Family', admin: false, who: [member('adm', 'Matt\'s Pixel', admin: true), member('me', 'Jake\'s phone', me: true), member('kid', 'Kids\' tablet')]);
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'member-kid');
    expect(find.byKey(const ValueKey('member-make-admin')), findsNothing);
    expect(find.text('Make admin'), findsNothing);
    expect(find.byKey(const ValueKey('member-remove')), findsOneWidget);
    await tapKey(tester, g, 'member-remove');
    await tapKey(tester, g, 'remove-confirm');
    expect(g.fake.argsOf['group_remove']!.last, {'group': 'g1', 'dev': 'kid'});
    expect(g.fake.madeAdmin, isEmpty);
    await g.dispose(tester);
  });

  testWidgets('the member rows never say Admin, and this device has no row action', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.textContaining('Admin'), findsNothing);
    expect(find.textContaining('admin'), findsNothing);
    await g.dispose(tester);
  });

  testWidgets('leaving is just a confirm, whoever made the group: no only-admin prompt', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'leave-group');
    expect(find.text('Leave Family?'), findsOneWidget);
    expect(find.textContaining('admin'), findsNothing);
    await tapKey(tester, g, 'leave-confirm');
    expect(g.fake.madeAdmin, isEmpty);
    expect(g.fake.argsOf['group_leave']!.last, {'group': 'g1'});
    await g.dispose(tester);
  });

  testWidgets('Leave can be cancelled and nothing is sent', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'leave-group');
    await tapKey(tester, g, 'leave-cancel');
    expect(g.fake.argsOf['group_leave'], anyOf(isNull, isEmpty));
    await g.dispose(tester);
  });

  for (final ios in [false, true]) {
    testWidgets('the location explainer before enabling background sharing: ${ios ? 'iPhone' : 'Android'} wording, battery line, both choices', (tester) async {
      final g = await GroupsRig.create(tester);
      g.fake.add('g1', 'Family', who: family());
      final loc = LocationService(source: RigPositionSource(), settingsDirOverride: g.r.dir);
      await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, location: loc, access: FakeAccess(LocationAccess.whileUsing), ios: ios));
      await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
      await tapKey(tester, g, 'share-switch');
      await tapKey(tester, g, 'explainer-while-open');
      await tapKey(tester, g, 'background-switch');
      expect(find.text('Keep sharing when Cache is closed?'), findsOneWidget);
      expect(find.textContaining(ios ? 'iPhone first asks "While Using"' : 'Android will open a settings page'), findsOneWidget);
      expect(find.textContaining('Background sharing uses battery'), findsOneWidget);
      expect(find.text('You can turn sharing off for each group at any time.'), findsOneWidget);
      expect(g.fake.argsOf['group_set_location']!.last, containsPair('background', false));
      await tapKey(tester, g, 'explainer-while-open');
      await g.settle(tester, ms: 120);
      expect(g.fake.argsOf['group_set_location']!.last['on'], true);
      loc.dispose();
      await g.dispose(tester);
    });
  }

  testWidgets('a refused phone permission leaves sharing off and says so', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    final src = RigPositionSource()
      ..permissionState = LocationPermissionState.notAsked
      ..grant = false;
    final loc = LocationService(source: src, settingsDirOverride: g.r.dir);
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, location: loc, access: FakeAccess(LocationAccess.denied), ios: false));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'share-switch');
    await tapKey(tester, g, 'explainer-continue');
    await g.settle(tester, ms: 120);
    expect(g.fake.calls, isNot(contains('group_set_location')));
    expect(find.textContaining('Cache cannot see where you are yet'), findsOneWidget);
    loc.dispose();
    await g.dispose(tester);
  });
}

void _extra() {
  testWidgets('Scan a code reads the QR and opens the confirmation card', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final scanner = FakeLinkScanner('CACHE-AAAA-BBBB-CCCC-DDDD');
    await show(tester, g, JoinGroupPage(env: GroupsEnv(groups: g.groups, scanner: scanner)));
    expect(find.byKey(const ValueKey('join-scan')), findsOneWidget);
    expect(find.byKey(const ValueKey('join-confirm')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('join-scan')));
    await g.settle(tester, ms: 600);
    expect(scanner.opened, isTrue);
    expect(find.byKey(const ValueKey('join-code')), findsNothing);
    expect(find.byKey(const ValueKey('join-confirm')), findsOneWidget);
    await g.dispose(tester);
  });
}

void _always() {
  testWidgets('the switch stays off and says so when "Allow all the time" is declined', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    final access = FakeAccess(LocationAccess.whileUsing);
    final loc = LocationService(source: RigPositionSource(), settingsDirOverride: g.r.dir);
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, location: loc, access: access, ios: false));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'share-switch');
    await tapKey(tester, g, 'explainer-while-open');
    await g.settle(tester, ms: 120);
    await tapKey(tester, g, 'background-switch');
    await tapKey(tester, g, 'explainer-continue');
    await g.settle(tester, ms: 120);
    expect(access.upgrades, 1);
    expect(tester.widget<Switch>(find.byKey(const ValueKey('background-switch'))).value, isFalse);
    expect(g.fake.argsOf['group_set_location']!.last, containsPair('background', false));
    expect(find.text(kAlwaysDeclined), findsOneWidget);
    loc.dispose();
    await g.dispose(tester);
  });

  testWidgets('starting sharing asks once and saves the choice, upgrading permission only when needed', (tester) async {
    for (final (keepSharing, alreadyAlways, grantAlways) in [
      (true, false, true),
      (false, false, true),
      (true, true, true),
      (true, false, false),
    ]) {
      final g = await GroupsRig.create(tester);
      g.fake.add('g1', 'Family', who: family());
      final access = FakeAccess(alreadyAlways ? LocationAccess.always : LocationAccess.denied)
        ..afterUpgrade = grantAlways ? LocationAccess.always : LocationAccess.whileUsing;
      final source = RigPositionSource(permissionState: alreadyAlways ? LocationPermissionState.granted : LocationPermissionState.notAsked)
        ..onCurrent = () {
          if (!alreadyAlways) access.value = LocationAccess.whileUsing;
        };
      final loc = LocationService(source: source, settingsDirOverride: g.r.dir);
      await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, location: loc, access: access, ios: false));
      await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
      await tapKey(tester, g, 'share-switch');
      expect(find.text('Keep sharing when Cache is closed?'), findsOneWidget);
      expect(tester.widget(find.byKey(const ValueKey('explainer-continue'))), isA<FilledButton>());
      expect(g.fake.calls, isNot(contains('group_set_location')));
      expect(source.asked, 0);
      await tapKey(tester, g, keepSharing ? 'explainer-continue' : 'explainer-while-open');
      await g.settle(tester, ms: 120);
      expect(source.asked, alreadyAlways ? 0 : 1);
      expect(access.upgrades, keepSharing && !alreadyAlways ? 1 : 0);
      expect(g.fake.argsOf['group_set_location'], hasLength(1));
      expect(g.fake.argsOf['group_set_location']!.single, containsPair('background', keepSharing && grantAlways));
      expect(g.fake.argsOf['group_set_location']!.single, containsPair('on', true));
      expect(find.text('Keep sharing when Cache is closed?'), findsNothing);
      loc.dispose();
      await g.dispose(tester);
    }
  });

  testWidgets('dismissing the background question leaves sharing and location permissions alone', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    final source = RigPositionSource(permissionState: LocationPermissionState.notAsked);
    final loc = LocationService(source: source, settingsDirOverride: g.r.dir);
    final access = FakeAccess(LocationAccess.denied);
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, location: loc, access: access));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'share-switch');
    expect(find.text('Keep sharing when Cache is closed?'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await g.settle(tester);
    expect(find.text('Keep sharing when Cache is closed?'), findsNothing);
    expect(g.fake.calls, isNot(contains('group_set_location')));
    expect(source.asked, 0);
    expect(access.upgrades, 0);
    loc.dispose();
    await g.dispose(tester);
  });

  testWidgets('a join that is said no to, and one nobody answered, say so on the joiner\'s screen', (tester) async {
    for (final end in ['rejected', 'expired']) {
      final g = await GroupsRig.create(tester);
      await g.start(tester);
      await show(tester, g, JoinGroupPage(env: g.env, initialCode: 'CACHE-AAAA-BBBB-CCCC-DDDD'));
      await tapKey(tester, g, 'join-go');
      expect(find.byKey(const ValueKey('join-waiting')), findsOneWidget);
      g.fake.joinState = end;
      await tester.pump(const Duration(seconds: 4));
      await g.settle(tester);
      expect(find.byKey(ValueKey('join-$end')), findsOneWidget);
      expect(find.text(end == 'rejected' ? 'Not accepted' : 'Nobody answered'), findsOneWidget);
      expect(find.textContaining(end == 'rejected' ? 'said no' : 'in time'), findsOneWidget);
      expect(find.byKey(const ValueKey('share-prompt-title')), findsNothing);
      // Back returns to the code.
      await tapKey(tester, g, 'join-again');
      expect(find.byKey(const ValueKey('join-code')), findsOneWidget);
      await g.dispose(tester);
    }
  });

  testWidgets('the request card asks "Let Bob\'s Pixel join Family?" on the group page and the Groups screen; any member answers; then it says who', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.joinRequests.add(joinRequest('r1', 'Bob\'s Pixel'));
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('Let Bob\'s Pixel join Family?'), findsOneWidget);
    expect(find.byKey(const ValueKey('request-approve')), findsOneWidget);
    expect(find.byKey(const ValueKey('request-reject')), findsOneWidget);
    await tapKey(tester, g, 'request-approve');
    expect(g.fake.argsOf['group_join_answer']!.last, {'request': 'r1', 'approve': true});
    expect(find.text('You let Bob\'s Pixel in'), findsOneWidget);
    expect(find.byKey(const ValueKey('request-approve')), findsNothing);
    await g.dispose(tester);

    final h = await GroupsRig.create(tester);
    h.fake.add('g1', 'Family', who: family());
    h.fake.joinRequests.addAll([joinRequest('r1', 'Bob\'s Pixel'), joinRequest('r2', 'Ann\'s phone', state: 'approved', byName: 'Mom'), joinRequest('r3', 'Tim\'s tablet', state: 'rejected', byName: 'Dad')]);
    await h.start(tester);
    await show(tester, h, GroupsScreen(env: h.env));
    expect(find.text('Let Bob\'s Pixel join Family?'), findsOneWidget);
    expect(find.text('Mom let Ann\'s phone in'), findsOneWidget);
    expect(find.text('Dad said no to Tim\'s tablet'), findsOneWidget);
    await tapKey(tester, h, 'request-reject');
    expect(h.fake.argsOf['group_join_answer']!.last, {'request': 'r1', 'approve': false});
    expect(find.text('You said no to Bob\'s Pixel'), findsOneWidget);
    await h.dispose(tester);
  });

  testWidgets('the activity list: newest first, with the time of each, for the kinds the engine logs and one it does not know', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.activity.addAll([
      activityRow(1, 'join_requested', {'name': 'Bob\'s Pixel'}),
      activityRow(2, 'join_approved', {'name': 'Bob\'s Pixel', 'by_name': 'Mom'}),
      activityRow(3, 'joined', {'name': 'Bob\'s Pixel'}),
      activityRow(4, 'left', {'name': 'Tim\'s tablet'}),
      activityRow(5, 'removed', {'name': 'Old phone', 'by_name': 'Mom'}),
      activityRow(6, 'renamed', {'old': 'Family', 'name': 'Family trip', 'by_name': 'Dad'}),
      activityRow(7, 'join_rejected', {'name': 'Eve\'s phone', 'by_name': 'Mom'}),
      activityRow(8, 'join_expired', {'name': 'Zed\'s phone'}),
      activityRow(9, 'location_seen', {}),
    ]);
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'group-activity');
    expect(g.fake.argsOf['group_activity']!.last, {'group': 'g1'});
    for (final t in [
      'Bob\'s Pixel asked to join',
      'Mom let Bob\'s Pixel in',
      'Bob\'s Pixel joined',
      'Tim\'s tablet left',
      'Mom removed Old phone',
      'Dad renamed the group from Family to Family trip',
      'Mom said no to Eve\'s phone',
      'Zed\'s phone asked to join, and nobody answered in time',
      'location seen',
    ]) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    // Newest first.
    final top = tester.getTopLeft(find.byKey(const ValueKey('activity-9'))).dy;
    expect(top, lessThan(tester.getTopLeft(find.byKey(const ValueKey('activity-1'))).dy));
    expect(find.textContaining('PM'), findsWidgets, reason: 'each line has its time');
    await g.dispose(tester);
  });

  testWidgets('a group file delete activity row opens its recorded recovery key', (tester) async {
    final g = await GroupsRig.create(tester);
    const message = 'Jo deleted guide.zim in Family · Restore it from Recently deleted';
    g.fake.add('g1', 'Family', who: family());
    g.fake.activity.add(activityRow(1, 'item_deleted', {'message': message, 'recoveryKey': 'group:held-op'}));
    String? opened;
    openRecentlyDeleted = (_, key) => opened = key;
    addTearDown(() => openRecentlyDeleted = null);
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'group-activity');
    await tapKey(tester, g, 'activity-1');
    expect(opened, 'group:held-op');
    expect(find.text(message), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('file recovery keeps linked rows and bytes when Groups is switched off', (tester) async {
    final g = await GroupsRig.create(tester, groupExchange: true);
    final engine = FileRecoveryFake(DateTime.now)
      ..hold('linked:hold', 'Linked file', 'Deleted by Tablet', bytes: 1200)
      ..hold('group:hold', 'Group file', 'Deleted by Jo · Family', bytes: 900);
    g.fake.fileRecovery = engine.call;
    await g.start(tester);
    Future<Map<String, dynamic>> list() => g.sharing.fileRecoveryCall('group_recovery_list', {'includeExpired': true});
    expect((await list())['held_bytes'], 2100);
    await tester.runAsync(() => g.sharing.setGroupsEnabled(false));
    expect(g.sharing.groupsOff, isTrue);
    final reply = await list();
    expect((reply['items'] as List).single['key'], 'linked:hold');
    expect(reply['held_bytes'], 1200);
    await g.dispose(tester);
  });

  testWidgets('a removal, a rename and an add are asked with their own words; the starter sees a waiting card with no buttons', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.joinRequests.addAll([
      {...joinRequest('r1', 'Kids\' tablet'), 'kind': 'remove', 'host_name': 'Mom'},
      {...joinRequest('r2', 'Trip'), 'kind': 'rename', 'old': 'Family', 'host_name': 'Mom'},
      {...joinRequest('r3', 'Watch'), 'kind': 'add', 'host_name': 'Mom'},
      {...joinRequest('r4', 'Old phone'), 'kind': 'remove', 'host_is_me': true},
    ]);
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('Mom wants to remove Kids\' tablet from Family'), findsOneWidget);
    expect(find.text('Mom wants to rename Family to Trip'), findsOneWidget);
    expect(find.text('Mom wants to add Watch to Family'), findsOneWidget);
    expect(find.byKey(const ValueKey('request-approve')), findsNWidgets(3), reason: 'the starter\'s own card has no buttons');
    expect(find.textContaining('You asked to remove Old phone from Family. Waiting for another member to say yes.'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('card-r1')));
    await tester.tap(find.descendant(of: find.byKey(const ValueKey('card-r1')), matching: find.byKey(const ValueKey('request-approve'))));
    await g.settle(tester);
    expect(g.fake.argsOf['group_join_answer']!.last, {'request': 'r1', 'approve': true});
    expect(find.text('You approved removing Kids\' tablet'), findsOneWidget);
    await g.dispose(tester);

    final h = await GroupsRig.create(tester);
    h.fake.add('g1', 'Family', who: family());
    h.fake.joinRequests.addAll([
      {...joinRequest('a', 'Old phone', state: 'approved', byName: 'Dad'), 'kind': 'remove'},
      {...joinRequest('b', 'Trip', state: 'rejected', byName: 'Dad'), 'kind': 'rename', 'old': 'Family'},
    ]);
    await h.start(tester);
    await show(tester, h, GroupsScreen(env: h.env));
    expect(find.text('Dad approved removing Old phone'), findsOneWidget);
    expect(find.text('Dad said no to renaming Family'), findsOneWidget);
    await h.dispose(tester);
  });

  testWidgets('Remove is offered in a group of two (done at once) and in a bigger one (the sheet says another member approves, then a waiting note)', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Pair', who: [member('me', 'Matt\'s Pixel', admin: true, me: true), member('kid', 'Kids\' tablet', admin: true)]);
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: (t, d) async => DeviceLockResult.ok));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'member-kid');
    expect(find.byKey(const ValueKey('member-remove')), findsOneWidget, reason: 'offered in a group of two');
    await tapKey(tester, g, 'member-remove');
    expect(find.byKey(const ValueKey('remove-note')), findsOneWidget);
    expect(find.textContaining('Another member has to say yes'), findsNothing, reason: 'nobody else to approve in a pair');
    expect(find.textContaining('You are the only two members. Removing Kids\' tablet takes effect when you unlock.'), findsOneWidget);
    await tapKey(tester, g, 'remove-confirm');
    expect(g.fake.argsOf['group_remove']!.last, {'group': 'g1', 'dev': 'kid'});
    expect(find.text('Kids\' tablet'), findsNothing, reason: 'removed at once');
    await g.dispose(tester);

    final h = await GroupsRig.create(tester);
    h.fake.add('g1', 'Family', who: [member('me', 'Matt\'s Pixel', admin: true, me: true), member('mom', 'Mom\'s phone', admin: true), member('kid', 'Kids\' tablet', admin: true)]);
    h.fake.changeWaits = true;
    await h.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: (t, d) async => DeviceLockResult.ok));
    await show(tester, h, GroupPage(env: h.env, groupId: 'g1'));
    await tapKey(tester, h, 'member-kid');
    await tapKey(tester, h, 'member-remove');
    expect(find.textContaining('Another member has to say yes before it happens.'), findsOneWidget);
    await tapKey(tester, h, 'remove-confirm');
    expect(find.text('Asked the other members to approve removing Kids\' tablet.'), findsOneWidget);
    expect(find.text('Kids\' tablet'), findsOneWidget, reason: 'still a member until someone approves');
    await h.dispose(tester);
  });

  testWidgets('Rename group: the row, the name field (64 bytes), alone at once, with others a request', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Solo');
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'rename-group');
    expect(find.byKey(const ValueKey('rename-field')), findsOneWidget);
    expect(find.byKey(const ValueKey('rename-note')), findsNothing, reason: 'alone: nobody to approve');
    await tester.enterText(find.byKey(const ValueKey('rename-field')), 'é' * 40);
    await tester.pump();
    expect(find.text('That name is too long.'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('rename-save'))).onPressed, isNull);
    await tester.enterText(find.byKey(const ValueKey('rename-field')), 'Solo trip');
    await tester.pump();
    await tapKey(tester, g, 'rename-save');
    expect(g.fake.argsOf['group_rename']!.last, {'group': 'g1', 'name': 'Solo trip'});
    expect(find.text('Solo trip'), findsWidgets);
    await g.dispose(tester);

    final h = await GroupsRig.create(tester);
    h.fake.add('g1', 'Family', who: family());
    h.fake.changeWaits = true;
    await h.start(tester);
    await show(tester, h, GroupPage(env: h.env, groupId: 'g1'));
    await tapKey(tester, h, 'rename-group');
    expect(find.byKey(const ValueKey('rename-note')), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('rename-field')), 'Trip');
    await tester.pump();
    await tapKey(tester, h, 'rename-save');
    expect(find.text('Asked the other members to approve renaming the group.'), findsOneWidget);
    await h.dispose(tester);
  });

  testWidgets('a Nearby invite that another member has to approve leads to the waiting page, then the group', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.invites.add({'invite': 'inv1', 'group': 'g9', 'name': 'Family', 'members': 4, 'from': 'Matt\'s Pixel', 'words': ['maple', 'river', 'lamp'], 'expires': DateTime.now().millisecondsSinceEpoch + 100000});
    g.fake.changeWaits = true;
    await g.start(tester);
    await show(tester, g, GroupInviteGate(env: g.env, child: SharingPage(sharing: g.sharing, groups: g.env)));
    await tapKey(tester, g, 'words-ok');
    await g.settle(tester);
    expect(find.byKey(const ValueKey('join-waiting')), findsOneWidget);
    expect(find.textContaining('Ask someone in Family to open Cache and tap Approve. You can close this page'), findsOneWidget);
    await letIn(tester, g);
    expect(find.byKey(const ValueKey('share-switch')), findsOneWidget);
    await g.dispose(tester);
  });
}

const _shareKinds = ['maps', 'library', 'models', 'videos', 'notebooks', 'settings', 'api_keys'];

class _SharingGroupsFake extends GroupsFake {
  final inventory = <String, List<Map<String, Object>>>{
    'models': [
      _item('valley', 'Valley', 1024),
      _item('ridge', 'Ridge', 2048),
      _item('other-group', 'From Camping', 4096, automatic: false),
      _item('linked', 'From Linked', 8192, automatic: false),
    ],
    'notebooks': [
      _item('journal', 'Journal', 256, private: true),
      _item('places', 'Saved Places', 512, places: true),
      _item('camp', 'Camp log', 1024),
    ],
  };

  static Map<String, Object> _item(String id, String name, int size, {
    bool automatic = true, bool private = false, bool places = false,
  }) => {'id': id, 'name': name, 'size': size, 'automatic': automatic, 'private': private, 'saved_places': places};

  final drafts = <(String, String), Map<String, Object?>>{};
  final generations = <(String, String), int>{};
  final writes = <(String, Map<String, Object?>)>[];
  bool notebooksAvailable = true;
  String notebookPreviewError = 'notebooks_unconfigured';
  bool staleNextCommit = false;
  bool rejectUnknownItems = false;
  Future<void> Function(String, Map<String, Object?>)? beforeChoice;
  int _preview = 0;
  final preferencePreviews = <Map<String, Object?>>[];
  static const fieldNames = ['appearance.theme', 'weather.sources'];
  static const apiKeyNames = ['live.key.forecast', 'search.kagi.key'];
  static const unrenderedValue = 'fixture value outside the preview schema';

  Map<String, Object?> _draft(String group, String kind) => drafts[(group, kind)] ?? {'enabled': false};
  String _generation(String group, String kind) => '${generations[(group, kind)] ?? 0}';

  String _mode(String group) {
    final draft = _draft(group, 'settings');
    return draft['enabled'] == true ? draft['settings_mode'] as String : 'Off';
  }

  Set<String> _directions(Object? mode) => switch (mode) {
    'Match' => {'send', 'take'},
    'SendMine' => {'send'},
    'TakeTheirs' => {'take'},
    _ => {},
  };

  List<Map<String, Object>> _rows(String kind, Map draft) => [
    for (final row in inventory[kind] ?? const [])
      _row(kind, row, draft),
  ];

  Map<String, Object> _row(String kind, Map<String, Object> item, Map draft) {
    final id = item['id'];
    final choice = (draft['items'] as Map?)?[id];
    final privateIncluded = (draft['include_private'] as List?)?.contains(id) ?? false;
    final selected = draft['enabled'] == true && choice != false &&
        (item['private'] == true ? privateIncluded : choice == true || item['automatic'] == true);
    return {
      ...item,
      'size_estimated': kind == 'notebooks',
      'private_included': privateIncluded,
      'selected': selected,
      'would_send': selected,
    };
  }

  Map<String, dynamic> _state(String group) => {
    'group': group,
    'roster_version': 1,
    'kinds': [
      for (final kind in _shareKinds)
        {
          'kind': kind,
          'enabled': _draft(group, kind)['enabled'],
          'selection_generation': _generation(group, kind),
          'inventory_available': kind != 'notebooks' || notebooksAvailable,
          'items': [
            if (kind != 'notebooks' || notebooksAvailable)
              ..._rows(kind, _draft(group, kind)).where((row) => row['selected'] == true),
          ],
          'item_choices': _draft(group, kind)['items'] ?? <String, bool>{},
          'include_private': _draft(group, kind)['include_private'] ?? <String>[],
          'settings_mode': _draft(group, kind)['settings_mode'] ?? 'Off',
          'settings': _draft(group, kind)['settings'] ?? <String>[],
          'key_names': _draft(group, kind)['key_names'] ?? <String>[],
        },
    ],
  };

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) async {
    if (method.startsWith('group_share_')) await beforeChoice?.call(method, args);
    switch (method) {
      case 'group_snapshot':
      case 'group_changes_since':
        return {'enabled': true, 'state': 'unavailable'};
      case 'group_preference_status':
        return {'enabled': true};
      case 'group_preference_inventory':
        return {'ok': true};
      case 'group_settings_preview':
        preferencePreviews.add(Map.of(args));
        final group = args['group'] as String;
        final mode = args['mode'] ?? _mode(group);
        final sends = _directions(mode).contains('send');
        final fields = args['fields'] as List? ?? _draft(group, 'settings')['settings'] as List? ?? const [];
        final keys = args['key_names'] as List? ?? _draft(group, 'api_keys')['key_names'] as List? ?? const [];
        return {
          'enabled': true, 'mode': _mode(group), 'preview_mode': mode,
          'available_fields': fieldNames, 'available_key_names': apiKeyNames,
          'fields': [if (sends) ...fieldNames.where(fields.contains)],
          'key_names': [if (sends) ...apiKeyNames.where(keys.contains)],
          'value': unrenderedValue,
        };
      case 'group_share_state':
        return _state(args['group'] as String);
      case 'group_share_preview':
        final group = args['group'] as String;
        final kind = args['kind'] as String;
        final draft = args['draft'] as Map;
        if (draft['remove_key'] != null &&
            (kind != 'api_keys' || draft['enabled'] == true)) {
          throw const CacheSearchException('invalid_draft', 'Invalid share choices');
        }
        if (kind == 'notebooks' && !notebooksAvailable && draft['enabled'] == true) {
          throw CacheSearchException(notebookPreviewError, 'Notebook inventory read failed');
        }
        final rows = _rows(kind, draft);
        final outgoing = rows.where((row) => row['would_send'] == true);
        final prior = _draft(group, kind);
        bool added(String field) => (draft[field] as List? ?? const []).any((name) => !(prior[field] as List? ?? const []).contains(name));
        final selected = _rows(kind, _draft(group, kind)).where((row) => row['selected'] == true).map((row) => row['id']).toSet();
        return {
          'group': group, 'kind': kind, 'enabled': draft['enabled'], 'roster_version': 1,
          'selection_generation': _generation(group, kind),
          'items': rows, 'total_bytes': outgoing.fold(0, (int sum, row) => sum + (row['size'] as int)),
          'new_items_included': draft['enabled'],
          'places_warning': outgoing.any((row) => row['saved_places'] == true),
          'widening': draft['enabled'] == true &&
              (prior['enabled'] == false || outgoing.any((row) => !selected.contains(row['id'])) ||
                  !_directions(prior['settings_mode']).containsAll(_directions(draft['settings_mode'])) ||
                  added('settings') || added('key_names')),
          'preview': 'preview-${++_preview}',
        };
      case 'group_share_commit':
      case 'group_share_narrow':
        writes.add((method, args));
        final group = args['group'] as String;
        final kind = args['kind'] as String;
        if (method == 'group_share_commit' && staleNextCommit) {
          staleNextCommit = false;
          inventory[kind]?.add(_item('replacement', 'New on this device', 4096));
          generations.update((group, kind), (old) => old + 1, ifAbsent: () => 1);
          throw const CacheSearchException('stale', 'Preview again');
        }
        if (method == 'group_share_narrow' && (args['draft'] as Map)['enabled'] == true) {
          expect(args['selection_generation'], _generation(group, kind));
        }
        final proposed = (args['draft'] as Map).cast<String, Object?>();
        final saved = _draft(group, kind);
        final edits = proposed['items'] as Map? ?? {};
        if (rejectUnknownItems && edits.entries.any((entry) =>
            (saved['items'] as Map?)?[entry.key] != entry.value &&
            !inventory[kind]!.any((row) => row['id'] == entry.key))) {
          throw const CacheSearchException('unknown_item', 'Item removed');
        }
        drafts[(group, kind)] = proposed['enabled'] == true ? proposed : {
          ...saved,
          'enabled': false,
          if (proposed['remove_key'] case final String removed)
            'key_names': (saved['key_names'] as List? ?? []).where((name) => name != removed).toList(),
        };
        generations.update((group, kind), (old) => old + 1, ifAbsent: () => 1);
        return _state(group);
      default:
        return super.call(method, args);
    }
  }
}

void _sharingChoices() {
  const add = 'group-share-add';
  Finder byKey(String key) => find.byKey(ValueKey(key));
  bool ticked(WidgetTester tester, String id) => tester.widget<Checkbox>(byKey('group-share-tick-$id')).value!;

  Future<({GroupsRig rig, _SharingGroupsFake engine})> setup(
    WidgetTester tester, {
    Future<DeviceLockResult> Function(String, String)? confirm,
    bool notebooksAvailable = true,
  }) async {
    final engine = _SharingGroupsFake()..notebooksAvailable = notebooksAvailable;
    engine.add('g1', 'Family', who: family());
    final rig = await GroupsRig.create(tester, fake: engine, groupExchange: true);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 1900);
    final settings = SettingsSync(
      sharing: rig.sharing,
      settings: [
        for (final (key, label, group) in [
          ('appearance.theme', 'Theme', SettingsGroupId.appearance),
          ('weather.sources', 'Weather sources', SettingsGroupId.weather),
        ])
          SyncedSetting(key: key, label: label, group: group, listenable: rig.sharing,
              read: () => fail('The preview may not read setting values'), write: (_) async => false),
      ],
      keys: () => [
        const SyncedKey(name: 'search.kagi.key', label: 'Kagi', read: _keyValueRead),
      ],
      storeKey: (_, _) async => false,
      dir: () async => null,
    );
    addTearDown(settings.dispose);
    await rig.start(tester, makeEnv: (groups) => GroupsEnv(groups: groups, confirmLock: confirm, settingsSync: settings));
    return (rig: rig, engine: engine);
  }

  testWidgets('each file kind previews, adds once, and narrows without changing location', (tester) async {
    final (:rig, :engine) = await setup(tester, confirm: (_, _) async => DeviceLockResult.ok);
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    for (final kind in _shareKinds.take(5)) {
      await tapKey(tester, rig, 'group-share-switch-$kind');
      expect(byKey(add), findsOneWidget, reason: '$kind has a preview and one Add action');
      expect(engine.writes.lastOrNull?.$1, isNot('group_share_commit'), reason: '$kind preview is read-only');
      await tapKey(tester, rig, add);
      expect(engine.writes.last.$1, 'group_share_commit', reason: '$kind Add commits the preview');
      expect((engine.writes.last.$2['draft'] as Map)['enabled'], true);
      await tapKey(tester, rig, 'group-share-switch-$kind');
      expect(engine.writes.last.$1, 'group_share_narrow', reason: '$kind switches off without another preview');
      expect((engine.writes.last.$2['draft'] as Map)['enabled'], false);
    }
    expect(engine.calls.where((call) => call == 'group_set_location'), isEmpty);
    await rig.dispose(tester);
  });

  testWidgets('group preferences preview all Settings directions and narrow immediately', (tester) async {
    var prompts = 0;
    final (:rig, :engine) = await setup(tester, confirm: (_, _) async {
      prompts++;
      return DeviceLockResult.ok;
    });
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    await tapKey(tester, rig, 'group-share-switch-settings');
    for (final label in ['Match', 'Send mine', 'Take theirs', 'Off']) {
      expect(find.text(label), findsWidgets);
    }
    await tapKey(tester, rig, 'group-setting-mode-Match');
    expect(ticked(tester, 'appearance.theme'), isTrue);
    expect(ticked(tester, 'weather.sources'), isTrue);
    expect(find.textContaining('Send 2 settings'), findsOneWidget);
    expect(engine.writes, isEmpty);
    expect(engine.preferencePreviews.last['mode'], 'Match');
    await tapKey(tester, rig, add);
    expect(engine.writes.single.$1, 'group_share_commit');
    expect(prompts, 1);

    await tapKey(tester, rig, 'group-share-tick-weather.sources');
    expect(engine.writes.last.$1, 'group_share_narrow');
    await tapKey(tester, rig, 'group-setting-mode-TakeTheirs');
    expect(engine.writes.last.$1, 'group_share_narrow');
    await tapKey(tester, rig, 'group-setting-mode-SendMine');
    expect(byKey(add), findsOneWidget);
    expect(engine.writes, hasLength(3));
    expect(prompts, 1);
    await tapKey(tester, rig, add);
    expect(engine.writes.last.$1, 'group_share_commit');
    expect(prompts, 2);
    await tapKey(tester, rig, 'group-setting-mode-Off');
    expect(engine.writes.last.$1, 'group_share_narrow');
    expect(prompts, 2);
    expect(engine.writes.every((write) => write.$2['group'] == 'g1'), isTrue);
    await rig.dispose(tester);
  });

  testWidgets('group preferences preview key names and require both sending and an individual tick', (tester) async {
    var prompts = 0;
    final (:rig, :engine) = await setup(tester, confirm: (_, _) async {
      prompts++;
      return DeviceLockResult.ok;
    });
    engine.drafts[('g1', 'settings')] = {'enabled': true, 'settings_mode': 'TakeTheirs'};
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    await tapKey(tester, rig, 'group-share-api_keys');
    expect(find.text('Kagi'), findsOneWidget);
    expect(find.text(_SharingGroupsFake.unrenderedValue), findsNothing);
    expect(tester.widget<Checkbox>(byKey('group-share-tick-search.kagi.key')).onChanged, isNull);
    expect(byKey(add), findsNothing);
    expect(engine.writes, isEmpty);

    await tapKey(tester, rig, 'group-share-settings');
    await tapKey(tester, rig, 'group-setting-mode-Match');
    await tapKey(tester, rig, add);
    await tapKey(tester, rig, 'group-share-switch-api_keys');
    expect(ticked(tester, 'live.key.forecast'), isFalse);
    expect(ticked(tester, 'search.kagi.key'), isFalse);
    expect(byKey(add), findsNothing);
    await tapKey(tester, rig, 'group-share-tick-search.kagi.key');
    expect(find.text('1 API key to send to Family'), findsOneWidget);
    expect(engine.preferencePreviews.last['key_names'], ['search.kagi.key']);
    expect(engine.writes, hasLength(1));
    expect(prompts, 1);
    await tapKey(tester, rig, add);
    expect((engine.writes.last.$2['draft'] as Map)['key_names'], ['search.kagi.key']);
    expect(prompts, 2);
    await tapKey(tester, rig, 'group-share-tick-search.kagi.key');
    expect(engine.writes.last.$1, 'group_share_narrow');
    expect((engine.writes.last.$2['draft'] as Map)['enabled'], false);
    expect(engine.drafts[('g1', 'api_keys')]!['key_names'], isEmpty);
    expect(tester.widget<Switch>(byKey('group-share-switch-api_keys')).value, isFalse);
    expect(prompts, 2);
    expect(engine.calls.where((method) => method == 'set_link' || method == 'set_secrets'), isEmpty);
    expect(find.text(_SharingGroupsFake.unrenderedValue), findsNothing);
    await rig.dispose(tester);
  });

  testWidgets('A3 residual an unticked draft key does not block the next tick', (tester) async {
    final (:rig, :engine) = await setup(tester, confirm: (_, _) async => DeviceLockResult.ok);
    engine.drafts[('g1', 'settings')] = {'enabled': true, 'settings_mode': 'SendMine'};
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    await tapKey(tester, rig, 'group-share-api_keys');
    await tapKey(tester, rig, 'group-share-tick-search.kagi.key');
    await tapKey(tester, rig, 'group-share-tick-search.kagi.key');
    expect(ticked(tester, 'search.kagi.key'), isFalse);
    expect(byKey(add), findsNothing);
    await tapKey(tester, rig, 'group-share-tick-live.key.forecast');
    expect(find.text('Sharing choices are unavailable.'), findsNothing);
    expect(ticked(tester, 'live.key.forecast'), isTrue);
    expect(byKey(add), findsOneWidget);
    expect(engine.writes, isEmpty);
    await tapKey(tester, rig, add);
    final committed = engine.writes.single.$2['draft'] as Map;
    expect(committed['remove_key'], isNull);
    expect(committed['key_names'], ['live.key.forecast']);
    await rig.dispose(tester);
  });

  testWidgets('A3 residual a rebased draft drops an applied key removal', (tester) async {
    final (:rig, :engine) = await setup(tester, confirm: (_, _) async => DeviceLockResult.ok);
    engine.drafts[('g1', 'settings')] = {'enabled': true, 'settings_mode': 'SendMine'};
    engine.drafts[('g1', 'api_keys')] = {'enabled': true, 'key_names': ['search.kagi.key']};
    final previews = <Map>[];
    engine.beforeChoice = (method, args) async {
      if (method == 'group_share_preview' && args['kind'] == 'api_keys') {
        previews.add(args['draft'] as Map);
      }
    };
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    await tapKey(tester, rig, 'group-share-api_keys');
    await tapKey(tester, rig, 'group-share-tick-live.key.forecast');
    engine.generations[('g1', 'api_keys')] = 1;
    await tapKey(tester, rig, 'group-share-tick-live.key.forecast');
    await tapKey(tester, rig, add);
    expect(find.text('Sharing changed. Review the updated choices before adding.'), findsOneWidget);
    expect(engine.writes, isEmpty);

    // The replacement is pending, with the saved key as its only tick.
    await tapKey(tester, rig, 'group-share-tick-search.kagi.key');
    final removal = engine.writes.single;
    expect(removal.$1, 'group_share_narrow');
    expect((removal.$2['draft'] as Map)['remove_key'], 'search.kagi.key');
    expect(previews.last['enabled'], isFalse);
    expect(previews.last['remove_key'], isNull);
    expect(byKey(add), findsNothing);
    await tapKey(tester, rig, 'group-share-tick-live.key.forecast');
    expect(ticked(tester, 'live.key.forecast'), isTrue);
    expect(engine.writes, hasLength(1));
    await tapKey(tester, rig, add);
    expect((engine.writes.last.$2['draft'] as Map)['key_names'], ['live.key.forecast']);
    await rig.dispose(tester);
  });

  testWidgets('group file choices start Off and enable with one Add after a read-only preview', (tester) async {
    final owner = Completer<DeviceLockResult>();
    var prompts = 0;
    final (:rig, :engine) = await setup(tester, confirm: (_, _) {
      prompts++;
      return owner.future;
    });
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    for (final kind in _shareKinds.take(5)) {
      expect(tester.widget<Switch>(byKey('group-share-switch-$kind')).value, isFalse);
    }
    expect(byKey(add), findsNothing);
    expect(find.text("Off. You're not sending your location to Family."), findsOneWidget);

    await tapKey(tester, rig, 'group-share-switch-models');
    expect(find.text('Valley'), findsOneWidget);
    expect(find.text('Ridge'), findsOneWidget);
    expect(find.textContaining('2 items to send to Family'), findsOneWidget);
    expect(find.textContaining('3 KB'), findsOneWidget);
    expect(ticked(tester, 'valley'), isTrue);
    expect(ticked(tester, 'other-group'), isFalse);
    expect(ticked(tester, 'linked'), isFalse);
    expect(find.text('From Camping'), findsOneWidget);
    expect(find.text('From Linked'), findsOneWidget);
    expect(engine.writes, isEmpty);
    expect(prompts, 0);

    await tester.ensureVisible(byKey(add));
    await tester.tap(byKey(add));
    await tester.tap(byKey(add));
    await rig.settle(tester);
    expect(prompts, 1);
    expect(engine.writes, isEmpty);
    owner.complete(DeviceLockResult.ok);
    await rig.settle(tester);
    expect(engine.writes.single.$1, 'group_share_commit');
    expect(engine.writes.single.$2['owner_checked'], isTrue);
    expect(byKey(add), findsNothing);
    expect(engine.calls.where((call) => call == 'group_set_location'), isEmpty);

    await tapKey(tester, rig, 'group-share-tick-valley');
    expect(engine.writes.last.$1, 'group_share_narrow');
    expect(ticked(tester, 'valley'), isFalse);
    expect(byKey(add), findsNothing);
    await tapKey(tester, rig, 'group-share-switch-models');
    expect(engine.writes.where((write) => write.$1 == 'group_share_narrow'), hasLength(2));
    expect(prompts, 1);
    await rig.dispose(tester);
  });

  testWidgets('private notebooks and Places use the Notebook preview and a separate item tick', (tester) async {
    final (:rig, :engine) = await setup(tester, confirm: (_, _) async => DeviceLockResult.ok);
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    await tapKey(tester, rig, 'group-share-notebooks');
    expect(ticked(tester, 'places'), isFalse);
    expect(ticked(tester, 'journal'), isFalse);
    await tapKey(tester, rig, 'group-share-tick-journal');
    expect(ticked(tester, 'journal'), isTrue);
    expect(ticked(tester, 'places'), isFalse);
    expect(ticked(tester, 'camp'), isFalse);
    expect(find.textContaining('1 item to send to Family'), findsOneWidget);
    expect(find.textContaining('Private', findRichText: true), findsWidgets);
    expect(engine.writes, isEmpty);
    await tapKey(tester, rig, add);
    expect((engine.writes.single.$2['draft'] as Map)['include_private'], ['journal']);
    await tapKey(tester, rig, 'group-share-tick-places');
    expect(
      find.text("Places: your saved places will be merged with Family's, and anyone in Family can change or delete them."),
      findsOneWidget,
    );
    expect(find.textContaining('2 items to send to Family'), findsOneWidget);
    expect(engine.writes, hasLength(1));
    await rig.dispose(tester);
  });

  testWidgets('missing Notebook inventory says no notebooks yet and Off still works', (tester) async {
    final (:rig, :engine) = await setup(tester, notebooksAvailable: false);
    engine.drafts[('g1', 'notebooks')] = {'enabled': true};
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    await tapKey(tester, rig, 'group-share-notebooks');
    expect(find.text('No notebooks yet.'), findsOneWidget);
    expect(find.textContaining('unavailable'), findsNothing);
    await tapKey(tester, rig, 'group-share-switch-notebooks');
    expect(engine.writes.single.$1, 'group_share_narrow');
    expect((engine.writes.single.$2['draft'] as Map)['enabled'], false);
    await rig.dispose(tester);
  });

  testWidgets('A3 fix a Notebook bridge failure is unavailable', (tester) async {
    final (:rig, :engine) = await setup(tester, notebooksAvailable: false);
    engine.notebookPreviewError = 'unavailable';
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    await tapKey(tester, rig, 'group-share-notebooks');
    expect(find.text('Sharing choices are unavailable.'), findsOneWidget);
    expect(find.text('No notebooks yet.'), findsNothing);
    await rig.dispose(tester);
  });

  testWidgets('A3 fix Off applies after a saved item disappears', (tester) async {
    final (:rig, :engine) = await setup(tester);
    engine.rejectUnknownItems = true;
    engine.drafts[('g1', 'models')] = {'enabled': true, 'items': {'valley': false}};
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    engine.drafts[('g1', 'models')] = {'enabled': true, 'items': {'ridge': false}};
    engine.inventory['models']!.removeWhere((row) => row['id'] == 'valley');
    await tapKey(tester, rig, 'group-share-switch-models');
    expect(engine.writes.single.$1, 'group_share_narrow');
    expect((engine.writes.single.$2['draft'] as Map)['items'], anyOf(isNull, isEmpty));
    expect(engine.drafts[('g1', 'models')]!['enabled'], false);
    expect(tester.widget<Switch>(byKey('group-share-switch-models')).value, isFalse);
    await rig.dispose(tester);
  });

  for (final refusal in ['unknown_item', 'not_member']) {
    testWidgets('A3 fix $refusal refreshes visible choices', (tester) async {
      final (:rig, :engine) = await setup(tester);
      engine.drafts[('g1', 'models')] = {'enabled': true};
      await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
      var reads = 0;
      var previewRefused = false;
      engine.beforeChoice = (method, _) async {
        if (method == 'group_share_preview') {
          previewRefused = true;
          engine.drafts[('g1', 'models')] = {'enabled': false};
          throw CacheSearchException(refusal, 'The choices changed');
        }
        if (method == 'group_share_state' && previewRefused) {
          reads++;
          if (refusal == 'not_member') throw const CacheSearchException('not_member', 'Group left');
        }
      };
      await tapKey(tester, rig, 'group-share-models');
      expect(reads, 1);
      expect(tester.widget<Switch>(byKey('group-share-switch-models')).value, isFalse);
      expect(tester.widget<Switch>(byKey('group-share-switch-models')).onChanged,
          refusal == 'not_member' ? isNull : isNotNull);
      expect(byKey(add), findsNothing);
      await rig.dispose(tester);
    });

    testWidgets('A3 fix $refusal during a narrow refreshes visible choices', (tester) async {
      final (:rig, :engine) = await setup(tester);
      engine.drafts[('g1', 'models')] = {'enabled': true};
      await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
      await tapKey(tester, rig, 'group-share-models');
      var refused = false;
      var reads = 0;
      engine.beforeChoice = (method, _) async {
        if (method == 'group_share_narrow') {
          refused = true;
          engine.drafts[('g1', 'models')] = {'enabled': false};
          throw CacheSearchException(refusal, 'The choices changed');
        }
        if (refused && method == 'group_share_state') {
          reads++;
          if (refusal == 'not_member') throw const CacheSearchException('not_member', 'Group left');
        }
      };
      await tapKey(tester, rig, 'group-share-tick-valley');
      expect(reads, 1);
      expect(tester.widget<Switch>(byKey('group-share-switch-models')).value, isFalse);
      expect(tester.widget<Switch>(byKey('group-share-switch-models')).onChanged,
          refusal == 'not_member' ? isNull : isNotNull);
      expect(byKey(add), findsNothing);
      await rig.dispose(tester);
    });
  }

  testWidgets('A3 fix opening a stale row shows one snapshot', (tester) async {
    final (:rig, :engine) = await setup(tester);
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    engine.drafts[('g1', 'models')] = {'enabled': true, 'items': {'valley': false}};
    engine.generations[('g1', 'models')] = 1;
    await tapKey(tester, rig, 'group-share-models');
    expect(tester.widget<Switch>(byKey('group-share-switch-models')).value, isTrue);
    expect(ticked(tester, 'valley'), isFalse);
    expect(ticked(tester, 'ridge'), isTrue);
    expect(byKey(add), findsNothing);
    await rig.dispose(tester);
  });

  testWidgets('a stale commit replaces the preview and waits for another Add', (tester) async {
    var prompts = 0;
    final (:rig, :engine) = await setup(tester, confirm: (_, _) async {
      prompts++;
      return DeviceLockResult.ok;
    });
    engine.staleNextCommit = true;
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    await tapKey(tester, rig, 'group-share-switch-models');
    await tapKey(tester, rig, add);
    expect(find.text('New on this device'), findsOneWidget);
    expect(find.textContaining('3 items to send to Family'), findsOneWidget);
    expect(find.text('Sharing changed. Review the updated choices before adding.'), findsOneWidget);
    expect(engine.writes, hasLength(1));
    expect(prompts, 1);
    await tapKey(tester, rig, add);
    expect(engine.writes, hasLength(2));
    expect(engine.writes.last.$2['preview'], isNot(engine.writes.first.$2['preview']));
    expect(prompts, 2);
    expect(byKey(add), findsNothing);
    await rig.dispose(tester);
  });

  for (final kind in ['settings', 'api_keys']) {
    final settings = kind == 'settings';
    testWidgets('A3 fix $kind retains an owner-cancelled draft and reviews a stale replacement', (tester) async {
      var prompts = 0;
      final (:rig, :engine) = await setup(tester, confirm: (_, _) async {
        return ++prompts == 1 ? DeviceLockResult.cancelled : DeviceLockResult.ok;
      });
      if (!settings) {
        engine.drafts[('g1', 'settings')] = {'enabled': true, 'settings_mode': 'SendMine'};
      }
      await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
      await tapKey(tester, rig, 'group-share-$kind');
      await tapKey(tester, rig, settings ? 'group-setting-mode-SendMine' : 'group-share-tick-search.kagi.key');
      final tick = settings ? 'appearance.theme' : 'search.kagi.key';
      expect(ticked(tester, tick), isTrue);
      await tapKey(tester, rig, add);
      expect(byKey(add), findsOneWidget);
      expect(ticked(tester, tick), isTrue);
      expect(engine.writes, isEmpty);
      engine.staleNextCommit = true;
      await tapKey(tester, rig, add);
      expect(byKey(add), findsOneWidget);
      expect(ticked(tester, tick), isTrue);
      expect(find.text('Sharing changed. Review the updated choices before adding.'), findsOneWidget);
      expect(engine.writes, hasLength(1));
      await tapKey(tester, rig, add);
      expect(engine.writes, hasLength(2));
      expect(engine.writes.last.$2['preview'], isNot(engine.writes.first.$2['preview']));
      expect(prompts, 3);
      expect(byKey(add), findsNothing);
      await rig.dispose(tester);
    });
  }

  for (final changeMode in [false, true]) {
    for (final stale in [false, true]) {
      testWidgets('A3 fix ${stale ? 'stale' : 'current'} preference rebase while narrowing a ${changeMode ? 'mode' : 'tick'}', (tester) async {
        var prompts = 0;
        final (:rig, :engine) = await setup(tester, confirm: (_, _) async {
          prompts++;
          return DeviceLockResult.ok;
        });
        engine.drafts[('g1', 'settings')] = {
          'enabled': true,
          'settings_mode': changeMode ? 'Match' : 'SendMine',
          'settings': ['appearance.theme'],
        };
        await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
        await tapKey(tester, rig, 'group-share-settings');
        await tapKey(tester, rig, changeMode ? 'group-share-tick-weather.sources' : 'group-setting-mode-Match');
        expect(byKey(add), findsOneWidget);
        if (stale) engine.generations[('g1', 'settings')] = 1;
        await tapKey(tester, rig, changeMode ? 'group-setting-mode-SendMine' : 'group-share-tick-appearance.theme');
        expect(byKey(add), findsOneWidget);
        expect(prompts, 0);
        expect(engine.writes.map((write) => write.$1), stale ? isEmpty : ['group_share_narrow']);
        expect(ticked(tester, 'appearance.theme'), changeMode);
        expect(ticked(tester, 'weather.sources'), changeMode);
        expect(engine.preferencePreviews.last['mode'], changeMode ? 'SendMine' : 'Match');
        await tapKey(tester, rig, add);
        expect(prompts, 1);
        expect(engine.writes.last.$1, 'group_share_commit');
        expect(engine.drafts[('g1', 'settings')]!['settings'],
            changeMode ? ['appearance.theme', 'weather.sources'] : isEmpty);
        expect(byKey(add), findsNothing);
        await rig.dispose(tester);
      });
    }
  }

  testWidgets('Add works after a screen lock is set following an initial refusal', (tester) async {
    const channel = MethodChannel('co.cache/device_lock');
    final messenger = tester.binding.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    var hasLock = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'available');
      return hasLock;
    });
    var prompts = 0;
    final (:rig, :engine) = await setup(tester, confirm: (_, _) async {
      prompts++;
      return hasLock ? DeviceLockResult.ok : DeviceLockResult.none;
    });
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    await tapKey(tester, rig, 'group-share-switch-models');
    await tapKey(tester, rig, add);
    expect(engine.writes, isEmpty);
    expect(prompts, 1);
    expect(byKey(add), findsOneWidget);
    expect(ticked(tester, 'ridge'), isTrue);
    hasLock = true;
    await tapKey(tester, rig, add);
    expect(prompts, 2);
    expect(engine.writes.single.$1, 'group_share_commit');
    await rig.dispose(tester);
  });

  testWidgets('A3 fix reopening a row clears a resolved screen lock notice', (tester) async {
    const channel = MethodChannel('co.cache/device_lock');
    final messenger = tester.binding.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    var hasLock = false;
    messenger.setMockMethodCallHandler(channel, (_) async => hasLock);
    final (:rig, :engine) = await setup(tester, confirm: (_, _) async => DeviceLockResult.none);
    await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
    await tapKey(tester, rig, 'group-share-switch-models');
    await tapKey(tester, rig, add);
    expect(find.text('Set a screen lock to widen sharing.'), findsOneWidget);
    await tapKey(tester, rig, 'group-share-maps');
    hasLock = true;
    await tapKey(tester, rig, 'group-share-models');
    await tapKey(tester, rig, 'group-share-tick-ridge');
    expect(find.text('Set a screen lock to widen sharing.'), findsNothing);
    expect(byKey(add), findsOneWidget);
    expect(engine.writes, isEmpty);
    await rig.dispose(tester);
  });

  for (final busy in [false, true]) {
    testWidgets('A3 residual Add keeps its draft when ${busy ? 'busy' : 'unavailable'}', (tester) async {
      var prompts = 0;
      final (:rig, :engine) = await setup(tester, confirm: (_, _) async {
        prompts++;
        return DeviceLockResult.ok;
      });
      await show(tester, rig, GroupPage(env: rig.env, groupId: 'g1'));
      await tapKey(tester, rig, 'group-share-switch-models');
      final submitted = <Object?>[];
      engine.beforeChoice = (method, args) async {
        if (method == 'group_share_commit') {
          submitted.add(args['preview']);
          if (!busy && submitted.length == 1) {
            throw const CacheSearchException('unavailable', 'Sharing temporarily unavailable');
          }
        }
      };

      final owner = Completer<OwnerProof?>();
      addTearDown(() { if (!owner.isCompleted) owner.complete(); });
      Future<GroupShareResult>? other;
      if (busy) {
        final choices = await rig.sharing.groupShareChoices('g1');
        final preview = await rig.sharing.previewGroupShare(
          'g1', GroupSyncKind.maps, GroupShareDraft(enabled: true),
          basis: choices.kinds[GroupSyncKind.maps]!,
        );
        expect(preview.widening, isTrue);
        other = rig.sharing.commitGroupShare(preview, askOwner: () => owner.future);
      }
      await tapKey(tester, rig, add);
      expect(find.text(busy ? 'Another sharing change is in progress.' : 'Sharing choices are unavailable.'), findsOneWidget);
      expect(byKey(add), findsOneWidget);
      expect(ticked(tester, 'ridge'), isTrue);
      expect(engine.writes, isEmpty);
      expect(prompts, busy ? 0 : 1);
      owner.complete();
      await other;
      await tapKey(tester, rig, add);
      expect(engine.writes.single.$1, 'group_share_commit');
      if (!busy) expect(submitted, [submitted.first, submitted.first]);
      expect(prompts, busy ? 1 : 2);
      expect(byKey(add), findsNothing);
      await rig.dispose(tester);
    });
  }

  testWidgets('A3 fix a link page keeps the draft during a roster lookup', (tester) async {
    final (:rig, :engine) = await setup(tester);
    engine.peers.add({'id': 'iph', 'name': 'iPhone'});
    await tester.runAsync(rig.sharing.refresh);
    await show(tester, rig, SharingDevicePage(sharing: rig.sharing, peer: 'iph', groups: rig.env));
    await tapKey(tester, rig, 'share-group-g1');
    await tapKey(tester, rig, 'group-share-switch-maps');
    expect(byKey(add), findsOneWidget);
    final lookup = Completer<void>();
    var started = false;
    engine.before = (method, _) async {
      if (method == 'group_members') {
        started = true;
        await lookup.future;
      }
    };
    addTearDown(() { if (!lookup.isCompleted) lookup.complete(); });
    engine.groups.single['version'] = 2;
    engine.bump();
    await tester.runAsync(rig.sharing.refresh);
    await rig.settle(tester);
    expect(started, isTrue);
    expect(byKey(add), findsOneWidget);
    lookup.complete();
    await rig.settle(tester);
    expect(byKey(add), findsOneWidget);
    expect(engine.writes, isEmpty);
    await rig.dispose(tester);
  });

  testWidgets('A3 residual a failed roster lookup retains the draft until membership is known', (tester) async {
    final (:rig, :engine) = await setup(tester);
    engine.peers.add({'id': 'iph', 'name': 'iPhone'});
    await tester.runAsync(rig.sharing.refresh);
    await show(tester, rig, SharingDevicePage(sharing: rig.sharing, peer: 'iph', groups: rig.env));
    await tapKey(tester, rig, 'share-group-g1');
    await tapKey(tester, rig, 'group-share-switch-maps');
    expect(byKey(add), findsOneWidget);

    var denied = 0;
    engine.before = (method, _) async {
      if (method == 'group_members') {
        denied++;
        throw const CacheSearchException('unavailable', 'Roster temporarily unavailable');
      }
    };
    engine.groups.single['version'] = 2;
    engine.bump();
    await tester.runAsync(rig.sharing.refresh);
    await rig.settle(tester);
    expect(denied, greaterThan(0));
    expect(byKey('share-group-g1'), findsOneWidget);
    expect(byKey(add), findsOneWidget);
    expect(engine.writes, isEmpty);

    engine.before = null;
    engine.members['g1'] = family().where((row) => row['dev'] != 'iph').toList();
    engine.groups.single['version'] = 3;
    engine.bump();
    await tester.runAsync(rig.sharing.refresh);
    await rig.settle(tester);
    expect(byKey('share-group-g1'), findsNothing);
    expect(byKey(add), findsNothing);
    await rig.dispose(tester);
  });

  testWidgets('Sharing and a common member link show the same scoped group choices', (tester) async {
    final (:rig, :engine) = await setup(tester);
    engine.add('g2', 'Camping');
    engine.peers.add({'id': 'iph', 'name': 'iPhone'});
    await tester.runAsync(rig.sharing.refresh);
    await show(tester, rig, SharingPage(sharing: rig.sharing, groups: rig.env));
    await tapKey(tester, rig, 'share-group-g1');
    await tapKey(tester, rig, 'group-share-switch-maps');
    expect(find.textContaining('to send to Family'), findsOneWidget);
    expect(engine.writes, isEmpty);

    await show(tester, rig, SharingDevicePage(sharing: rig.sharing, peer: 'iph', groups: rig.env));
    expect(byKey('share-group-g2'), findsNothing);
    await tapKey(tester, rig, 'share-group-g1');
    await tapKey(tester, rig, 'group-share-switch-maps');
    expect(find.textContaining('to send to Family'), findsOneWidget);
    expect(engine.writes, isEmpty);
    await tapKey(tester, rig, 'group-share-settings');
    await tapKey(tester, rig, 'group-setting-mode-SendMine');
    expect(engine.preferencePreviews.last['group'], 'g1');
    expect(engine.preferencePreviews.last['mode'], 'SendMine');
    expect(engine.writes, isEmpty);
    await rig.dispose(tester);
  });

  testWidgets('a failed member lookup keeps a previously known common group visible', (tester) async {
    final (:rig, :engine) = await setup(tester);
    engine.peers.add({'id': 'iph', 'name': 'iPhone'});
    await tester.runAsync(rig.sharing.refresh);
    await show(tester, rig, SharingDevicePage(sharing: rig.sharing, peer: 'iph', groups: rig.env));
    expect(byKey('share-group-g1'), findsOneWidget);

    engine.groups.single['version'] = 2;
    engine.refuse['group_members'] = 'temporary timeout';
    engine.bump();
    await rig.env.groups.refresh();
    await rig.settle(tester);
    expect(byKey('share-group-g1'), findsOneWidget, reason: 'a temporary lookup failure keeps the previous common-group result');
    await rig.dispose(tester);
  });
}

Future<String?> _keyValueRead() async => fail('The preview may not read API key values');
