// The Groups section is not on Sharing and sync any more: Sharing and sync (opened through Settings, given the hub's groups as the
// shell's routes do) has no Groups section, and the Groups screen holds it.

import 'package:cache/groups/groups_pages.dart';
import 'package:cache/screens/settings_screen.dart';
import 'package:cache/settings/hub.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';

void main() {
  testWidgets('Sharing and sync opened from Settings has no Groups section; the Groups screen has it', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family');
    await g.start(tester);
    final r = g.r;
    r.hub = SettingsHub(
      sharing: g.sharing,
      groups: g.env,
      settings: r.settings,
      policy: r.policy,
      webSearch: r.webSearch,
      storage: r.storage,
      weather: r.weather,
      openUrl: (u) async => r.opened.add(u),
    );
    await r.show(tester, SettingsScreen(deps: r.deps));
    final row = find.byKey(const ValueKey('settings-sharing'));
    await tester.ensureVisible(row);
    await tester.tap(row);
    await g.settle(tester);
    expect(find.text('LINKED DEVICES'), findsOneWidget, reason: 'the rest of the page stays as it was');
    expect(find.text('GROUPS'), findsNothing);
    expect(find.text('Family'), findsNothing);
    expect(find.text('Create a group'), findsNothing);
    await g.dispose(tester);
  });

  testWidgets('the Groups screen holds the groups, Join with a code and Create a group', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake.add('g1', 'Family');
    await g.start(tester);
    await g.r.show(tester, GroupsScreen(env: g.env));
    expect(find.text('GROUPS'), findsOneWidget);
    expect(find.text('Family'), findsOneWidget);
    expect(find.text('Join with a code'), findsOneWidget);
    expect(find.text('Create a group'), findsOneWidget);
    await g.dispose(tester);
  });
}
