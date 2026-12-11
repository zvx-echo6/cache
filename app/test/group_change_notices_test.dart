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
}

class _Access implements NotificationAccess {
  int asked = 0;

  @override
  Future<bool> request() async {
    asked++;
    return true;
  }
}
