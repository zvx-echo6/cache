// Sharing and sync in the browser: SharingState with the web driver, which asks Cache Server's sharing host (`sharing.*` ops through
// /api/core) instead of running the engine. The same cases as sharing_test.dart where they make sense for the server, and the Sharing
// page on that driver: its code, a pasted link, the linked device's row, and the Library, Models and Notebooks switches.

import 'dart:async';
import 'dart:io';

import 'package:cache/platform/fresh_auth.dart';
import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/screens/settings/ways_to_connect_page.dart';
import 'package:cache/screens/settings/widgets.dart' show SettingsRow;
import 'package:cache/settings/data_kinds.dart';
import 'package:cache/sharing/share_items.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache/theme.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'browse/fakes.dart' show testPolicy;
import 'support/sharing_host_fake.dart';
import 'support/sync_fake.dart' show linkCodeLines;

/// What a browser knows of the kinds: the phone's own list, whose folders are not the browser's (every folder is null).
List<DataKind> _kinds() => [
  DataKind(
    id: 'library',
    label: 'Library',
    icon: Icons.menu_book_outlined,
    shared: () => const {'library': null, 'libraries': null},
    items: () => const [
      ShareItem(share: 'library', path: 'wikimed.zim', name: 'Medical encyclopedia', bytes: 1400 << 20),
      ShareItem(share: 'library', path: 'canning.zim', name: 'Home canning', bytes: 29 << 20),
    ],
    remoteItem: libraryRemoteItem,
  ),
  DataKind(
    id: 'models',
    label: 'Models',
    icon: Icons.memory,
    shared: () => const {'models': null},
    items: () => const [ShareItem(share: 'models', path: 'gemma.gguf', name: 'Gemma 4 E2B', bytes: 3200 << 20)],
    remoteItem: modelRemoteItem,
  ),
  DataKind(id: 'regions', label: 'Regions', icon: Icons.map_outlined, shareLabel: 'Maps', shared: () => const {'maps': null, 'regions': null}),
  DataKind(id: 'notebooks', label: 'Notebooks', icon: Icons.book_outlined, shared: () => const {'notebooks': null}),
  DataKind(id: 'videos', label: 'Videos and weather', icon: Icons.smart_display_outlined, shareLabel: 'Videos', shared: () => const {'videos': null}),
];

FakeSharingHost _host() => FakeSharingHost(table: {
  'library': {'library': '/srv/zims', 'libraries': '/srv/libraries'},
  'regions': {'maps': '/srv/layers', 'regions': '/srv/regions'},
  'models': {'models': '/srv/models'},
  'notebooks': {'notebooks': '/srv/nb'},
  'videos': {'videos': '/srv/videos'},
});

SharingState _web(CoreTransport host, Directory dir) =>
    SharingState(policy: testPolicy(), supportDir: () async => dir, kinds: _kinds(), remote: host);

/// Holds the first status reply while a tab is closed. Later reads are ordinary
/// host requests, so a leaked poll is visible in the fake host's call log.
class _HeldStateTransport implements CoreTransport {
  _HeldStateTransport(this.host);

  final FakeSharingHost host;
  final release = Completer<void>();
  bool _held = false;

  @override
  Future<dynamic> call(String op, Map<String, dynamic> args) async {
    final reply = await host.call(op, args);
    if (op == 'sharing.state' && !_held) {
      _held = true;
      await release.future;
    }
    return reply;
  }

  @override
  Future<void> close() => host.close();
}

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 5400);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
}

/// Lets the page settle: the fake host answers in microtasks, so a few pumps run everything a tap started.
Future<void> _settle(WidgetTester tester, [int n = 8]) async {
  for (var i = 0; i < n; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

Future<void> _tap(WidgetTester tester, Finder f) async {
  await tester.tap(f);
  await _settle(tester);
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('sharing-web'));
  tearDown(() => dir.deleteSync(recursive: true));

  testWidgets('a tab reloads its settings when the host\'s settings_applied moves, once per move, and not when it stays', (tester) async {
    final host = _host()..settingsApplied = 1;
    final s = _web(host, dir);
    var reloads = 0;
    s.onSettingsApplied = () => reloads++;
    await s.init();
    await s.setUp();
    await _settle(tester);
    expect(reloads, 0, reason: 'the first reading is the baseline, not a change');
    await tester.pump(const Duration(seconds: 6));
    expect(reloads, 0, reason: 'the counter did not move');
    host.settingsApplied = 2;
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    expect(reloads, 1);
    await tester.pump(const Duration(seconds: 6));
    expect(reloads, 1, reason: 'the same value again does not reload');
    host.settingsApplied = 3;
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    expect(reloads, 2);
    s.dispose();
  });


  testWidgets('not set up: polling reads only the host cache; setup starts sharing on the server', (tester) async {
    final host = _host();
    final s = _web(host, dir);
    await s.init();
    expect(s.enabled, isFalse);
    expect(s.running, isFalse);
    expect(host.sync.calls, isEmpty, reason: 'the engine runs on the server, and only once set up');
    await tester.pump(const Duration(seconds: 6));
    expect(host.count('sharing.state'), greaterThan(1), reason: 'another tab can set up the shared host');
    expect(host.ops.every((op) => op == 'sharing.state'), isTrue);
    expect(host.sync.calls, isEmpty, reason: 'reading the cache does not open or operate the engine');

    await s.setUp();
    expect(s.enabled, isTrue);
    expect(s.running, isTrue);
    expect(host.count('sharing.setup'), 1);
    expect(s.name, 'Cache Server', reason: 'the server names itself; the browser has no say');
    expect(s.myId, 'me');
    expect(File('${dir.path}/sharing.json').existsSync(), isFalse, reason: 'the browser keeps no sharing.json: the server does');
    expect(host.sync.calls, isNot(contains('set_policy')), reason: "the network rule is the phone's");
    s.dispose();
  });

  testWidgets('an existing tab sees another tab set up sharing without reloading', (tester) async {
    final host = _host();
    final first = _web(host, dir);
    final second = _web(host, dir);
    await first.init();
    await second.init();
    expect(first.enabled, isFalse);
    expect(second.enabled, isFalse);
    expect(host.sync.calls, isEmpty);

    await second.setUp();
    await second.entryPointSet(host: 'rt.example.net', port: 4242);
    await tester.pump(const Duration(seconds: 2));
    expect(first.enabled, isTrue);
    expect(first.running, isTrue);
    expect(first.myId, second.myId);
    expect(first.entries.single.host, 'rt.example.net');
    expect(host.count('sharing.setup'), 1, reason: 'the observing tab never sets sharing up itself');
    first.dispose();
    second.dispose();
  });

  testWidgets('repeated initialization keeps one host poll', (tester) async {
    final host = _host();
    final s = _web(host, dir);
    await s.init();
    await s.init();
    final before = host.count('sharing.state');
    await tester.pump(const Duration(seconds: 2));
    expect(host.count('sharing.state'), before + 1);
    s.dispose();
  });

  for (final fail in [false, true]) {
    testWidgets('disposing during the first status ${fail ? 'failure' : 'reply'} leaves no poll or notifications', (tester) async {
      final host = _host()..enabled = true;
      final transport = _HeldStateTransport(host);
      final s = _web(transport, dir);
      var notifications = 0;
      s.addListener(() => notifications++);
      final opening = s.init();
      await tester.pump();
      expect(host.count('sharing.state'), 1);
      s.dispose();
      if (fail) {
        transport.release.completeError(const CacheSearchException('internal', 'host unavailable'));
      } else {
        transport.release.complete();
      }
      await opening;
      await tester.pump(const Duration(seconds: 6));
      expect(host.count('sharing.state'), 1);
      expect(host.count('sharing.call'), 0, reason: 'the disposed tab does not fetch share items');
      expect(notifications, 0);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('the state is read every 2 s while set up, and the poll stops with dispose', (tester) async {
    final host = _host()..enabled = true;
    final s = _web(host, dir);
    await s.init();
    expect(s.running, isTrue, reason: 'a server that was set up before shows at once');
    final before = host.count('sharing.state');
    host.sync.peers.add({'id': 'p1', 'name': 'Desk', 'linked': 1, 'last_seen': 1, 'via': 'direct', 'error': null});
    await tester.pump(const Duration(seconds: 2));
    expect(host.count('sharing.state'), greaterThan(before));
    expect(s.peers.map((p) => p['id']), ['p1'], reason: 'what changed on the server shows without any action here');
    final n = host.count('sharing.state');
    await tester.pump(const Duration(seconds: 4));
    expect(host.count('sharing.state'), n + 2);
    s.dispose();
    await tester.pump(const Duration(seconds: 6));
    expect(host.count('sharing.state'), n + 2, reason: 'no poll after dispose');
  });

  testWidgets('same-size share edits notify once after their revision settles', (tester) async {
    final host = _host()..enabled = true;
    final share = <String, dynamic>{'id': 'notebooks', 'name': 'Notebooks', 'files': 1, 'bytes': 100, 'revision': 'epoch:1'};
    host.sync.shares.add(share);
    final s = _web(host, dir);
    final seen = <Set<String>>[];
    s.onShareChanged = seen.add;
    await s.init();
    await s.refresh();
    expect(seen, isEmpty, reason: 'the first snapshot and unchanged revision are not arrivals');

    share['revision'] = 'epoch:2';
    share['pending_files'] = 1;
    await s.refresh();
    expect(seen, isEmpty, reason: 'a partly received folder is not ready to read');
    share['pending_files'] = 0;
    await s.refresh();
    expect(seen, [{'notebooks'}], reason: 'contents changed even though file and byte totals did not');
    await s.refresh();
    expect(seen, hasLength(1), reason: 'one callback per settled revision');

    share['revision'] = 'new-epoch:2';
    await s.refresh();
    expect(seen, [{'notebooks'}, {'notebooks'}], reason: 'a replaced index is also a change');
    s.dispose();
  });

  testWidgets('older hosts without a revision still notify on settled count and byte changes', (tester) async {
    final host = _host()..enabled = true;
    final share = <String, dynamic>{'id': 'libraries', 'name': 'Library', 'files': 1, 'bytes': 100};
    host.sync.shares.add(share);
    final s = _web(host, dir);
    final seen = <Set<String>>[];
    s.onShareChanged = seen.add;
    await s.init();
    share['bytes'] = 101;
    share['pending_files'] = 1;
    await s.refresh();
    expect(seen, isEmpty);
    share['pending_files'] = 0;
    await s.refresh();
    expect(seen, [{'libraries'}]);
    share['files'] = 2;
    await s.refresh();
    expect(seen, [{'libraries'}, {'libraries'}]);
    await s.refresh();
    expect(seen, hasLength(2));
    s.dispose();
  });

  testWidgets('an initial host failure is shown and polling recovers without reinitialization', (tester) async {
    final host = _host()..enabled = true;
    host.stateError = const CacheSearchException('internal', 'Cache Server could not be reached: offline');
    final s = _web(host, dir);
    await s.init();
    expect(s.running, isFalse);
    expect(s.error, contains('Sharing could not start'));
    host.stateError = null;
    await tester.pump(const Duration(seconds: 2));
    expect(s.running, isTrue);
    expect(s.error, isNull);
    expect(host.count('sharing.setup'), 0);
    s.dispose();
  });

  testWidgets('link with a code: started at once, polled until done; the device shows; a failure says why', (tester) async {
    final host = _host()..enabled = true;
    final s = _web(host, dir);
    await s.init();

    ({String peer, String name})? got;
    final f = s.link('CACHE1-TESTCODE').then((r) => got = r);
    await tester.pump();
    expect(host.count('sharing.link_start'), 1);
    expect(host.opArgs[host.ops.indexOf('sharing.link_start')], {'code': 'CACHE1-TESTCODE'});
    expect(got, isNull, reason: 'the host answers at once; the link is still going');
    for (var i = 0; i < 8 && got == null; i++) {
      await tester.pump(const Duration(milliseconds: 500));
    }
    await f;
    expect(got, (peer: 'peer1', name: 'Desk'));
    expect(s.peerOf('peer1')?['name'], 'Desk');

    host.sync.linkError = const CacheSearchException('link_code_used', 'that code has run out');
    Object? err;
    final g = s.link('CACHE1-OTHER').then<void>((_) {}, onError: (Object e) => err = e);
    for (var i = 0; i < 8 && err == null; i++) {
      await tester.pump(const Duration(milliseconds: 500));
    }
    await g;
    expect(err, isA<CacheSearchException>().having((e) => e.code, 'code', 'link_code_used').having((e) => e.message, 'message', contains('that code has run out')));
    s.dispose();
  });

  testWidgets('the actions go through sharing.call, with the same arguments as on the phone', (tester) async {
    final host = _host()..enabled = true;
    host.sync.peers.add({'id': 'p1', 'name': 'Desk', 'linked': 1, 'last_seen': 1, 'via': 'direct', 'error': null});
    final s = _web(host, dir);
    await s.init();
    expect(await s.linkCode(), 'CACHE-7KQF-M2XD-P4WN-R7TA-H3JC-V6YB-Q5LE-W2FS-ZQ');
    await s.rename('Basement');
    expect(s.name, 'Basement');
    await s.renamePeer('p1', 'Office');
    expect(s.peerOf('p1')?['name'], 'Office');
    await s.setLink('p1', {'mode': 'match'});
    expect(host.sync.argsOf['set_link']!.single, {'peer': 'p1', 'link': {'mode': 'match'}});
    await s.syncNow();
    await s.syncPeer('p1');
    expect(host.sync.argsOf['sync_now'], [<String, Object?>{}, {'peer': 'p1'}]);
    await s.unlink('p1');
    expect(s.peers, isEmpty);
    expect(host.count('sharing.call'), greaterThanOrEqualTo(7));
    s.dispose();
  });

  testWidgets('entry points are read from the host snapshot, changed through the host and survive a tab reload', (tester) async {
    final host = _host()..enabled = true;
    final s = _web(host, dir);
    await s.init();
    final id = await s.entryPointSet(host: 'rt.example.net', port: 4242, private: true, networkName: 'family', passphrase: 'submitted-only');
    expect(s.entries.single.id, id);
    expect(s.entries.single.host, 'rt.example.net');
    expect(s.entries.single.hasPassphrase, isTrue);
    expect(host.sync.argsOf['entry_point_set']!.single['passphrase'], 'submitted-only');
    expect(host.sync.calls, isNot(contains('entry_points')), reason: 'the browser receives the already cached list with sharing.state');

    await s.entryPointSet(id: id, capBytes: 100 << 20);
    expect(s.entries.single.capBytes, 100 << 20);
    expect(s.entries.single.hasPassphrase, isTrue);
    expect(host.sync.argsOf['entry_point_set']!.last.containsKey('passphrase'), isFalse, reason: 'an unchanged private credential stays on the server');
    await s.entryPointOn(id, false);
    expect(s.entries.single.on, isFalse);
    s.dispose();

    final again = _web(host, dir);
    await again.init();
    expect(again.entries.single.host, 'rt.example.net');
    expect(again.entries.single.on, isFalse);
    expect(again.entries.single.hasPassphrase, isTrue);
    await again.entryPointRemove(id);
    expect(again.entries, isEmpty);
    again.dispose();
  });

  testWidgets('the server exposes Ways to connect and names the entry point used by a peer', (tester) async {
    _tall(tester);
    final host = _host()..enabled = true;
    host.sync.addEntry('entry-1', 'rt.example.net', 4242, private: true, network: 'family', pass: true);
    host.sync.peers.add({'id': 'phone', 'name': 'Pixel', 'linked': 1, 'last_seen': 1, 'via': 'entry:entry-1', 'live': true, 'error': null, 'connection_state': 'connected'});
    final s = _web(host, dir);
    await s.init();
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: SharingPage(sharing: s)));
    await _settle(tester);
    expect(find.textContaining('Relay through rt.example.net'), findsOneWidget);
    expect(find.textContaining('Local network and 1 entry point'), findsNWidgets(2));
    await _tap(tester, find.byKey(const ValueKey('ways-to-connect')));
    expect(find.byType(WaysToConnectPage), findsOneWidget);
    expect(find.byKey(const ValueKey('entry-entry-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('bluetooth-way')), findsNothing, reason: 'entry-point support does not claim a Linux Bluetooth adapter');
    host.entriesError = 'Entry point status could not be refreshed. Cache will retry.';
    await s.refresh();
    await _settle(tester);
    expect(find.text(host.entriesError!), findsOneWidget, reason: 'cached settings are not presented as freshly checked after a host failure');
    host.entriesError = null;
    await s.refresh();
    await _settle(tester);
    await _tap(tester, find.byKey(const ValueKey('entry-switch-entry-1')));
    expect(host.sync.argsOf['entry_point_on']!.single, {'id': 'entry-1', 'on': false});
    expect(s.entries.single.on, isFalse);
    await tester.pumpWidget(const SizedBox());
    s.dispose();
  });

  testWidgets('Linux Bluetooth controls the host and distinguishes starting, unavailable and adapter readiness', (tester) async {
    _tall(tester);
    final host = _host()..enabled = true;
    host.bluetooth = {'supported': true, 'backend': 'bluez', 'enabled': false, 'active': false};
    final s = _web(host, dir);
    await s.init();
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: WaysToConnectPage(sharing: s)));
    await _settle(tester);
    final way = find.byKey(const ValueKey('bluetooth-way'));
    expect(way, findsOneWidget);
    expect(find.textContaining('even with no browser open'), findsOneWidget);
    await _tap(tester, find.descendant(of: way, matching: find.byType(Switch)));
    expect(host.count('sharing.bluetooth'), 1);
    expect(host.bluetoothWanted, isTrue);
    expect(s.bluetoothWanted, isTrue);
    expect(find.textContaining('Starting on this computer'), findsOneWidget);
    expect(host.sync.calls, isNot(contains('bluetooth_start')), reason: 'a browser asks the service, never a mobile or Web Bluetooth adapter');
    expect(File('${dir.path}/sharing.json').existsSync(), isFalse);

    host.bluetooth['error'] = 'BlueZ discovery unavailable; check Bluetooth service access';
    await s.refresh();
    await _settle(tester);
    expect(find.textContaining('Bluetooth unavailable on this computer'), findsOneWidget);
    expect(find.text(host.bluetooth['error'] as String), findsOneWidget);
    host.bluetooth.addAll({'error': null, 'enabled': true, 'active': true});
    await s.refresh();
    await _settle(tester);
    expect(find.textContaining('Ready for nearby devices'), findsOneWidget);
    expect(s.peers, isEmpty, reason: 'adapter readiness never invents an authenticated device');
    expect(thisServerWays(0, bluetooth: true), 'Local network and Bluetooth');

    await tester.pumpWidget(const SizedBox());
    s.dispose();
    final reloaded = _web(host, dir);
    await reloaded.init();
    expect(reloaded.bluetoothWanted, isTrue);
    expect(reloaded.bluetoothStatus.active, isTrue);
    await reloaded.setBluetooth(false);
    expect(host.bluetoothWanted, isFalse);
    expect(reloaded.bluetoothStatus.active, isFalse);
    reloaded.dispose();
  });

  testWidgets('portable bridge metadata is never displayed as a Linux Bluetooth capability', (tester) async {
    final host = _host()..enabled = true;
    host.bluetoothWanted = true;
    host.bluetooth = {'supported': true, 'backend': 'android', 'enabled': true, 'active': true};
    final s = _web(host, dir);
    await s.init();
    expect(s.bluetoothStatus.supported, isFalse);
    expect(s.bluetoothStatus.active, isFalse);
    s.dispose();
  });

  testWidgets('a kind on and off, an item switched off, and an item switched on in a kind that is off', (tester) async {
    final host = _host()..enabled = true;
    final s = _web(host, dir);
    await s.init();
    final lib = s.kinds.firstWhere((k) => k.id == 'library');
    expect(s.kindOn(lib), isFalse);

    await s.setShared(lib, true);
    expect(host.opArgs[host.ops.indexOf('sharing.set_kind')], {'kind': 'library', 'on': true});
    expect(s.shareOf('library')?['path'], '/srv/zims', reason: "the server's folder, not one of the browser");
    expect(s.shareOf('libraries')?['path'], '/srv/libraries');
    expect(s.kindOn(lib), isTrue);

    final items = s.itemsOf(lib);
    expect(items.every((i) => s.itemOn(lib, i.item)), isTrue);
    await s.setItem(lib, items[1].item, false);
    expect(s.itemOn(lib, items[1].item), isFalse, reason: 'the off list comes back with the state');
    expect(s.itemOn(lib, items[0].item), isTrue);
    await s.setItem(lib, items[1].item, true);
    expect(s.itemOn(lib, items[1].item), isTrue);

    await s.setShared(lib, false);
    expect(s.kindOn(lib), isFalse);
    expect(s.shareOf('library'), isNull);

    // An item switched on in a kind that is off shares the kind with that item alone: the host is given every item.
    await s.setItem(lib, items[0].item, true);
    final i = host.ops.lastIndexOf('sharing.set_item');
    expect(host.opArgs[i]['all'], ['library/wikimed.zim', 'library/canning.zim']);
    expect(s.kindOn(lib), isTrue);
    expect(s.itemOn(lib, items[0].item), isTrue);
    expect(s.itemOn(lib, items[1].item), isFalse);
    s.dispose();
  });

  testWidgets('a restart (a new tab) picks up what the server already runs, with no question', (tester) async {
    final host = _host();
    final first = _web(host, dir);
    await first.init();
    await first.setUp();
    first.dispose();
    final again = _web(host, dir);
    await again.init();
    expect(again.running, isTrue);
    expect(host.count('sharing.setup'), 1);
    again.dispose();
  });

  testWidgets("the engine's key methods are not reachable from the browser, and the browser asks for none", (tester) async {
    final host = _host()..enabled = true;
    await expectLater(
      host.call('sharing.call', {'method': 'set_secrets', 'args': {}}),
      throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'forbidden')),
    );
    final s = _web(host, dir);
    await s.init();
    await s.setSecrets('p1', {'a': 'b'});
    expect(await s.takeSecrets(), isEmpty, reason: "keys are the server's own, later");
    expect(host.sync.calls, isNot(contains('set_secrets')));
    expect(host.sync.calls, isNot(contains('take_secrets')));
    s.dispose();
  });

  testWidgets('the page: set up, the code, a pasted link, the linked device row, and the Library, Models and Notebooks switches', (tester) async {
    _tall(tester);
    final host = _host();
    final s = _web(host, dir);
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: SharingPage(sharing: s, serverPassword: (p) async => p == "pw" ? const FreshAuthAnswer(FreshAuthOutcome.ok, "tok1") : const FreshAuthAnswer(FreshAuthOutcome.wrong))));
    await tester.pump();
    expect(find.text('Set up sharing'), findsOneWidget);
    // On a server the setup line says what setting up does there (the phone's says "this device's identity").
    expect(find.textContaining('Setting up gives Cache on this computer its own identity for linking with your devices.'), findsOneWidget);
    expect(find.textContaining("creates this device's identity"), findsNothing);
    await _tap(tester, find.text('Set up sharing'));
    expect(find.text('Cache Server'), findsOneWidget, reason: "the server's own name");
    // "This device" is a server, not a phone
    final me = find.ancestor(of: find.text('Cache Server'), matching: find.byType(SettingsRow));
    expect(find.descendant(of: me, matching: find.byIcon(Icons.dns)), findsOneWidget);
    expect(find.descendant(of: me, matching: find.byIcon(Icons.smartphone)), findsNothing);
    expect(find.text('Show my link code'), findsOneWidget);
    expect(find.text('Enter a link code'), findsOneWidget);

    // Only the kinds the server can share so far.
    expect(find.byKey(const ValueKey('share-library')), findsOneWidget);
    expect(find.byKey(const ValueKey('share-models')), findsOneWidget);
    expect(find.byKey(const ValueKey('share-notebooks')), findsOneWidget);
    for (final k in ['regions', 'videos']) {
      expect(find.byKey(ValueKey('share-$k')), findsNothing, reason: '$k comes in a later slice');
    }
    expect(s.shareKinds.map((k) => k.id), ['library', 'models', 'notebooks']);

    // The code and its QR.
    await _tap(tester, find.byKey(const ValueKey('show-code')));
    expect(find.text('Show my link code'), findsOneWidget, reason: 'its own page now, with a back arrow');
    expect(linkCodeLines(tester).join(), 'CACHE-7KQF-M2XD-P4WN-R7TA-H3JC-V6YB-Q5LE-W2FS-ZQ');
    expect(find.text('Copy code'), findsOneWidget);
    await tester.pageBack();
    await _settle(tester);
    expect(find.text('Copy code'), findsNothing);

    // A pasted link: nothing is linked until Link is tapped, then the device is there.
    await _tap(tester, find.byKey(const ValueKey('enter-code')));
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'CACHE1-PASTEDCODE');
    expect(host.count('sharing.link_start'), 0);
    await tester.tap(find.text('Link'));
    for (var i = 0; i < 10 && find.text('Linked with Desk').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 500));
    }
    expect(host.count('sharing.link_start'), 1);
    expect(find.text('Linked with Desk'), findsOneWidget);
    expect(find.byKey(const ValueKey('peer-peer1')), findsOneWidget);
    expect(find.text('Desk'), findsOneWidget);

    // A kind's switch shares the server's folder.
    expect(find.text('Not shared'), findsNWidgets(3));
    await tester.tap(find.descendant(of: find.byKey(const ValueKey('share-models')), matching: find.byType(Switch)));
    await _settle(tester);
    expect(s.shareOf('models')?['path'], '/srv/models');
    expect(find.textContaining('1 of 1 shared'), findsOneWidget);

    // The linked device's page: Sync now and Unlink go to the server.
    await _tap(tester, find.byKey(const ValueKey('peer-peer1')));
    await _tap(tester, find.byKey(const ValueKey('device-sync')));
    expect(host.sync.argsOf['sync_now']!.last, {'peer': 'peer1'});
    await _tap(tester, find.byKey(const ValueKey('device-unlink')));
    expect(find.text('Unlink Desk?'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('confirm-unlink')));
    await _settle(tester);
    // A browser has no screen lock: the server's sign-in password is typed again, and its one-use token goes with the unlink.
    expect(find.text('Cache Server password'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('owner-password')), 'pw');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('owner-confirm')));
    await tester.runAsync(() async {
      for (var i = 0; i < 200 && !(host.sync.argsOf['unlink'] != null); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await _settle(tester);
    expect(host.sync.argsOf['unlink']!.single, {'peer': 'peer1'});
    expect(host.opArgs[host.ops.lastIndexOf('sharing.call')], containsPair('fresh', 'tok1'));
    expect(s.peers, isEmpty);

    await tester.pumpWidget(const SizedBox());
    s.dispose();
  });
}
