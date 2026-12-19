import 'package:cache/groups/group_sync_status_lines.dart';
import 'package:cache/sharing/groups_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';

void main() {
  testWidgets('Waiting for space appears, yields to an existing transfer label, and clears on completion at both widths', (tester) async {
    final rig = await GroupsRig.create(tester, groupExchange: true);
    var deleteCalls = 0;
    var rowTaps = 0;
    rig.fake
      ..add('g1', 'Fixture group')
      ..groupItemsByPath['/content/item'] = {'id': 'catalogue-item', 'kind': 'models', 'status': 'waiting_for_space'};
    await rig.start(tester);
    await tester.runAsync(rig.sharing.refreshGroupSync);
    addTearDown(() async => rig.dispose(tester));

    Future<void> show({bool desktop = false, bool transfer = false}) async {
      if (desktop) {
        tester.view.physicalSize = const Size(1440, 1000);
        tester.view.devicePixelRatio = 1;
      }
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ListTile(
            key: const ValueKey('fixture-item-row'),
            title: const Text('Fixture model'),
            subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (transfer) const Text('Downloading'),
              GroupSyncStatusLine(sharing: rig.sharing, kind: GroupSyncKind.models, path: '/content/item', higherPriorityStatus: transfer),
            ]),
            onTap: () => rowTaps++,
            trailing: IconButton(key: const ValueKey('delete-item'), tooltip: 'Delete', onPressed: () => deleteCalls++, icon: const Icon(Icons.delete)),
          ),
        ),
      ));
      await rig.settle(tester);
    }

    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await show();
    expect(find.text('Waiting for space'), findsOneWidget);
    await show(transfer: true);
    expect(find.text('Downloading'), findsOneWidget);
    expect(find.text('Waiting for space'), findsNothing, reason: 'an existing transfer label takes precedence');
    await show(desktop: true);
    expect(find.text('Waiting for space'), findsOneWidget);

    rig.fake.groupItemsByPath['/content/item']!['status'] = 'up_to_date';
    rig.fake.syncCursor++;
    await tester.runAsync(rig.sharing.refreshGroupSync);
    await tester.pump();
    expect(find.text('Waiting for space'), findsNothing, reason: 'a completed item clears the reserve label from the refreshed snapshot');
    expect(find.byKey(const ValueKey('fixture-item-row')), findsOneWidget);
    expect(find.byType(Navigator), findsOneWidget, reason: 'the existing row remains in place and no navigation is added');
    expect(find.byKey(const ValueKey('delete-item')), findsOneWidget, reason: 'the existing delete action stays on the row');
    await tester.tap(find.text('Fixture model'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('delete-item')));
    await tester.pump();
    expect(rowTaps, 1, reason: 'the row keeps its existing tap action');
    expect(deleteCalls, 1, reason: 'the row keeps its existing delete action');
    expect(find.byType(Navigator), findsOneWidget, reason: 'status text adds no route');
  });

  testWidgets('an unmatched catalogue row stays unlabelled', (tester) async {
    final rig = await GroupsRig.create(tester, groupExchange: true);
    rig.fake.add('g1', 'Fixture group');
    await rig.start(tester);
    await tester.runAsync(rig.sharing.refreshGroupSync);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ListTile(
          key: const ValueKey('fixture-item-row'),
          title: const Text('Fixture model'),
          subtitle: GroupSyncStatusLine(sharing: rig.sharing, kind: GroupSyncKind.models, path: '/missing'),
        ),
      ),
    ));
    await rig.settle(tester);
    expect(find.text('Waiting for space'), findsNothing);
    expect(find.byKey(const ValueKey('fixture-item-row')), findsOneWidget);
    await rig.dispose(tester);
  });

  testWidgets('an item lookup timeout stays unknown on narrow and desktop layouts', (tester) async {
    final rig = await GroupsRig.create(tester, groupExchange: true);
    rig.fake
      ..add('g1', 'Fixture group')
      ..groupItemsByPath['/content/item'] = {'id': 'catalogue-item', 'kind': 'models', 'status': 'waiting_for_space'}
      ..refuse['group_item_for_path'] = 'timeout';
    await rig.start(tester);
    await tester.runAsync(rig.sharing.refreshGroupSync);
    addTearDown(() async => rig.dispose(tester));

    for (final size in [const Size(430, 900), const Size(1440, 1000)]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ListTile(
            key: const ValueKey('fixture-item-row'),
            title: const Text('Fixture model'),
            subtitle: GroupSyncStatusLine(sharing: rig.sharing, kind: GroupSyncKind.models, path: '/content/item'),
          ),
        ),
      ));
      await rig.settle(tester);
      expect(find.text('Waiting for space'), findsNothing, reason: 'a lookup timeout does not invent a match');
      expect(find.byKey(const ValueKey('fixture-item-row')), findsOneWidget);
    }
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  });
}
