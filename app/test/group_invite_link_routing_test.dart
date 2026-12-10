import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/sharing/link_inbox.dart';
import 'package:cache/sharing/link_url.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';

// A group invite code is `CACHE-` and 16 characters; a device link code is `CACHE-` and 34.
const _group = 'CACHE-AAAA-BBBB-CCCC-DDDD';
const _device = 'CACHE-AAAA-BBBB-CCCC-DDDD-EEEE-FFFF-GGGG-HHHH-II';

// The dialog (the Sharing page has a row with the same words).
final _linkDialog = find.descendant(of: find.byType(AlertDialog), matching: find.text('Enter a link code'));

Future<GroupsRig> _open(WidgetTester tester, String link) async {
  final g = await GroupsRig.create(tester);
  await g.start(tester);
  final inbox = LinkInbox(channel: const MethodChannel('co.cache/group-link-test'));
  await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: SharingPage(sharing: g.sharing, groups: g.env, inbox: inbox)));
  await g.settle(tester);
  inbox.offer(link);
  await g.settle(tester);
  return g;
}

void main() {
  test('a group invite code is told from a device link code by its length', () {
    expect(isGroupInviteCode(_group), isTrue);
    expect(isGroupInviteCode(_group.toLowerCase()), isTrue);
    expect(isGroupInviteCode(_device), isFalse);
    expect(isGroupInviteCode('CACHE1-TESTCODE'), isFalse);
    expect(isGroupInviteCode('hello'), isFalse);
  });

  testWidgets('a group invite link from outside opens the group invite, not "Enter a link code"', (tester) async {
    final g = await _open(tester, buildLinkUrl(_group));
    expect(find.byKey(const ValueKey('join-code')), findsOneWidget);
    expect(find.byKey(const ValueKey('join-confirm')), findsOneWidget, reason: 'the code is a group code');
    expect(_linkDialog, findsNothing);
    await g.dispose(tester);
  });

  testWidgets('a device link code from outside still opens "Enter a link code"', (tester) async {
    final g = await _open(tester, buildLinkUrl(_device));
    expect(_linkDialog, findsOneWidget);
    expect(find.byKey(const ValueKey('join-code')), findsNothing);
    await g.dispose(tester);
  });
}
