// The app-side findings of the 2026-12-12 Codex re-review of the Groups fixes: engine answers read as the engine gives them (a linked
// invite, a browser whose sign-in ran out, the pause over every group, a join that went through), the own row's time, the 64-byte
// names, a member with no name, notifications before the location questions, and wording that does not promise more than is true.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/background/sync_background.dart' show readSyncConfig;
import 'package:cache/groups/group_change_notices.dart';
import 'package:cache/groups/group_requests.dart' show JoinRequestCard;
import 'package:cache/groups/groups_controller.dart';
import 'package:cache/groups/groups_env.dart';
import 'package:cache/groups/groups_location_feed.dart';
import 'package:cache/groups/groups_map_ui.dart';
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/groups/groups_text.dart';
import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/nav/notification_access.dart';
import 'package:cache/platform/fresh_auth.dart';
import 'package:cache/screens/settings/more_modules_page.dart' show moduleWhy;
import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/settings/location_access.dart';
import 'package:cache/sharing/groups_models.dart';
import 'package:cache/sharing/link_url.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache/theme.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/groups_rig.dart';
import 'support/settings_rig.dart';
import 'support/sync_fake.dart';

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

class _Sink implements GroupChangeSink {
  final List<({String id, String title, String body})> shown = [];

  @override
  Future<bool> show({required String id, required String title, required String body, String? request}) async {
    shown.add((id: id, title: title, body: body));
    return true;
  }

  final List<String> cancelled = [];

  @override
  Future<void> cancel(String id) async => cancelled.add(id);
}

List<Map<String, Object?>> family() => [
  member('me', 'Matt\'s Pixel', admin: true, me: true),
  member('iph', 'iPhone'),
  member('kid', 'Kids\' tablet'),
];

void main() {
  // ---- background labelling ----
  test('a reading is a background one by where it came from, not by whether Cache is in front when it is sent', () {
    final away = Fix(lat: 1, lon: 2, accuracyM: 5, time: DateTime(2026, 12, 12, 9));
    final screen = Fix(lat: 1, lon: 2, accuracyM: 5, time: DateTime(2026, 12, 12, 9));
    expect(groupFixIsBackground(away, backgroundFix: away, takenInFront: false), isTrue, reason: 'the background service\'s reading, sent after Cache came back');
    expect(groupFixIsBackground(screen, backgroundFix: away, takenInFront: true), isFalse, reason: 'an equal reading from the screen is not the service\'s');
    expect(groupFixIsBackground(screen, backgroundFix: null, takenInFront: false), isTrue);
  });

  // ---- contract: linked invite ----
  testWidgets('adding linked devices: "asked" counts only the invites sent; one in the group already is said so', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: [member('me', 'Matt\'s Pixel', admin: true, me: true), member('kid', 'Kid')]);
    final now = DateTime.now().millisecondsSinceEpoch;
    g.fake.peers
      ..add({'id': 'truck', 'name': 'Truck tablet', 'linked': 1, 'last_seen': now, 'via': 'wifi'})
      ..add({'id': 'desk', 'name': 'Desk', 'linked': 1, 'last_seen': now, 'via': 'wifi'});
    g.fake.linkedAlreadyIn.add('desk');
    await g.start(tester);
    await tester.runAsync(g.sharing.refresh);
    await show(tester, g, Scaffold(body: Builder(builder: (c) => TextButton(key: const ValueKey('go'), onPressed: () => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => AddDevicesPage(env: g.env, groupId: 'g1', linked: true))), child: const Text('go')))));
    await tapKey(tester, g, 'go');
    await tester.tap(find.byKey(const ValueKey('linked-truck')));
    await tester.tap(find.byKey(const ValueKey('linked-desk')));
    await tester.pump();
    await tapKey(tester, g, 'add-picked');
    expect(find.text('Asked 1 device. Accept it on that device. 1 device is already in the group.'), findsOneWidget);
    expect(linkedAddedText(asked: 0, already: 1), '1 device is already in the group.');
    await g.dispose(tester);
  });

  // ---- contract: the browser's sign-in ran out ----
  test('the server\'s answers to the password typed again: right, wrong (an empty 401), signed out (a structured 401), no password', () async {
    Future<FreshAuthAnswer> ask(int status, String body) =>
        confirmServerPassword('pw', client: MockClient((_) async => http.Response(body, status)), endpoint: Uri.parse('http://x/auth/confirm'));
    final ok = await ask(200, jsonEncode({'ok': true, 'result': {'fresh': 'tok', 'ttl': 120}}));
    expect((ok.outcome, ok.token), (FreshAuthOutcome.ok, 'tok'));
    expect((await ask(401, '')).outcome, FreshAuthOutcome.wrong);
    expect((await ask(401, jsonEncode({'ok': false, 'error': {'code': 'unauthorized', 'message': 'sign in first'}}))).outcome, FreshAuthOutcome.signedOut);
    expect((await ask(403, jsonEncode({'ok': false, 'error': {'code': 'password_not_used'}}))).outcome, FreshAuthOutcome.noPassword);
    expect((await ask(500, '')).outcome, FreshAuthOutcome.failed);
  });

  testWidgets('a browser whose sign-in ran out is told to sign in again, and nothing is removed', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: null, serverPassword: (p) async => const FreshAuthAnswer(FreshAuthOutcome.signedOut)));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'member-kid');
    await tapKey(tester, g, 'member-remove');
    await tapKey(tester, g, 'remove-confirm');
    await tester.enterText(find.byKey(const ValueKey('owner-password')), 'pw');
    await tester.pump();
    await tapKey(tester, g, 'owner-confirm');
    expect(find.text('Your sign-in to Cache Server ran out. Sign in again, then try again.'), findsOneWidget);
    expect(g.fake.argsOf['group_remove'], anyOf(isNull, isEmpty));
    await g.dispose(tester);
  });

  // ---- contract: the pause over every group ----
  testWidgets('"Resume all groups" (two groups held by the pause over every group) ends that pause, and only that action does', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', state: 'sharing', precision: 'exact', who: family())
      ..add('g2', 'Camp', state: 'sharing', precision: 'exact', who: family())
      ..pausedAll = DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch ~/ 1000;
    await g.start(tester);
    expect(g.groups.byId('g1')!.sharing.isPaused, isTrue, reason: 'the pause over every group holds it');
    await show(tester, g, Builder(builder: (c) => Center(child: TextButton(key: const ValueKey('open'), onPressed: () => showGroupSharingSheet(c, g.map), child: const Text('open')))));
    await tapKey(tester, g, 'open');
    expect(find.text('Resume all groups'), findsOneWidget);
    await tapKey(tester, g, 'sheet-resume');
    expect(g.fake.argsOf['group_pause_all']!.last, {'paused_until': null});
    expect(g.groups.byId('g1')!.sharing.isSharing, isTrue);
    expect(g.groups.byId('g2')!.sharing.isSharing, isTrue);
    expect(find.byKey(const ValueKey('sharing-sheet-title')), findsNothing, reason: 'it went through');
    await g.dispose(tester);
  });

  // ---- contract: this device's own time ----
  test('this device\'s row gives the time of its last location, not a send it cannot know about; a location set but not shared says so', () {
    final now = DateTime(2026, 12, 9, 15);
    const on = GroupSharing(state: GroupShareState.sharing, precision: GroupPrecision.exact);
    final mine = GroupPosition.fromJson({'dev': 'me', 'state': 'live', 'precision': 'exact', 't': now.subtract(const Duration(minutes: 2)).millisecondsSinceEpoch ~/ 1000, 'lat': 1, 'lon': 2, 'this_device': true});
    expect(ownStatusText(on, mine, now), 'Sharing location · Last location from this device 2 min ago');
    expect(ownStatusText(on, null, now), 'Sharing location · No location from this device yet');
    const off = GroupSharing(state: GroupShareState.off, precision: GroupPrecision.exact);
    expect(ownStatusText(off, null, now, placeSet: true), 'Location set · not sharing');
    expect(ownStatusText(off, null, now), 'Not sharing location');
  });

  // ---- contract: a join that went through ----
  testWidgets('a join that went through is seen when its request goes and its group appears; told in the background', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.joining.add({'request': 'r1', 'group_name': 'Family', 'state': 'waiting', 'group': null});
    await g.start(tester);
    final sink = _Sink();
    final n = GroupChangeNotices(groups: g.groups, sink: sink, inBackground: () => true);
    final came = <String>[];
    final sub = g.groups.joinedGroups.listen((x) => came.add(x.id));
    // As the engine: the request leaves group_joining once in, its status names the group, and the group is listed.
    g.fake.joining.clear();
    g.fake.joinState = 'joined';
    g.fake.joinedGroup = 'g7';
    g.fake.add('g7', 'Family', who: family());
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(came, ['g7']);
    expect(sink.shown.map((s) => (s.id, s.title)), [('joined-g7', 'You\'re in Family')]);
    unawaited(sub.cancel()); // not awaited: a broadcast cancel answers on the root zone, which a widget test never runs
    n.dispose();
    await g.dispose(tester);
  });

  testWidgets('a group that appears without a join this device waited on is not taken for one', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final came = <String>[];
    final sub = g.groups.joinedGroups.listen((x) => came.add(x.id));
    g.fake.add('g1', 'Family');
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(came, isEmpty);
    unawaited(sub.cancel()); // not awaited: a broadcast cancel answers on the root zone, which a widget test never runs
    await g.dispose(tester);
  });

  testWidgets('back on the Groups screen when the join goes through, notifications are offered there', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.joining.add({'request': 'r1', 'group_name': 'Family', 'state': 'waiting', 'group': null});
    var asked = 0;
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: null, ios: false, askNotifications: () async => asked++, notificationStatus: () async => NotificationPermission.notAsked));
    await show(tester, g, GroupsScreen(env: g.env));
    expect(find.byKey(const ValueKey('notify-title')), findsNothing);
    g.fake.joining.clear();
    g.fake.joinState = 'joined';
    g.fake.joinedGroup = 'g7';
    g.fake.add('g7', 'Family', who: family());
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(find.byKey(const ValueKey('notify-title')), findsOneWidget);
    await tapKey(tester, g, 'notify-allow');
    expect(asked, 1);
    await g.dispose(tester);
  });

  testWidgets('a permission already refused (Android 13 and later say "not allowed" once it was asked) is not offered again', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: null, ios: false, askNotifications: () async {}, notificationStatus: () async => NotificationPermission.notAllowed));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1', justCreated: true));
    expect(find.byKey(const ValueKey('notify-title')), findsNothing);
    await g.dispose(tester);
  });

  // ---- names ----
  testWidgets('names are held to 64 bytes in the field, before anything is saved', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    await show(tester, g, CreateGroupPage(env: g.env));
    await tester.enterText(find.byKey(const ValueKey('group-name')), 'Family');
    await tester.enterText(find.byKey(const ValueKey('your-name')), 'é' * 33);
    await tester.pump();
    expect(find.text('That name is too long.'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('group-create'))).onPressed, isNull);
    await tester.enterText(find.byKey(const ValueKey('your-name')), 'é' * 32);
    await tester.pump();
    expect(find.text('That name is too long.'), findsNothing);
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('group-create'))).onPressed, isNotNull);
    expect(nameOk('a' * 64), isTrue);
    expect(nameOk('a' * 65), isFalse);
    await g.dispose(tester);
  });

  testWidgets('a member with no known name is never "A device (1)": the remove sheet names it by its key', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: [member('me', 'Matt\'s Pixel', me: true), {...member('3f2a9c', 'x'), 'name': null}, {...member('77b1e0', 'x'), 'name': null}]);
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('Unnamed device 3F2A'), findsOneWidget);
    expect(find.text('Unnamed device 77B1'), findsOneWidget);
    expect(find.textContaining('A device'), findsNothing);
    await tapKey(tester, g, 'member-3f2a9c');
    await tapKey(tester, g, 'member-remove');
    expect(find.text('Remove Unnamed device 3F2A from Family?'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('"Saved" is said only when the name was saved', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'own-name-change');
    await tester.enterText(find.byKey(const ValueKey('your-name')), 'Matt');
    await tester.pump();
    g.fake.refuse['set_name'] = 'the engine is busy';
    await tapKey(tester, g, 'own-name-save');
    expect(find.text('the engine is busy'), findsOneWidget);
    expect(find.textContaining('Saved.'), findsNothing);
    await g.dispose(tester);
  });

  // ---- notifications before location ----
  testWidgets('turning sharing on asks for notifications before the location questions', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    final loc = LocationService(source: RigPositionSource(), settingsDirOverride: g.r.dir);
    var asked = 0;
    await g.start(tester, makeEnv: (c) => GroupsEnv(
      groups: c,
      location: loc,
      access: FakeAccess(LocationAccess.whileUsing),
      ios: true,
      askNotifications: () async {
        expect(find.text('Keep sharing when Cache is closed?'), findsNothing);
        asked++;
      },
    ));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'share-switch');
    expect(asked, 1);
    expect(find.text('Keep sharing when Cache is closed?'), findsOneWidget);
    await tapKey(tester, g, 'explainer-while-open');
    await g.settle(tester, ms: 120);
    loc.dispose();
    await g.dispose(tester);
  });

  // ---- wording ----
  testWidgets('"even when Cache is closed" only when the phone allows location all the time', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', state: 'sharing', precision: 'exact', who: family());
    g.fake.groups.first['location'] = {...g.fake.groups.first['location']! as Map<String, Object?>, 'background': true};
    final loc = LocationService(source: RigPositionSource(), settingsDirOverride: g.r.dir);
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, location: loc, access: FakeAccess(LocationAccess.whileUsing), ios: false));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.textContaining('even when Cache is closed'), findsNothing);
    expect(find.text(backgroundLine(true, 'Family', always: false)), findsOneWidget);
    loc.dispose();
    await g.dispose(tester);
  });

  test('the words do not promise more than is true', () {
    final now = DateTime(2026, 12, 9, 15);
    expect(yourLocationLine(GroupSharing(state: GroupShareState.paused, precision: GroupPrecision.exact, pausedUntil: DateTime(2026, 12, 9, 16)), 'Family', now),
        'Paused until 4:00 PM. Nothing new goes to Family; members may still see your last shared location.');
    expect(removedText('Family', by: 'Mom'), contains('They may still see your last shared location.'));
    expect(kCreateNote, contains('When there is someone else in the group, another member says yes first.'));
    expect(inviteCodeNote(DateTime(2026, 12, 9, 15, 15), now, alone: true), contains('You say yes to each one, as you are the only member.'));
    expect(inviteCodeNote(DateTime(2026, 12, 9, 15, 15), now), contains('or until you make another code on this phone'));
    expect(linkedJoinNote(alone: true), contains('it joins once it says yes'));
  });

  testWidgets('while Groups is off no invite shows; it shows once Groups is back on', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.invites.add({'invite': 'inv1', 'group': 'g9', 'name': 'Family', 'members': 4, 'from': 'Matt\'s Pixel', 'words': ['maple', 'river', 'lamp'], 'expires': DateTime.now().millisecondsSinceEpoch + 100000});
    var off = true;
    await g.start(tester);
    await show(tester, g, GroupInviteGate(env: g.env, muted: () => off, child: const Scaffold(body: Text('page'))));
    expect(find.text('Matt\'s Pixel invites you to Family'), findsNothing);
    off = false;
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(find.text('Matt\'s Pixel invites you to Family'), findsOneWidget);
    await g.dispose(tester);
  });

  // ---- round 3: the engine at 7de74bde ----
  testWidgets('Cancel on a waiting join: told to the engine once, the card goes at once, and the group it may still get is not a join', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.joining.add({'request': 'r1', 'group_name': 'Family', 'state': 'waiting', 'group': null});
    await g.start(tester);
    final came = <String>[];
    final sub = g.groups.joinedGroups.listen((x) => came.add(x.id));
    await show(tester, g, Scaffold(body: SingleChildScrollView(child: GroupsSection(env: g.env))));
    await tapKey(tester, g, 'join-cancel');
    expect(g.fake.argsOf['group_join_dismiss'], [{'request': 'r1'}], reason: 'a second dismiss would drop the withdrawal the engine still sends');
    expect(g.fake.joining.single['state'], 'cancelling');
    expect(find.byKey(const ValueKey('joining-r1')), findsNothing);
    // A yes that came first: the engine takes the group (and then leaves it). That is not "You're in".
    g.fake.add('g7', 'Family', who: family());
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(came, isEmpty);
    expect(find.byKey(const ValueKey('notify-title')), findsNothing);
    unawaited(sub.cancel()); // not awaited: see above
    await g.dispose(tester);
  });

  testWidgets('a cancel the engine refuses is said, and the card keeps waiting', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.joining.add({'request': 'r1', 'group_name': 'Family', 'state': 'waiting', 'group': null});
    await g.start(tester);
    await show(tester, g, Scaffold(body: SingleChildScrollView(child: GroupsSection(env: g.env))));
    g.fake.refuse['group_join_dismiss'] = 'the engine is busy';
    await tapKey(tester, g, 'join-cancel');
    expect(find.text(kJoinCancelFailed), findsOneWidget);
    expect(find.byKey(const ValueKey('joining-r1')), findsOneWidget);
    expect(find.byKey(const ValueKey('join-cancel')), findsOneWidget);
    await g.dispose(tester);
  });

  test('every activity kind the engine writes has words: a change that failed, a request called off', () {
    ActivityEntry a(String kind, Map<String, Object?> data) => ActivityEntry.fromJson(activityRow(1, kind, data));
    expect(activityText(a('join_failed', {'name': 'Bob\'s Pixel', 'by': 'k1', 'by_name': 'Mom', 'self': false})),
        'Mom said yes to letting Bob\'s Pixel in, but it did not go through. The request is still open.');
    expect(activityText(a('join_failed', {'name': 'Bob\'s Pixel'})), 'Letting Bob\'s Pixel in did not go through. The request is still open.');
    expect(activityText(a('add_failed', {'name': 'Truck', 'by': 'me', 'self': true})), 'You said yes to adding Truck, but it did not go through. The request is still open.');
    expect(activityText(a('remove_failed', {'name': 'Old phone'})), 'Removing Old phone did not go through. The request is still open.');
    expect(activityText(a('rename_failed', {'name': 'Trip', 'old': 'Family'})), 'Renaming the group to Trip did not go through. The request is still open.');
    expect(activityText(a('join_withdrawn', {'name': 'Bob\'s Pixel'})), 'Bob\'s Pixel stopped asking to join');
    expect(activityText(a('add_withdrawn', {'name': 'Truck', 'by': 'k1', 'by_name': 'Mom'})), 'Truck cancelled, so it was not added');
    expect(activityText(a('remove_withdrawn', {'name': 'Old phone', 'by': 'k1', 'by_name': 'Mom'})), 'Mom called off removing Old phone');
    expect(activityText(a('rename_withdrawn', {'name': 'Trip', 'by': 'k1', 'by_name': 'Mom'})), 'Mom called off renaming the group to Trip');
    for (final k in ['join', 'add', 'remove', 'rename']) {
      for (final s in ['failed', 'withdrawn']) {
        expect(activityText(a('${k}_$s', {'name': 'X'})), isNot(contains('_')), reason: '${k}_$s is worded, not shown as its kind');
      }
    }
  });

  testWidgets('an answer that waits for the member holding the request says it is queued, and is not asked again', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.joinRequests.add({...joinRequest('q1', 'Bob\'s Pixel'), 'answered': true, 'host_name': 'Mom\'s Pixel', 'host_is_me': false});
    await g.start(tester);
    await show(tester, g, Scaffold(body: SingleChildScrollView(child: GroupsSection(env: g.env))));
    expect(find.text('You said yes. Your answer goes to Mom\'s Pixel, which holds the request and makes the change. You can\'t answer again here.'), findsOneWidget);
    expect(find.byKey(const ValueKey('request-approve')), findsNothing);
    expect(find.byKey(const ValueKey('request-reject')), findsNothing);
    await g.dispose(tester);
  });

  test('the code holder\'s own yes waits a moment for the joining phone, and says so rather than looking stuck', () {
    final mine = JoinRequest.fromJson({...joinRequest('q1', 'Bob\'s Pixel', state: 'approved', byMe: true, hostIsMe: true)});
    expect(joinAnswered(mine), 'You let Bob\'s Pixel in. It shows in the group once its phone confirms, usually within a few seconds.');
    final other = JoinRequest.fromJson({...joinRequest('q1', 'Bob\'s Pixel', state: 'approved', byName: 'Mom')});
    expect(joinAnswered(other), 'Mom let Bob\'s Pixel in');
  });

  testWidgets('a pause that ran out is seen from positions_rev alone (groups_rev does not move with time)', (tester) async {
    final g = await GroupsRig.create(tester);
    final until = DateTime.now().add(const Duration(minutes: 1)).millisecondsSinceEpoch ~/ 1000;
    g.fake.add('g1', 'Family', state: 'paused', precision: 'exact', pausedUntil: until, who: family());
    await g.start(tester);
    await tester.runAsync(g.sharing.refresh);
    await g.settle(tester);
    expect(g.groups.byId('g1')!.sharing.isPaused, isTrue);
    // Without positions_rev moving, nothing is read again (the check that the next lines are not passing by chance).
    g.fake.groups.first['location'] = {'state': 'sharing', 'precision': 'exact', 'paused_until': null};
    await tester.runAsync(g.sharing.refresh);
    await g.settle(tester);
    expect(g.groups.byId('g1')!.sharing.isPaused, isTrue);
    // Time passes in the engine: the group shares again, and only positions_rev moves.
    g.fake.groups.first['location'] = {'state': 'sharing', 'precision': 'exact', 'paused_until': null};
    g.fake.positionsRev++;
    await tester.runAsync(g.sharing.refresh);
    await g.settle(tester);
    expect(g.groups.byId('g1')!.sharing.isSharing, isTrue);
    await g.dispose(tester);
  });

  testWidgets('with nothing paused, positions moving does not read the groups again', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', state: 'sharing', precision: 'exact', who: family());
    await g.start(tester);
    await tester.runAsync(g.sharing.refresh);
    await g.settle(tester);
    final before = g.fake.calls.where((c) => c == 'groups').length;
    g.fake.positionsRev++;
    await tester.runAsync(g.sharing.refresh);
    await g.settle(tester);
    expect(g.fake.calls.where((c) => c == 'groups').length, before);
    await g.dispose(tester);
  });

  // ---- round 4: Codex review 3 ----
  testWidgets('one group\'s "Share again now" never lifts the pause over every group; its page then says so and offers Resume all groups', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', state: 'sharing', precision: 'exact', who: family())
      ..add('g2', 'Camp', state: 'sharing', precision: 'exact', who: family())
      ..pausedAll = DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch ~/ 1000;
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'resume');
    expect(g.fake.argsOf['group_pause_all'], isNull, reason: 'one group\'s button must not share with every group');
    expect(g.fake.argsOf['group_set_location']!.last['group'], 'g1');
    expect(g.groups.byId('g1')!.sharing.isPaused, isTrue);
    expect(g.groups.byId('g2')!.sharing.isPaused, isTrue, reason: 'Camp stays paused');
    expect(find.text(kStillHeldByAll), findsOneWidget);
    expect(find.textContaining('All your groups are paused until '), findsOneWidget);
    expect(find.byKey(const ValueKey('resume')), findsNothing);
    await tapKey(tester, g, 'resume-all');
    expect(g.fake.argsOf['group_pause_all']!.single, {'paused_until': null});
    expect(g.groups.byId('g1')!.sharing.isSharing, isTrue);
    expect(g.groups.byId('g2')!.sharing.isSharing, isTrue);
    await g.dispose(tester);
  });

  testWidgets('a group paused on its own: "Share again now" shares again with it alone', (tester) async {
    final g = await GroupsRig.create(tester);
    final until = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000;
    g.fake
      ..add('g1', 'Family', state: 'paused', precision: 'exact', pausedUntil: until, who: family())
      ..add('g2', 'Camp', state: 'paused', precision: 'exact', pausedUntil: until, who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'resume');
    expect(g.fake.argsOf['group_pause_all'], isNull);
    expect(g.groups.byId('g1')!.sharing.isSharing, isTrue);
    expect(g.groups.byId('g2')!.sharing.isPaused, isTrue);
    expect(find.text(kStillHeldByAll), findsNothing);
    await g.dispose(tester);
  });

  testWidgets('the map sheet: one group held by the pause over every group stays open after Share again now, then offers Resume all groups', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', state: 'sharing', precision: 'exact', who: family())
      ..pausedAll = DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch ~/ 1000;
    await g.start(tester);
    await show(tester, g, Builder(builder: (c) => Center(child: TextButton(key: const ValueKey('open'), onPressed: () => showGroupSharingSheet(c, g.map), child: const Text('open')))));
    await tapKey(tester, g, 'open');
    expect(find.text('Share again now'), findsOneWidget);
    await tapKey(tester, g, 'sheet-resume');
    expect(g.fake.argsOf['group_pause_all'], isNull);
    expect(find.byKey(const ValueKey('sharing-sheet-title')), findsOneWidget, reason: 'still paused: the sheet stays');
    expect(find.byKey(const ValueKey('sheet-all-paused')), findsOneWidget);
    expect(find.text('Resume all groups'), findsOneWidget);
    await tapKey(tester, g, 'sheet-resume');
    expect(g.fake.argsOf['group_pause_all']!.single, {'paused_until': null});
    expect(g.groups.byId('g1')!.sharing.isSharing, isTrue);
    await g.dispose(tester);
  });

  testWidgets('Groups off with the sharing engine not running: refused and said, never shown as off before the engine has it', (tester) async {
    final g = await GroupsRig.create(tester);
    final stopped = SharingState(policy: g.r.policy, supportDir: () async => g.r.dir, kinds: const [], opener: (_) async => g.fake);
    final c = GroupsController(stopped, clock: () => g.clock);
    Object? refused;
    await tester.runAsync(() async {
      try {
        await c.moduleOff();
      } catch (e) {
        refused = e;
      }
    });
    expect(refused, isA<CacheSearchException>());
    expect(moduleWhy(refused!), 'the sharing engine is not running, so it cannot keep the choice yet. Turn on Sharing and sync, then try again.');
    expect(g.fake.argsOf['groups_set_enabled'], isNull);
    expect(c.moduleChanging, isFalse);
    c.dispose();
    stopped.dispose();
    await g.start(tester);
    await g.dispose(tester);
  });

  test('nothing goes to the groups until the switch and the engine agree Groups is on (at startup the engine has not said yet)', () {
    expect(groupsMaySend(seeded: true, moduleOn: true, engineOff: false), isTrue);
    expect(groupsMaySend(seeded: true, moduleOn: true, engineOff: null), isFalse, reason: 'the engine has not said yet');
    expect(groupsMaySend(seeded: true, moduleOn: true, engineOff: true), isFalse);
    expect(groupsMaySend(seeded: true, moduleOn: false, engineOff: false), isFalse, reason: 'switched off, the engine not told yet');
    expect(groupsMaySend(seeded: false, moduleOn: true, engineOff: false), isFalse);
  });

  testWidgets('a reading is classed when it is taken: one read for the car screen with the phone closed stays a background one', (tester) async {
    final g = await GroupsRig.create(tester);
    var screen = AppLifecycleState.resumed;
    final loc = LocationService(source: RigPositionSource(), settingsDirOverride: g.r.dir, phoneScreen: () => screen);
    final front = Fix(lat: 1, lon: 2, accuracyM: 5, time: DateTime(2026, 12, 12, 9));
    loc.publish(front);
    expect(loc.takenInFront(front), isTrue);
    loc.carScreen(true);
    screen = AppLifecycleState.paused;
    loc.didChangeAppLifecycleState(AppLifecycleState.paused);
    final car = Fix(lat: 1, lon: 2.1, accuracyM: 5, time: DateTime(2026, 12, 12, 9, 1));
    loc.publish(car);
    expect(loc.takenInFront(car), isFalse);
    // Cache comes to the front before it is sent: still a background reading.
    screen = AppLifecycleState.resumed;
    loc.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(loc.takenInFront(car), isFalse);
    expect(groupFixIsBackground(car, backgroundFix: null, takenInFront: loc.takenInFront(car)), isTrue);
    loc.dispose();
    await g.start(tester);
    await g.dispose(tester);
  });

  test('a join being cancelled reads as its own state, not as waiting', () {
    expect(JoinWait.parse('cancelling'), JoinWait.cancelling);
    expect(JoinWait.parse('waiting'), JoinWait.waiting);
  });

  testWidgets('a join that went through is the group the engine names for that request, never one picked by its name', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.joining.add({'request': 'r1', 'group_name': 'Family', 'state': 'waiting', 'group': null});
    await g.start(tester);
    final came = <String>[];
    final sub = g.groups.joinedGroups.listen((x) => came.add(x.id));
    // The request goes; another "Family" (g5) appears; the engine says r1 got g8, not listed yet.
    g.fake.joining.clear();
    g.fake.joinState = 'joined';
    g.fake.joinedGroup = 'g8';
    g.fake.add('g5', 'Family', who: family());
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(came, isEmpty, reason: 'g5 has the name, not the request');
    // g8 shows up a moment later (a read in between): it is still found by the request.
    g.fake.add('g8', 'Family', who: family());
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(came, ['g8']);
    unawaited(sub.cancel()); // not awaited: see above
    await g.dispose(tester);
  });

  testWidgets('Cancel while joining from an invite: the join already sent is undone when it answers', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.invites.add({'invite': 'inv1', 'group': 'g9', 'name': 'Family', 'members': 4, 'from': 'Matt\'s Pixel', 'words': ['maple', 'river', 'lamp'], 'expires': DateTime.now().millisecondsSinceEpoch + 100000});
    g.fake.name = 'Matt\'s Pixel';
    await g.start(tester);
    await tester.runAsync(g.sharing.refresh);
    final hold = g.fake.holdJoin = Completer<void>();
    await show(tester, g, GroupInviteGate(env: g.env, child: const Scaffold(body: Text('page'))));
    await tester.tap(find.text('Join'));
    await tester.pump();
    await tester.tap(find.text('Cancel'));
    await g.settle(tester);
    expect(g.fake.argsOf['group_answer']!.map((a) => a['join']), [true, false]);
    hold.complete();
    await g.settle(tester);
    await g.settle(tester);
    expect(g.fake.argsOf['group_leave']!.single['group'], startsWith('joined'), reason: 'the group it got is left');
    expect(g.groups.groups, isEmpty);
    expect(find.text('page'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('an answered request: its notification goes, and an old notification\'s button does not answer again', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.joinRequests.add({...joinRequest('q1', 'Bob\'s Pixel'), 'host_name': 'Mom\'s Pixel', 'host_is_me': false});
    await g.start(tester);
    final sink = _Sink();
    final n = GroupChangeNotices(groups: g.groups, sink: sink, inBackground: () => true);
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(sink.shown.map((s) => s.id), contains(GroupChangeNotices.requestId('q1')));
    g.fake.joinRequests.single['answered'] = true;
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(sink.cancelled, contains(GroupChangeNotices.requestId('q1')));
    await tester.runAsync(() => g.groups.answerRequest('q1', approve: false));
    expect(g.fake.argsOf['group_join_answer'], isNull);
    n.dispose();
    await g.dispose(tester);
  });

  // ---- round 4b: the newcomer anchor ----
  final anchor = '${'ab' * 16}${'cd' * 32}';

  test('the invite link carries the anchor as a=; older builds, which cut at "?", still read the plain code', () {
    final link = buildLinkUrl('CACHE-AAAA-BBBB-CCCC-DDDD', groupName: 'Family', anchor: anchor.toUpperCase());
    expect(link, 'cachelink://link/CACHE-AAAA-BBBB-CCCC-DDDD?n=Family&a=$anchor');
    expect(linkCodeFrom(link), 'CACHE-AAAA-BBBB-CCCC-DDDD');
    expect(linkAnchorFrom(link), anchor);
    expect(linkGroupNameFrom(link), 'Family');
    expect(buildLinkUrl('CACHE-AAAA-BBBB-CCCC-DDDD', anchor: anchor), 'cachelink://link/CACHE-AAAA-BBBB-CCCC-DDDD?a=$anchor');
    expect(buildLinkUrl('CACHE-AAAA-BBBB-CCCC-DDDD', anchor: 'not-hex'), 'cachelink://link/CACHE-AAAA-BBBB-CCCC-DDDD', reason: 'a bad anchor is left out');
    expect(linkAnchorFrom('cachelink://link/CACHE-AAAA-BBBB-CCCC-DDDD?a=1234'), isNull);
    expect(linkAnchorFrom('CACHE-AAAA-BBBB-CCCC-DDDD'), isNull, reason: 'a typed code has none');
  });

  test('a group code is 16 characters, or 20 with the fifth group; a device link code is 34', () {
    expect(isGroupInviteCode('CACHE-AAAA-BBBB-CCCC-DDDD'), isTrue);
    expect(isGroupInviteCode('cache-aaaa-bbbb-cccc-dddd-eeee'), isTrue);
    expect(isGroupInviteCode('CACHE-AAAA-BBBB-CCCC-DDDD-EE'), isFalse);
    expect(isGroupInviteCode('CACHE-${'A' * 34}'), isFalse);
  });

  testWidgets('the link sent and the QR carry the anchor the engine gave', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.inviteAnchor = anchor;
    final sent = <String>[];
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: null, ios: false, share: (t) async => sent.add(t)));
    await show(tester, g, InviteCodePage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'share-link');
    expect(sent.single, contains('cachelink://link/CACHE-AAAA-BBBB-CCCC-DDDD?n=Family&a=$anchor'));
    expect(sent.single, contains('type CACHE-AAAA-BBBB-CCCC-DDDD.'), reason: 'the typed code stays the plain code');
    await g.dispose(tester);
  });

  testWidgets('a link\'s anchor goes to the engine with its code; a code typed in its place goes without one', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.name = 'Matt\'s Pixel';
    await g.start(tester);
    await tester.runAsync(g.sharing.refresh);
    await show(tester, g, JoinGroupPage(env: g.env, initialCode: 'CACHE-AAAA-BBBB-CCCC-DDDD', groupName: 'Family', initialAnchor: anchor));
    await tapKey(tester, g, 'join-go');
    expect(g.fake.argsOf['group_join_code']!.last, {'code': 'CACHE-AAAA-BBBB-CCCC-DDDD', 'anchor': anchor});
    await g.dispose(tester);

    final h = await GroupsRig.create(tester);
    h.fake.name = 'Matt\'s Pixel';
    await h.start(tester);
    await tester.runAsync(h.sharing.refresh);
    await show(tester, h, JoinGroupPage(env: h.env, initialCode: 'CACHE-AAAA-BBBB-CCCC-DDDD', initialAnchor: anchor));
    await tester.enterText(find.byKey(const ValueKey('join-code')), 'CACHE-EEEE-FFFF-GGGG-HHHH-JJJJ');
    await tester.pump();
    await tapKey(tester, h, 'join-go');
    expect(h.fake.argsOf['group_join_code']!.last, {'code': 'CACHE-EEEE-FFFF-GGGG-HHHH-JJJJ'});
    await h.dispose(tester);
  });

  testWidgets('an invite too old to check is said plainly, with a way to ask for a fresh one', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.name = 'Matt\'s Pixel';
    final sent = <String>[];
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: null, ios: false, share: (t) async => sent.add(t)));
    await tester.runAsync(g.sharing.refresh);
    await show(tester, g, JoinGroupPage(env: g.env, initialCode: 'CACHE-AAAA-BBBB-CCCC-DDDD', groupName: 'Family', initialAnchor: anchor));
    g.fake.refuse['group_join_code'] = kEngineStaleInvite;
    await tapKey(tester, g, 'join-go');
    expect(find.text(kStaleInvite), findsOneWidget);
    expect(find.textContaining('too old to check:'), findsNothing, reason: 'not the engine\'s words');
    await tapKey(tester, g, 'join-ask-fresh');
    expect(sent.single, freshInviteAsk('Family'));
    expect(joinProblemText(kEngineWrongGroup), (text: kWrongGroupInvite, askFresh: true));
    expect(joinProblemText('no route to the group'), (text: 'no route to the group', askFresh: false));
    await g.dispose(tester);
  });

  testWidgets('the engine opens with the Groups switch (groups_off), here and in the background round\'s settings', (tester) async {
    final g = await GroupsRig.create(tester);
    bool? off = true;
    Map<String, Object?>? opened;
    final dir = Directory('${g.r.dir.path}/gs')..createSync();
    final s = SharingState(policy: g.r.policy, supportDir: () async => dir, kinds: const [], groupsOffAtStart: () => off, opener: (c) async {
      opened = c;
      return FakeSync();
    });
    await tester.runAsync(s.setUp);
    expect(opened!['groups_off'], isTrue);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    expect(readSyncConfig(dir.path)?['groups_off'], isTrue);
    // Switched on: nothing is given (the engine keeps what it saved), and the background settings drop the old Off.
    off = null;
    await tester.runAsync(() async {
      s.groupsSwitchChanged();
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    expect(readSyncConfig(dir.path)!.containsKey('groups_off'), isFalse);
    s.dispose();
    await g.start(tester);
    await g.dispose(tester);
  });

  // ---- round 5 ----
  testWidgets('Cancel while joining from an invite never leaves a group this device held before (the invite gave it back)', (tester) async {
    for (final flag in [null, true]) {
      final g = await GroupsRig.create(tester);
      g.fake.add('g1', 'Family', who: family());
      g.fake.invites.add({'invite': 'inv1', 'group': 'g1', 'name': 'Family', 'members': 3, 'from': 'Mom\'s Pixel', 'words': ['maple', 'river', 'lamp'], 'expires': DateTime.now().millisecondsSinceEpoch + 100000});
      g.fake.name = 'Matt\'s Pixel';
      g.fake.joinGivesGroup = 'g1';
      g.fake.joinAlreadyFlag = flag;
      await g.start(tester);
      await tester.runAsync(g.sharing.refresh);
      final hold = g.fake.holdJoin = Completer<void>();
      await show(tester, g, GroupInviteGate(env: g.env, child: const Scaffold(body: Text('page'))));
      await tester.tap(find.text('Join'));
      await tester.pump();
      await tester.tap(find.text('Cancel'));
      await g.settle(tester);
      hold.complete();
      await g.settle(tester);
      await g.settle(tester);
      expect(g.fake.argsOf['group_leave'], isNull, reason: 'Family was held before: it is not left (already_member: $flag)');
      expect(g.groups.byId('g1'), isNotNull);
      await g.dispose(tester);
    }
    expect(GroupJoin.fromJson({'ok': true, 'group': 'g1', 'already_member': true}).alreadyMember, isTrue);
  });

  testWidgets('Resume all preserves a Stop between its final list and write', (tester) async {
    final g = await GroupsRig.create(tester);
    final row = g.fake.add('g1', 'Family', state: 'paused', pausedUntil: DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000);
    await g.start(tester);
    var stopped = false;
    g.fake.before = (method, args) async {
      if (method != 'group_set_location') return;
      stopped = true;
      row['location'] = {...row['location']! as Map<String, Object?>, 'state': 'off', 'paused_until': null};
    };
    await tester.runAsync(g.groups.resumeAll);
    expect(stopped, isTrue);
    expect((row['location']! as Map)['state'], 'off');
    await g.dispose(tester);
  });

  testWidgets('Resume all resumes a group only while it is still paused when its turn comes: a newer Pause, Stop or pause over all wins', (tester) async {
    final g = await GroupsRig.create(tester);
    final until = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000;
    g.fake
      ..add('g1', 'Family', state: 'paused', precision: 'exact', pausedUntil: until, who: family())
      ..add('g2', 'Camp', state: 'paused', precision: 'exact', pausedUntil: until, who: family())
      ..add('g3', 'Work', state: 'paused', precision: 'exact', pausedUntil: until, who: family())
      ..add('g4', 'Club', state: 'off', precision: 'exact', who: family());
    await g.start(tester);
    var once = false;
    g.fake.before = (method, args) async {
      if (once || method != 'group_set_location' || args['group'] != 'g1' || args['on'] != true) return;
      once = true;
      // While Family's write is under way: Camp is paused again here, and Work is turned off from another device.
      unawaited(g.groups.pause('g2', DateTime.now().add(const Duration(hours: 3))));
      final w = g.fake.groups.firstWhere((x) => x['group'] == 'g3');
      w['location'] = {...w['location']! as Map<String, Object?>, 'state': 'off', 'paused_until': null};
    };
    await tester.runAsync(g.groups.resumeAll);
    await g.settle(tester);
    final on = [for (final a in g.fake.argsOf['group_set_location']!) if (a['on'] == true) a['group']];
    expect(on, ['g1'], reason: 'Camp (paused again), Work (turned off) and Club (off) are not turned on');
    await tester.runAsync(g.groups.refresh);
    expect(g.groups.byId('g2')!.sharing.isPaused, isTrue);
    expect(g.groups.byId('g3')!.sharing.isSharing, isFalse);
    expect(g.groups.byId('g4')!.sharing.isSharing, isFalse);
    await g.dispose(tester);

    final h = await GroupsRig.create(tester);
    h.fake
      ..add('g1', 'Family', state: 'paused', precision: 'exact', pausedUntil: until, who: family())
      ..add('g2', 'Camp', state: 'paused', precision: 'exact', pausedUntil: until, who: family());
    await h.start(tester);
    var first = false;
    h.fake.before = (method, args) async {
      if (first || method != 'group_set_location' || args['on'] != true) return;
      first = true;
      unawaited(h.groups.pauseAll(DateTime.now().add(const Duration(hours: 2))));
    };
    await tester.runAsync(h.groups.resumeAll);
    await h.settle(tester);
    expect([for (final a in h.fake.argsOf['group_set_location']!) if (a['on'] == true) a['group']], ['g1'], reason: 'a new pause over all stops the rest');
    await h.dispose(tester);
  });

  test('the sharing engine opens only once the saved layout (the Groups switch) was read; a layout that fails to read does not block it', () async {
    final layout = Completer<void>();
    var opened = 0;
    final done = openSharingAfterLayout(layout.future, () async => opened++);
    await Future<void>.delayed(Duration.zero);
    expect(opened, 0, reason: 'not before the layout is read: groups_off would be left out');
    layout.complete();
    await done;
    expect(opened, 1);
    await openSharingAfterLayout(Future<void>.error(StateError('unreadable')), () async => opened++);
    expect(opened, 2);
  });

  testWidgets('a group invite scanned from the Sharing screen\'s Enter a link code keeps its anchor and group name for the join', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.name = 'Matt\'s Pixel';
    await g.start(tester);
    await tester.runAsync(g.sharing.refresh);
    final cam = FakeLinkScanner('cachelink://link/CACHE-AAAA-BBBB-CCCC-DDDD?n=Family&a=$anchor');
    await show(tester, g, SharingPage(sharing: g.sharing, groups: g.env, scanner: cam));
    await tester.tap(find.text('Enter a link code'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('scan-code')));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await g.settle(tester);
    expect(cam.opened, isTrue);
    expect(find.byType(JoinGroupPage), findsOneWidget);
    await tapKey(tester, g, 'join-go');
    expect(g.fake.argsOf['group_join_code']!.last, {'code': 'CACHE-AAAA-BBBB-CCCC-DDDD', 'anchor': anchor});
    await g.dispose(tester);
  });

  testWidgets('a car-only cold start (no phone screen has come) reads as background until the phone\'s screen is actually in front', (tester) async {
    final g = await GroupsRig.create(tester);
    AppLifecycleState? screen; // Android Auto started Cache with the phone app closed: the platform has said nothing (or detached)
    final loc = LocationService(source: RigPositionSource(), settingsDirOverride: g.r.dir, phoneScreen: () => screen);
    loc.carScreen(true);
    final cold = Fix(lat: 1, lon: 2, accuracyM: 5, time: DateTime(2026, 12, 12, 9));
    loc.publish(cold);
    expect(loc.takenInFront(cold), isFalse, reason: 'the start counts as in front for the stream, not for the groups');
    expect(groupFixIsBackground(cold, backgroundFix: null, takenInFront: loc.takenInFront(cold)), isTrue);
    screen = AppLifecycleState.detached;
    final still = Fix(lat: 1, lon: 2.1, accuracyM: 5, time: DateTime(2026, 12, 12, 9, 1));
    loc.publish(still);
    expect(loc.takenInFront(still), isFalse);
    // The phone app is opened: from then on its fixes are in front.
    screen = AppLifecycleState.resumed;
    loc.didChangeAppLifecycleState(AppLifecycleState.resumed);
    final opened = Fix(lat: 1, lon: 2.2, accuracyM: 5, time: DateTime(2026, 12, 12, 9, 2));
    loc.publish(opened);
    expect(loc.takenInFront(opened), isTrue);
    loc.dispose();
    await g.start(tester);
    await g.dispose(tester);
  });

  testWidgets('a join request is answered once from this device: a second tap or a notification\'s button before the refresh sends nothing', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.joinRequests.add({...joinRequest('q1', 'Bob\'s Pixel'), 'host_name': 'Mom\'s Pixel', 'host_is_me': false});
    await g.start(tester);
    final hold = Completer<void>();
    g.fake.before = (method, args) async {
      if (method == 'group_join_answer') await hold.future;
    };
    await show(tester, g, Scaffold(body: ListenableBuilder(listenable: g.groups, builder: (_, _) => JoinRequestCard(request: g.groups.requests.single, groups: g.groups))));
    await tester.tap(find.byKey(const ValueKey('request-approve')));
    await tester.pump();
    expect(tester.widget<OutlinedButton>(find.byKey(const ValueKey('request-reject'))).onPressed, isNull, reason: 'locked from the first tap');
    await tester.tap(find.byKey(const ValueKey('request-reject')));
    await tester.pump();
    // An old notification's No arrives too.
    unawaited(g.groups.answerRequest('q1', approve: false));
    hold.complete();
    await g.settle(tester);
    expect(g.fake.argsOf['group_join_answer'], [{'request': 'q1', 'approve': true}]);
    expect(g.groups.answeredHere('q1'), isTrue);
    await g.dispose(tester);

    // One that did not go through can be answered again.
    final h = await GroupsRig.create(tester);
    h.fake.add('g1', 'Family', who: family());
    h.fake.joinRequests.add({...joinRequest('q1', 'Bob\'s Pixel'), 'host_name': 'Mom\'s Pixel', 'host_is_me': false});
    await h.start(tester);
    h.fake.refuse['group_join_answer'] = 'offline';
    Object? err;
    await tester.runAsync(() async {
      try {
        await h.groups.answerRequest('q1', approve: true);
      } catch (e) {
        err = e;
      }
    });
    expect(err, isA<CacheSearchException>());
    expect(h.groups.answeredHere('q1'), isFalse);
    await tester.runAsync(() => h.groups.answerRequest('q1', approve: true));
    expect(h.fake.argsOf['group_join_answer']!.last, {'request': 'q1', 'approve': true});
    await h.dispose(tester);
  });

  testWidgets('Cancel during the refresh after the join answered still undoes the join', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.invites.add({'invite': 'inv1', 'group': 'g9', 'name': 'Family', 'members': 4, 'from': 'Matt\'s Pixel', 'words': ['maple', 'river', 'lamp'], 'expires': DateTime.now().millisecondsSinceEpoch + 100000});
    g.fake.name = 'Matt\'s Pixel';
    await g.start(tester);
    await tester.runAsync(g.sharing.refresh);
    // The engine answers with the group (g9, not held before) and changes nothing else, so the refresh after the answer is this dialog's.
    g.fake.joinGivesGroup = 'g9';
    final refreshing = Completer<void>();
    var answered = false;
    g.fake.before = (method, args) async {
      if (method == 'group_answer') answered = true;
      if (method == 'groups' && answered && !refreshing.isCompleted) await refreshing.future;
    };
    await show(tester, g, GroupInviteGate(env: g.env, child: const Scaffold(body: Text('page'))));
    await tester.tap(find.text('Join'));
    await g.settle(tester);
    expect(g.fake.argsOf['group_answer']!.single['join'], isTrue, reason: 'the join answered; the refresh after it is held');
    await tester.tap(find.text('Cancel'));
    await g.settle(tester);
    refreshing.complete();
    await g.settle(tester);
    await g.settle(tester);
    expect(g.fake.argsOf['group_leave']!.single['group'], 'g9', reason: 'the group it got is left');
    expect(find.byType(GroupPage), findsNothing);
    expect(find.text('page'), findsOneWidget);
    await g.dispose(tester);
  });

  // Cancel during the refresh after an invite join; [letInMeanwhile] lets the device into g9 another way (a newer admission) first.
  Future<GroupsRig> cancelDuringRefresh(WidgetTester tester, {int? admission, bool letInMeanwhile = false}) async {
    final g = await GroupsRig.create(tester);
    g.fake.invites.add({'invite': 'inv1', 'group': 'g9', 'name': 'Family', 'members': 4, 'from': 'Matt\'s Pixel', 'words': ['maple', 'river', 'lamp'], 'expires': DateTime.now().millisecondsSinceEpoch + 100000});
    g.fake.name = 'Matt\'s Pixel';
    await g.start(tester);
    await tester.runAsync(g.sharing.refresh);
    g.fake.joinGivesGroup = 'g9';
    g.fake.joinAdmission = admission;
    final refreshing = Completer<void>();
    var answered = false;
    g.fake.before = (method, args) async {
      if (method == 'group_answer') answered = true;
      if (method == 'groups' && answered && !refreshing.isCompleted) await refreshing.future;
    };
    await show(tester, g, GroupInviteGate(env: g.env, child: const Scaffold(body: Text('page'))));
    await tester.tap(find.text('Join'));
    await g.settle(tester);
    await tester.tap(find.text('Cancel'));
    await g.settle(tester);
    if (letInMeanwhile) {
      // An approved join request let the device in as well: a newer admission, and the group is listed.
      g.fake.latestAdmission = (admission ?? 0) + 1;
      g.fake.add('g9', 'Family', admin: false, who: [
        {'dev': 'adm', 'name': 'Matt\'s Pixel', 'admin': true, 'added_at': 1700000000000, 'this_device': false},
        {'dev': 'me', 'name': 'Test phone', 'admin': false, 'added_at': 1700000000000, 'this_device': true},
      ]);
    }
    refreshing.complete();
    await g.settle(tester);
    await g.settle(tester);
    return g;
  }

  testWidgets('Cancel during the refresh passes the join\'s admission to group_leave', (tester) async {
    final g = await cancelDuringRefresh(tester, admission: 7);
    expect(g.fake.argsOf['group_leave']!.single, {'group': 'g9', 'admission': 7});
    await g.dispose(tester);
  });

  testWidgets('Cancel during the refresh: the engine keeps the group a newer admission let in, and the app keeps it listed', (tester) async {
    final g = await cancelDuringRefresh(tester, admission: 7, letInMeanwhile: true);
    expect(g.fake.argsOf['group_leave']!.single['admission'], 7);
    expect(g.env.groups.groups.map((x) => x.id), contains('g9'), reason: 'kept: the group stays listed');
    expect(g.env.groups.leftGroups, isNot(contains('g9')), reason: 'kept: no left message');
    expect(find.text(inviteCancelUndoFailed('Family')), findsNothing);
    expect(find.byType(GroupPage), findsNothing);
    await g.dispose(tester);
  });

  testWidgets('Cancel during the refresh with a reply that has no admission leaves as before', (tester) async {
    final g = await cancelDuringRefresh(tester);
    expect(g.fake.argsOf['group_leave']!.single, {'group': 'g9'}, reason: 'no admission sent');
    expect(g.env.groups.leftGroups, contains('g9'));
    await g.dispose(tester);
  });

  testWidgets('an invite from a linked device that is the group\'s only member does not promise another member\'s yes', (tester) async {
    for (final members in [1, 3]) {
      final g = await GroupsRig.create(tester);
      g.fake.invites.add({'invite': 'inv1', 'group': 'g9', 'name': 'Family', 'members': members, 'from': 'Matt\'s Pixel', 'linked': true, 'words': <String>[], 'expires': DateTime.now().millisecondsSinceEpoch + 100000});
      g.fake.name = 'Matt\'s Tablet';
      await g.start(tester);
      await tester.runAsync(g.sharing.refresh);
      await show(tester, g, GroupInviteGate(env: g.env, child: const Scaffold(body: Text('page'))));
      await g.settle(tester);
      if (members == 1) {
        expect(find.text('Matt\'s Pixel is the only member of Family, so no one else needs to say yes.'), findsOneWidget);
        expect(find.textContaining('Someone else'), findsNothing);
      } else {
        expect(find.text('Someone else in Family says yes before you are in.'), findsOneWidget);
      }
      await g.dispose(tester);
    }
  });

  // ---- a request that let this device in is kept by the engine as a "joined" row ----
  testWidgets('a joined row first seen as joined is announced once, dismissed, and never shown as a waiting card; the group stays', (tester) async {
    final g = await GroupsRig.create(tester);
    final came = <String>[];
    await g.start(tester);
    final sub = g.groups.joinedGroups.listen((x) => came.add(x.id));
    await show(tester, g, GroupsScreen(env: g.env));
    g.fake.add('g7', 'Family', who: family());
    g.fake.joining.add({'request': 'r1', 'group_name': 'Family', 'state': 'joined', 'group': 'g7'});
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(came, ['g7']);
    expect(g.fake.calls.where((c) => c == 'group_join_dismiss').length, 1);
    expect(g.fake.joining, isEmpty);
    expect(g.groups.joining, isEmpty);
    expect(find.byKey(const ValueKey('joining-r1')), findsNothing);
    expect(g.groups.byId('g7'), isNotNull);
    expect(g.fake.calls, isNot(contains('group_leave')));
    expect(g.fake.calls, isNot(contains('group_remove')));
    unawaited(sub.cancel()); // not awaited: a broadcast cancel answers on the root zone, which a widget test never runs
    await g.dispose(tester);
  });

  testWidgets('a joined row whose group is not listed yet shows no card and is announced once the group is listed', (tester) async {
    final g = await GroupsRig.create(tester);
    final came = <String>[];
    await g.start(tester);
    final sub = g.groups.joinedGroups.listen((x) => came.add(x.id));
    await show(tester, g, GroupsScreen(env: g.env));
    g.fake.joining.add({'request': 'r1', 'group_name': 'Family', 'state': 'joined', 'group': 'g7'});
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(find.byKey(const ValueKey('joining-r1')), findsNothing);
    expect(came, isEmpty);
    expect(g.fake.joining, hasLength(1));
    g.fake.add('g7', 'Family', who: family());
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(came, ['g7']);
    expect(g.fake.joining, isEmpty);
    unawaited(sub.cancel()); // not awaited: a broadcast cancel answers on the root zone, which a widget test never runs
    await g.dispose(tester);
  });

  testWidgets('a request seen waiting and then joined is announced once only', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.joining.add({'request': 'r1', 'group_name': 'Family', 'state': 'waiting', 'group': null});
    await g.start(tester);
    final came = <String>[];
    final sub = g.groups.joinedGroups.listen((x) => came.add(x.id));
    // The engine keeps the request as a joined row now, and lists the group.
    g.fake.joining.first['state'] = 'joined';
    g.fake.joining.first['group'] = 'g7';
    g.fake.joinState = 'joined';
    g.fake.joinedGroup = 'g7';
    g.fake.add('g7', 'Family', who: family());
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(came, ['g7']);
    expect(g.fake.calls.where((c) => c == 'group_join_dismiss').length, 1);
    expect(g.fake.joining, isEmpty);
    expect(g.groups.joining, isEmpty);
    expect(g.groups.byId('g7'), isNotNull);
    unawaited(sub.cancel()); // not awaited: a broadcast cancel answers on the root zone, which a widget test never runs
    await g.dispose(tester);
  });
}
