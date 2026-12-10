// Sharing and sync opened through the Settings screen shows the Groups section (the page is given the hub's groups, as the shell's routes do).

import 'package:cache/screens/settings_screen.dart';
import 'package:cache/settings/hub.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';

void main() {
  testWidgets('Sharing and sync opened from Settings shows the Groups section', (tester) async {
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
    expect(find.text('GROUPS'), findsOneWidget);
    expect(find.text('Family'), findsOneWidget);
    expect(find.text('Create a group'), findsOneWidget);
    await g.dispose(tester);
  });
}
