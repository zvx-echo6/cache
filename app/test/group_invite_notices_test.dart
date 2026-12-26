import 'dart:async';

import 'package:cache/groups/group_invite_notices.dart';
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/theme.dart';
import 'package:cache/weather/alert_notifier.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';

class _Sink implements GroupInviteSink {
  final List<Map<String, Object?>> shown = [];
  final List<String> cancelled = [];

  @override
  Future<bool> show({required String id, required String title, required String body, DateTime? expires}) async {
    shown.add({'id': id, 'title': title, 'body': body, 'expires': expires});
    return true;
  }

  @override
  Future<void> cancel(String id) async => cancelled.add(id);
}

Map<String, Object?> _invite(GroupsRig g, {String id = 'inv1', String from = 'Matt\'s Pixel', int secs = 120}) => {
  'invite': id,
  'group': 'g9',
  'name': 'Family',
  'members': 4,
  'from': from,
  'words': ['maple', 'river', 'lamp'],
  'expires': g.clock.millisecondsSinceEpoch + secs * 1000,
};

/// An invite arrives at the engine and the controller asks for it.
Future<void> _arrive(WidgetTester tester, GroupsRig g, Map<String, Object?> invite) async {
  g.fake.invites.add(invite);
  g.fake.bump();
  await tester.runAsync(g.groups.refresh);
  await g.settle(tester);
}

void main() {
  testWidgets('in the background, an invite gets one notification with the inviter, the group and where to go', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final sink = _Sink();
    final n = GroupInviteNotices(groups: g.groups, sink: sink, inBackground: () => true);
    await _arrive(tester, g, _invite(g));
    expect(sink.shown, hasLength(1));
    expect(sink.shown.single['id'], 'inv1');
    expect(sink.shown.single['title'], 'Matt\'s Pixel invited you to a group');
    expect(sink.shown.single['body'], 'Family. Open Cache to join.');
    n.dispose();
    await g.dispose(tester);
  });

  testWidgets('no name from the inviter says "A device"', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final sink = _Sink();
    final n = GroupInviteNotices(groups: g.groups, sink: sink, inBackground: () => true);
    await _arrive(tester, g, _invite(g, from: ''));
    expect(sink.shown.single['title'], 'A device invited you to a group');
    n.dispose();
    await g.dispose(tester);
  });

  testWidgets('the same invite is not told again while it stays, and a second invite is told once', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final sink = _Sink();
    final n = GroupInviteNotices(groups: g.groups, sink: sink, inBackground: () => true);
    await _arrive(tester, g, _invite(g));
    for (var i = 0; i < 3; i++) {
      g.fake.bump();
      await tester.runAsync(g.groups.refresh);
      await g.settle(tester);
    }
    n.check();
    expect(sink.shown, hasLength(1));
    await _arrive(tester, g, _invite(g, id: 'inv2'));
    expect(sink.shown.map((s) => s['id']), ['inv1', 'inv2']);
    n.dispose();
    await g.dispose(tester);
  });

  testWidgets('nothing is shown while Cache is in front, and it is not shown late for an invite the person saw', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final sink = _Sink();
    var back = false;
    final n = GroupInviteNotices(groups: g.groups, sink: sink, inBackground: () => back);
    await _arrive(tester, g, _invite(g));
    expect(sink.shown, isEmpty);
    back = true;
    n.check();
    expect(sink.shown, hasLength(1), reason: 'an invite still live when Cache goes back is told once');
    n.dispose();
    await g.dispose(tester);
  });

  testWidgets('the notification is taken away when the invite is answered', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final sink = _Sink();
    final n = GroupInviteNotices(groups: g.groups, sink: sink, inBackground: () => true);
    await _arrive(tester, g, _invite(g));
    g.fake.invites.clear();
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(sink.cancelled, ['inv1']);
    n.dispose();
    await g.dispose(tester);
  });

  testWidgets('the notification is taken away when the invite expires, and a later invite is told again', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final sink = _Sink();
    final n = GroupInviteNotices(groups: g.groups, sink: sink, inBackground: () => true);
    await _arrive(tester, g, _invite(g, secs: 60));
    expect(sink.shown, hasLength(1));
    n.check(); // the end-of-invite timer is made here, in the test clock (the one made while the engine answered ran in real time)
    g.clock = g.clock.add(const Duration(seconds: 61));
    await tester.pump(const Duration(seconds: 62));
    expect(sink.cancelled, ['inv1']);
    await _arrive(tester, g, _invite(g, id: 'inv3'));
    expect(sink.shown.map((s) => s['id']), ['inv1', 'inv3']);
    n.dispose();
    await g.dispose(tester);
  });

  testWidgets('coming back to Cache takes the notification away and does not tell about the same invite again', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final sink = _Sink();
    final n = GroupInviteNotices(groups: g.groups, sink: sink, inBackground: () => true);
    await _arrive(tester, g, _invite(g));
    n.onFront();
    expect(sink.cancelled, ['inv1']);
    n.check();
    expect(sink.shown, hasLength(1));
    n.dispose();
    await g.dispose(tester);
  });

  testWidgets('tapping the notification opens the invite prompt for that invite, once', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final ctl = StreamController<String>.broadcast();
    addTearDown(ctl.close);
    const prompt = 'Matt\'s Pixel invites you to Family';
    await _arrive(tester, g, _invite(g));
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.dark),
      home: GroupInviteGate(env: g.env, taps: ctl.stream, child: const Scaffold(body: Text('Some page'))),
    ));
    await g.settle(tester);
    expect(find.text(prompt), findsOneWidget, reason: 'the prompt is up when Cache opens (it was made in the background)');
    ctl.add('inv1');
    await g.settle(tester);
    expect(find.text(prompt), findsOneWidget, reason: 'a tap while the prompt is up does not stack a second');
    // Not now closes it; the engine still has the invite (the phone kept it), and the gate does not show it again by itself
    await tester.tap(find.byKey(const ValueKey('words-cancel')));
    await g.settle(tester);
    g.fake.invites.add(_invite(g));
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(find.text(prompt), findsNothing);
    ctl.add('other');
    await g.settle(tester);
    expect(find.text(prompt), findsNothing, reason: 'another invite\'s tap shows nothing');
    ctl.add('inv1');
    await g.settle(tester);
    expect(find.text(prompt), findsOneWidget, reason: 'the tap brings the prompt back');
    await g.dispose(tester);
  });

  test('the payload of the notification carries the invite id and is not mistaken for an alert', () {
    expect(groupInviteFromPayload(groupInvitePayload('inv1')), 'inv1');
    expect(groupInviteFromPayload('{"place":"p","address":"a"}'), isNull);
    expect(groupInviteFromPayload('group-invite:'), isNull);
    expect(groupInviteFromPayload(null), isNull);
  });

  testWidgets('an invite whose group is held back until the inviter taps names no group', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    final sink = _Sink();
    final n = GroupInviteNotices(groups: g.groups, sink: sink, inBackground: () => true);
    await _arrive(tester, g, {..._invite(g), 'group': '', 'name': '', 'members': 0});
    expect(sink.shown.single['title'], 'Matt\'s Pixel invited you to a group');
    expect(sink.shown.single['body'], 'Open Cache to join.');
    n.dispose();
    await g.dispose(tester);
  });
}
