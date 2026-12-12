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

  test('the link carries the group name as ?n=, clipped to 64 bytes; an older build reads it without the name and keeps the code', () {
    final link = buildLinkUrl(_group, groupName: 'Family trip & Co');
    expect(link, 'cachelink://link/$_group?n=Family+trip+%26+Co');
    expect(linkGroupNameFrom(link), 'Family trip & Co');
    // linkCodeFrom is what every build runs on a link: it cuts from the first ? so the code stands alone.
    expect(linkCodeFrom(link), _group);
    expect(buildLinkUrl(_group), 'cachelink://link/$_group', reason: 'no name: the link is as it was');
    expect(buildLinkUrl(_group, groupName: '  '), buildLinkUrl(_group));
    expect(linkGroupNameFrom(buildLinkUrl(_group)), isNull);
    expect(linkGroupNameFrom(_group), isNull, reason: 'a typed code never carries a name');
    final long = 'é' * 50;
    final clipped = linkGroupNameFrom(buildLinkUrl(_group, groupName: long))!;
    expect(clipped, 'é' * 32);
    expect(clipLinkName('a' * 100).length, 64);
    expect(linkGroupNameFrom('cachelink://link/$_group?n=%E0%A4%A'), isNull, reason: 'a damaged name is no name');
  });

  testWidgets('a group invite link with a name opens the join confirm naming the group', (tester) async {
    final g = await _open(tester, buildLinkUrl(_group, groupName: 'Family trip'));
    expect(find.text('Join Family trip?'), findsOneWidget);
    expect(find.byKey(const ValueKey('join-confirm')), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('a link with no name still says "this group", and so does the typed code', (tester) async {
    final g = await _open(tester, buildLinkUrl(_group));
    expect(find.text('Join this group?'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('a device link code from outside still opens "Enter a link code"', (tester) async {
    final g = await _open(tester, buildLinkUrl(_device));
    expect(_linkDialog, findsOneWidget);
    expect(find.byKey(const ValueKey('join-code')), findsNothing);
    await g.dispose(tester);
  });
}
