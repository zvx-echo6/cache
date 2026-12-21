import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache/groups/groups_env.dart';
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/groups/invite_share.dart';
import 'package:cache/platform/share_or_copy.dart';
import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/sharing/link_url.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show SystemChannels;
import 'package:flutter_test/flutter_test.dart';
import 'package:share_plus/share_plus.dart';

import 'support/groups_rig.dart';

const _code = 'CACHE-AAAA-BBBB-CCCC-DDDD-EEEE';
final _anchor = '0123456789abcdef' * 6;
final _link = buildGroupInviteUrl(_code, anchor: _anchor, groupName: 'Family Trip')!;
final _png = Uint8List.fromList([137, 80, 78, 71]);

Future<GroupsRig> _show(
  WidgetTester tester, {
  Future<void> Function(ShareParams)? share,
  Future<void> Function(String)? textShare,
  Future<Uint8List> Function(String)? render,
  bool autoShare = false,
  bool legacy = false,
}) async {
  final g = await GroupsRig.create(tester);
  g.fake.add('g1', 'Family\nTrip');
  if (!legacy) {
    g.fake.inviteCode = _code;
    g.fake.inviteAnchor = _anchor;
  }
  await g.start(tester, makeEnv: (groups) => GroupsEnv(groups: groups, share: textShare, shareInvite: share));
  await tester.pumpWidget(MaterialApp(
    theme: buildTheme(CacheThemeId.light),
    home: InviteCodePage(env: g.env, groupId: 'g1', shareAtOnce: autoShare, renderQr: render ?? (_) async => _png),
  ));
  await g.settle(tester);
  return g;
}

void main() {
  testWidgets('automatic share and manual retry use the same code, URL and attached picture', (tester) async {
    final sent = <ShareParams>[];
    final rendered = <String>[];
    final g = await _show(tester, autoShare: true, share: (p) async => sent.add(p), render: (link) async {
      rendered.add(link);
      return _png;
    });
    expect(sent, hasLength(1));
    await tester.tap(find.byKey(const ValueKey('share-link')));
    await g.settle(tester);
    expect(sent, hasLength(2));
    expect(rendered, [_link, _link]);
    expect(g.fake.argsOf['group_invite_code'], hasLength(1));
    for (final p in sent) {
      expect(p.text, 'Join Family Trip in Cache.\n$_link');
      expect(p.sharePositionOrigin!.isEmpty, isFalse);
      expect(p.fileNameOverrides, ['Cache-invite.png']);
      expect(p.files!.single.mimeType, 'image/png');
      expect(await p.files!.single.readAsBytes(), _png);
    }
    final displayed = tester.widget<LinkQr>(find.byType(LinkQr));
    expect(displayed.link, buildLinkUrl(_code, anchor: _anchor, groupName: 'Family Trip'));
    expect(find.text(_code), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('render failure sends the text once and explains the absent image', (tester) async {
    final sent = <ShareParams>[];
    final g = await _show(tester, share: (p) async => sent.add(p), render: (_) async => throw StateError('render'));
    await tester.tap(find.byKey(const ValueKey('share-link')));
    await g.settle(tester);
    expect(sent.single.text, 'Join Family Trip in Cache.\n$_link');
    expect(sent.single.files, isNull);
    expect(find.textContaining('QR picture could not be made'), findsOneWidget);
    expect(g.fake.argsOf['group_invite_code'], hasLength(1));
    await g.dispose(tester);
  });

  testWidgets('a code that expires while the picture renders is never shared', (tester) async {
    final rendering = Completer<Uint8List>();
    final sent = <ShareParams>[];
    final g = await _show(tester, share: (p) async => sent.add(p), render: (_) => rendering.future);
    await tester.tap(find.byKey(const ValueKey('share-link')));
    await tester.pump();
    g.clock = g.clock.add(const Duration(minutes: 15));
    rendering.complete(_png);
    await g.settle(tester);
    expect(sent, isEmpty);
    expect(find.text('This code has expired.'), findsOneWidget);
    expect(g.fake.argsOf['group_invite_code'], hasLength(1));
    await g.dispose(tester);
  });

  testWidgets('an older engine uses the existing legacy text and shows the update hint', (tester) async {
    final sent = <String>[];
    final g = await _show(tester, legacy: true, textShare: (text) async => sent.add(text));
    expect(find.textContaining('Update Cache'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('share-link')));
    await g.settle(tester);
    expect(sent.single, contains('cachelink://link/CACHE-AAAA-BBBB-CCCC-DDDD'));
    expect(sent.single, contains('Modules → Join a group'));
    await g.dispose(tester);
  });

  testWidgets('without a share sheet the explicit button still copies text only', (tester) async {
    final original = systemShareAvailable;
    systemShareAvailable = () => false;
    addTearDown(() => systemShareAvailable = original);
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
      return null;
    });
    final sent = <ShareParams>[];
    final g = await _show(tester, share: (p) async => sent.add(p));
    await tester.tap(find.byKey(const ValueKey('share-link')));
    await g.settle(tester);
    expect(sent, isEmpty);
    expect(find.text('Invite copied'), findsOneWidget);
    expect(copied.single, 'Join Family Trip in Cache.\n$_link');
    await g.dispose(tester);
  });

  test('stale cleanup removes only this invite and its Android copy', () async {
    final dir = await Directory.systemTemp.createTemp('invite-share-test-');
    addTearDown(() => dir.delete(recursive: true));
    final files = InviteShareFiles(dir.path, android: true);
    final old = await files.write(_png);
    final next = await files.write(_png);
    expect(old.name, isNot(next.name));
    final share = await Directory('${dir.path}/share_plus').create();
    final copy = await File(old.path).copy('${share.path}/${old.name}');
    final unrelated = await File('${share.path}/unrelated.png').writeAsBytes(_png);
    await files.removeStale();
    expect(await copy.exists(), isTrue);
    await files.removeStale(now: DateTime.now().add(inviteShareRetention + const Duration(seconds: 1)));
    expect(await File(old.path).exists(), isFalse);
    expect(await copy.exists(), isFalse);
    expect(await unrelated.exists(), isTrue);
  });
}
