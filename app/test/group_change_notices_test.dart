import 'package:cache/groups/group_change_notices.dart';
import 'package:cache/groups/groups_text.dart';
import 'package:cache/nav/notification_access.dart';
import 'package:cache/sharing/groups_models.dart';
import 'package:cache/weather/alert_notifier.dart' show groupRequestFromPayload, groupRequestPayload, LocalAlertNotifier;
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';

class _Sink implements GroupChangeSink {
  final List<({String id, String title, String body, String? request})> shown = [];
  final List<String> cancelled = [];

  @override
  Future<bool> show({required String id, required String title, required String body, String? request}) async {
    shown.add((id: id, title: title, body: body, request: request));
    return true;
  }

  @override
  Future<void> cancel(String id) async => cancelled.add(id);
}

ActivityEntry entry(String kind, Map<String, Object?> data) => ActivityEntry.fromJson(activityRow(1, kind, data));

void main() {
  test('the notification texts for each change', () {
    expect(groupChangeText(entry('join_requested', {'name': 'Bob\'s Pixel'}))!.title, 'Let Bob\'s Pixel join Family?');
    expect(groupChangeText(entry('joined', {'name': 'Bob\'s Pixel'}))!.body, 'Bob\'s Pixel joined');
    expect(groupChangeText(entry('left', {'name': 'Tim\'s tablet'}))!.body, 'Tim\'s tablet left');
    expect(groupChangeText(entry('removed', {'name': 'Old phone', 'by_name': 'Mom'}))!.body, 'Mom removed Old phone');
    final r = groupChangeText(entry('renamed', {'old': 'Family', 'name': 'Family trip', 'by_name': 'Dad'}))!;
    expect((r.title, r.body), ('Family trip', 'Dad renamed the group from Family'));
    // What this device did itself is not announced, and neither is a kind people are not told about.
    expect(groupChangeText(entry('removed', {'name': 'Old phone', 'self': true})), isNull);
    expect(groupChangeText(entry('join_approved', {'name': 'Bob\'s Pixel', 'by_name': 'Mom'})), isNull);
  });

  test('a join request\'s payload reads back, and no other payload is taken for one', () {
    expect(groupRequestFromPayload(groupRequestPayload('r1')), 'r1');
    expect(groupRequestFromPayload('group-invite:i1'), isNull);
    expect(groupRequestFromPayload('group-request:'), isNull);
    expect(groupRequestFromPayload(null), isNull);
    expect(LocalAlertNotifier.kRequestCategory, 'group-request');
    expect((LocalAlertNotifier.kRequestApprove, LocalAlertNotifier.kRequestReject), ('approve', 'reject'));
  });

  testWidgets('in the background: a request is announced with its buttons, then taken away when answered; changes are announced once', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: [member('me', 'Matt\'s Pixel', admin: true, me: true), member('kid', 'Kid')]);
    await g.start(tester);
    var back = true;
    final sink = _Sink();
    final n = GroupChangeNotices(groups: g.groups, sink: sink, inBackground: () => back);
    // A request arrives, and a rename and a join happen.
    g.fake.joinRequests.add(joinRequest('r1', 'Bob\'s Pixel'));
    g.fake.activity.addAll([
      activityRow(1, 'join_requested', {'name': 'Bob\'s Pixel'}, t: g.groups.now.millisecondsSinceEpoch + 1000),
      activityRow(2, 'joined', {'name': 'Ann\'s phone'}, t: g.groups.now.millisecondsSinceEpoch + 2000),
      activityRow(3, 'renamed', {'old': 'Family', 'name': 'Trip', 'by_name': 'Mom'}, t: g.groups.now.millisecondsSinceEpoch + 3000),
    ]);
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    final ask = sink.shown.where((s) => s.request != null).toList();
    expect(ask.map((s) => (s.title, s.request)), [('Let Bob\'s Pixel join Family?', 'r1')]);
    expect(sink.shown.where((s) => s.request == null).map((s) => s.body), ['Ann\'s phone joined', 'Mom renamed the group from Family']);
    // Looking again tells nothing twice.
    n.check();
    await g.settle(tester);
    expect(sink.shown.length, 3);
    // The request is answered (by another member): its notification goes.
    g.fake.joinRequests.first['state'] = 'approved';
    await g.groups.refresh();
    await g.settle(tester);
    expect(sink.cancelled, [GroupChangeNotices.requestId('r1')]);
    back = false;
    n.dispose();
    await g.dispose(tester);
  });

  testWidgets('a request that came while Cache was in front is announced when Cache goes to the back, once, and stays until it is answered', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: [member('me', 'Matt\'s Pixel', admin: true, me: true), member('kid', 'Kid')]);
    await g.start(tester);
    var back = false;
    final sink = _Sink();
    final n = GroupChangeNotices(groups: g.groups, sink: sink, inBackground: () => back);
    // The join request arrives with Cache in front: its card is on the screen, so no notification.
    g.fake.joinRequests.add(joinRequest('r1', 'Bob\'s Pixel'));
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    expect(sink.shown, isEmpty);
    // Nothing else changes; Cache goes to the back: now it is announced, with its buttons.
    back = true;
    n.onBack();
    await g.settle(tester);
    expect(sink.shown.map((s) => (s.title, s.request)), [('Let Bob\'s Pixel join Family?', 'r1')]);
    n.onBack();
    await g.settle(tester);
    expect(sink.shown.length, 1, reason: 'once');
    // Back in front: the person may not open the group page, so the notification stays (it is still there after Cache was opened).
    back = false;
    n.onFront();
    await g.settle(tester);
    expect(sink.cancelled, isEmpty);
    // Answered: now it goes.
    g.fake.joinRequests.first['state'] = 'approved';
    await g.groups.refresh();
    await g.settle(tester);
    expect(sink.cancelled, [GroupChangeNotices.requestId('r1')]);
    n.dispose();
    await g.dispose(tester);
  });

  testWidgets('notification permission is asked when location sharing in a group first turns on, and not before', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: [member('me', 'Matt\'s Pixel', admin: true, me: true), member('kid', 'Kid')]);
    final access = _Access();
    await g.start(tester);
    final ask = GroupNotificationAsk(groups: g.groups, access: access);
    expect(access.asked, 0, reason: 'a group alone asks nothing');
    await g.groups.setOn('g1', on: true);
    await g.settle(tester);
    expect(access.asked, 1);
    await g.groups.setOn('g1', on: false);
    await g.groups.setOn('g1', on: true);
    await g.settle(tester);
    expect(access.asked, 1, reason: 'once for each run');
    ask.dispose();
    await g.dispose(tester);
  });

  test('the activity and notification words for removals, renames, adds and being removed', () {
    ActivityEntry e(String kind, Map<String, Object?> data) => entry(kind, data);
    expect(activityText(e('remove_requested', {'name': 'Old phone', 'by_name': 'Mom'})), 'Mom asked to remove Old phone');
    expect(activityText(e('remove_approved', {'name': 'Old phone', 'by_name': 'Dad'})), 'Dad approved removing Old phone');
    expect(activityText(e('remove_rejected', {'name': 'Old phone', 'by_name': 'Dad'})), 'Dad said no to removing Old phone');
    expect(activityText(e('remove_expired', {'name': 'Old phone'})), 'Removing Old phone: nobody answered in time');
    expect(activityText(e('rename_requested', {'old': 'Family', 'name': 'Trip', 'by_name': 'Mom'})), 'Mom asked to rename the group from Family to Trip');
    expect(activityText(e('rename_approved', {'name': 'Trip', 'by_name': 'Dad'})), 'Dad approved renaming the group to Trip');
    expect(activityText(e('add_approved', {'name': 'Watch', 'by_name': 'Dad'})), 'Dad let Watch in');
    expect(activityText(e('add_requested', {'name': 'Watch', 'self': true})), 'You asked to add Watch');
    expect(activityText(e('you_removed', {'by_name': 'Mom'})), 'You were removed from Family by Mom');
    // Outcomes are told to the members who did not do them; a request is told by its own notification, not as a change.
    expect(groupChangeText(e('remove_approved', {'name': 'Old phone', 'by_name': 'Dad'}))!.body, 'Dad approved removing Old phone');
    expect(groupChangeText(e('remove_approved', {'name': 'Old phone', 'by_name': 'Dad', 'self': true})), isNull);
    expect(groupChangeText(e('rename_expired', {'name': 'Trip'}))!.body, 'Renaming the group to Trip: nobody answered in time');
    final gone = groupChangeText(e('you_removed', {'by_name': 'Mom'}))!;
    expect((gone.title, gone.body), ('You were removed from Family', 'by Mom'));
    expect(groupChangeText(e('remove_requested', {'name': 'Old phone', 'by_name': 'Mom'})), isNull);
  });

  testWidgets('a removal request is announced to a member who can answer it, not to the member that started it', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family', who: [member('me', 'Matt\'s Pixel', admin: true, me: true), member('kid', 'Kid'), member('mom', 'Mom')]);
    await g.start(tester);
    final sink = _Sink();
    final n = GroupChangeNotices(groups: g.groups, sink: sink, inBackground: () => true);
    g.fake.joinRequests.addAll([
      {...joinRequest('x1', 'Kid'), 'kind': 'remove', 'host_name': 'Mom'},
      {...joinRequest('x2', 'Old phone'), 'kind': 'remove', 'host_is_me': true},
    ]);
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    expect(sink.shown.map((s) => (s.title, s.request)), [('Mom wants to remove Kid from Family', 'x1')]);
    n.dispose();
    await g.dispose(tester);
  });
}

class _Access implements NotificationAccess {
  int asked = 0;

  @override
  Future<NotificationPermission?> status() async => null;

  @override
  Future<bool> request() async {
    asked++;
    return true;
  }
}
