import 'package:cache/groups/groups_pages.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';

/// A page that is not Sharing, under the gate the app puts around everything.
Future<void> _open(WidgetTester tester, GroupsRig g, {CacheThemeId theme = CacheThemeId.dark}) async {
  await tester.pumpWidget(MaterialApp(
    theme: buildTheme(theme),
    home: GroupInviteGate(env: g.env, child: const Scaffold(body: Center(child: Text('Some other page')))),
  ));
  await g.settle(tester);
}

Map<String, Object?> _invite() => {
  'invite': 'inv1',
  'group': 'g9',
  'name': 'Family',
  'members': 4,
  'from': 'Matt\'s Pixel',
  'words': ['maple', 'river', 'lamp'],
  'expires': DateTime.now().millisecondsSinceEpoch + 100000,
};

void main() {
  testWidgets('an invite shows over a page that is not Sharing, with the words, Join and No thanks', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.invites.add(_invite());
    await g.start(tester);
    await _open(tester, g);
    expect(find.text('Some other page'), findsOneWidget);
    expect(find.text('Matt\'s Pixel invites you to Family'), findsOneWidget);
    expect(find.text('maple · river · lamp'), findsOneWidget);
    expect(find.text('Join'), findsOneWidget);
    expect(find.text('No thanks'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('an invite that arrives while the person is on another page shows there', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    await _open(tester, g);
    g.fake.invites.add(_invite());
    g.fake.bump();
    await tester.runAsync(g.groups.refresh);
    await g.settle(tester);
    expect(find.text('Matt\'s Pixel invites you to Family'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('Join answers yes', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.invites.add(_invite());
    await g.start(tester);
    await _open(tester, g);
    await tester.tap(find.byKey(const ValueKey('words-ok')));
    await g.settle(tester);
    expect(g.fake.argsOf['group_answer']!.last, {'invite': 'inv1', 'join': true});
    await g.dispose(tester);
  });

  testWidgets('No thanks answers no, closes, and leaves nothing behind', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.invites.add(_invite());
    await g.start(tester);
    await _open(tester, g);
    await tester.tap(find.byKey(const ValueKey('words-cancel')));
    await g.settle(tester);
    expect(g.fake.argsOf['group_answer']!.last, {'invite': 'inv1', 'join': false});
    expect(find.text('Matt\'s Pixel invites you to Family'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    expect(g.groups.groups, isEmpty);
    expect(g.groups.invites, isEmpty);
    expect(find.text('Some other page'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('an invite whose group is held back until the inviter taps shows the words and no group name', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.invites.add({..._invite(), 'group': '', 'name': '', 'members': 0});
    await g.start(tester);
    await _open(tester, g);
    expect(find.text('Matt\'s Pixel invites you to a group'), findsOneWidget);
    expect(find.text('maple · river · lamp'), findsOneWidget);
    expect(find.text('Join'), findsOneWidget);
    await g.dispose(tester);
  });
}
