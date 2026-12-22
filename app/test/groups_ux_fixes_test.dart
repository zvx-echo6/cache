// The Groups fixes from the 2026-12-12 reviews: names people can tell apart, notifications that are offered and kept, the ways to
// join, owner proof before a removal, the per-group "keep sharing when Cache is closed" choice, and Groups off in the engine.

import 'package:cache/groups/group_change_notices.dart';
import 'package:cache/groups/groups_env.dart';
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/groups/groups_text.dart';
import 'package:cache/location/location_service.dart';
import 'package:cache/nav/notification_access.dart';
import 'package:cache/platform/connection_keep.dart';
import 'package:cache/platform/device_lock.dart';
import 'package:cache/settings/location_access.dart';
import 'package:cache/sharing/groups_models.dart';
import 'package:cache/sharing/nearby.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';
import 'support/settings_rig.dart';

Future<void> show(WidgetTester tester, GroupsRig g, Widget page, {double scale = 1}) async {
  await tester.pumpWidget(MaterialApp(
    theme: buildTheme(CacheThemeId.dark),
    builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
    home: page,
  ));
  await g.settle(tester);
}

Future<void> tapKey(WidgetTester tester, GroupsRig g, String key) async {
  final f = find.byKey(ValueKey(key));
  await tester.ensureVisible(f);
  await tester.tap(f);
  await g.settle(tester);
}

class _Sink implements GroupChangeSink {
  final List<({String id, String title, String body, String? request})> shown = [];
  final List<String> cancelled = [];
  /// How many of the next shows fail (the system would not show them).
  int failNext = 0;

  @override
  Future<bool> show({required String id, required String title, required String body, String? request}) async {
    if (failNext > 0) {
      failNext--;
      return false;
    }
    shown.add((id: id, title: title, body: body, request: request));
    return true;
  }

  @override
  Future<void> cancel(String id) async => cancelled.add(id);
}

List<Map<String, Object?>> family() => [
  member('me', 'Matt\'s Pixel', admin: true, me: true),
  member('iph', 'iPhone'),
  member('kid', 'Kids\' tablet'),
];

void main() {
  // ---- names ----
  test('members with the same name are numbered by device key; this device is left out; a default name is one Cache gave', () {
    final l = memberLabels([
      (dev: 'b', name: 'iPhone', me: false),
      (dev: 'a', name: 'iphone', me: false),
      (dev: 'me', name: 'iPhone', me: true),
      (dev: 'c', name: 'Mom', me: false),
    ]);
    expect(l, {'a': 'iphone (1)', 'b': 'iPhone (2)', 'me': 'iPhone', 'c': 'Mom'});
    expect(isDefaultName('Android device'), isTrue);
    expect(isDefaultName('iPhone'), isTrue);
    expect(isDefaultName(null), isTrue);
    expect(isDefaultName('Mom'), isFalse);
  });

  test('the own row and the member rows never say "now" before a location went; a last place says when', () {
    final now = DateTime(2026, 12, 9, 15);
    const on = GroupSharing(state: GroupShareState.sharing, precision: GroupPrecision.exact);
    expect(ownStatusText(on, null, now), 'Sharing location · No location from this device yet');
    expect(ownStatusText(const GroupSharing(state: GroupShareState.off, precision: GroupPrecision.exact), null, now), 'Not sharing location');
    expect(pastText(DateTime(2026, 12, 9, 13, 5), now), '1:05 PM');
    expect(pastText(DateTime(2026, 12, 8, 13, 5), now), 'yesterday 1:05 PM');
    expect(pastText(DateTime(2026, 12, 1, 13, 5), now), 'Dec 1, 1:05 PM');
  });

  testWidgets('Create asks "Your name in groups" and saves it as the device name before the group is made', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.name = 'Android device';
    await tester.runAsync(g.sharing.refresh);
    await g.start(tester);
    await show(tester, g, CreateGroupPage(env: g.env));
    expect(find.text('Your name in groups'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('group-name')), 'Family');
    await tester.pump();
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('group-create'))).onPressed, isNull, reason: 'Cache\'s own name is not offered: the person names themself');
    await tester.enterText(find.byKey(const ValueKey('your-name')), 'Mom');
    await tester.pump();
    await tapKey(tester, g, 'group-create');
    expect(g.fake.argsOf['set_name']!.last, {'name': 'Mom'});
    expect(g.fake.calls.indexOf('set_name'), lessThan(g.fake.calls.indexOf('group_create')), reason: 'the group keeps the name its maker had');
    await g.dispose(tester);
  });

  testWidgets('the Join confirm asks the name too: Join waits for one', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.name = 'Android device';
    await tester.runAsync(g.sharing.refresh);
    await g.start(tester);
    await show(tester, g, JoinGroupPage(env: g.env, initialCode: 'CACHE-AAAA-BBBB-CCCC-DDDD'));
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('join-go'))).onPressed, isNull);
    await tester.enterText(find.byKey(const ValueKey('your-name')), 'Sam');
    await tester.pump();
    await tapKey(tester, g, 'join-go');
    expect(g.fake.argsOf['group_join_code']!.single, {'code': 'CACHE-AAAA-BBBB-CCCC-DDDD', 'name': 'Sam'});
    expect(g.fake.argsOf['set_name']!.single, {'name': 'Sam'});
    expect(g.fake.calls.indexOf('group_join_code'), lessThan(g.fake.calls.indexOf('set_name')));
    await g.dispose(tester);
  });

  testWidgets('this device\'s row reads "<name> (you)" with Change; Change says the name goes to every group, in time', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('Matt\'s Pixel (you)'), findsOneWidget, reason: 'the name this device joined with');
    await tapKey(tester, g, 'own-name-change');
    expect(find.text('Your name in groups'), findsWidgets, reason: 'the title (and the field\'s label)');
    expect(find.text('This name goes to all your groups, including the ones you are already in. Some members may see your old name for a while. Here you are Matt\'s Pixel.'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('your-name')), 'Matt');
    await tester.pump();
    await tapKey(tester, g, 'own-name-save');
    expect(g.fake.argsOf['set_name']!.last, {'name': 'Matt'});
    expect(find.text('Saved. Your groups get Matt over time; some members may see your old name for a while.'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('two members with one name are told apart on the group page', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: [member('me', 'Matt\'s Pixel', me: true), member('b', 'iPhone'), member('a', 'iPhone')]);
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('iPhone (1)'), findsOneWidget);
    expect(find.text('iPhone (2)'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('a request from a device that never set a name says so; a named one does not', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.joinRequests.addAll([joinRequest('r1', 'Android device'), joinRequest('r2', 'Bob\'s Pixel')]);
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.byKey(const ValueKey('unnamed-note')), findsOneWidget);
    expect(find.text(kUnnamedRequestNote), findsOneWidget);
    await g.dispose(tester);
  });

  // ---- notifications ----
  testWidgets('right after a create, notifications are offered with a one-line reason, whether or not location is shared', (tester) async {
    final g = await GroupsRig.create(tester);
    var asked = 0;
    var status = NotificationPermission.notAsked;
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: null, ios: false, askNotifications: () async => asked++, notificationStatus: () async => status));
    await show(tester, g, CreateGroupPage(env: g.env));
    await tester.enterText(find.byKey(const ValueKey('group-name')), 'Family');
    await tester.pump();
    await tapKey(tester, g, 'group-create');
    expect(find.byKey(const ValueKey('notify-title')), findsOneWidget);
    expect(find.text(kNotificationsWhy), findsOneWidget);
    await tapKey(tester, g, 'notify-allow');
    expect(asked, 1);
    expect(g.fake.calls, isNot(contains('group_set_location')), reason: 'location stays off');
    await g.dispose(tester);

    // Already answered: nothing is shown.
    final h = await GroupsRig.create(tester);
    status = NotificationPermission.allowed;
    await h.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: null, ios: false, askNotifications: () async => asked++, notificationStatus: () async => status));
    h.fake.add('g1', 'Family', who: family());
    await h.groups.refresh();
    await show(tester, h, GroupPage(env: h.env, groupId: 'g1', justCreated: true));
    expect(find.byKey(const ValueKey('notify-title')), findsNothing);
    await h.dispose(tester);
  });

  testWidgets('a request notification that could not be shown is tried again; it counts as told only once it showed', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    final sink = _Sink()..failNext = 1;
    final n = GroupChangeNotices(groups: g.groups, sink: sink, inBackground: () => true);
    g.fake.joinRequests.add(joinRequest('r1', 'Bob\'s Pixel'));
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    expect(sink.shown, isEmpty);
    n.check();
    await g.settle(tester);
    expect(sink.shown.map((s) => s.id), [GroupChangeNotices.requestId('r1')]);
    n.check();
    await g.settle(tester);
    expect(sink.shown, hasLength(1), reason: 'told once');
    n.dispose();
    await g.dispose(tester);
  });

  testWidgets('this device\'s own request said no to, or run out, is told in the background; a failed show is tried again', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.joining.add({'request': 'r1', 'group_name': 'Family', 'state': 'waiting', 'group': null});
    await g.start(tester);
    final sink = _Sink()..failNext = 1;
    final n = GroupChangeNotices(groups: g.groups, sink: sink, inBackground: () => true);
    n.check();
    g.fake.joining.first['state'] = 'rejected';
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    expect(sink.shown, isEmpty, reason: 'the first show failed');
    n.check();
    await g.settle(tester);
    expect(sink.shown.single.title, 'Not accepted');
    expect(sink.shown.single.body, 'A member of Family said no, so you were not added.');
    n.dispose();
    await g.dispose(tester);
  });

  test('a join said no to and one that ran out are told to the members too', () {
    ActivityEntry e(String kind, Map<String, Object?> d) => ActivityEntry.fromJson(activityRow(1, kind, d));
    expect(groupChangeText(e('join_rejected', {'name': 'Eve\'s phone', 'by_name': 'Mom'}))!.body, 'Mom said no to Eve\'s phone');
    expect(groupChangeText(e('join_expired', {'name': 'Zed\'s phone'}))!.body, 'Zed\'s phone asked to join, and nobody answered in time');
  });

  test('on Android the connection service is kept for groups alone, without linked devices', () {
    expect(connectionKeepWanted(android: true, reticulum: true, sharingRunning: true, linkedDevices: 0, groups: 1), isTrue);
    expect(connectionKeepWanted(android: true, reticulum: true, sharingRunning: true, linkedDevices: 0), isFalse);
    expect(connectionKeepWanted(android: false, reticulum: true, sharingRunning: true, linkedDevices: 0, groups: 2), isFalse);
  });

  // ---- joining ----
  testWidgets('Join a group offers Enter code, Scan QR code and Find a phone nearby; nearby makes this phone discoverable', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, scanner: FakeLinkScanner('x'), confirmLock: null, ios: false, nearby: () => NearbyController(c.sharing.callQuiet, every: const Duration(days: 1))));
    await show(tester, g, JoinGroupPage(env: g.env));
    expect(find.byKey(const ValueKey('join-code')), findsOneWidget);
    expect(find.text('Scan a code'), findsOneWidget);
    expect(find.text('Find a phone nearby'), findsOneWidget);
    await tapKey(tester, g, 'join-nearby');
    expect(find.byType(JoinNearbyPage), findsOneWidget);
    expect(g.fake.calls, contains('pairing_open'), reason: 'this phone can be seen while the page is open');
    expect(find.textContaining('Link'), findsNothing, reason: 'never offers to link the phones');
    Navigator.of(tester.element(find.byType(JoinNearbyPage))).pop();
    await g.settle(tester);
    expect(g.fake.calls, contains('pairing_close'));
    await g.dispose(tester);
  });

  testWidgets('a waiting request says who to ask, that the page can close, and when it ends', (tester) async {
    final g = await GroupsRig.create(tester);
    final ends = DateTime.now().add(const Duration(minutes: 30));
    g.fake.joining.add({'request': 'r1', 'group_name': 'Family', 'state': 'waiting', 'group': null, 'expires': ends.millisecondsSinceEpoch});
    await g.start(tester);
    await show(tester, g, GroupsScreen(env: g.env));
    expect(find.textContaining('Ask someone in Family to open Cache and tap Approve. You can close this page'), findsOneWidget);
    expect(find.textContaining('The request ends at ${untilText(ends, DateTime.now())}.'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('the legacy share includes the code, expiry and a path available with Groups off', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    final sent = <String>[];
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: null, ios: false, share: (t) async => sent.add(t)));
    await show(tester, g, InviteCodePage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'share-link');
    expect(sent.single, startsWith('Join my group "Family" in Cache: '));
    expect(sent.single, contains('Modules → Join a group and type CACHE-AAAA-BBBB-CCCC-DDDD'));
    expect(sent.single, contains('Works until '));
    await g.dispose(tester);
  });

  testWidgets('the Groups screen with no groups says what Groups is for', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    await show(tester, g, GroupsScreen(env: g.env));
    expect(find.text(kGroupsIntro), findsOneWidget);
    expect(find.text('Join a group'), findsOneWidget);
    await g.dispose(tester);
  });

  // ---- removal and being removed ----
  testWidgets('a phone with no screen lock set removes nothing and says to set one up', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, confirmLock: (t, d) async => DeviceLockResult.none));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'member-kid');
    await tapKey(tester, g, 'member-remove');
    await tapKey(tester, g, 'remove-confirm');
    expect(g.fake.argsOf['group_remove'], anyOf(isNull, isEmpty));
    expect(find.text(kNoLockToRemove), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('once this device is out of the group the page says so plainly, with Back to Groups', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    g.fake.groups.clear();
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    expect(find.byKey(const ValueKey('group-gone')), findsOneWidget);
    expect(find.textContaining("You can't see its members any more, and nothing new goes to them. They may still see your last shared location."), findsOneWidget);
    expect(find.byKey(const ValueKey('back-to-groups')), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('an answered request\'s card shows on one visit, not every time after', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    g.fake.joinRequests.add(joinRequest('r2', 'Ann\'s phone', state: 'approved', byName: 'Mom'));
    await g.start(tester);
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('Mom let Ann\'s phone in'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('Mom let Ann\'s phone in'), findsNothing);
    await g.dispose(tester);
  });

  // ---- keep sharing when Cache is closed; Groups off ----
  testWidgets('"Keep sharing when Cache is closed" is a per-group switch; on asks first and tells the engine', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', state: 'sharing', precision: 'exact', who: family());
    final loc = LocationService(source: RigPositionSource(), settingsDirOverride: g.r.dir);
    final access = FakeAccess(LocationAccess.always);
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, location: loc, access: access, ios: false));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text(backgroundLine(false, 'Family')), findsOneWidget, reason: 'a group from before is off: the choice is made again');
    await tapKey(tester, g, 'background-switch');
    expect(find.text('Keep sharing when Cache is closed?'), findsOneWidget);
    await tapKey(tester, g, 'explainer-continue');
    await g.settle(tester, ms: 120);
    expect(g.fake.argsOf['group_set_location']!.last, {'group': 'g1', 'background': true});
    expect(find.text(backgroundLine(true, 'Family')), findsOneWidget);
    await tapKey(tester, g, 'background-switch');
    expect(g.fake.argsOf['group_set_location']!.last, {'group': 'g1', 'background': false});
    loc.dispose();
    await g.dispose(tester);
  });

  testWidgets('turning sharing on sends the "only while Cache is open" choice with it', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: family());
    final loc = LocationService(source: RigPositionSource(), settingsDirOverride: g.r.dir);
    await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, location: loc, access: FakeAccess(LocationAccess.whileUsing), ios: false));
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    await tapKey(tester, g, 'share-switch');
    await tapKey(tester, g, 'explainer-while-open');
    await g.settle(tester, ms: 120);
    expect(g.fake.argsOf['group_set_location']!.last, containsPair('background', false));
    expect(g.fake.argsOf['group_set_location']!.last, containsPair('on', true));
    loc.dispose();
    await g.dispose(tester);
  });

  testWidgets('Groups off: the engine is the record; the switch follows it, and nothing here ever turns Groups back on', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final moved = <bool>[];
    // The engine says off while the switch is on (turned off elsewhere, or it took the off and the switch had not moved yet): the switch
    // goes off, and nothing is written.
    g.fake.groupsOff = true;
    await tester.runAsync(g.sharing.refresh);
    await tester.runAsync(() => g.groups.reconcileModule(moduleOn: true, setModuleOn: moved.add));
    expect(moved, [false]);
    expect(g.fake.argsOf['groups_set_enabled'], isNull);
    // The switch is off and the engine is on (it went off while the engine could not be told): the engine is told off.
    g.fake.groupsOff = false;
    await tester.runAsync(g.sharing.refresh);
    await tester.runAsync(() => g.groups.reconcileModule(moduleOn: false, setModuleOn: moved.add));
    expect(g.fake.argsOf['groups_set_enabled']!.single, {'on': false});
    expect(moved, [false], reason: 'the switch is not turned on by the engine');
    await g.dispose(tester);
  });

  testWidgets('while the switch is being moved the two are not brought in line, so a refresh half-way cannot undo it', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.groupsOff = true;
    await g.start(tester);
    await tester.runAsync(g.sharing.refresh);
    final moved = <bool>[];
    // Turning Groups on: the engine is told first; a refresh that lands before the switch moves changes nothing.
    await tester.runAsync(() async {
      final on = g.groups.moduleOn();
      await g.groups.reconcileModule(moduleOn: false, setModuleOn: moved.add);
      await on;
    });
    expect(g.fake.argsOf['groups_set_enabled']!.single, {'on': true});
    expect(g.groups.moduleChanging, isTrue, reason: 'until the switch has moved');
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    expect(g.groups.moduleChanging, isFalse);
    expect(moved, isEmpty);
    await g.dispose(tester);
  });

  testWidgets('an off the engine refuses is said, and the module stays on; one that could not be told in the background is shown', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.groupsOff = false;
    await g.start(tester);
    await tester.runAsync(g.sharing.refresh);
    g.fake.refuse['groups_set_enabled'] = 'the disk is full';
    Object? refused;
    await tester.runAsync(() async {
      try {
        await g.groups.moduleOff();
      } catch (e) {
        refused = e;
      }
    });
    expect(refused, isNotNull, reason: 'the refusal reaches the switch, which stays on');
    expect(g.groups.moduleChanging, isFalse);
    g.fake.refuse['groups_set_enabled'] = 'the disk is full';
    await tester.runAsync(() => g.groups.reconcileModule(moduleOn: false, setModuleOn: (_) {}));
    expect(g.groups.offError, 'the disk is full');
    await g.dispose(tester);
  });

  // ---- large text ----
  testWidgets('at large text the pause buttons stack, and the switch reads "Share my location with Family"', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', state: 'sharing', precision: 'exact', who: family());
    await g.start(tester);
    final handle = tester.ensureSemantics();
    await show(tester, g, GroupPage(env: g.env, groupId: 'g1'), scale: 2);
    final a = tester.getTopLeft(find.byKey(const ValueKey('pause-hour')));
    final b = tester.getTopLeft(find.byKey(const ValueKey('pause-tomorrow')));
    expect(b.dy, greaterThan(a.dy), reason: 'one under the other');
    expect(find.bySemanticsLabel(RegExp('Share my location with Family')), findsOneWidget);
    expect(tester.takeException(), isNull);
    handle.dispose();
    await g.dispose(tester);
  });
}
