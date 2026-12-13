import 'package:cache/groups/group_change_notices.dart';
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/groups/groups_text.dart' show kUnnamedRequestNote;
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';

const _anyone = 'Anyone else in the group can answer. The first answer counts.';

Future<void> _show(WidgetTester tester, GroupsRig g, Widget page) async {
  await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: page));
  await g.settle(tester);
}

class _Sink implements GroupChangeSink {
  final List<String> bodies = [];

  @override
  Future<bool> show({required String id, required String title, required String body, String? request}) async {
    bodies.add(body);
    return true;
  }

  @override
  Future<void> cancel(String id) async {}
}

void main() {
  testWidgets('the approve card says "Anyone else can answer" only when another member can answer too', (tester) async {
    final g = await GroupsRig.create(tester);
    // This device is the only member: nobody else can answer.
    g.fake.add('g1', 'LinkTest', who: [member('me', 'Pixel', admin: true, me: true)]);
    g.fake.joinRequests.add(joinRequest('r1', 'Android device', groupName: 'LinkTest'));
    await g.start(tester);
    await _show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('Let Android device join LinkTest?'), findsOneWidget);
    expect(find.byKey(const ValueKey('request-approve')), findsOneWidget);
    expect(find.text(_anyone), findsNothing);
    // A removal of the only other member by a third: the starter and the target cannot answer, so nobody else can.
    g.fake.add('g2', 'Trio', who: [member('me', 'Pixel', admin: true, me: true), member('mom', 'Mom'), member('kid', 'Kid')]);
    g.fake.joinRequests.add({...joinRequest('x1', 'Kid', group: 'g2', groupName: 'Trio'), 'kind': 'remove', 'host': 'mom', 'dev': 'kid', 'host_name': 'Mom'});
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    final x1 = g.groups.requests.firstWhere((r) => r.id == 'x1');
    expect(g.groups.othersCanAnswer(x1), isFalse);
    // A join in a group of three: the third member can answer as well.
    g.fake.joinRequests.add(joinRequest('r2', 'Watch', group: 'g2', groupName: 'Trio'));
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    expect(g.groups.othersCanAnswer(g.groups.requests.firstWhere((r) => r.id == 'r2')), isTrue);
    await _show(tester, g, GroupPage(env: g.env, groupId: 'g2'));
    expect(find.text(_anyone), findsOneWidget, reason: 'only the join card of Trio has the line');
    await g.dispose(tester);
  });

  testWidgets('the notification for a request carries the "anyone else" line only when another member can answer, and says when the device never set a name', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'LinkTest', who: [member('me', 'Pixel', admin: true, me: true)]);
    g.fake.add('g2', 'Trio', who: [member('me', 'Pixel', admin: true, me: true), member('mom', 'Mom'), member('kid', 'Kid')]);
    await g.start(tester);
    final sink = _Sink();
    final n = GroupChangeNotices(groups: g.groups, sink: sink, inBackground: () => true);
    g.fake.joinRequests.addAll([joinRequest('r1', 'Android device'), joinRequest('r2', 'Watch', group: 'g2', groupName: 'Trio')]);
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    expect(sink.bodies, [kUnnamedRequestNote, 'Anyone else in the group can answer.'], reason: '"Android device" is the name Cache gave it: the notification says so');
    n.dispose();
    await g.dispose(tester);
  });

  testWidgets('an answered request card is gone after this device left or was removed, and does not come back when it is let in again', (tester) async {
    final g = await GroupsRig.create(tester);
    final who = [member('me', 'iPhone', me: true), member('px', 'Pixel', admin: true)];
    g.fake.add('g1', 'LinkTest', who: who);
    g.fake.joinRequests.add(joinRequest('r1', 'Android device', group: 'g1', groupName: 'LinkTest', state: 'approved', byMe: true));
    await g.start(tester);
    await _show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('You let Android device in'), findsOneWidget);

    // Removed (the engine drops the group and hides its requests), then let in again: the engine lists the old answered request again.
    final saved = Map<String, Object?>.of(g.fake.groups.firstWhere((x) => x['group'] == 'g1'));
    g.fake.groups.removeWhere((x) => x['group'] == 'g1');
    final held = List<Map<String, Object?>>.of(g.fake.joinRequests);
    g.fake.joinRequests.clear();
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    g.fake.groups.add(saved);
    g.fake.joinRequests.addAll(held);
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    expect(g.groups.requests.where((r) => r.id == 'r1'), isEmpty);
    await _show(tester, g, GroupPage(env: g.env, groupId: 'g1'));
    expect(find.text('You let Android device in'), findsNothing);

    // A new answered request of the same group shows.
    g.fake.joinRequests.add(joinRequest('r2', 'Watch', group: 'g1', groupName: 'LinkTest', state: 'approved', byName: 'Pixel'));
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    expect(find.text('Pixel let Watch in'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('leaving a group hides its answered requests before the engine drops them', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'LinkTest', who: [member('me', 'iPhone', me: true), member('px', 'Pixel', admin: true)]);
    g.fake.joinRequests.add(joinRequest('r1', 'Android device', group: 'g1', groupName: 'LinkTest', state: 'approved', byMe: true));
    await g.start(tester);
    expect(g.groups.requests, hasLength(1));
    await g.groups.leave('g1');
    g.fake.add('g1', 'LinkTest', who: [member('me', 'iPhone', me: true), member('px', 'Pixel', admin: true)]);
    g.fake.bump();
    await g.groups.refresh();
    await g.settle(tester);
    expect(g.groups.requests, isEmpty);
    await g.dispose(tester);
  });
}
