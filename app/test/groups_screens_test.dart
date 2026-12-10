import 'package:cache/groups/groups_env.dart';
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart' show LocationPermissionState;
import 'package:cache/platform/device_lock.dart';
import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/settings/location_access.dart';
import 'package:cache/sharing/nearby.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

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

List<Map<String, Object?>> family() => [
  member('me', 'Matt\'s Pixel', admin: true, me: true),
  member('iph', 'iPhone'),
  member('kid', 'Kids\' tablet'),
];

void main() {
  _always();
  _extra();
  testWidgets('the sharing page lists the groups with what the location is doing, and Join and Create', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', state: 'sharing', precision: 'exact', who: family())
      ..add('g2', 'Hunting camp');
    await g.start(tester);
    await show(tester, g, SharingPage(sharing: g.sharing, groups: g.env));
    expect(find.text('Family'), findsOneWidget);
    expect(find.text('3 devices · Sharing your location'), findsOneWidget);
    expect(find.text('1 device · Your location is off'), findsOneWidget);
    expect(find.text('Join with a code'), findsOneWidget);
    expect(find.text('Create a group'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('a group can be created: name, Create, then the page with the big Add devices button', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    await show(tester, g, SharingPage(sharing: g.sharing, groups: g.env));
    await tapKey(tester, g, 'create-group');
    expect(find.text('Create'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('group-create'))).onPressed, isNull, reason: 'no name yet');
    await tester.enterText(find.byKey(const ValueKey('group-name')), 'Family');
    await tester.pump();
    await tapKey(tester, g, 'group-create');
    expect(g.fake.argsOf['group_create']!.last, {'name': 'Family'});
    expect(find.byKey(const ValueKey('add-devices-big')), findsOneWidget, reason: 'only this device in it: the prominent action');
    expect(find.byKey(const ValueKey('add-devices-small')), findsNothing);
    expect(find.text('Off. Nobody in Family sees where you are.'), findsOneWidget);
    expect(find.text('Matt\'s Pixel (this device)').evaluate().isEmpty, isTrue, reason: 'this device is called what the engine calls it');
    expect(find.text('Test phone (this device)'), findsOneWidget);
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

  testWidgets('the group page: your location on top, members with one vocabulary, + Add for admins, Leave', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', state: 'sharing', precision: 'exact', who: family())
      ..positions['g1'] = [
        position('iph', 'iPhone', at: DateTime.now().subtract(const Duration(minutes: 2))),
        position('kid', 'Kids\' tablet', state: 'last_known', at: DateTime(2026, 12, 9, 13, 5)),
      ];
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('YOUR LOCATION'), findsOneWidget);
    expect(find.text('Exact'), findsOneWidget);
    expect(find.text('Approximate'), findsOneWidget);
    expect(find.text('1 hour'), findsOneWidget);
    expect(find.text('Until tomorrow'), findsOneWidget);
    expect(find.text('Stop'), findsOneWidget);
    expect(find.text('Matt\'s Pixel (this device)'), findsOneWidget);
    expect(find.textContaining('Sharing location · 2 min ago'), findsOneWidget);
    expect(find.textContaining('Not heard from since 1:05 PM'), findsOneWidget);
    expect(find.byKey(const ValueKey('add-devices-small')), findsOneWidget);
    expect(find.byKey(const ValueKey('add-devices-big')), findsNothing, reason: 'the big button is for an empty group');
    expect(find.text('Notebooks, places, library and more are coming.'), findsOneWidget);
    expect(find.text('Leave group'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('a member who is not an admin sees the note and no Add', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', admin: false, who: [member('adm', 'Matt\'s Pixel', admin: true), member('me', 'Jake\'s phone', me: true)]);
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.byKey(const ValueKey('add-devices-small')), findsNothing);
    expect(find.text('Only admins can add devices. Admin: Matt\'s Pixel.'), findsOneWidget);
    expect(find.text('Location is off'), findsOneWidget, reason: 'this device: off by default');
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
    expect(find.text('Off. Nobody in Family sees where you are.'), findsOneWidget);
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
    expect(find.text('Only devices in Family see it.'), findsOneWidget);
    await tapKey(tester, g, 'share-switch');
    expect(g.fake.argsOf['group_set_location']!.last['on'], false);
    await g.dispose(tester);
  });

  testWidgets('joining with a code: confirm says location stays off, then the group page and the share prompt', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    await show(tester, g, SharingPage(sharing: g.sharing, groups: g.env));
    await tapKey(tester, g, 'join-with-code');
    expect(find.byKey(const ValueKey('join-confirm')), findsNothing, reason: 'no code yet');
    await tester.enterText(find.byKey(const ValueKey('join-code')), 'CACHE-AAAA-BBBB-CCCC-DDDD');
    await tester.pump();
    expect(find.text('Join this group?'), findsOneWidget);
    expect(find.text('Your location stays off until you turn it on.'), findsOneWidget);
    await tapKey(tester, g, 'join-go');
    await g.settle(tester);
    expect(g.fake.argsOf['group_join_code']!.last, {'code': 'CACHE-AAAA-BBBB-CCCC-DDDD'});
    // The group page, and over it the question.
    expect(find.byKey(const ValueKey('share-prompt-title')), findsOneWidget);
    expect(find.text('Share your location with Family?'), findsOneWidget);
    expect(find.text('Approximate (about 1 mile)'), findsOneWidget);
    expect(find.byKey(const ValueKey('add-devices-small')), findsNothing, reason: 'not an admin');
    await tapKey(tester, g, 'share-approx');
    expect(g.fake.argsOf['group_set_location']!.last, containsPair('precision', 'approx'));
    expect(g.fake.argsOf['group_set_location']!.last['on'], true);
    await g.dispose(tester);
  });

  testWidgets('Not now on the share prompt leaves the location off', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    await show(tester, g, JoinGroupPage(env: g.env, initialCode: 'CACHE-AAAA-BBBB-CCCC-DDDD'));
    await tapKey(tester, g, 'join-go');
    await tapKey(tester, g, 'share-not-now');
    expect(g.fake.calls, isNot(contains('group_set_location')));
    expect(find.text('Location is off'), findsOneWidget);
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

  testWidgets('the invite code page shows the code, the QR and the 15 minutes', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    await show(tester, g, InviteCodePage(env: g.env, groupId: 'g1'));
    expect(g.fake.argsOf['group_invite_code']!.last, {'group': 'g1'});
    expect(find.text('CACHE-AAAA-BBBB-CCCC-DDDD'), findsOneWidget);
    expect(find.text('Anyone can join with this for 15 minutes'), findsOneWidget);
    expect(find.byType(LinkQr), findsOneWidget);
    expect(find.text('Copy code'), findsOneWidget);
    expect(find.text('Share link'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('add devices: linked devices join at once; the count is on the button', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: [member('me', 'Matt\'s Pixel', admin: true, me: true), member('kid', 'Kids\' tablet')]);
    g.fake.peers
      ..add({'id': 'kid', 'name': 'Kids\' tablet', 'linked': 1, 'last_seen': DateTime.now().millisecondsSinceEpoch, 'via': 'wifi'})
      ..add({'id': 'truck', 'name': 'Truck tablet', 'linked': 1, 'last_seen': DateTime.now().millisecondsSinceEpoch, 'via': 'wifi'});
    await g.start(tester);
    await g.sharing.refresh();
    await show(tester, g, AddDevicesPage(env: g.env, groupId: 'g1'));
    expect(find.text('Truck tablet'), findsOneWidget);
    expect(find.text('Kids\' tablet'), findsNothing, reason: 'already in the group');
    expect(find.text('Your linked devices join right away.'), findsOneWidget);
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

  testWidgets('the invited phone sees the words and answers: Join opens the group with the share prompt', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.invites.add({'invite': 'inv1', 'group': 'g9', 'name': 'Family', 'members': 4, 'from': 'Matt\'s Pixel', 'words': ['maple', 'river', 'lamp'], 'expires': DateTime.now().millisecondsSinceEpoch + 100000});
    await g.start(tester);
    await show(tester, g, GroupInviteGate(env: g.env, child: SharingPage(sharing: g.sharing, groups: g.env)));
    await g.settle(tester);
    expect(find.text('Matt\'s Pixel invites you to Family'), findsOneWidget);
    expect(find.text('Check that Matt\'s Pixel shows the same three words.'), findsOneWidget);
    expect(find.text('Not now'), findsOneWidget);
    await tapKey(tester, g, 'words-ok');
    await g.settle(tester);
    expect(g.fake.argsOf['group_answer']!.last, {'invite': 'inv1', 'join': true});
    expect(find.byKey(const ValueKey('share-prompt-title')), findsOneWidget);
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

  testWidgets('make admin from a member row calls group_make_admin', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'member-iph');
    await tapKey(tester, g, 'member-make-admin');
    expect(g.fake.madeAdmin.single, {'group': 'g1', 'dev': 'iph'});
    await g.dispose(tester);
  });

  testWidgets('the only admin leaving is asked to make another device admin first', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'leave-group');
    expect(find.text('You\'re the only admin.'), findsOneWidget);
    expect(find.text('Make another device admin before you leave?'), findsOneWidget);
    expect(find.text('Make iPhone admin'), findsOneWidget, reason: 'the first other device is chosen');
    await tapKey(tester, g, 'admin-pick-kid');
    expect(find.text('Make Kids\' tablet admin'), findsOneWidget);
    await tapKey(tester, g, 'make-admin-leave');
    expect(g.fake.madeAdmin.single, {'group': 'g1', 'dev': 'kid'});
    expect(g.fake.argsOf['group_leave']!.last, {'group': 'g1'});
    await g.dispose(tester);
  });

  testWidgets('the only admin cannot leave without choosing: no Leave anyway, Cancel leaves nothing changed', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'leave-group');
    expect(find.text('Leave anyway'), findsNothing);
    expect(find.byKey(const ValueKey('leave-anyway')), findsNothing);
    await tapKey(tester, g, 'only-admin-cancel');
    expect(g.fake.madeAdmin, isEmpty);
    expect(g.fake.argsOf['group_leave'], anyOf(isNull, isEmpty));
    await g.dispose(tester);
  });

  testWidgets('a device that is not the only admin leaves after a plain confirm', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', admin: false, who: [member('adm', 'Matt\'s Pixel', admin: true), member('me', 'Jake\'s phone', me: true)]);
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'leave-group');
    expect(find.text('Leave Family?'), findsOneWidget);
    await tapKey(tester, g, 'leave-confirm');
    expect(g.fake.argsOf['group_leave']!.last, {'group': 'g1'});
    await g.dispose(tester);
  });

  for (final ios in [false, true]) {
    testWidgets('the location explainer before turning sharing on: ${ios ? 'iPhone' : 'Android'} wording, battery line, both choices', (tester) async {
      final g = await GroupsRig.create(tester);
      g.fake.add('g1', 'Family', who: family());
      final loc = LocationService(source: RigPositionSource(), settingsDirOverride: g.r.dir);
      await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, location: loc, access: FakeAccess(LocationAccess.whileUsing), ios: ios));
      await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
      await tapKey(tester, g, 'share-switch');
      expect(find.text('Keep sharing when Cache is closed?'), findsOneWidget);
      expect(find.textContaining(ios ? 'iPhone first asks "While Using"' : 'Android will open a settings page'), findsOneWidget);
      expect(find.textContaining('uses little battery'), findsOneWidget);
      expect(find.text('You can turn sharing off for each group at any time.'), findsOneWidget);
      expect(g.fake.calls, isNot(contains('group_set_location')), reason: 'the switch stays off until the phone says yes');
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
  testWidgets('Scan a code reads the QR and fills the box', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final scanner = FakeLinkScanner('CACHE-AAAA-BBBB-CCCC-DDDD');
    await show(tester, g, JoinGroupPage(env: GroupsEnv(groups: g.groups, scanner: scanner)));
    expect(find.byKey(const ValueKey('join-scan')), findsOneWidget);
    expect(find.byKey(const ValueKey('join-confirm')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('join-scan')));
    await g.settle(tester, ms: 600);
    expect(scanner.opened, isTrue);
    expect(find.text('CACHE-AAAA-BBBB-CCCC-DDDD'), findsOneWidget);
    expect(find.byKey(const ValueKey('join-confirm')), findsOneWidget);
    await g.dispose(tester);
  });
}

void _always() {
  testWidgets('Continue asks for "all the time" as a second step after "while using"; only-while-open does not', (tester) async {
    for (final cont in [true, false]) {
      final g = await GroupsRig.create(tester);
      g.fake.add('g1', 'Family', who: family());
      final loc = LocationService(source: RigPositionSource(), settingsDirOverride: g.r.dir);
      final access = FakeAccess(LocationAccess.whileUsing)..afterUpgrade = LocationAccess.always;
      await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, location: loc, access: access, ios: false));
      await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
      await tapKey(tester, g, 'share-switch');
      await tapKey(tester, g, cont ? 'explainer-continue' : 'explainer-while-open');
      await g.settle(tester, ms: 120);
      expect(access.upgrades, cont ? 1 : 0);
      expect(g.fake.argsOf['group_set_location']!.last['on'], true);
      loc.dispose();
      await g.dispose(tester);
    }
  });
}
