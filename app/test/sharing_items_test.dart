// Sharing and sync, per item: each kind's items with their own switches carried by the kind's one share (the engine's `off`),
// what earlier versions left (kinds ticked before items existed, the Shared folder), private notebooks, Sync now for
// everything, a kind or an item, and the linked device's page.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/platform/device_lock.dart';
import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/settings/data_kinds.dart';
import 'package:cache/sharing/group_share_choices.dart';
import 'package:cache/sharing/share_items.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache/sources/sources_state.dart' show kZimNotShared;
import 'package:cache/sources/libraries_state.dart' as libraries_state;
import 'package:cache/sources/sources_state.dart' as sources_state;
import 'package:cache/sharing/share_rules.dart' as share_rules;
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'browse/fakes.dart' show testPolicy;
import 'support/sync_fake.dart';

class _AdmissionSync extends FakeSync {
  Completer<void>? admission;
  Object? syncError;
  void Function()? onSync;
  Map<String, dynamic> syncReply = const {'ok': true};
  int requests = 0;

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) async {
    if (method != 'sync_now') return super.call(method, args);
    requests++;
    final gate = admission;
    if (gate != null) await gate.future;
    final failure = syncError;
    if (failure != null) throw failure;
    onSync?.call();
    await super.call(method, args);
    return syncReply;
  }
}

Map<String, dynamic> _round(Map<String, String> contacts, {bool complete = true, List<String> pending = const []}) => {
  'round': {'contacts': contacts, 'complete': complete, 'pending_shares': pending},
};

/// Sharing on a fake engine in a temp folder, with Library (ZIMs and libraries), Models and Notebooks (one private).
class _Rig {
  _Rig(this.dir) {
    for (final d in ['zims', 'libraries', 'models', 'notebook-share']) {
      Directory('${dir.path}/$d').createSync(recursive: true);
    }
  }

  final Directory dir;
  final sync = _AdmissionSync();
  final configs = <Map<String, Object?>>[];

  /// The private notebook's "Include in sync and sharing".
  bool privateIncluded = false;
  final privateSet = <bool>[];

  late final List<DataKind> kinds = [
    DataKind(
      id: 'library',
      label: 'Library',
      icon: Icons.menu_book_outlined,
      shared: () => {'library': Directory('${dir.path}/zims'), 'libraries': Directory('${dir.path}/libraries')},
      items: () => const [
        ShareItem(share: 'library', path: 'wikimed.zim', name: 'Medical encyclopedia', bytes: 1400 << 20),
        ShareItem(share: 'library', path: 'canning.zim', name: 'Home canning', bytes: 29 << 20),
        ShareItem(share: 'libraries', path: 'field-manuals', name: 'Field manuals', bytes: 7700 << 20),
      ],
      remoteItem: libraryRemoteItem,
    ),
    DataKind(
      id: 'models',
      label: 'Models',
      icon: Icons.memory,
      shared: () => {'models': Directory('${dir.path}/models')},
      items: () => const [ShareItem(share: 'models', path: 'gemma.gguf', name: 'Gemma 4 E2B', bytes: 3200 << 20)],
      remoteItem: modelRemoteItem,
    ),
    DataKind(
      id: 'notebooks',
      label: 'Notebooks',
      icon: Icons.book_outlined,
      shared: () => {'notebooks': Directory('${dir.path}/notebook-share')},
      items: () => [
        const ShareItem(share: 'notebooks', path: 'Journal', name: 'Journal'),
        ShareItem(share: 'notebooks', path: 'Health log', name: 'Health log', private: true, on: privateIncluded),
      ],
      remoteItem: notebookRemoteItem,
      setPrivate: (it, on) async {
        privateSet.add(on);
        privateIncluded = on;
      },
    ),
  ];

  DataKind kind(String id) => kinds.firstWhere((k) => k.id == id);

  SharingState make({Future<void> Function()? beforeSync}) => SharingState(
    policy: testPolicy(wifi: true),
    supportDir: () async => dir,
    kinds: kinds,
    beforeSync: beforeSync,
    opener: (c) async {
      configs.add(c);
      return sync;
    },
  );

  List<Map<String, Object?>> calls(String m) => sync.argsOf[m] ?? const [];
}

Future<_Rig> _rig() async => _Rig(await Directory.systemTemp.createTemp('sharing-items'));

void main() {
  test('a Linked notebook needs its own group tick even after Private is off', () {
    final defaults = GroupShareDraft(enabled: true);
    final included = GroupShareDraft(enabled: true, items: {'book': true});
    final excluded = GroupShareDraft(enabled: true, items: {'book': false});
    expect(defaults.allowsPublicNotebook('family', 'book', null), isTrue);
    expect(defaults.allowsPublicNotebook('family', 'book', null, linkedOrigin: true), isFalse);
    expect(included.allowsPublicNotebook('family', 'book', null, linkedOrigin: true), isTrue);
    expect(excluded.allowsPublicNotebook('family', 'book', null, linkedOrigin: true), isFalse);
  });

  test('a group private tick uses a private grant and preserves the other item choices', () {
    final item = GroupShareItem.fromJson({
      'id': 'book', 'name': 'Journal', 'size': 32, 'size_estimated': true,
      'private': true, 'private_included': false, 'saved_places': false,
      'selected': false, 'would_send': false,
    });
    final original = GroupShareDraft(enabled: true, items: {'other': false}, includePrivate: ['kept']);
    final included = original.withItem(item, true);
    expect(original.items, {'other': false});
    expect(included.items, {'other': false, 'book': true});
    expect(included.includePrivate, {'kept', 'book'});
    final excluded = included.withItem(item, false);
    expect(excluded.items, {'other': false, 'book': false});
    expect(excluded.includePrivate, {'kept'});
  });

  test('notebook sync metadata is not listed as a notebook', () {
    expect(notebookRemoteItem('notebooks', 'photos', 10), isNull);
    expect(notebookRemoteItem('notebooks', '_deleted', 20), isNull);
    expect(notebookRemoteItem('notebooks', 'Field notes', 30)?.name, 'Field notes');
  });

  test('each item has its own switch, and the kind\'s one share carries the items switched off', () async {
    final r = await _rig();
    // Desk holds a ZIM this device does not.
    r.sync.items['library'] = [
      {'name': 'wikimed.zim', 'files': 1, 'bytes': 1400 << 20, 'peers': [{'peer': 'p1', 'peer_name': 'Desk', 'files': 1, 'bytes': 1400 << 20}]},
      {'name': 'wikipedia.zim', 'files': 0, 'bytes': 0, 'peers': [{'peer': 'p1', 'peer_name': 'Desk', 'files': 1, 'bytes': 118 << 30}]},
      {'name': 'wikimed.zim.pdfindex', 'files': 0, 'bytes': 0, 'peers': [{'peer': 'p1', 'peer_name': 'Desk', 'files': 3, 'bytes': 10}]},
    ];
    final s = r.make();
    await s.setUp();
    final lib = r.kind('library');
    await s.setShared(lib, true);
    expect([for (final c in r.calls('share_add')) c['id']], ['library', 'libraries'], reason: 'one share per folder of the kind, never one per item');

    final items = s.itemsOf(lib);
    expect([for (final i in items) i.item.name], ['Medical encyclopedia', 'Home canning', 'Field manuals', 'wikipedia'],
        reason: "this device's items, then what only a linked device holds; a file that is not a ZIM is not an item");
    final wikipedia = items.last;
    expect(wikipedia.here, isFalse);
    expect(wikipedia.peers, ['Desk']);
    expect(wikipedia.bytes, 118 << 30);
    expect(items.every((i) => s.itemOn(lib, i.item)), isTrue, reason: 'a kind switched on shares every item');

    // Two items off, one of them only on Desk: the share's list reaches the engine.
    await s.setItem(lib, items[1].item, false);
    await s.setItem(lib, wikipedia.item, false);
    expect(r.calls('set_off').last, {'id': 'library', 'off': ['canning.zim', 'wikipedia.zim']});
    expect(r.sync.off['libraries'], isNull, reason: 'the other folder of the kind has nothing off');
    expect(s.itemOn(lib, items[1].item), isFalse);
    expect(s.itemOn(lib, items[0].item), isTrue);
    // A library switched off goes to its own folder's list.
    await s.setItem(lib, items[2].item, false);
    expect(r.calls('set_off').last, {'id': 'libraries', 'off': ['field-manuals']});
    await s.setItem(lib, items[1].item, true);
    expect(r.calls('set_off').last, {'id': 'library', 'off': ['wikipedia.zim']});
    s.dispose();

    // A restart: the engine starts with the same lists.
    final again = r.make();
    await again.init();
    final off = r.configs.last['off'] as Map;
    expect(off['library'], ['wikipedia.zim']);
    expect(off['libraries'], ['field-manuals']);
    expect(off['models'], isEmpty);
    again.dispose();
    await r.dir.delete(recursive: true);
  });

  test("what earlier versions left: a kind that was ticked shares every item, one that wasn't has every item off", () async {
    final r = await _rig();
    // sharing.json as 1.0 wrote it, and the engine's shares as 1.0 left them: Library ticked, Models not.
    File('${r.dir.path}/sharing.json').writeAsStringSync(jsonEncode({'enabled': true}));
    r.sync.shares
      ..add({'id': 'library', 'name': 'Library (library)', 'path': '${r.dir.path}/zims'})
      ..add({'id': 'libraries', 'name': 'Library (libraries)', 'path': '${r.dir.path}/libraries'});
    final s = r.make();
    await s.init();
    expect(s.running, isTrue);
    final lib = r.kind('library'), models = r.kind('models');
    expect(s.kindOn(lib), isTrue);
    expect(s.itemsOf(lib).every((i) => s.itemOn(lib, i.item)), isTrue, reason: 'nothing that synced before stops');
    expect((r.configs.single['off'] as Map)['library'], isEmpty);
    expect((r.configs.single['off'] as Map)['libraries'], isEmpty);
    expect(s.kindOn(models), isFalse);
    expect(s.itemsOf(models).any((i) => s.itemOn(models, i.item)), isFalse, reason: 'a kind that was off starts with every item off');
    expect(r.calls('share_add'), isEmpty, reason: 'nothing new is shared at start');

    // Switching one item on in a kind that is off shares the kind with that item alone.
    r.sync.items['models'] = [
      {'name': 'gemma.gguf', 'files': 1, 'bytes': 1, 'peers': []},
      {'name': 'qwen.gguf', 'files': 0, 'bytes': 0, 'peers': [{'peer': 'p1', 'peer_name': 'Desk', 'files': 1, 'bytes': 5}]},
    ];
    await s.refreshItems();
    final qwen = s.itemsOf(models).firstWhere((i) => i.item.path == 'qwen.gguf').item;
    await s.setItem(models, qwen, true);
    expect(s.kindOn(models), isTrue);
    expect(r.calls('set_off').last, {'id': 'models', 'off': ['gemma.gguf']}, reason: 'given before the share is added');
    expect(r.sync.calls.lastIndexOf('set_off'), lessThan(r.sync.calls.lastIndexOf('share_add')));
    expect(s.itemOn(models, qwen), isTrue);
    // Switching the kind off and on again keeps the item switches: gemma stays off.
    await s.setShared(models, false);
    expect(s.itemsOf(models).any((i) => s.itemOn(models, i.item)), isFalse);
    await s.setShared(models, true);
    expect(s.itemOn(models, qwen), isTrue);
    expect(r.calls('set_off').last, {'id': 'models', 'off': ['gemma.gguf']});
    s.dispose();
    await r.dir.delete(recursive: true);
  });

  test('item switches keep their state through the kind off and on, and through a restart', () async {
    final r = await _rig();
    final s = r.make();
    await s.setUp();
    final lib = r.kind('library');
    await s.setShared(lib, true);
    final items = s.itemsOf(lib);
    await s.setItem(lib, items[1].item, false);
    expect(r.calls('set_off').last, {'id': 'library', 'off': ['canning.zim']});
    await s.setShared(lib, false);
    await s.setShared(lib, true);
    expect(s.itemOn(lib, items[1].item), isFalse, reason: 'it was off, it is still off');
    expect(s.itemOn(lib, items[0].item), isTrue);
    expect(r.calls('set_off').last, {'id': 'library', 'off': ['canning.zim']}, reason: 'the engine is not offered it');
    expect(r.calls('share_add').last['id'], isNotNull);
    expect(r.sync.calls.lastIndexOf('set_off'), lessThan(r.sync.calls.lastIndexOf('share_add')), reason: 'off list given before the share is re-added');
    s.dispose();
    final again = r.make();
    await again.init();
    expect((r.configs.last['off'] as Map)['library'], ['canning.zim']);
    again.dispose();
    await r.dir.delete(recursive: true);
  });

  test('the Shared folder stops being shared at start, and its files stay where they are', () async {
    final r = await _rig();
    final shared = Directory('${r.dir.path}/Shared')..createSync();
    File('${shared.path}/plans.txt').writeAsStringSync('keep me');
    File('${r.dir.path}/sharing.json').writeAsStringSync(jsonEncode({'enabled': true}));
    r.sync.shares.add({'id': 'shared', 'name': 'Shared folder', 'path': shared.path});
    final s = r.make();
    await s.init();
    expect(r.calls('share_remove'), [
      {'id': 'shared'},
    ]);
    expect(s.shareOf('shared'), isNull);
    expect(File('${shared.path}/plans.txt').readAsStringSync(), 'keep me', reason: 'no data is lost');
    expect([for (final k in s.shareKinds) k.sharingLabel], ['Library', 'Models', 'Notebooks']);
    s.dispose();
    // Not asked again on the next start.
    final again = r.make();
    await again.init();
    expect(r.calls('share_remove'), hasLength(1));
    again.dispose();
    await r.dir.delete(recursive: true);
  });

  test('private notebooks are listed and start off, also when the kind is switched on', () async {
    final r = await _rig();
    final s = r.make();
    await s.setUp();
    final nb = r.kind('notebooks');
    expect((r.configs.single['off'] as Map)['notebooks'], ['Health log'], reason: 'off from the engine\'s start');
    await s.setShared(nb, true);
    final items = {for (final i in s.itemsOf(nb)) i.item.name: i.item};
    expect(items.keys, ['Journal', 'Health log']);
    expect(s.itemOn(nb, items['Journal']!), isTrue);
    expect(s.itemOn(nb, items['Health log']!), isFalse);
    expect(r.sync.off['notebooks'], isNull, reason: 'the engine already has it from its start');

    // Switched on: its "Include in sync and sharing", and the engine's list.
    await s.setItem(nb, items['Health log']!, true);
    expect(r.privateSet, [true]);
    expect(r.calls('set_off').last, {'id': 'notebooks', 'off': <String>[]});
    final now = s.itemsOf(nb).firstWhere((i) => i.item.private).item;
    expect(s.itemOn(nb, now), isTrue);
    await s.setItem(nb, now, false);
    expect(r.privateSet, [true, false]);
    expect(r.calls('set_off').last, {'id': 'notebooks', 'off': ['Health log']});
    s.dispose();
    await r.dir.delete(recursive: true);
  });

  testWidgets('Sync now: everything, a kind, an item', (tester) async {
    // Taller than the default: the page has the Ways to connect row now, and the buttons under it must be on screen.
    tester.view.physicalSize = const Size(2400, 3600);
    addTearDown(tester.view.reset);
    final r = await tester.runAsync(_rig);
    final s = r!.make();
    await tester.runAsync(s.setUp);
    await tester.runAsync(() => s.setShared(r.kind('library'), true));
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: SharingPage(sharing: s)));
    await tester.pump();

    expect(find.text('Library'), findsOneWidget);
    expect(find.text('3 of 3 shared · 8.9 GB'), findsOneWidget);
    expect(find.text('Not shared'), findsNWidgets(2));
    await tester.tap(find.byKey(const ValueKey('sync-all')));
    await tester.pump();
    expect(r.calls('sync_now').last, isEmpty, reason: 'Sync all now: every folder with every device');

    // The kind's page.
    await tester.tap(find.byKey(const ValueKey('share-library')));
    await tester.pumpAndSettle();
    expect(find.text('Share Library'), findsOneWidget);
    expect(find.text('Medical encyclopedia'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('kind-sync')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(r.calls('sync_now').last, {
      'shares': ['library', 'libraries'],
    });

    // One item.
    await tester.tap(find.byTooltip('Sync Home canning now'));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(r.calls('sync_now').last, {
      'share': 'library',
      'paths': ['canning.zim'],
    });

    // An item switched off (saving the choice writes a file, so it runs outside the test's clock): its switch shows off, and
    // there is nothing to sync for it.
    final canning = s.itemsOf(r.kind('library')).firstWhere((i) => i.item.path == 'canning.zim').item;
    await tester.runAsync(() => s.setItem(r.kind('library'), canning, false));
    await tester.pump();
    expect(r.sync.off['library'], ['canning.zim']);
    final sw = tester.widget<Switch>(find.descendant(of: find.byKey(const ValueKey('item-library/canning.zim')), matching: find.byType(Switch)));
    expect(sw.value, isFalse);
    final button = tester.widget<IconButton>(find.descendant(of: find.byKey(const ValueKey('item-library/canning.zim')), matching: find.byType(IconButton)));
    expect(button.onPressed, isNull);
    expect(find.text('2 of 3 shared · 8.9 GB'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    s.dispose();
    await tester.runAsync(() => r.dir.delete(recursive: true));
  });

  testWidgets("a linked device's page: status and free space, Sync now, Rename, Unlink", (tester) async {
    final r = await tester.runAsync(_rig);
    final s = r!.make();
    await tester.runAsync(s.setUp);
    r.sync.peers.add({
      'id': 'p1',
      'name': 'Desk',
      'linked': 1,
      'last_seen': DateTime.now().millisecondsSinceEpoch - 120000,
      'via': 'direct',
      'error': null,
      'free_bytes': 612 << 30,
    });
    await tester.runAsync(s.refresh);
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: SharingPage(sharing: s, confirmLock: (t, d) async => DeviceLockResult.ok)));
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('peer-p1')));
    await tester.pumpAndSettle();
    expect(find.text('Connected directly'), findsOneWidget);
    expect(find.text('Last seen 2 min ago'), findsNothing, reason: 'connected: the page does not say when it was last seen');
    expect(find.text('612.0 GB free'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('device-sync')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(r.calls('sync_now').last, {'peer': 'p1'}, reason: 'Sync now with this device only');

    await tester.tap(find.byKey(const ValueKey('device-rename')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('peer-name')), 'Office');
    await tester.tap(find.text('Save'));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pumpAndSettle();
    expect(r.calls('set_peer_name').last, {'peer': 'p1', 'name': 'Office'});
    expect(find.text('Office'), findsOneWidget, reason: 'the page takes the new name');

    expect(find.text('It can no longer connect to this device. Files already here stay.'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('device-unlink')));
    await tester.pumpAndSettle();
    // One question first; Cancel leaves the device linked.
    expect(find.text('Unlink Office?'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(r.calls('unlink'), isEmpty, reason: 'Cancel does nothing');
    await tester.tap(find.byKey(const ValueKey('device-unlink')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-unlink')));
    await tester.runAsync(() async {
      for (var i = 0; i < 200 && !(r.calls('unlink').isNotEmpty); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();
    expect(r.calls('unlink').last, {'peer': 'p1'});
    expect(find.byKey(const ValueKey('peer-p1')), findsNothing, reason: 'back on Sharing and sync, the device is gone');
    expect(find.text('Show my link code'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    s.dispose();
    await tester.runAsync(() => r.dir.delete(recursive: true));
  });

  testWidgets("a linked device's page has no \"Don't replace my copies\" switch (sync is fully shared both ways), and the engine is not told about one", (tester) async {
    final r = await tester.runAsync(_rig);
    final s = r!.make();
    await tester.runAsync(s.setUp);
    // 51.3 testers' saved file may still say keep_copies: nothing of it shows or is sent
    r.sync.peers.add({'id': 'p1', 'name': 'Desk', 'linked': 1, 'last_seen': DateTime.now().millisecondsSinceEpoch - 120000, 'via': 'direct', 'error': null, 'keep_copies': true});
    await tester.runAsync(s.refresh);
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: SharingDevicePage(sharing: s, peer: 'p1')));
    await tester.pump();
    expect(find.byKey(const ValueKey('device-no-replace')), findsNothing);
    expect(find.textContaining("Don't replace my copies"), findsNothing);
    expect(find.byType(Switch), findsNothing);
    expect(r.configs.last.containsKey('beside'), isFalse);
    expect(r.configs.last.containsKey('not_copies'), isFalse);
    expect(r.calls('set_keep_copies'), isEmpty);
    await tester.pumpWidget(const SizedBox());
    s.dispose();
    await tester.runAsync(() => r.dir.delete(recursive: true));
  });

  test("the Activity holds this app's own lines (notebook sync) with the engine's, newest first", () async {
    final r = await _rig();
    final s = r.make();
    await s.setUp();
    s.addActivity('Notebooks: 3 entries arrived from your other devices');
    expect(s.activity.first['text'], 'Notebooks: 3 entries arrived from your other devices');
    s.dispose();
    await r.dir.delete(recursive: true);
  });

  test("a ZIM's saved icon goes with it: off and synced with the item, never an item of its own", () async {
    final r = await _rig();
    r.sync.items['library'] = [
      {'name': 'wikimed.zim', 'files': 1, 'bytes': 10, 'peers': []},
      {'name': 'wikimed.zim.icon.png', 'files': 1, 'bytes': 2, 'peers': []},
      // a ZIM only a linked device holds, switched off here: its icon is left off too
      {'name': 'canning.zim', 'files': 0, 'bytes': 0, 'peers': [{'peer': 'p1', 'peer_name': 'Desk', 'files': 1, 'bytes': 9}]},
      {'name': 'canning.zim.icon.png', 'files': 0, 'bytes': 0, 'peers': [{'peer': 'p1', 'peer_name': 'Desk', 'files': 1, 'bytes': 2}]},
    ];
    final lib = DataKind(
      id: 'library',
      label: 'Library',
      icon: Icons.menu_book_outlined,
      shared: () => {'library': Directory('${r.dir.path}/zims')},
      items: () => const [ShareItem(share: 'library', path: 'wikimed.zim', name: 'Medical encyclopedia', bytes: 10)],
      remoteItem: libraryRemoteItem,
      alongside: libraryAlongside,
    );
    final s = SharingState(
      policy: testPolicy(wifi: true),
      supportDir: () async => r.dir,
      kinds: [lib],
      opener: (c) async => r.sync,
    );
    await s.setUp();
    await s.setShared(lib, true);
    final items = s.itemsOf(lib);
    expect([for (final i in items) i.item.path], ['wikimed.zim', 'canning.zim'], reason: 'the picture is not an item');

    await s.setItem(lib, items[0].item, false);
    await s.setItem(lib, items[1].item, false);
    expect(r.calls('set_off').last, {
      'id': 'library',
      'off': ['canning.zim', 'canning.zim.icon.png', 'wikimed.zim', 'wikimed.zim.icon.png'],
    });
    await s.setItem(lib, items[0].item, true);
    expect(r.calls('set_off').last, {'id': 'library', 'off': ['canning.zim', 'canning.zim.icon.png']});

    await s.syncItem(items[0].item);
    expect(r.calls('sync_now').last, {
      'share': 'library',
      'paths': ['wikimed.zim', 'wikimed.zim.icon.png'],
    });
    expect(libraryAlongside('libraries', 'field-manuals'), isEmpty);
    expect(libraryAlongside('library', 'x.txt'), isEmpty);
    expect(kZimNotShared, ['*.illustration.png'], reason: 'the picture read from the ZIM is made on each device');
    s.dispose();
    await r.dir.delete(recursive: true);
  });

  test('the phone and Cache Server share one set of not-shared lists (share_rules.dart, which the server helper reads)', () {
    // declared once: a second declaration in the app would win over the export and the two would drift apart
    expect(identical(libraries_state.kLibraryNotShared, share_rules.kLibraryNotShared), isTrue);
    expect(identical(sources_state.kZimNotShared, share_rules.kZimNotShared), isTrue);
    expect(share_rules.kLibraryNotShared, [
      '*/index',
      '*/index-snapshots',
      // a person's own library (My books) keeps its shard and lists to each device; only its packs, PDFs and settings sync
      'my-books*/shard*',
      'my-books*/copies.jsonl',
      'my-books*/documents.tsv',
      'my-books*/SHA256SUMS',
    ]);
  });

  // ---- an item's row opens it where the app has a page for it; the Switch alone toggles

  Future<(_Rig, SharingState)> kindPage(WidgetTester tester, {ShareItemOpener? open}) async {
    final r = (await tester.runAsync(_rig))!;
    final s = r.make();
    await tester.runAsync(s.setUp);
    await tester.runAsync(() => s.setShared(r.kind('notebooks'), true));
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: SharingKindPage(sharing: s, kind: r.kind('notebooks'), onOpenItem: open)));
    await tester.pump();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      s.dispose();
      await r.dir.delete(recursive: true);
    });
    return (r, s);
  }

  /// Saving a choice writes a file (outside the test's clock): let real time pass until [done], with a bound.
  Future<void> settleCalls(WidgetTester tester, [bool Function()? done]) async {
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
      if (done == null || done()) return;
    }
  }

  testWidgets('a row with a target opens it and does not toggle; the Switch still toggles; a row with none toggles as before', (tester) async {
    final opened = <String>[];
    final (r, _) = await kindPage(tester, open: (context, kind, item) => item.path == 'Journal' ? () => opened.add(item.path) : null);
    final before = r.calls('set_off').length;
    await tester.tap(find.text('Journal'));
    await settleCalls(tester);
    expect(opened, ['Journal']);
    expect(r.calls('set_off'), hasLength(before), reason: 'opening the item changes nothing');
    final row = find.byKey(const ValueKey('item-notebooks/Journal'));
    await tester.tap(find.descendant(of: row, matching: find.byType(Switch)));
    await settleCalls(tester, () => r.calls('set_off').length > before);
    expect(opened, ['Journal'], reason: 'the Switch does not open');
    expect((r.calls('set_off').last['off'] as List), contains('Journal'));
    // Health log has no target: its row toggles (a private notebook: its Include in sync and sharing)
    await tester.tap(find.text('Health log'));
    await settleCalls(tester, () => r.privateSet.isNotEmpty);
    expect(r.privateSet, [true]);
    expect(opened, ['Journal']);
  });

  testWidgets('where nothing is wired the whole row still toggles sharing', (tester) async {
    final (r, _) = await kindPage(tester);
    final before = r.calls('set_off').length;
    await tester.tap(find.text('Journal'));
    await settleCalls(tester, () => r.calls('set_off').length > before);
    expect((r.calls('set_off').last['off'] as List), contains('Journal'));
  });

  testWidgets('Sync now acknowledges its request without claiming a completed exchange', (tester) async {
    // Taller than the default: the page has the Ways to connect row now, and the buttons under it must be on screen.
    tester.view.physicalSize = const Size(2400, 3600);
    addTearDown(tester.view.reset);
    final r = await tester.runAsync(_rig);
    final s = r!.make();
    await tester.runAsync(s.setUp);
    r.sync.peers.add({'id': 'p1', 'name': 'Desk', 'linked': 1, 'last_seen': DateTime.now().millisecondsSinceEpoch, 'via': 'direct', 'error': null});
    await tester.runAsync(s.refresh);
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: SharingPage(sharing: s)));
    await tester.pump();

    Future<void> tapAndRead(Finder f) async {
      await tester.tap(f);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }

    // Nothing is shared with anyone: Sync now says so on the device's page.
    await tester.tap(find.byKey(const ValueKey('peer-p1')));
    await tester.pumpAndSettle();
    await tapAndRead(find.byKey(const ValueKey('device-sync')));
    expect(find.text('Nothing is shared yet'), findsOneWidget);
    expect(r.calls('sync_now').last, {'peer': 'p1'}, reason: 'the sync still goes ahead');

    // Shared, and nothing new on the other device.
    await tester.runAsync(() => s.setShared(r.kind('models'), true));
    await tester.runAsync(s.refresh);
    await tester.pump();
    await tapAndRead(find.byKey(const ValueKey('device-sync')));
    expect(find.text('Sync requested'), findsOneWidget);
    expect(find.text('Nothing is shared yet'), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.byKey(const ValueKey('sync-all')), 200);
    await tapAndRead(find.byKey(const ValueKey('sync-all')));
    expect(find.text('Sync requested'), findsOneWidget, reason: 'Sync all now on the main page says it too');
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 2000));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('peer-p1')));
    await tester.pumpAndSettle();

    // Something to fetch from the other device: the existing line.
    r.sync.syncReply = _round({'p1': 'answered'}, pending: ['models']);
    await tester.runAsync(s.refresh);
    await tester.pump();
    await tapAndRead(find.byKey(const ValueKey('device-sync')));
    await tester.pump(const Duration(seconds: 1)); // the earlier message finishes leaving, this one comes in
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Sync requested'), findsOneWidget);
    expect(find.text('Up to date'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    s.dispose();
    await tester.runAsync(() => r.dir.delete(recursive: true));
  });

  test('Sync now result: no linked device or a folder kept with none is Nothing is shared yet; one kept with a device is Sync requested', () async {
    final r = await _rig();
    final s = r.make();
    await s.setUp();
    await s.setShared(r.kind('models'), true);
    await s.refresh();
    String result({String? peer}) => s.syncResult(peer: peer, working: 'Syncing');

    expect(s.shares, isNotEmpty);
    expect(result(), 'Nothing is shared yet', reason: 'a kind is on but no device is linked');

    r.sync.peers.add({'id': 'p1', 'name': 'Desk', 'linked': 1, 'link': {'mode': 'match'}});
    r.sync.peers.add({'id': 'p2', 'name': 'Shed', 'linked': 1});
    r.sync.shares.first['with'] = <String>[];
    await s.refresh();
    expect(result(), 'Nothing is shared yet', reason: 'an empty list keeps the folder from every device');
    expect(result(peer: 'p1'), 'Nothing is shared yet');

    r.sync.shares.first['with'] = ['send'];
    await s.refresh();
    expect(result(), 'Nothing is shared yet', reason: 'no linked device has that kind of link');

    r.sync.shares.first['with'] = ['match'];
    await s.refresh();
    expect(result(), 'Sync requested');
    expect(result(peer: 'p1'), 'Sync requested');
    expect(result(peer: 'p2'), 'Sync requested', reason: 'a link with no mode counts as match');

    r.sync.shares.first.remove('with');
    await s.refresh();
    expect(s.syncResult(peer: 'p1', reply: _round({'p1': 'answered'}, pending: ['models']), working: 'Syncing'), 'Syncing',
        reason: 'no list: every linked device');
    s.dispose();
    await r.dir.delete(recursive: true);
  });

  test('Sync now result: the always-shared folders and the Bookshelves log are not what the person shared', () async {
    final r = await _rig();
    final s = r.make();
    await s.setUp();
    await s.refresh();
    // As the engine reports them with every kind off and the device's settings sync Off ("Each keeps its own"): the indexes (no
    // `with`), the settings log (Match and Send mine) and the Bookshelves log (Match), and the device's link Off.
    r.sync.peers.add({'id': 'p1', 'name': 'Desk', 'linked': 1, 'link': {'mode': 'off', 'from': 'me', 'at': 5}});
    r.sync.shares
      ..add({'id': 'indexes', 'name': 'Search indexes', 'path': '/support/shared-indexes', 'with': null})
      ..add({'id': 'settings', 'name': 'Settings', 'path': '/support/settings-sync', 'with': ['match', 'send']})
      ..add({'id': 'bookshelves', 'name': 'Bookshelves', 'path': '/support/bookshelves', 'with': ['match']});
    await s.refresh();
    String result({Iterable<String>? shareIds, String? peer}) => s.syncResult(shareIds: shareIds, peer: peer, working: 'Syncing');
    expect(result(), 'Nothing is shared yet', reason: 'the indexes go to the device but are not something the person switched on');
    expect(result(peer: 'p1'), 'Nothing is shared yet');

    // The device's settings sync is on (Match): the settings log counts, the other two still do not.
    r.sync.peers.first['link'] = {'mode': 'match'};
    await s.refresh();
    expect(result(), 'Sync requested', reason: 'settings are shared with this device');
    expect(result(shareIds: ['indexes', 'bookshelves']), 'Nothing is shared yet');

    // Send mine counts too; Off again does not.
    r.sync.peers.first['link'] = {'mode': 'send', 'from': 'me'};
    await s.refresh();
    expect(result(), 'Sync requested');
    r.sync.peers.first['link'] = {'mode': 'off'};
    await s.refresh();
    expect(result(), 'Nothing is shared yet');

    // A kind switched on counts again, whatever the settings say.
    await s.setShared(r.kind('models'), true);
    await s.refresh();
    expect(result(), 'Sync requested');
    s.dispose();
    await r.dir.delete(recursive: true);
  });
  test('Sync now uses pending work from the receipt for shared folders in scope', () async {
    final r = await _rig();
    final s = r.make();
    await s.setUp();
    await s.setShared(r.kind('models'), true);
    await s.setShared(r.kind('library'), true);
    r.sync.peers.add({'id': 'p1', 'name': 'Desk', 'linked': 1, 'link': {'mode': 'match'}});
    r.sync.peers.add({'id': 'p2', 'name': 'Shed', 'linked': 1, 'link': {'mode': 'match'}});
    await s.refresh();
    const shared = 'models';
    expect(s.shares.map((e) => e['id']), containsAll(['models', 'library']));
    String result(List<String> pending, {Iterable<String>? shareIds, String? peer}) => s.syncResult(
      reply: _round({if (peer != 'p2') 'p1': 'answered', if (peer != 'p1') 'p2': 'answered'}, pending: pending),
      shareIds: shareIds, peer: peer, working: 'Syncing',
    );
    expect(result([]), 'Up to date');
    expect(result([shared]), 'Syncing');
    expect(result([shared], shareIds: [shared]), 'Syncing');
    expect(result([shared], peer: 'p1'), 'Syncing');
    expect(result([shared], shareIds: ['library']), 'Up to date');
    r.sync.shares.add({'id': 'indexes', 'name': 'Search indexes', 'path': '/support/shared-indexes', 'with': null});
    await s.refresh();
    expect(result(['indexes']), 'Up to date', reason: 'an always-shared folder does not count');
    expect(result(['elsewhere']), 'Up to date');
    s.dispose();
    await r.dir.delete(recursive: true);
  });

  test('Sync now result reflects the completed round for every linked device in scope', () async {
    final r = await _rig();
    final s = r.make();
    await s.setUp();
    await s.setShared(r.kind('models'), true);
    final seen = DateTime.now().millisecondsSinceEpoch;
    r.sync.peers.addAll([
      {'id': 'p1', 'name': 'Desk', 'linked': 1, 'link': {'mode': 'match'}, 'connection_state': 'connected', 'live': true, 'last_seen': seen},
      {'id': 'p2', 'name': 'Shed', 'linked': 1, 'link': {'mode': 'match'}, 'connection_state': 'checking', 'last_seen': seen - 60000},
    ]);
    await s.refresh();

    String result(Map<String, String> contacts, {bool complete = true, List<String> pending = const []}) =>
        s.syncResult(reply: _round(contacts, complete: complete, pending: pending), working: 'Syncing');
    expect(result({'p1': 'answered', 'p2': 'unreachable'}), '1 device not reachable',
        reason: 'the receipt records the contact failure while the card is still checking');
    expect(result({'p1': 'answered', 'p2': 'answered'}), 'Up to date');
    expect(result({'p1': 'unreachable', 'p2': 'unreachable'}), '2 devices not reachable');
    expect(result({'p1': 'failed', 'p2': 'unreachable'}), 'Sync requested · 1 device not reachable');
    expect(result({'p1': 'unreachable', 'p2': 'pending'}, complete: false), 'Sync requested · 1 device not reachable');
    expect(result({'p1': 'answered', 'p2': 'pending'}, complete: false), 'Sync requested');
    expect(result({'p1': 'answered', 'p2': 'unreachable'}, pending: ['models']), 'Syncing · 1 device not reachable');

    s.dispose();
    await r.dir.delete(recursive: true);
  });

  test('Sync now never says Up to date beside a device that is Not reachable or was not reached', () async {
    final r = await _rig();
    final s = r.make();
    await s.setUp();
    await s.setShared(r.kind('models'), true);
    r.sync.peers.addAll([
      {'id': 'p1', 'name': 'Desk', 'linked': 1, 'link': {'mode': 'match'}, 'connection_state': 'connected'},
      {'id': 'p2', 'name': 'Shed', 'linked': 1, 'link': {'mode': 'match'}, 'connection_state': 'unreachable'},
    ]);
    await s.refresh();
    String result(Map<String, String> contacts) => s.syncResult(reply: _round(contacts), working: 'Syncing');
    expect(result({'p1': 'answered', 'p2': 'answered'}), 'Sync requested · 1 device not reachable',
        reason: 'the card says Not reachable');
    r.sync.peers.last['connection_state'] = 'connected';
    await s.refresh();
    expect(result({'p1': 'answered'}), 'Sync requested', reason: 'a device in scope was not in the round');
    expect(result({'p1': 'answered', 'p2': 'answered'}), 'Up to date');
    s.dispose();
    await r.dir.delete(recursive: true);
  });

  test('Sync now distinguishes unreachable devices from skipped rounds and work failures', () async {
    final r = await _rig();
    final s = r.make();
    await s.setUp();
    await s.setShared(r.kind('models'), true);
    r.sync.peers.add({'id': 'p1', 'name': 'Shed', 'linked': 1, 'connection_state': 'unreachable'});
    await s.refresh();

    String result(String contact, {String? blocked}) {
      final reply = _round({'p1': contact});
      if (blocked != null) (reply['round'] as Map)['blocked'] = blocked;
      return s.syncResult(reply: reply, working: 'Sync requested');
    }

    expect(result('skipped'), 'Sync requested', reason: 'an unconfirmed Reticulum link was skipped');
    expect(result('failed'), 'Sync requested', reason: 'a slow link without summaries could not do the work');
    expect(result('skipped', blocked: 'store_converting'), 'Moving the file store to its new format');
    expect(result('skipped', blocked: 'no_network'), 'Sync is paused: no network it may use');
    expect(result('skipped', blocked: 'stopping'), 'Sharing is stopping');
    expect(result('unreachable'), '1 device not reachable');

    s.dispose();
    await r.dir.delete(recursive: true);
  });

  test('Sync now reports a peer it asked even when no selected share uses that peer link mode', () async {
    final r = await _rig();
    final s = r.make();
    await s.setUp();
    await s.setShared(r.kind('models'), true);
    final seen = DateTime.now().millisecondsSinceEpoch;
    r.sync.peers.addAll([
      {'id': 'p1', 'name': 'Desk', 'linked': 1, 'link': {'mode': 'match'}, 'connection_state': 'connected', 'live': true, 'last_seen': seen},
      {'id': 'p2', 'name': 'Shed', 'linked': 1, 'link': {'mode': 'off'}, 'connection_state': 'unreachable', 'last_seen': seen - 60000},
    ]);
    await s.refresh();

    expect(s.syncResult(shareIds: ['models'], reply: _round({'p1': 'answered', 'p2': 'unreachable'}), working: 'Syncing'),
        '1 device not reachable');

    s.dispose();
    await r.dir.delete(recursive: true);
  });

  testWidgets('queued sync admission never claims cached clean state completed', (tester) async {
    tester.view.physicalSize = const Size(1170, 6000);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final r = (await tester.runAsync(_rig))!;
    final s = r.make();
    await tester.runAsync(s.setUp);
    await tester.runAsync(() => s.setShared(r.kind('models'), true));
    final seen = DateTime.now().millisecondsSinceEpoch - 1000;
    r.sync.peers.add({'id': 'p1', 'name': 'Desk', 'linked': 1,
      'last_seen': seen, 'via': 'bluetooth', 'live': true,
      'connection_state': 'connected'});
    await tester.runAsync(s.refresh);
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: SharingPage(sharing: s)));
    await tester.pump();
    r.sync.admission = Completer<void>();
    await tester.tap(find.byKey(const ValueKey('sync-all')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(r.sync.requests, 1);
    expect(find.text('Sync requested'), findsNothing);
    expect(find.text('Up to date'), findsNothing);
    expect(tester.widget<TextButton>(find.byKey(const ValueKey('sync-all'))).onPressed, isNull);
    expect(tester.widgetList<Switch>(find.byType(Switch)).any((switchWidget) => switchWidget.onChanged != null), isTrue,
        reason: 'waiting for a sync result leaves the Sharing page controls available');
    r.sync.admission!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(find.text('Sync requested'), findsOneWidget);
    expect(find.text('Up to date'), findsNothing);
    expect(r.sync.peers.single['last_seen'], seen, reason: 'admission supplied no fresh contact');
    expect(find.textContaining('Bluetooth'), findsOneWidget);
    expect(find.textContaining('Not reachable'), findsNothing);
    expect(r.calls('sync_now').single, isEmpty);
    await tester.pumpWidget(const SizedBox());
    s.dispose();
    await tester.runAsync(() => r.dir.delete(recursive: true));
  });

  testWidgets('failed sync request reports failure rather than requested or completed', (tester) async {
    tester.view.physicalSize = const Size(1170, 6000);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final r = (await tester.runAsync(_rig))!;
    final s = r.make();
    await tester.runAsync(s.setUp);
    await tester.runAsync(() => s.setShared(r.kind('models'), true));
    r.sync.peers.add({'id': 'p1', 'name': 'Desk', 'linked': 1});
    await tester.runAsync(s.refresh);
    r.sync.syncError = StateError('TEST_SYNC_REJECTED');
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: SharingPage(sharing: s)));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('sync-all')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(find.textContaining('TEST_SYNC_REJECTED'), findsOneWidget);
    expect(find.text('Sync requested'), findsNothing);
    expect(find.text('Up to date'), findsNothing);
    expect(r.sync.requests, 1);
    expect(r.calls('sync_now'), isEmpty);
    await tester.pumpWidget(const SizedBox());
    s.dispose();
    await tester.runAsync(() => r.dir.delete(recursive: true));
  });

  testWidgets('sync result reads the scope after notebook preparation', (tester) async {
    tester.view.physicalSize = const Size(1170, 6000);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final r = (await tester.runAsync(_rig))!;
    late SharingState s;
    var prepared = 0;
    s = r.make(beforeSync: () async {
      prepared++;
      await s.setShared(r.kind('models'), true);
    });
    await tester.runAsync(s.setUp);
    r.sync.peers.add({'id': 'p1', 'name': 'Desk', 'linked': 1});
    await tester.runAsync(s.refresh);
    expect(s.syncResult(working: 'Sync requested'), 'Nothing is shared yet');
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: SharingPage(sharing: s)));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('sync-all')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
    expect(prepared, 1);
    expect(r.sync.requests, 1);
    expect(find.text('Sync requested'), findsOneWidget);
    expect(find.text('Nothing is shared yet'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    s.dispose();
    await tester.runAsync(() => r.dir.delete(recursive: true));
  });

  testWidgets('authenticated status after admission updates route without inventing command completion', (tester) async {
    tester.view.physicalSize = const Size(1170, 6000);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final r = (await tester.runAsync(_rig))!;
    final s = r.make();
    await tester.runAsync(s.setUp);
    await tester.runAsync(() => s.setShared(r.kind('models'), true));
    final seen = DateTime.now().millisecondsSinceEpoch - 1000;
    r.sync.peers.add({'id': 'p1', 'name': 'Desk', 'linked': 1,
      'last_seen': seen, 'via': 'wifi', 'live': true,
      'connection_state': 'checking', 'error': 'old work error'});
    r.sync.onSync = () {
      r.sync.peers.single.addAll({'last_seen': seen + 1000,
        'via': 'bluetooth', 'connection_state': 'connected'});
    };
    await tester.runAsync(s.refresh);
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: SharingPage(sharing: s)));
    await tester.pump();
    expect(find.textContaining('Reconnecting'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('sync-all')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(find.text('Sync requested'), findsOneWidget);
    expect(find.text('Up to date'), findsNothing);
    expect(find.textContaining('Bluetooth'), findsOneWidget);
    expect(find.textContaining('Not reachable'), findsNothing);
    expect(r.sync.peers.single['last_seen'], seen + 1000);
    await tester.pumpWidget(const SizedBox());
    s.dispose();
    await tester.runAsync(() => r.dir.delete(recursive: true));
  });
}
