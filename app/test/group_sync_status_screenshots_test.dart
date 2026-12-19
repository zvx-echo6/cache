import 'dart:io';
import 'dart:ui' as ui;

import 'package:cache/groups/group_sync_status_lines.dart';
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/sharing/groups_models.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';

Future<void> _saveScreenshot(WidgetTester tester, String name) async {
  final folder = Platform.environment['A4_SCREENSHOT_DIR'];
  if (folder == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('screenshot-root')));
  final image = await boundary.toImage(pixelRatio: 1);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  await File('$folder/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
}

void main() {
  testWidgets('capture fixture member and item status rows at phone and desktop sizes', (tester) async {
    final rig = await GroupsRig.create(tester, groupExchange: true);
    rig.fake
      ..add('fixture-group', 'Fixture group', who: [
        member('fixture-self', 'Fixture owner', me: true),
        member('fixture-old', 'Fixture member'),
      ])
      ..memberCompatibility['fixture-old'] = 'update_required'
      ..groupItemsByPath['/fixture/model.gguf'] = {'id': 'fixture-model', 'kind': 'models', 'status': 'waiting_for_space'};
    await rig.start(tester);
    await tester.runAsync(rig.sharing.refreshGroupSync);
    expect(rig.sharing.groupSync?.groups['fixture-group']?.on, isTrue);
    expect(rig.sharing.groupMemberCompatibility('fixture-group', 'fixture-old'), GroupMemberCompatibility.updateRequired);
    addTearDown(() async => rig.dispose(tester));

    Future<void> screenshot(String name, Size size, Widget child) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(RepaintBoundary(
        key: const ValueKey('screenshot-root'),
        child: MaterialApp(theme: buildTheme(CacheThemeId.dark), home: child),
      ));
      await rig.settle(tester);
      await tester.runAsync(() => _saveScreenshot(tester, name));
    }

    const phone = Size(430, 900);
    const desktop = Size(1440, 900);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await screenshot('member-phone', phone, GroupPage(env: rig.env, groupId: 'fixture-group'));
    expect(find.text('Update Cache to sync with Fixture group'), findsOneWidget);
    await screenshot('member-desktop', desktop, GroupPage(env: rig.env, groupId: 'fixture-group'));
    expect(find.text('Update Cache to sync with Fixture group'), findsOneWidget);

    Widget itemPage() => Scaffold(
      appBar: AppBar(title: const Text('Models')),
      body: ListView(children: [
        ListTile(
          key: const ValueKey('fixture-model-row'),
          title: const Text('Fixture model'),
          subtitle: GroupSyncStatusLine(sharing: rig.sharing, kind: GroupSyncKind.models, path: '/fixture/model.gguf'),
        ),
      ]),
    );
    await screenshot('item-phone', phone, itemPage());
    expect(find.text('Waiting for space'), findsOneWidget);
    await screenshot('item-desktop', desktop, itemPage());
    expect(find.text('Waiting for space'), findsOneWidget);
  });
}
