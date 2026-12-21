import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../../app/lib/sharing/groups_models.dart';
import '../../../app/lib/sharing/share_rules.dart' show kLibraryNotShared;
import '../../../app/test/support/file_recovery_fake.dart';
import '../../../packages/cache_search/lib/src/core_dispatch.dart';
import '../../../packages/cache_search/lib/src/errors.dart';
import '../bin/line_protocol.dart';
import '../bin/sharing_host.dart';
import 'fake_native.dart';

/// What the engine keeps between opens (its sync.json): the shares.
class FakeDisk {
  final List<Map<String, dynamic>> shares = [];
}

/// A stand-in for the sync engine: records every call and the config it was opened with, keeps shares in [disk].
class FakeCore implements SyncCoreLike {
  FakeCore(this.disk, this.config);

  final FakeDisk disk;
  final Map<String, Object?> config;
  final List<(String, Map<String, Object?>)> calls = [];
  bool closed = false;

  /// While set, `link` waits for it (then answers with [linkResult] or throws [linkError]).
  Completer<void>? linkGate;
  Object? linkError;
  List<Map<String, dynamic>> peers = [];
  List<Map<String, dynamic>> entries = [];
  final Map<String, Object> failures = {};
  Map<String, dynamic> bluetooth = {'supported': false, 'handle': null, 'ready': null, 'peers': 0};
  int _bluetoothHandle = 0;
  String? bluetoothOpenError;
  bool bluetoothReadyOnStart = false;
  Completer<void>? bluetoothStatusGate;
  Map<String, dynamic> syncReply = const {'ok': true};
  bool? groupsOff;
  String? groupNotebookRevision;
  Map<String, dynamic> Function(String, Map<String, Object?>)? catalogueReply;
  FileRecoveryFake? fileRecovery;

  /// `groups` rows: {group, location: {state, precision}}.
  List<Map<String, dynamic>> groupRows = [];

  List<String> names(String m) => [for (final c in calls) if (c.$1 == m) c.$1];
  List<Map<String, Object?>> argsOf(String m) => [for (final c in calls) if (c.$1 == m) c.$2];

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) async {
    if (closed) throw const CacheSearchException('sync', 'Sharing is stopped');
    calls.add((method, args));
    if (failures.containsKey(method)) throw failures[method]!;
    final recovery = fileRecovery;
    if (recovery != null && (method.startsWith('group_recovery_') || method.startsWith('group_early_expiry_'))) {
      return recovery.call(method, args);
    }
    switch (method) {
      case 'sync_now':
        return syncReply;
      case 'status':
        return {'id': 'me', 'name': 'Fake', 'peers': peers, 'shares': [for (final s in disk.shares) ({...s})],
          'offers': <Object>[], 'groups_off': ?groupsOff, 'group_notebooks_rev': ?groupNotebookRevision};
      case 'group_snapshot':
      case 'group_changes_since':
        return catalogueReply?.call(method, args) ?? {'ok': true};
      case 'share_add':
        disk.shares.add({'id': args['id'], 'name': args['name'], 'path': args['path'], 'files': 0, 'bytes': 0, 'pending_files': 0});
        return {'ok': true, 'id': args['id']};
      case 'share_remove':
        disk.shares.removeWhere((s) => s['id'] == args['id']);
        return {'ok': true};
      case 'link':
        final g = linkGate;
        if (g != null) await g.future;
        if (linkError != null) throw linkError!;
        return {'ok': true, 'peer': 'peer-1', 'name': 'Phone'};
      case 'link_code':
        return {'code': 'CACHE1-abc', 'valid_secs': 900};
      case 'groups':
        return {'ok': true, 'groups': [for (final g in groupRows) ({...g})]};
      case 'entry_points':
        return {'entries': [for (final e in entries) {...e}]};
      case 'bluetooth_status':
        final result = {...bluetooth};
        await bluetoothStatusGate?.future;
        return result;
      case 'bluetooth_start':
        if (bluetooth['handle'] != null && bluetooth['terminal'] != true) return {'ok': true, 'handle': bluetooth['handle']};
        bluetooth = {...bluetooth, 'handle': ++_bluetoothHandle, 'ready': bluetoothReadyOnStart, 'peers': 0,
          'terminal': bluetoothOpenError != null, 'health_message': bluetoothOpenError};
        return {'ok': true, 'handle': _bluetoothHandle};
      case 'bluetooth_stop':
        bluetooth = {...bluetooth, 'handle': null, 'ready': null, 'peers': 0, 'terminal': false, 'health_message': null};
        return {'ok': true};
      case 'take_secrets':
        return {
          'secrets': {
            'peer-1': {'k': 'v'},
          },
        };
      default:
        return {'ok': true};
    }
  }

  @override
  Future<void> close() async => closed = true;
}

Future<void> until(bool Function() ok, {int ms = 3000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late Directory tmp;
  late Directory data, support, docs;
  late FakeDisk disk;
  late List<FakeCore> opened;
  late List<SharingHost> hosts;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('sharing_host_test');
    data = Directory('${tmp.path}/data')..createSync();
    support = Directory('${data.path}/app/support')..createSync(recursive: true);
    docs = Directory('${data.path}/app/docs')..createSync(recursive: true);
    disk = FakeDisk();
    opened = [];
    hosts = [];
  });
  tearDown(() async {
    for (final h in hosts) {
      await h.stop();
    }
    tmp.deleteSync(recursive: true);
  });

  SharingHost host({
    Duration poll = const Duration(milliseconds: 20),
    Map<String, Object?> engineConfig = const {},
    Future<SyncCoreLike> Function(Map<String, Object?>)? opener,
    void Function(String)? log,
    List<String> Function()? drainLog,
    DateTime Function()? bluetoothNow,
  }) {
    final h = SharingHost(
      log: log,
      drainLog: drainLog,
      dataDir: data,
      supportDir: support,
      docsDir: docs,
      deviceName: 'Test box',
      engineConfig: engineConfig,
      pollEvery: poll,
      bluetoothNow: bluetoothNow,
      opener: opener ??
          (cfg) async {
            final c = FakeCore(disk, cfg);
            opened.add(c);
            return c;
          },
    );
    hosts.add(h);
    return h;
  }

  Map<String, dynamic> flag() => jsonDecode(File('${data.path}/sharing.json').readAsStringSync()) as Map<String, dynamic>;

  Future<SyncCoreLike> bluez(Map<String, Object?> cfg) async {
    final c = FakeCore(disk, cfg)..bluetooth['supported'] = true;
    c.bluetooth['backend'] = 'bluez';
    opened.add(c);
    return c;
  }

  test('Sync now forwards its round receipt while the host status refresh is waiting', () async {
    final h = host(poll: const Duration(hours: 1));
    await h.setUp();
    final core = opened.single;
    core.syncReply = {
      'ok': true,
      'round': {'complete': false, 'contacts': {'peer-1': 'failed'}, 'pending_shares': <String>[]},
    };
    final refresh = Completer<void>();
    final reads = core.names('bluetooth_status').length;
    core.bluetoothStatusGate = refresh;
    try {
      expect(await h.call('sync_now', {}).timeout(const Duration(seconds: 2)), core.syncReply);
      await until(() => core.names('bluetooth_status').length > reads);
      expect(refresh.isCompleted, isFalse);
    } finally {
      refresh.complete();
    }
  });

  test('Linux Bluetooth is one persisted host choice and cached status for all tabs', () async {
    final h = host(opener: bluez, poll: const Duration(hours: 1));
    await h.setUp();
    final core = opened.single;
    expect((h.snapshot()['bluetooth'] as Map)['supported'], isTrue);
    expect(core.names('bluetooth_start'), isEmpty);
    await h.invoke('sharing.bluetooth', {'on': true});
    expect(flag()['bluetooth'], isTrue);
    expect(core.names('bluetooth_start'), hasLength(1));
    expect((h.snapshot()['bluetooth'] as Map)['active'], isFalse, reason: 'starting is not proof of a usable adapter');
    core.bluetooth['ready'] = true;
    await h.call('sync_now', {});
    final reads = core.names('bluetooth_status').length;
    for (var i = 0; i < 50; i++) {
      final state = (await h.invoke('sharing.state', {})) as Map;
      expect((state['bluetooth'] as Map)['active'], isTrue);
      (state['bluetooth'] as Map)['active'] = false;
    }
    expect(core.names('bluetooth_status'), hasLength(reads), reason: 'tabs do not poll or start the native adapter');
    for (final method in ['bluetooth_start', 'bluetooth_stop', 'bluetooth_status']) {
      await expectLater(h.call(method, {}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'forbidden')));
    }
    await h.stop();
    final reopened = host(opener: bluez, poll: const Duration(hours: 1));
    await reopened.init();
    expect(reopened.snapshot()['bluetooth_wanted'], isTrue);
    expect(opened.last.names('bluetooth_start'), hasLength(1), reason: 'the service restores the choice without a browser');
    await reopened.invoke('sharing.bluetooth', {'on': false});
    expect(flag()['bluetooth'], isNot(true));
    expect((reopened.snapshot()['bluetooth'] as Map)['active'], isFalse);
    expect(opened.last.bluetooth['handle'], isNull);
  });

  test('an unavailable adapter keeps IP alive and retries only after the host backoff', () async {
    var now = DateTime.utc(2026, 12, 4);
    File('${data.path}/sharing.json').writeAsStringSync(jsonEncode({'enabled': true, 'bluetooth': true, 'ask_since': 1}));
    final h = host(poll: const Duration(hours: 1), bluetoothNow: () => now, opener: (cfg) async {
      final c = await bluez(cfg) as FakeCore;
      c.bluetoothOpenError = 'BlueZ service unavailable';
      return c;
    });
    await h.init();
    final core = opened.single;
    expect(h.running, isTrue);
    expect(h.error, isNull);
    expect((h.snapshot()['bluetooth'] as Map)['error'], 'BlueZ service unavailable');
    expect((h.snapshot()['bluetooth'] as Map)['active'], isFalse);
    expect(core.names('bluetooth_start'), hasLength(1));
    for (var i = 0; i < 5; i++) { await h.call('sync_now', {}); }
    expect(core.names('bluetooth_start'), hasLength(1));
    now = now.add(const Duration(seconds: 31));
    core.bluetoothOpenError = null;
    core.bluetoothReadyOnStart = true;
    await h.call('sync_now', {});
    expect(core.names('bluetooth_start'), hasLength(2));
    expect((h.snapshot()['bluetooth'] as Map)['active'], isTrue);
    expect((h.snapshot()['bluetooth'] as Map)['error'], isNull);
    expect(core.argsOf('set_policy'), [{'network': true}], reason: 'Bluetooth availability never revokes IP');
    expect(core.closed, isFalse);
    expect(core.names('bluetooth_stop'), isEmpty, reason: 'native start retires the terminal session itself');
  });

  for (final part in ['discovery', 'advertising', 'l2cap']) {
    test('a retrying $part keeps the same session with or without peers', () async {
      var now = DateTime.utc(2026, 12, 4);
      final h = host(opener: bluez, poll: const Duration(hours: 1), bluetoothNow: () => now);
      await h.setUp();
      final core = opened.single..bluetoothReadyOnStart = true;
      await h.setBluetooth(true);
      final handle = core.bluetooth['handle'];
      final ready = part != 'advertising';
      for (final peers in [2, 0]) {
        core.bluetooth.addAll({'ready': ready, 'gatt': 'ok', part: 'retrying',
          'health_message': 'BlueZ $part unavailable', 'peers': peers});
        now = now.add(const Duration(seconds: 32));
        await h.call('sync_now', {});
        final status = h.snapshot()['bluetooth'] as Map;
        expect(status['handle'], handle);
        expect(status['peers'], peers);
        expect(status['active'], ready || peers > 0);
        expect(status[part], 'retrying');
        expect(status['gatt'], 'ok');
        expect(status['health_message'], 'BlueZ $part unavailable');
        expect(status['error'], isNull);
        expect(core.names('bluetooth_start'), hasLength(1));
        expect(core.names('bluetooth_stop'), isEmpty);
      }
    });
  }

  test('a native start error remains visible during backoff and does not abort sharing', () async {
    var now = DateTime.utc(2026, 12, 4);
    final h = host(opener: bluez, poll: const Duration(hours: 1), bluetoothNow: () => now);
    await h.setUp();
    final core = opened.single;
    core.failures['bluetooth_start'] = const CacheSearchException('sync', 'Reticulum is restarting');
    await h.setBluetooth(true);
    await h.call('sync_now', {});
    expect((h.snapshot()['bluetooth'] as Map)['supported'], isTrue);
    expect((h.snapshot()['bluetooth'] as Map)['error'], contains('could not start'));
    expect(core.names('bluetooth_start'), hasLength(1));
    expect(h.running, isTrue);
    core.failures.clear();
    core.bluetoothReadyOnStart = true;
    now = now.add(const Duration(seconds: 31));
    await h.call('sync_now', {});
    expect((h.snapshot()['bluetooth'] as Map)['active'], isTrue);
    expect((h.snapshot()['bluetooth'] as Map)['error'], isNull);
  });

  test('a failing status keeps the last handle and peers, and logs the reason once per interval', () async {
    var now = DateTime.utc(2026, 12, 8);
    final lines = <String>[];
    final h = host(opener: bluez, poll: const Duration(hours: 1), bluetoothNow: () => now, log: lines.add);
    await h.setUp();
    final core = opened.single;
    core.bluetoothReadyOnStart = true;
    await h.setBluetooth(true);
    expect((h.snapshot()['bluetooth'] as Map)['active'], isTrue);
    final handle = core.bluetooth['handle'];
    core.bluetooth['peers'] = 2;
    await h.call('sync_now', {});
    core.failures['bluetooth_status'] = const CacheSearchException('sync', 'lock poisoned');
    now = now.add(const Duration(seconds: 31));
    await h.call('sync_now', {});
    expect(core.names('bluetooth_start'), hasLength(1));
    expect(core.names('bluetooth_stop'), isEmpty);
    final status = h.snapshot()['bluetooth'] as Map;
    expect(status['handle'], handle);
    expect(status['peers'], 2);
    final err = status['error'] as String;
    expect(err, contains('Cache will retry'));
    expect(err, contains('bluetooth_status'));
    expect(err, contains('lock poisoned'));
    expect(lines.where((l) => l.contains('bluetooth_status failed') && l.contains('lock poisoned')), hasLength(1));
    now = now.add(const Duration(seconds: 5));
    await h.call('sync_now', {});
    expect(lines.where((l) => l.contains('bluetooth_status failed')), hasLength(1), reason: 'logged once per interval');
    core.failures.clear();
    core.bluetooth.addAll({'ready': false, 'terminal': true, 'health_message': 'org.bluez left the system bus'});
    now = now.add(const Duration(seconds: 31));
    await h.call('sync_now', {});
    expect(core.names('bluetooth_start'), hasLength(2));
    expect(core.names('bluetooth_stop'), isEmpty);
    expect((h.snapshot()['bluetooth'] as Map)['handle'], isNot(handle));
    expect((h.snapshot()['bluetooth'] as Map)['active'], isTrue);
    expect((h.snapshot()['bluetooth'] as Map)['error'], isNull);
  });

  test('a malformed status answer is logged once per interval with the exception text', () async {
    var now = DateTime.utc(2026, 12, 8);
    final lines = <String>[];
    final h = host(opener: bluez, poll: const Duration(hours: 1), bluetoothNow: () => now, log: lines.add);
    await h.setUp();
    final core = opened.single..bluetoothReadyOnStart = true;
    await h.setBluetooth(true);
    core.bluetooth['peers'] = 'x';
    now = now.add(const Duration(seconds: 31));
    await h.call('sync_now', {});
    expect((h.snapshot()['bluetooth'] as Map)['error'], contains('Cache will retry'));
    final first = lines.where((l) => l.contains('Bluetooth check failed')).toList();
    expect(first, hasLength(1));
    expect(first.single, contains('is not a subtype'));
    now = now.add(const Duration(seconds: 5));
    await h.call('sync_now', {});
    expect(lines.where((l) => l.contains('Bluetooth check failed')), hasLength(1), reason: 'once per interval');
    now = now.add(const Duration(seconds: 31));
    await h.call('sync_now', {});
    expect(lines.where((l) => l.contains('Bluetooth check failed')), hasLength(2));
  });

  test('portable or older native builds never claim a Linux radio', () async {
    final h = host(poll: const Duration(hours: 1), opener: (cfg) async {
      final c = await bluez(cfg) as FakeCore;
      c.bluetooth['backend'] = 'android';
      return c;
    });
    await h.setUp();
    expect((h.snapshot()['bluetooth'] as Map)['supported'], isFalse);
    await expectLater(h.invoke('sharing.bluetooth', {'on': true}), throwsA(isA<CacheSearchException>()));
    await expectLater(h.invoke('sharing.bluetooth', {'on': 'yes'}), throwsA(isA<CacheSearchException>()));
    expect(opened.single.names('bluetooth_start'), isEmpty);
    opened.single.bluetooth = {'handle': null, 'peers': 0};
    await h.call('sync_now', {});
    expect((h.snapshot()['bluetooth'] as Map)['supported'], isFalse);
  });

  test('a failed Bluetooth status query keeps the control visible without claiming readiness', () async {
    final h = host(opener: bluez, poll: const Duration(hours: 1));
    await h.setUp();
    final core = opened.single..bluetoothReadyOnStart = true;
    await h.setBluetooth(true);
    core.failures['bluetooth_status'] = const CacheSearchException('sync', 'query failed');
    await h.call('sync_now', {});
    expect((h.snapshot()['bluetooth'] as Map)['supported'], isTrue);
    expect((h.snapshot()['bluetooth'] as Map)['active'], isFalse);
    expect((h.snapshot()['bluetooth'] as Map)['error'], isNotNull);
    expect(core.names('bluetooth_start'), hasLength(1), reason: 'an unreadable status must not start another adapter');
    expect(h.running, isTrue);
    core.failures.clear();
    await h.call('sync_now', {});
    expect((h.snapshot()['bluetooth'] as Map)['active'], isTrue);
    expect((h.snapshot()['bluetooth'] as Map)['error'], isNull);
  });

  test('a late Bluetooth status cannot repopulate a stopped host', () async {
    final h = host(opener: bluez);
    await h.setUp();
    final core = opened.single;
    core.bluetoothReadyOnStart = true;
    await h.setBluetooth(true);
    final reads = core.names('bluetooth_status').length;
    final gate = core.bluetoothStatusGate = Completer<void>();
    await until(() => core.names('bluetooth_status').length > reads);
    await h.stop();
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect((h.snapshot()['bluetooth'] as Map)['active'], isFalse);
    expect((h.snapshot()['bluetooth'] as Map)['supported'], isFalse);
    expect(h.running, isFalse);
  });

  test('the share table maps the phone\'s share ids onto the server folders', () {
    final t = host().table;
    final d = data.path, s = support.path, o = docs.path;
    expect({for (final k in t.kinds) k.id: k.shares}, {
      'library': {'library': '$o/zims', 'libraries': '$o/libraries'},
      'regions': {'maps': '$s/layers', 'regions': '$s/regions'},
      'models': {'models': '$d/models'},
      'notebooks': {'notebooks': '$s/notebook-share'},
      'videos': {'videos': '$o/videos'},
    });
    expect(t.always.single.id, 'indexes');
    expect(t.always.single.dir.path, '$s/shared-indexes');
    expect({for (final l in t.links) l.id: l.dir.path}, {'settings': '$s/settings-sync', 'bookshelves': '$d/bookshelves'});
    expect({for (final l in t.links) l.id: l.modes}, {
      'settings': ['match', 'send'],
      'bookshelves': ['match'],
    });
    final ex = {for (final k in t.kinds) ...k.notShared};
    // the same lists the phone's Library kind gives its engine (app/lib/main.dart dataKinds): a server that synced what phones never
    // do would send those files, and their deletes, to every linked device
    expect(ex['libraries'], kLibraryNotShared);
    expect(ex['libraries'], containsAll(['*/index', '*/index-snapshots', 'my-books*/shard*', 'my-books*/copies.jsonl', 'my-books*/documents.tsv', 'my-books*/SHA256SUMS']));
    expect(ex['library'], ['*.illustration.png']);
    expect(ex['maps'], contains('tiles.sqlite*'));
    expect(ex['regions'], contains('places/index'));
    expect(ex['models'], contains('*.part'));
  });

  test('the engine\'s buffered log lines are drained into the log after the open and on every status refresh', () async {
    final lines = <String>[];
    final buffer = <String>['sync open: start +0 ms'];
    final h = host(
      log: lines.add,
      drainLog: () {
        final taken = List<String>.of(buffer);
        buffer.clear();
        return taken;
      },
    );
    await h.invoke('sharing.setup', {});
    // the lines the open said reach the log, once each
    expect(lines, contains('sync open: start +0 ms'));
    expect(buffer, isEmpty);
    // a line the engine says later is taken by the next poll
    buffer.add('sync: later line');
    await until(() => lines.contains('sync: later line'));
    expect(lines.where((l) => l == 'sync open: start +0 ms'), hasLength(1));
  });

  test('nothing starts until sharing is set up, and the state says so', () async {
    final h = host();
    await h.init();
    expect(opened, isEmpty);
    expect(File('${data.path}/sharing.json').existsSync(), isFalse);
    final s = h.snapshot();
    expect(s['enabled'], false);
    expect(s['running'], false);
    expect(s['status'], isEmpty);
    expect(await h.invoke('sharing.state', {}), s);
  });

  test('set up opens the engine on <data>/sync with the phone\'s config, adds the always and link shares, and saves sharing.json', () async {
    final h = host();
    await h.invoke('sharing.setup', {});
    final c = opened.single;
    final cfg = c.config;
    expect(cfg['dir'], '${data.path}/sync');
    expect(cfg['name'], 'Test box');
    expect(cfg['reticulum'], true, reason: 'Cache on Linux discovers devices on the same Wi-Fi');
    expect(cfg['device_kind'], 'computer');
    // the network settings are the engine's defaults, as on the phone: none of them is given
    for (final k in ['relay', 'relay_urls', 'dht', 'mdns', 'lookup', 'lookup_url', 'port', 'interval_secs', 'reserve_bytes']) {
      expect(cfg.containsKey(k), isFalse, reason: k);
    }
    expect((cfg['exclude'] as Map)['libraries'], kLibraryNotShared);
    expect((cfg['exclude'] as Map)['library'], ['*.illustration.png']);
    expect((cfg['exclude'] as Map)['indexes'], contains('.local'));
    expect(cfg['only'], {'indexes': <String>[]});
    expect(cfg['local_deletes'], {'indexes': ['*/*/snap']});
    expect((cfg['last'] as Map)['indexes'], ['*/*/snap/*/manifest.json']);
    expect((cfg['hidden'] as Map)['indexes'], contains('*/*/snap/*/.managed.json'));
    expect((cfg['hidden'] as Map)['libraries'], [
      '*/published-keywords/library/*/snap/*/.managed.json',
      '*/published-keywords/library/*/snap/*/.tantivy-meta.lock',
    ]);
    expect((cfg['last'] as Map)['libraries'], ['*/published-keywords/library/*/snap/*/manifest.json']);
    expect(cfg['with'], {'settings': ['match', 'send'], 'bookshelves': ['match']});
    expect(cfg['never_fetch'], <String, Object?>{});
    // the second copy of the device's key, outside the sync folder (the engine keeps it: cache_sync identity.rs)
    expect(cfg['identity_keep'], '${data.path}/identity-keep');
    expect(cfg.containsKey('make_identity'), isFalse, reason: 'a new identity may be made when every copy is gone');
    expect(cfg['off'], {'library': <String>[], 'libraries': <String>[], 'maps': <String>[], 'regions': <String>[], 'models': <String>[], 'notebooks': <String>[], 'videos': <String>[]});
    expect(c.argsOf('set_policy'), [
      {'network': true},
    ]);
    expect({for (final a in c.argsOf('share_add')) a['id']: a['path']}, {
      'indexes': '${support.path}/shared-indexes',
      'settings': '${support.path}/settings-sync',
      'bookshelves': '${data.path}/bookshelves',
    });
    for (final p in ['${support.path}/shared-indexes', '${support.path}/settings-sync', '${data.path}/bookshelves']) {
      expect(Directory(p).existsSync(), isTrue, reason: p);
    }
    final f = flag();
    expect(f['enabled'], true);
    expect(f['ask_since'], isA<int>());
    expect(f.containsKey('off'), isFalse);
    expect(h.snapshot()['running'], true);
  });

  test('the server\'s own Bookshelves log is never fetched from another device, before the folder is shared, and again at every open', () async {
    final h = host();
    await h.setUp();
    final c = opened.single;
    // the engine's id is the device id the Bookshelves log is named by (log/<id>.jsonl, written by the Rust server alone)
    expect(c.argsOf('set_never_fetch'), [
      {'id': 'bookshelves', 'never_fetch': ['log/me.jsonl']},
    ]);
    final order = [for (final call in c.calls) call.$1 == 'share_add' ? 'add:${call.$2['id']}' : call.$1];
    expect(order.indexOf('set_never_fetch'), lessThan(order.indexOf('add:bookshelves')));
    // the other devices' logs, and every other share, are left alone
    await h.stop();
    final again = host();
    await again.init();
    expect(opened.last.argsOf('set_never_fetch'), [
      {'id': 'bookshelves', 'never_fetch': ['log/me.jsonl']},
    ]);
  });

  test('a kind on adds its folders as shares named as on the phone; off removes the shares and keeps the files', () async {
    final h = host();
    await h.setUp();
    final c = opened.single;
    await h.invoke('sharing.set_kind', {'kind': 'regions', 'on': true, 'fresh_ok': true});
    expect({for (final a in c.argsOf('share_add')) a['id']: a['name']}, containsPair('maps', 'Regions (maps)'));
    expect({for (final a in c.argsOf('share_add')) a['id']: a['path']}, containsPair('regions', '${support.path}/regions'));
    await h.invoke('sharing.set_kind', {'kind': 'models', 'on': true, 'fresh_ok': true});
    expect({for (final a in c.argsOf('share_add')) a['id']: a['name']}, containsPair('models', 'Models'));
    File('${data.path}/models/a.gguf')
      ..createSync(recursive: true)
      ..writeAsStringSync('x');
    await h.invoke('sharing.set_kind', {'kind': 'models', 'on': false});
    expect(c.argsOf('share_remove'), [
      {'id': 'models', 'keep_history': true},
    ]);
    expect(File('${data.path}/models/a.gguf').existsSync(), isTrue);
    await expectLater(h.invoke('sharing.set_kind', {'kind': 'nonsense', 'on': true, 'fresh_ok': true}),
        throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'bad_args')));
  });

  test('items switched off go to the engine as the share\'s off list, are kept in sharing.json, and are given again at every open', () async {
    final h = host();
    await h.setUp();
    await h.setKind('library', true);
    await h.invoke('sharing.set_item', {'kind': 'library', 'key': 'library/big.zim', 'on': false});
    expect(opened.single.argsOf('set_off').last, {'id': 'library', 'off': ['big.zim']});
    expect(flag()['off'], {'library': ['library/big.zim']});
    // a second item, then the first one back on
    await h.setItem('library', 'libraries/mine', false);
    expect(opened.single.argsOf('set_off').last, {'id': 'libraries', 'off': ['mine']});
    await h.setItem('library', 'library/big.zim', true);
    expect(opened.single.argsOf('set_off').last, {'id': 'library', 'off': <String>[]});
    expect(flag()['off'], {'library': ['libraries/mine']});
    // one item on in a kind that is off shares the kind with that item alone
    await h.setKind('library', false);
    await h.setItem('library', 'library/a.zim', true, all: ['library/a.zim', 'library/b.zim', 'libraries/mine']);
    expect(opened.single.argsOf('set_off').last, {'id': 'library', 'off': ['b.zim']});
    expect(flag()['off'], {'library': ['libraries/mine', 'library/b.zim']});
    expect(h.kindOn(h.table.kinds.first), isTrue);
    await h.setKind('library', false);
    await expectLater(h.setItem('library', 'library/a.zim', true), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'bad_args')));
  });

  test('a kind switched off and on again keeps the items that were off', () async {
    final h = host();
    await h.setUp();
    await h.setKind('models', true);
    await h.setItem('models', 'models/x.gguf', false);
    await h.setKind('models', false);
    await h.setKind('models', true);
    expect(opened.single.argsOf('set_off').last, {'id': 'models', 'off': ['x.gguf']});
    expect(flag()['off'], {'models': ['models/x.gguf']});
  });

  test('a restart starts sharing again by itself and gives the config again; shares kept by the engine are not added twice', () async {
    final h1 = host();
    await h1.setUp();
    await h1.setKind('models', true);
    await h1.setItem('models', 'models/x.gguf', false);
    await h1.stop();
    expect(opened.single.closed, isTrue);
    // the next helper: nothing asked, sharing.json says enabled
    final h2 = host();
    await h2.init();
    expect(opened, hasLength(2));
    final c = opened.last;
    expect(h2.snapshot()['running'], true);
    expect(c.config['dir'], '${data.path}/sync');
    expect((c.config['off'] as Map)['models'], ['x.gguf']);
    expect((c.config['with'] as Map).keys, containsAll(['settings', 'bookshelves']));
    expect((c.config['only'] as Map)['indexes'], <String>[]);
    expect(c.names('share_add'), isEmpty, reason: 'the engine kept its shares: ${disk.shares.map((s) => s['id'])}');
    expect(disk.shares.map((s) => s['id']), containsAll(['indexes', 'settings', 'bookshelves', 'models']));
    expect(h2.snapshot()['off'], {'models': ['models/x.gguf']});
  });

  test('sharing.json that was never set up or says disabled starts nothing; one without ask_since gets it', () async {
    File('${data.path}/sharing.json').writeAsStringSync(jsonEncode({'enabled': false}));
    final h = host();
    await h.init();
    expect(opened, isEmpty);
    expect(flag()['ask_since'], isA<int>());
    expect(flag()['enabled'], false);
  });

  test('the status is polled into a cache: the state costs no engine call, however many tabs ask', () async {
    final h = host();
    await h.setUp();
    final c = opened.single;
    await until(() => c.names('status').length >= 4);
    expect(((h.snapshot()['status'] as Map)['name']), 'Fake');
    final before = c.names('status').length;
    // a burst of tabs asking at one moment
    for (var i = 0; i < 50; i++) {
      await h.invoke('sharing.state', {});
    }
    expect(c.names('status').length - before, lessThan(4), reason: 'the burst made no engine calls of its own');
    // and `status` through sharing.call is the cache too
    final n = c.names('status').length;
    final s = await h.invoke('sharing.call', {'method': 'status', 'args': {}}) as Map;
    expect(s['name'], 'Fake');
    expect(c.names('status').length - n, lessThan(4));
  });

  test('the production poll is every 2 s', () {
    expect(SharingHost(dataDir: data, supportDir: support, docsDir: docs).pollEvery, const Duration(seconds: 2));
  });

  test('entry points are cached once for every tab and expose public settings without credentials', () async {
    final h = host(poll: const Duration(days: 1), opener: (cfg) async {
      final c = FakeCore(disk, cfg)
        ..entries = [
          {
            'id': 'entry-1', 'host': 'rt.example.net', 'port': 4242, 'private': true, 'network_name': 'family',
            'has_passphrase': true, 'passphrase': 'never-return-this', 'on': true, 'cap_bytes': 50 << 20,
            'status': 'connected', 'checked': 1234, 'dev': 'internal-device', 't': 42,
          },
        ];
      opened.add(c);
      return c;
    });
    await h.setUp();
    final c = opened.single;
    final entries = h.snapshot()['entries'] as List;
    expect(entries.single, {
      'id': 'entry-1', 'host': 'rt.example.net', 'port': 4242, 'private': true, 'network_name': 'family',
      'has_passphrase': true, 'on': true, 'cap_bytes': 50 << 20, 'status': 'connected', 'checked': 1234,
    });
    expect(jsonEncode(h.snapshot()), isNot(contains('never-return-this')));
    final before = c.calls.length;
    for (var i = 0; i < 50; i++) {
      expect((await h.invoke('sharing.state', {}) as Map)['entries'], entries);
      expect(await h.invoke('sharing.call', {'method': 'entry_points'}), {'entries': entries});
    }
    expect(c.calls.length, before, reason: 'tabs read the host cache, not the native engine');
    (entries.single as Map)['host'] = 'changed-in-a-tab';
    expect((h.snapshot()['entries'] as List).single['host'], 'rt.example.net', reason: 'a response cannot mutate the host cache');

    c.failures['entry_points'] = const CacheSearchException('sync', 'engine unavailable');
    await h.invoke('sharing.call', {'method': 'sync_now'});
    expect((h.snapshot()['entries'] as List).single['host'], 'rt.example.net');
    expect(h.snapshot()['entries_error'], isNotNull, reason: 'a failed refresh keeps the last settings with an explicit warning');
    await expectLater(h.invoke('sharing.call', {'method': 'entry_points'}), throwsA(isA<CacheSearchException>()));
    c.failures.clear();
    await h.invoke('sharing.call', {'method': 'sync_now'});
    expect(h.snapshot()['entries_error'], isNull);
    await h.stop();
    expect(h.snapshot()['entries'], isEmpty, reason: 'the next engine must not inherit a stopped session\'s settings');
  });

  test('entry-point edits reach the engine, refresh the public list and preserve validation failures', () async {
    final h = host(poll: const Duration(days: 1));
    await h.setUp();
    final c = opened.single;
    const entry = {'id': 'entry-1', 'host': 'rt.example.net', 'port': 4242, 'has_passphrase': true};
    c.entries = [{...entry}];
    final set = {'id': 'entry-1', 'host': 'rt.example.net', 'port': 4242, 'private': true, 'network_name': 'family', 'passphrase': 'submitted-only'};
    await h.invoke('sharing.call', {'method': 'entry_point_set', 'args': set});
    expect(c.argsOf('entry_point_set').single, set);
    expect(h.snapshot()['entries'], [entry]);
    expect(jsonEncode(h.snapshot()), isNot(contains('submitted-only')));

    await h.invoke('sharing.call', {'method': 'entry_point_on', 'args': {'id': 'entry-1', 'on': false}});
    expect(c.argsOf('entry_point_on').single, {'id': 'entry-1', 'on': false});
    c.entries = [];
    await h.invoke('sharing.call', {'method': 'entry_point_remove', 'args': {'id': 'entry-1'}});
    expect(c.argsOf('entry_point_remove').single, {'id': 'entry-1'});
    expect(h.snapshot()['entries'], isEmpty);

    c.failures['entry_point_set'] = const CacheSearchException('bad_args', 'That entry point is already in your list.');
    await expectLater(
      h.invoke('sharing.call', {'method': 'entry_point_set', 'args': set}),
      throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'bad_args').having((e) => e.message, 'message', 'That entry point is already in your list.')),
    );
  });

  test('a browser cannot reach the keys, nor anything the host owns; the allowed methods pass through', () async {
    final h = host();
    await h.setUp();
    final c = opened.single;
    for (final m in ['set_secrets', 'take_secrets', 'link', 'share_add', 'share_join', 'share_remove', 'set_off', 'set_only', 'set_never_fetch', 'set_share_with', 'set_policy', 'network_changed', 'set_keep_copies', 'group_notebook_exclude_import', 'nope']) {
      await expectLater(
        h.invoke('sharing.call', {'method': m, 'args': {'peer': 'p', 'secrets': {'k': 'v'}, 'path': '/etc'}}),
        throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'forbidden')),
        reason: m,
      );
    }
    final names = c.calls.map((x) => x.$1).toSet();
    expect(names.intersection({'set_secrets', 'take_secrets', 'link', 'share_join', 'set_share_with', 'network_changed', 'nope'}), isEmpty);
    // only the host's own start-up share_add calls happened, none with the browser's path
    expect(c.argsOf('share_add').every((a) => a['path'] != '/etc'), isTrue);
    expect(await h.invoke('sharing.call', {
      'method': 'link_code', 'args': {}, 'fresh_ok': true, 'browser_session': 'browser',
    }), containsPair('code', 'CACHE1-abc'));
    for (final m in ['unlink', 'set_name', 'set_peer_name', 'sync_now', 'share_items']) {
      await h.invoke('sharing.call', {'method': m, 'args': {'x': 1}, if (SharingHost.freshMethods.contains(m)) 'fresh_ok': true});
      expect(c.argsOf(m).last, {'x': 1}, reason: m);
    }
    // the error codes reach the browser as the line protocol's error
    final out = await handleLine(jsonEncode({'id': 1, 'op': 'sharing.call', 'args': {'method': 'take_secrets', 'args': {}}}), CoreDispatcher(() => FakeNative()), handlers: [SharingOps(h)]);
    expect((jsonDecode(out) as Map)['error'], containsPair('code', 'forbidden'));
  });

  test('a browser may switch Include API keys; the answer lists the devices with it on; an unlink tells the settings sync', () async {
    final h = host();
    final on = <String>{};
    final unlinked = <String>[];
    h.keyNames = () => [
      {'name': 'live.key.owm', 'on': <String>[]},
    ];
    h.includeKeys = () => on.toList()..sort();
    h.setIncludeKeys = (peer, v) async => v ? on.add(peer) : on.remove(peer);
    h.onUnlinked = (peer) async => unlinked.add(peer);
    await h.setUp();
    final c = opened.single;
    expect(SharingHost.browserMethods, contains('set_include_keys'));
    final r = await h.invoke('sharing.call', {'method': 'set_include_keys', 'args': {'peer': 'peer-1', 'on': true}, 'fresh_ok': true});
    expect(r, containsPair('include', ['peer-1']));
    expect(await h.invoke('sharing.call', {'method': 'key_names', 'args': {}}), containsPair('include', ['peer-1']));
    expect(c.names('set_include_keys'), isEmpty, reason: 'answered by the host, never the engine');
    await expectLater(h.invoke('sharing.call', {'method': 'set_include_keys', 'args': {'peer': 'peer-1', 'on': 'yes'}}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'bad_args')));
    await h.invoke('sharing.call', {'method': 'unlink', 'args': {'peer': 'peer-1'}, 'fresh_ok': true});
    expect(c.argsOf('unlink').last, {'peer': 'peer-1'});
    expect(unlinked, ['peer-1']);
  });

  test('a browser may ask the key names and tick one: names and ticks only, answered by the host and never by the engine', () async {
    final h = host();
    final asked = <String>[];
    h.keyNames = () => [
      {'name': 'live.key.owm', 'on': ['peer-1']},
    ];
    h.setKeyOn = (peer, name, on) async {
      asked.add('$peer|$name|$on');
      return [
        {'name': name, 'on': on ? [peer] : <String>[]},
      ];
    };
    await h.setUp();
    final c = opened.single;
    expect(SharingHost.browserMethods, containsAll(['key_names', 'set_key_on']));
    expect(SharingHost.secretMethods, containsAll(['set_secrets', 'take_secrets']));
    // Nearby linking (the "Show my link code" page): a browser may open and close pairing, list what is nearby, link and answer.
    expect(SharingHost.browserMethods, containsAll(['pairing_open', 'pairing_close', 'nearby_list', 'nearby_link', 'nearby_state', 'nearby_answer']));
    expect(SharingHost.browserMethods.intersection(SharingHost.secretMethods), isEmpty);
    final names = await h.invoke('sharing.call', {'method': 'key_names', 'args': {}});
    expect(names, {
      'keys': [
        {'name': 'live.key.owm', 'on': ['peer-1']},
      ],
    });
    final set = await h.invoke('sharing.call', {'method': 'set_key_on', 'args': {'peer': 'peer-1', 'name': 'live.key.owm', 'on': true}, 'fresh_ok': true});
    expect(asked, ['peer-1|live.key.owm|true']);
    expect(set, {
      'keys': [
        {'name': 'live.key.owm', 'on': ['peer-1']},
      ],
    });
    expect(c.names('key_names'), isEmpty);
    expect(c.names('set_key_on'), isEmpty);
    // the same over the line protocol a browser uses
    final out = await handleLine(
      jsonEncode({'id': 1, 'op': 'sharing.call', 'args': {'method': 'set_key_on', 'args': {'peer': 'peer-1', 'name': 'live.key.owm', 'on': false}}}),
      CoreDispatcher(() => FakeNative()),
      handlers: [SharingOps(h)],
    );
    expect((jsonDecode(out) as Map)['error'], isNull);
    expect(asked.last, 'peer-1|live.key.owm|false');
    // a request that is not shaped right never reaches the keys
    for (final bad in [
      <String, dynamic>{'name': 'live.key.owm', 'on': true},
      {'peer': 'peer-1', 'on': true},
      {'peer': 'peer-1', 'name': 'live.key.owm'},
      {'peer': 'peer-1', 'name': 'live.key.owm', 'on': 'yes'},
    ]) {
      await expectLater(h.invoke('sharing.call', {'method': 'set_key_on', 'args': bad, 'fresh_ok': true}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'bad_args')), reason: '$bad');
    }
    expect(asked, hasLength(2));
    // the keys themselves stay refused
    for (final m in ['set_secrets', 'take_secrets']) {
      await expectLater(h.invoke('sharing.call', {'method': m, 'args': {}}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'forbidden')), reason: m);
    }
  });

  test('a Bookshelves identity by itself does not mean Sharing was configured', () async {
    final h = host(engineConfig: {'group_exchange': true});
    File('${data.path}/sync/identity.key').createSync(recursive: true);
    await h.init();
    expect(h.snapshot()['sharing_configured'], isFalse);
    expect(opened, isEmpty);
    File('${data.path}/sync/sync.json').writeAsStringSync('{}');
    expect(h.snapshot()['sharing_configured'], isTrue);
  });

  test('the notebook editor can resolve one portable group ID when Sharing is set up', () async {
    final h = host();
    final resolved = <String>[];
    h.notebookShareIdentity = (id) async {
      resolved.add(id);
      return id == 'local-notebook' ? 'portable-notebook' : null;
    };
    await h.setUp();
    expect(await h.invoke('sharing.notebook_identity', {'notebook': 'local-notebook'}), {'sync_id': 'portable-notebook'});
    expect(await h.invoke('sharing.notebook_identity', {'notebook': 'unknown'}), {'sync_id': null});
    expect(resolved, ['local-notebook', 'unknown']);

    final stopped = host()..notebookShareIdentity = (_) async => fail('Sharing is not set up');
    await expectLater(stopped.invoke('sharing.notebook_identity', {'notebook': 'local-notebook'}),
        throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'sync')));
  });

  test('a stopped sharing host reports whether it has stored groups', () async {
    final h = host(engineConfig: {'group_exchange': true});
    expect(await h.invoke('sharing.group_presence', {}), {'has_groups': false});
    final saved = File('${h.syncDir.path}/groups.json')..createSync(recursive: true);
    saved.writeAsStringSync('{"groups":[{}],"off":true}');
    expect(await h.invoke('sharing.group_presence', {}), {'has_groups': true});
    saved.writeAsStringSync('{"groups":[]}');
    expect(await h.invoke('sharing.group_presence', {}), {'has_groups': false});
    saved.writeAsStringSync('{unreadable');
    expect(await h.invoke('sharing.group_presence', {}), {'has_groups': null});
  });

  test('Groups off suppresses group notebook signals and catalogue reads', () async {
    final h = host(opener: (cfg) async {
      final core = FakeCore(disk, cfg)..groupsOff = true;
      opened.add(core);
      return core;
    });
    final signals = <String>[];
    h.onShareChanged = signals.addAll;
    await h.setUp();
    final core = opened.single..groupNotebookRevision = '1:1';
    await until(() => h.status['group_notebooks_rev'] == '1:1');
    expect(h.snapshot()['group_exchange'], isTrue);
    expect(signals, isNot(contains('group-notebooks')));
    expect(core.names('group_snapshot'), isEmpty);
    expect(core.names('group_changes_since'), isEmpty);
    core.groupsOff = false;
    await until(() => signals.contains('group-notebooks'));
  });

  test('the helper applies committed group changes without a browser or linked peer', () async {
    final h = host(engineConfig: {'group_exchange': true}, poll: const Duration(milliseconds: 20));
    final applied = <GroupSyncUpdate>[];
    h.onGroupSyncApplied = (update) async {
      // Notebook apply uses this host operation. The group observer cannot
      // hold the sharing call lock while the metadata pass runs.
      await h.refreshGate();
      applied.add(update);
    };
    await h.setUp();
    final core = opened.single;
    expect(h.snapshot()['group_exchange'], isTrue);
    var cursor = 1;
    var unavailable = false;
    core.catalogueReply = (method, args) {
      if (unavailable) return {'enabled': true, 'state': 'unavailable', 'epoch': null, 'cursor': null};
      final status = {'enabled': true, 'state': 'ok', 'epoch': 'opaque-epoch', 'cursor': cursor};
      if (method == 'group_snapshot') return {...status, 'groups': [], 'inventory': []};
      return {
        ...status, 'reset': false,
        'changes': [
          if (args['cursor'] != cursor)
            {'epoch': 'opaque-epoch', 'cursor': cursor, 'kind': 'models', 'id': 'model',
             'type': 'install', 'group': null, 'files': [], 'previous_files': []},
        ],
      };
    };
    await until(() => applied.length == 1);
    expect(applied.single.full, isTrue);
    expect(h.peers, isEmpty);
    unavailable = true;
    cursor++;
    final before = core.names('group_changes_since').length;
    await until(() => core.names('group_changes_since').length > before);
    expect(applied, hasLength(1));
    unavailable = false;
    await until(() => applied.length == 2);
    expect(applied.last.kinds, {GroupSyncKind.models});
    expect(applied.last.changes.single.type, GroupChangeType.install);
    core.groupsOff = true;
    await until(() => h.status['groups_off'] == true);
    final off = core.names('group_changes_since').length;
    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(core.names('group_changes_since'), hasLength(off));
  });

  test('a browser may make and run groups, send them nothing it should not, and still cannot reach the keys or the engine\'s test hooks', () async {
    final h = host();
    await h.setUp();
    final c = opened.single;
    expect(SharingHost.browserMethods, containsAll(SharingHost.groupMethods));
    final calls = {
      'group_create': {'name': 'Family'},
      'groups': <String, Object?>{},
      'group_members': {'group': 'g1'},
      'group_invite_code': {'group': 'g1'},
      'group_join_code': {'code': 'abc'},
      'group_answer': {'invite': 'i1', 'accept': true},
      'group_join_answer': {'request': 'r1', 'approve': false},
      'group_remove': {'group': 'g1', 'device': 'd1'},
      'group_rename': {'group': 'g1', 'name': 'Kin'},
      'group_leave': {'group': 'g1'},
      'group_set_location': {'group': 'g1', 'mode': 'exact'},
      'group_pause_all': {'until': 1},
      'group_positions': {'group': 'g1'},
      'group_activity': {'group': 'g1'},
      'group_place_settings': {'group': 'g1', 'arrival_notices': true},
      'groups_set_enabled': {'on': false},
      'groups_enable_for_join': <String, Object?>{},
    };
    for (final e in calls.entries) {
      final r = await h.invoke('sharing.call', {'method': e.key, 'args': e.value, if (SharingHost.freshMethods.contains(e.key)) 'fresh_ok': true});
      expect(r, containsPair('ok', true), reason: e.key);
      expect(c.argsOf(e.key).last, e.value, reason: '${e.key} reaches the engine with the browser\'s own arguments');
    }
    // what a browser still may not do: the keys, a member's admin flag, the test hooks, and a position for the server
    for (final m in ['set_secrets', 'take_secrets', 'group_make_admin', 'group_report_position', 'test_group_beat', 'test_group_remove_now', 'test_group_add_plain']) {
      await expectLater(h.invoke('sharing.call', {'method': m, 'args': {}}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'forbidden')), reason: m);
      expect(c.names(m), isEmpty, reason: '$m never reaches the engine');
    }
  });

  test('browser file recovery scopes restore and both purges to linked holds with Groups off', () async {
    final h = host(engineConfig: {'group_exchange': true}, poll: const Duration(hours: 1));
    await h.setUp();
    final core = opened.single;
    final recovery = FileRecoveryFake(DateTime.now)
      ..hold('group:expired', 'Group file', 'Deleted by Jo · Family', expired: true, bytes: 8000)
      ..hold('linked:expired', 'Old linked file', 'Deleted by Tablet', expired: true)
      ..hold('linked:restored', 'Linked file', 'Deleted by Tablet')
      ..hold('linked:unannounced', 'Moving linked file', 'Deleted by Tablet', expired: true, announced: false);
    core
      ..groupsOff = true
      ..fileRecovery = recovery;
    await h.call('sync_now', {});
    Future<Map<String, dynamic>> call(String method, [Map<String, dynamic> args = const {}]) => h.call(method, args);
    final list = await call('group_recovery_list', {'includeExpired': true});
    expect((list['items'] as List).map((row) => row['key']), ['linked:expired', 'linked:restored', 'linked:unannounced']);
    expect(list['held_bytes'], 3072);
    expect((await call('group_recovery_restore', {'id': 'group:expired'}))['ok'], isFalse);
    expect((await call('group_recovery_restore', {'id': 'linked:restored'}))['ok'], isTrue);
    expect(await h.purgeExpiredFileHolds(), isFalse);
    expect(recovery.rows.map((row) => row['key']), ['group:expired', 'linked:unannounced']);
    expect((await call('group_recovery_purge_all'))['count'], 1);
    expect(recovery.rows.single['key'], 'group:expired');
    expect(core.argsOf('group_recovery_restore'), [{'id': 'linked:restored'}]);
    expect(core.argsOf('group_recovery_purge'), [{'id': 'linked:expired'}, {'id': 'linked:unannounced'}]);
  });

  test('host Clean up prefers explicit file failures and supports the legacy pending reply', () async {
    final h = host(engineConfig: {'group_exchange': true}, poll: const Duration(hours: 1));
    await h.setUp();
    final recovery = FileRecoveryFake(DateTime.now)..filesPending = true;
    opened.single.fileRecovery = recovery;
    expect(await h.purgeExpiredFileHolds(), isTrue);
    recovery.filesFailed = false;
    expect(await h.purgeExpiredFileHolds(), isFalse);
    recovery
      ..filesPending = false
      ..filesFailed = true;
    expect(await h.purgeExpiredFileHolds(), isTrue);
  });

  test('browser file restore requires fresh proof only for group re-sharing', () async {
    final h = host(engineConfig: {'group_exchange': true}, poll: const Duration(hours: 1));
    await h.setUp();
    final core = opened.single;
    final recovery = FileRecoveryFake(DateTime.now)
      ..hold('linked:local', 'Linked file', 'Deleted by Tablet')
      ..hold('group:local', 'Local group copy', 'Deleted by Jo · Family', reshares: false)
      ..hold('group:shared', 'Shared copy', 'Deleted by Jo · Family', reshares: true)
      ..hold('group:legacy', 'Legacy shared copy', 'Deleted by Jo · Family')
      ..hold('group:stale', 'Stale local copy', 'Deleted by Jo · Family', reshares: false)
      ..hold('group:purge', 'Delete permanently', 'Deleted by Jo · Family', reshares: true)
      ..reshareRequired.add('group:stale');
    core.fileRecovery = recovery;

    Future<Object?> restore(String id, {bool fresh = false}) => h.invoke('sharing.call', {
      'method': 'group_recovery_restore',
      'args': {'id': id, 'reshare': true},
      if (fresh) 'fresh_ok': true,
    });
    const requiredProof = {'ok': false, 'error': 'proof_required', 'reshares': true};
    expect(await restore('linked:local'), containsPair('ok', true));
    expect(await restore('group:local'), containsPair('ok', true));
    expect(await restore('group:shared'), requiredProof);
    expect(await restore('legacy'), requiredProof, reason: 'a legacy bare id inherits its canonical group key');
    expect(core.argsOf('group_recovery_restore'), [{'id': 'linked:local'}, {'id': 'group:local'}]);
    expect(await restore('group:stale'), requiredProof);
    expect(await restore('group:stale', fresh: true), containsPair('ok', true));
    expect(await restore('group:shared', fresh: true), containsPair('ok', true));
    expect(await restore('legacy', fresh: true), containsPair('ok', true));
    expect(core.argsOf('group_recovery_restore').skip(2), [
      {'id': 'group:stale'},
      {'id': 'group:stale', 'reshare': true},
      {'id': 'group:shared', 'reshare': true},
      {'id': 'group:legacy', 'reshare': true},
    ]);
    expect(await h.call('group_recovery_purge', {'id': 'group:purge'}), containsPair('count', 1));
    expect(recovery.rows, isEmpty);
  });

  test('group inventory is registered by the host and browser calls can read, delete and recover files', () async {
    final standard = host(poll: const Duration(hours: 1));
    await standard.setUp();
    expect(opened.single.argsOf('register_circle_root'), hasLength(6));
    expect(opened.single.config.containsKey('group_only'), isFalse);
    await standard.stop();

    final h = host(engineConfig: {'group_only': true}, poll: const Duration(hours: 1));
    await h.setUp();
    final core = opened.last;
    expect(core.config['group_only'], isTrue);
    final roots = {for (final args in core.argsOf('register_circle_root')) args['folder']: args['path']};
    expect(roots, {
      'library': '${docs.path}/zims',
      'libraries': '${docs.path}/libraries',
      'maps': '${support.path}/layers',
      'regions': '${support.path}/regions',
      'models': '${data.path}/models',
      'videos': '${docs.path}/videos',
    });
    expect(core.config['group_inventory_roots'], {...roots, 'indexes': '${support.path}/shared-indexes'});
    expect(core.config['group_notebook_db'], '${support.path}/notebook/notebook.sqlite');
    expect(disk.shares.map((share) => share['id']).toSet().intersection(roots.keys.toSet()), isEmpty);
    final zim = File('${docs.path}/zims/test.zim')..writeAsStringSync('test');

    final calls = <String, Map<String, Object?>>{
      'group_snapshot': {},
      'group_changes_since': {'epoch': 'published-epoch', 'cursor': 42},
      'group_item_for_path': {'path': zim.path},
      'group_item_status': {},
      'group_sync_status': {'group': 'group-1'},
      'group_delete_item': {'id': 'item-1'},
      'group_recovery_list': {'includeExpired': true, 'key': 'group:hold'},
      'group_recovery_purge': {'id': 'linked:hold'},
      'group_recovery_purge_expired': {},
      'group_recovery_purge_all': {},
      'group_early_expiry_status': {},
      'group_early_expiry_mark_seen': {},
    };
    for (final entry in calls.entries) {
      final result = await h.invoke('sharing.call', {'method': entry.key, 'args': entry.value});
      expect(result, {'ok': true}, reason: entry.key);
      expect(core.argsOf(entry.key), [entry.value], reason: entry.key);
    }
    await h.invoke('sharing.call', {'method': 'group_recovery_purge_expired', 'args': {'now': 9999999999999}});
    expect(core.argsOf('group_recovery_purge_expired'), [{}, {}], reason: 'the engine checks expiry with the host clock');

    final outside = File('${tmp.path}/outside')..writeAsStringSync('outside');
    final sibling = File('${docs.path}/zimsX/test.zim')
      ..createSync(recursive: true)
      ..writeAsStringSync('outside');
    final escape = Link('${docs.path}/zims/escape.zim')..createSync(outside.path);
    for (final path in [outside.path, sibling.path, '${docs.path}/zims/../zimsX/test.zim', escape.path]) {
      await expectLater(
        h.invoke('sharing.call', {'method': 'group_item_for_path', 'args': {'path': path}}),
        throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'bad_args')),
        reason: path,
      );
    }
    expect(core.argsOf('group_item_for_path'), hasLength(1));
    core.failures['group_item_for_path'] =
        const CacheSearchException('contains_group_items', 'contains_group_items', itemIds: ['zim-1', 'zim-2']);
    final error = await handleLine(
      jsonEncode({'id': 1, 'op': 'sharing.call', 'args': {'method': 'group_item_for_path', 'args': {'path': zim.parent.path}}}),
      CoreDispatcher(() => FakeNative()), handlers: [SharingOps(h)],
    );
    expect(jsonDecode(error), {
      'id': 1, 'ok': false,
      'error': {'code': 'contains_group_items', 'message': 'contains_group_items', 'items': ['zim-1', 'zim-2']},
    });
    for (final method in ['register_circle_root', 'group_notebook_select', 'group_select', 'share_add']) {
      final before = core.names(method).length;
      await expectLater(
        h.invoke('sharing.call', {'method': method, 'args': {}, 'fresh_ok': true}),
        throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'forbidden')),
        reason: method,
      );
      expect(core.names(method), hasLength(before), reason: method);
    }
  });

  test('a browser removes a device from a group or unlinks one only with the password given again just now', () async {
    final h = host();
    await h.setUp();
    final c = opened.single;
    expect(SharingHost.freshMethods, {'group_remove', 'unlink'});
    for (final m in SharingHost.freshMethods) {
      // Signed in is not enough: without the server's `fresh_ok` (set only after POST /auth/confirm) the call never reaches the engine.
      await expectLater(h.invoke('sharing.call', {'method': m, 'args': {'peer': 'p1'}}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'fresh_auth_required')), reason: m);
      // A `fresh_ok` inside the method's own arguments is the browser's, not the server's: refused too.
      await expectLater(h.invoke('sharing.call', {'method': m, 'args': {'peer': 'p1', 'fresh_ok': true}}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'fresh_auth_required')), reason: m);
      expect(c.names(m), isEmpty, reason: ' never reaches the engine');
      await h.invoke('sharing.call', {'method': m, 'args': {'peer': 'p1'}, 'fresh_ok': true});
      expect(c.argsOf(m).last, {'peer': 'p1'}, reason: m);
    }
    // The host's own code needs no password.
    await h.call('unlink', {'peer': 'p2'}, trusted: true);
    expect(c.argsOf('unlink').last, {'peer': 'p2'});
  });

  Map<String, dynamic> row(String id, String state, [String precision = 'exact']) => {
        'group': id,
        'location': {'state': state, 'precision': precision, 'paused_until': null},
      };

  test('a browser may read, set and clear the server\'s fixed location, which is checked and kept with the host\'s settings', () async {
    final h = host(poll: const Duration(hours: 1));
    await h.setUp();
    Future<Object?> call(String m, [Map<String, Object?> a = const {}]) => h.invoke('sharing.call', {'method': m, 'args': a});
    expect(await call('device_location'), {'location': null});
    expect(await call('device_location_set', {'lat': 43.615, 'lon': -116.2023, 'label': '  Home  '}), {
      'ok': true,
      'location': {'lat': 43.615, 'lon': -116.2023, 'label': 'Home'},
    });
    expect(await call('device_location'), {'location': {'lat': 43.615, 'lon': -116.2023, 'label': 'Home'}});
    expect(flag()['location'], {'lat': 43.615, 'lon': -116.2023, 'label': 'Home'});
    expect(flag()['enabled'], isTrue, reason: 'the other settings stay');
    // no label is fine; a blank one is none
    expect(await call('device_location_set', {'lat': 0, 'lon': 180, 'label': ' '}), containsPair('location', {'lat': 0.0, 'lon': 180.0}));
    // checked
    for (final bad in <Map<String, Object?>>[
      {'lat': 90.1, 'lon': 0},
      {'lat': -90.1, 'lon': 0},
      {'lat': 0, 'lon': 180.5},
      {'lat': 0, 'lon': -181},
      {'lat': '43', 'lon': 1},
      {'lat': 1},
      {'lat': double.nan, 'lon': 1},
      {'lat': 1, 'lon': 1, 'label': 5},
      {'lat': 1, 'lon': 1, 'label': 'x' * 81},
      <String, Object?>{},
    ]) {
      await expectLater(call('device_location_set', bad), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'bad_args')), reason: '$bad');
    }
    expect((await call('device_location') as Map)['location'], containsPair('lat', 0.0), reason: 'a refused call changes nothing');
    // kept across a restart of the host
    await h.stop();
    final again = host(poll: const Duration(hours: 1));
    await again.init();
    expect(await again.invoke('sharing.call', {'method': 'device_location', 'args': {}}), {'location': containsPair('lon', 180.0)});
    // cleared
    expect(await again.invoke('sharing.call', {'method': 'device_location_clear', 'args': {}}), {'ok': true, 'location': null});
    expect(await again.invoke('sharing.call', {'method': 'device_location', 'args': {}}), {'location': null});
    expect(flag().containsKey('location'), isFalse);
    // a browser still cannot send a position itself
    await expectLater(call('group_report_position', {'lat': 1, 'lon': 1}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'forbidden')));
  });

  test('the fixed location is given to the engine as the device\'s position only while a group is being shared with, on a change and on the heartbeat', () async {
    var now = DateTime.utc(2026, 12, 11, 12);
    final h = SharingHost(
      dataDir: data,
      supportDir: support,
      docsDir: docs,
      pollEvery: const Duration(milliseconds: 15),
      reportEvery: const Duration(minutes: 5),
      clock: () => now,
      opener: (cfg) async {
        final c = FakeCore(disk, cfg);
        opened.add(c);
        return c;
      },
    );
    hosts.add(h);
    await h.setUp();
    final c = opened.single;
    List<Map<String, Object?>> reports() => c.argsOf('group_report_position');
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 120));
    Future<Object?> call(String m, [Map<String, Object?> a = const {}]) => h.invoke('sharing.call', {'method': m, 'args': a});

    // nothing is set: nothing is given, even with a group on
    c.groupRows = [row('g1', 'sharing')];
    await settle();
    expect(reports(), isEmpty, reason: 'no fixed location, no position');
    expect(c.names('groups'), isEmpty, reason: 'and the engine is not even asked');

    // set, with every group off or paused: nothing is given
    c.groupRows = [row('g1', 'off'), row('g2', 'paused')];
    await call('device_location_set', {'lat': 43.615, 'lon': -116.2023, 'label': 'Home'});
    await settle();
    expect(reports(), isEmpty, reason: 'nobody is being shared with');

    // a group turned on: given at once, once (the engine snaps it to the group\'s precision)
    c.groupRows = [row('g1', 'sharing', 'approx'), row('g2', 'paused')];
    await settle();
    expect(reports(), hasLength(1));
    expect(reports().single, {'lat': 43.615, 'lon': -116.2023, 'acc': 10});
    await settle();
    expect(reports(), hasLength(1), reason: 'not again until something changes or the heartbeat');

    // another group on, or a precision change: given again
    c.groupRows = [row('g1', 'sharing', 'approx'), row('g2', 'sharing', 'exact')];
    await settle();
    expect(reports(), hasLength(2));
    c.groupRows = [row('g1', 'sharing', 'exact'), row('g2', 'sharing', 'exact')];
    await settle();
    expect(reports(), hasLength(3));

    // the heartbeat
    now = now.add(const Duration(minutes: 4));
    await settle();
    expect(reports(), hasLength(3));
    now = now.add(const Duration(minutes: 2));
    await settle();
    expect(reports(), hasLength(4), reason: 'the heartbeat gives the position again so the engine\'s copy does not go stale');

    // a new place is given at once
    await call('device_location_set', {'lat': 44.0, 'lon': -116.0});
    expect(reports().last, {'lat': 44.0, 'lon': -116.0, 'acc': 10});
    expect(reports(), hasLength(5));

    // everything paused or off: nothing more, however long
    c.groupRows = [row('g1', 'paused'), row('g2', 'off')];
    now = now.add(const Duration(minutes: 30));
    await settle();
    expect(reports(), hasLength(5));
    expect(c.names('group_clear_position'), isEmpty, reason: 'setting a place never clears the engine\'s');

    // the engine could not drop it: Remove location says it failed (the engine would still give the old place)
    c.failures['group_clear_position'] = const CacheSearchException('sync', 'busy');
    await expectLater(call('device_location_clear'), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'location_not_cleared')));
    c.failures.remove('group_clear_position');

    // cleared: the engine drops the position it holds at once; nothing more, even with a group on
    await call('device_location_clear');
    expect(c.names('group_clear_position'), hasLength(2));
    c.groupRows = [row('g1', 'sharing')];
    now = now.add(const Duration(minutes: 30));
    await settle();
    expect(reports(), hasLength(5));
  });

  test('a fixed location is given on the first poll after the host starts, with no browser open', () async {
    File('${data.path}/sharing.json').writeAsStringSync(jsonEncode({'enabled': true, 'ask_since': 1, 'location': {'lat': 1.5, 'lon': 2.5}}));
    final h = host(poll: const Duration(milliseconds: 15), opener: (cfg) async {
      final c = FakeCore(disk, cfg)..groupRows = [row('g1', 'sharing', 'approx')];
      opened.add(c);
      return c;
    });
    await h.init();
    await until(() => opened.single.argsOf('group_report_position').isNotEmpty);
    expect(opened.single.argsOf('group_report_position').first, {'lat': 1.5, 'lon': 2.5, 'acc': 10});
  });

  test('a browser\'s set_link tells the settings sync which link it changed and what that link was before; nothing else does', () async {
    final h = host();
    final heard = <(String, Map<String, dynamic>?)>[];
    h.onLinkSet = (peer, before) async => heard.add((peer, before));
    await h.setUp();
    final c = opened.single;
    c.peers = [
      {'id': 'peer-1', 'linked': 1, 'link': {'mode': 'off'}},
    ];
    await h.invoke('sharing.call', {'method': 'sync_now', 'args': {}});
    expect(heard, isEmpty);
    await h.invoke('sharing.call', {'method': 'set_link', 'args': {'peer': 'peer-1', 'link': {'mode': 'match'}}, 'fresh_ok': true});
    expect(heard, hasLength(1));
    expect(heard.single.$1, 'peer-1');
    expect(heard.single.$2, containsPair('link', {'mode': 'off'}));
    expect(c.argsOf('set_link').single['peer'], 'peer-1');
    await h.invoke('sharing.call', {'method': 'set_link', 'args': {'peer': 'peer-1', 'link': {'mode': 'off'}}}, trusted: true);
    expect(heard, hasLength(1), reason: 'only a browser\'s change is seeded: the host\'s own calls are not');
  });

  test('Linked settings need proof for a broader direction or included settings', () async {
    final h = host(engineConfig: {'group_exchange': true});
    await h.setUp();
    final c = opened.single;
    const peer = 'peer-1';
    final ourId = h.myId!;
    Future<Object?> change(Map<String, Object?> link, {bool fresh = false}) => h.invoke(
      'sharing.call', {'method': 'set_link', 'args': {'peer': peer, 'link': link}, if (fresh) 'fresh_ok': true},
    );
    final refused = throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'proof_required'));
    for (final (before, after) in [
      ({'mode': 'off'}, {'mode': 'match'}),
      ({'mode': 'send', 'from': peer}, {'mode': 'match'}),
      ({'mode': 'off'}, {'mode': 'send', 'from': ourId}),
      ({'mode': 'send', 'from': ourId}, {'mode': 'send', 'from': peer}),
      ({'mode': 'match', 'off_keys': ['ask.model']}, {'mode': 'match'}),
    ]) {
      c.peers = [{'id': peer, 'linked': 1, 'link': before}];
      await h.invoke('sharing.call', {'method': 'sync_now', 'args': {}});
      final count = c.argsOf('set_link').length;
      await expectLater(change(after), refused);
      expect(c.argsOf('set_link'), hasLength(count));
      await change(after, fresh: true);
      expect(c.argsOf('set_link'), hasLength(count + 1));
    }
    c.peers = [{'id': peer, 'linked': 1, 'link': {'mode': 'match'}}];
    await h.invoke('sharing.call', {'method': 'sync_now', 'args': {}});
    await change({'mode': 'match', 'off_groups': ['appearance']});
    await change({'mode': 'send', 'from': peer});
    await change({'mode': 'off'});
  });

  for (final method in ['set_key_on', 'set_include_keys']) {
    test('$method needs proof to turn on and no proof to turn off', () async {
      final h = host(engineConfig: {'group_exchange': true});
      await h.setUp();
      final writes = <bool>[];
      h.keyNames = () => [];
      h.setIncludeKeys = (_, on) async => writes.add(on);
      h.setKeyOn = (_, _, on) async {
        writes.add(on);
        return [];
      };
      Future<Object?> change(bool on, {bool fresh = false}) => h.invoke(
        'sharing.call', {'method': method, 'args': {'peer': 'peer-1', 'name': 'live.key.owm', 'on': on}, if (fresh) 'fresh_ok': true},
      );
      await expectLater(change(true), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'proof_required')));
      expect(writes, isEmpty);
      await change(true, fresh: true);
      await change(false);
      expect(writes, [true, false]);
    });
  }

  test('the key ops of a host with no keys behind it say so and never fall through to the engine', () async {
    final h = host();
    await h.setUp();
    final c = opened.single;
    for (final m in ['key_names', 'set_key_on']) {
      await expectLater(h.invoke('sharing.call', {'method': m, 'args': {'peer': 'p', 'name': 'n', 'on': true}}), throwsA(isA<CacheSearchException>()), reason: m);
    }
    expect(c.names('key_names'), isEmpty);
    expect(c.names('set_key_on'), isEmpty);
  });

  test('the host does the keys itself, from inside, and a trusted call may use any method', () async {
    final h = host();
    await h.setUp();
    final c = opened.single;
    await h.setSecrets('peer-1', {'openai': 'sk-x'});
    expect(c.argsOf('set_secrets').single, {'peer': 'peer-1', 'secrets': {'openai': 'sk-x'}});
    expect(await h.takeSecrets(), {
      'peer-1': {'k': 'v'},
    });
    await h.invoke('sharing.call', {'method': 'take_secrets', 'args': {}}, trusted: true);
    expect(c.names('take_secrets'), hasLength(2));
    await h.setOnly('indexes', ['zim/a/**', 'zim/a/**']);
    expect(c.argsOf('set_only').single['id'], 'indexes');
  });

  test('before sharing is set up the engine ops say so', () async {
    final h = host();
    await expectLater(h.invoke('sharing.call', {
      'method': 'link_code', 'args': {}, 'fresh_ok': true, 'browser_session': 'browser',
    }), throwsA(isA<CacheSearchException>().having((e) => e.message, 'message', contains('not set up'))));
    await expectLater(h.invoke('sharing.link_start', {'code': 'x'}), throwsA(isA<CacheSearchException>()));
    await expectLater(h.invoke('sharing.bogus', {}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'unsupported')));
    await expectLater(h.invoke('sharing.link_start', {}), throwsA(isA<CacheSearchException>()));
  });

  test('link_start returns at once; the snapshot carries linking, then done with the peer and its name', () async {
    final h = host();
    await h.setUp();
    final c = opened.single;
    c.linkGate = Completer<void>();
    final first = await h.invoke('sharing.link_start', {'code': 'CACHE1-zzz', 'fresh_ok': true}) as Map;
    expect(first, {'state': 'linking'});
    expect((h.snapshot()['link'] as Map)['state'], 'linking');
    // the helper is not stuck behind the long call: other ops answer meanwhile
    expect((await h.invoke('sharing.state', {}) as Map)['running'], true);
    await expectLater(h.invoke('sharing.link_start', {'code': 'again', 'fresh_ok': true}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'busy')));
    expect(c.argsOf('link').single, {'code': 'CACHE1-zzz'});
    c.linkGate!.complete();
    await until(() => (h.snapshot()['link'] as Map)['state'] == 'done');
    expect(h.snapshot()['link'], {'state': 'done', 'peer': 'peer-1', 'name': 'Phone'});
    // and a refused link says why
    c
      ..linkGate = null
      ..linkError = const CacheSearchException('link_no_reach', 'the other device did not answer');
    await h.invoke('sharing.link_start', {'code': 'CACHE1-yyy', 'fresh_ok': true});
    await until(() => (h.snapshot()['link'] as Map)['state'] == 'failed');
    expect(h.snapshot()['link'], {'state': 'failed', 'error': 'the other device did not answer', 'kind': 'link_no_reach'});
  });

  test('a share that settles with other contents is reported once nothing is pending', () async {
    final h = host();
    final seen = <Set<String>>[];
    h.onShareChanged = seen.add;
    await h.setUp();
    await h.setKind('models', true);
    final c = opened.single;
    await until(() => c.names('status').length >= 3);
    final m = disk.shares.firstWhere((s) => s['id'] == 'models');
    m
      ..['files'] = 2
      ..['bytes'] = 10
      ..['pending_files'] = 1;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(seen, isEmpty, reason: 'mid-sync is not a change');
    m['pending_files'] = 0;
    await until(() => seen.isNotEmpty);
    expect(seen.first, {'models'});
    expect((h.snapshot()['changed'] as Map)['models'], 1);
    final n = seen.length;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(seen, hasLength(n), reason: 'one change is reported once');
  });

  test('same-size share edits notify once at settlement and a new epoch is a change', () async {
    final h = host(poll: const Duration(hours: 1));
    await h.setUp();
    await h.setKind('notebooks', true);
    final sh = disk.shares.firstWhere((s) => s['id'] == 'notebooks');
    sh.addAll({'files': 1, 'bytes': 24, 'revision': 'first:1', 'pending_files': 0});
    await h.call('sync_now', {});
    final seen = <Set<String>>[];
    h.onShareChanged = seen.add;
    final before = (h.snapshot()['changed'] as Map)['notebooks'] as int? ?? 0;

    sh.addAll({'revision': 'first:2', 'pending_files': 1});
    await h.call('sync_now', {});
    expect(seen, isEmpty, reason: 'an equal-size edit is not imported while files are pending');
    sh['pending_files'] = 0;
    await h.call('sync_now', {});
    expect(seen, [{'notebooks'}]);
    expect((h.snapshot()['changed'] as Map)['notebooks'], before + 1);
    await h.call('sync_now', {});
    expect(seen, hasLength(1), reason: 'the same settled revision is reported once');

    sh['revision'] = 'replacement:2';
    await h.call('sync_now', {});
    expect(seen, [{'notebooks'}, {'notebooks'}], reason: 'a reset index cannot reuse a previous counter');
  });

  test('a start that fails says why, leaves nothing half open, and set up again retries', () async {
    var fail = true;
    final h = host(
      opener: (cfg) async {
        if (fail) throw const CacheSearchException('internal', 'no port');
        final c = FakeCore(disk, cfg);
        opened.add(c);
        return c;
      },
    );
    await h.setUp();
    var s = h.snapshot();
    expect((s['enabled'], s['running'], s['error']), (true, false, 'Sharing could not start: no port'));
    fail = false;
    await h.setUp();
    s = h.snapshot();
    expect((s['running'], s['error']), (true, null));
  });

  test('stopping closes the engine and ends the polling; the shares stay set', () async {
    final h = host();
    await h.setUp();
    final c = opened.single;
    await until(() => c.names('status').length >= 2);
    await h.stop();
    expect(c.closed, isTrue);
    final n = c.names('status').length;
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(c.names('status').length, n);
    expect(disk.shares, isNotEmpty);
    expect(h.snapshot()['running'], false);
  });

  test('the host stops when the helper\'s input ends', () async {
    final h = host();
    await h.setUp();
    final c = opened.single;
    final out = <String>[];
    await serveLines(
      Stream.value(utf8.encode('${jsonEncode({'id': 1, 'op': 'sharing.state', 'args': {}})}\n${jsonEncode({'id': 2, 'op': 'sharing.link_code'})}\n')),
      out.add,
      CoreDispatcher(() => FakeNative()),
      handlers: [SharingOps(h)],
      onEnd: h.stop,
    );
    expect(jsonDecode(out[1]), containsPair('ok', true));
    expect(jsonDecode(out[2]), containsPair('ok', false));
    expect(c.closed, isTrue);
  });
}
