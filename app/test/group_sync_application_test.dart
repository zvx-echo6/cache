import 'dart:convert';
import 'dart:io';

import 'package:cache/app_state.dart';
import 'package:cache/background/sync_background.dart';
import 'package:cache/library/group_library_metadata.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/sharing/groups_models.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

import 'browse/fakes.dart';
import 'support/sync_fake.dart';

const _epoch = '049074df18773a241721fff5522af049';

String _wire(GroupSyncKind kind) => kind == GroupSyncKind.apiKeys ? 'api_keys' : kind.name;

class _Catalogue extends FakeSync {
  bool exchange = true, groupsOff = false, unreadable = false, reset = false;
  String epoch = _epoch;
  int cursor = 1;
  GroupSyncKind kind = GroupSyncKind.models;
  String itemStatus = 'waiting_for_space';
  String action = 'update';
  final List<String> bridgeCalls = [];

  Map<String, dynamic> get availability => {
    'enabled': exchange, 'state': unreadable ? 'unavailable' : 'ok',
    'epoch': exchange && !unreadable ? epoch : null,
    'cursor': exchange && !unreadable ? cursor : null,
  };

  Map<String, dynamic> get file => {
    'folder': _wire(kind), 'relative_path': 'member/item', 'path': '/content/member/item',
  };

  Map<String, dynamic> get snapshot => {
    ...availability,
    if (!unreadable) 'groups': [
      if (exchange) {
        'group': 'weekend', 'name': 'Weekend', 'on': !groupsOff,
        'kinds': [
          for (final current in GroupSyncKind.values) {
            'kind': _wire(current), 'on': !groupsOff && kind == current,
            'publication': 'received', 'status': itemStatus,
            'selection': [
              if (current == kind) {
                'id': 'local-catalogue-id', 'kind': _wire(current), 'title': 'Item', 'private': false,
                'selected': !groupsOff, 'publication': 'received', 'status': itemStatus,
                'active_circles': [{'group': 'weekend', 'kind': _wire(current)}],
              },
            ],
          },
        ],
      },
    ],
    if (!unreadable) 'inventory': [
      if (exchange && action != 'hold') {
        'id': 'local-catalogue-id', 'kind': _wire(kind), 'title': 'Item', 'private': false, 'managed': false,
        'unit': {'folder': _wire(kind), 'name': 'item', 'path': '/content/member/item'},
        'files': [file], 'active_circles': [{'group': 'weekend', 'kind': _wire(kind)}],
      },
    ],
  };

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) async {
    if (method == 'status') {
      return {
        ...await super.call(method, args), 'id': 'device', 'groups_off': groupsOff, 'rounds': 1,
        if (exchange) 'group_notebooks_rev': '1:1',
      };
    }
    if (method == 'groups_set_enabled') {
      groupsOff = args['enabled'] != true;
      return {'ok': true};
    }
    if (method == 'group_snapshot') {
      bridgeCalls.add(method);
      return snapshot;
    }
    if (method == 'group_changes_since') {
      bridgeCalls.add(method);
      final restart = reset || args['epoch'] != epoch;
      return {
        ...availability,
        if (!unreadable) 'reset': restart,
        if (!unreadable) 'changes': [
          if (exchange && !restart && (args['cursor'] as int) < cursor)
            {
              'epoch': epoch, 'cursor': cursor, 'kind': _wire(kind), 'id': 'local-catalogue-id',
              'type': action, 'group': null,
              'files': [if (action != 'hold') file], 'previous_files': [file],
            },
        ],
      };
    }
    if (method == 'group_sync_status') {
      bridgeCalls.add(method);
      return {'members': [{'device': 'old-peer', 'compatibility': {'state': 'update_required'}}]};
    }
    return super.call(method, args);
  }
}

class _Web implements CoreTransport {
  _Web(this.engine);
  final _Catalogue engine;

  @override
  Future<dynamic> call(String op, Map<String, dynamic> args) async => switch (op) {
    'sharing.state' => {'enabled': true, 'running': true, 'status': await engine.call('status')},
    'sharing.call' => engine.call(args['method'] as String, (args['args'] as Map).cast<String, Object?>()),
    _ => throw StateError('Unexpected call $op'),
  };

  @override
  Future<void> close() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('group-app-'));
  tearDown(() => dir.deleteSync(recursive: true));

  SharingState make(_Catalogue core, {bool native = true}) => SharingState(
    policy: testPolicy(), kinds: const [], supportDir: () async => dir,
    groupExchange: native && core.exchange, opener: (_) async => core, remote: native ? null : _Web(core),
    log: (_) {},
  );

  for (final kind in GroupSyncKind.values) {
    test('${kind.name}: native and web cold start, sleep, rescan, unreadable, Groups off and converge without links', () async {
      final core = _Catalogue()..kind = kind;
      final local = make(core);
      final web = make(core, native: false);
      addTearDown(local.dispose);
      addTearDown(web.dispose);
      final nativeApplied = <GroupSyncUpdate>[];
      final browserApplied = <GroupSyncUpdate>[];
      local.onGroupSyncApplied = (u) async => nativeApplied.add(u);
      web.onGroupSyncApplied = (u) async => browserApplied.add(u);

      await local.setUp();
      await web.init();
      final left = local.groupSync!.groups['weekend']!.kinds[kind]!;
      final right = web.groupSync!.groups['weekend']!.kinds[kind]!;
      expect(local.peers, isEmpty);
      expect(web.peers, isEmpty);
      expect(left.on, right.on);
      expect(left.selections.single.id, right.selections.single.id);
      expect(left.selections.single.selected, right.selections.single.selected);
      expect(left.status, GroupSyncStatus.waitingForSpace);
      expect(left.status, right.status);
      expect(local.groupSync!.groups['weekend']!.updateMessage(local.groupMemberCompatibility('weekend', 'old-peer')),
          'Update Cache to sync with Weekend');
      expect(nativeApplied.single.kinds, contains(kind));
      expect(browserApplied.single.kinds, contains(kind));

      core.cursor++;
      core.unreadable = true;
      await local.refresh();
      await web.refresh();
      expect(local.groupSync!.checkpoint!.cursor, 1);
      expect(web.groupSync!.checkpoint!.cursor, 1);
      expect(nativeApplied, hasLength(1));
      expect(browserApplied, hasLength(1));

      core
        ..unreadable = false
        ..itemStatus = 'up_to_date'
        ..action = 'install';
      await local.onFront();
      await web.onFront();
      expect(local.groupSync!.checkpoint!.cursor, 2);
      expect(web.groupSync!.checkpoint!.cursor, 2);
      expect(nativeApplied.last.changes.single.type, GroupChangeType.install);
      expect(browserApplied.last.changes.single.type, GroupChangeType.install);

      core.cursor++;
      core
        ..groupsOff = true
        ..action = 'hold';
      core.bridgeCalls.clear();
      await local.refresh();
      await web.refresh();
      expect(local.groupSync, isNull);
      expect(web.groupSync, isNull);
      expect(core.bridgeCalls, isEmpty);

      core.groupsOff = false;
      await local.refresh();
      await web.refresh();
      expect(nativeApplied.last.changes.single.type, GroupChangeType.hold);
      expect(browserApplied.last.changes.single.type, GroupChangeType.hold);
      expect(local.groupSync!.inventory, isEmpty);
      expect(web.groupSync!.inventory, isEmpty);

      core
        ..epoch = 'ae9074df18773a241721fff5522af049'
        ..cursor = 1
        ..action = 'restore';
      await local.refresh();
      await web.refresh();
      expect(nativeApplied.last.full, isTrue);
      expect(browserApplied.last.full, isTrue);
      expect(nativeApplied.last.changes, isEmpty);
      expect(local.groupSync!.inventory.keys, web.groupSync!.inventory.keys);
    });

    test('${kind.name}: a group-only background run continues after the linked round finishes', () async {
      final core = _Catalogue()..kind = kind;
      final updates = <GroupSyncUpdate>[];
      File('${dir.path}/sharing.json').writeAsStringSync('{"enabled":true}');
      await writeSyncConfig(dir.path, {'group_exchange': true});
      var clock = DateTime(2026, 12, 18);
      final result = await syncBackgroundJob(
        support: dir.path, opener: (_) async => core, budget: const Duration(seconds: 3),
        battery: () async => null, connection: () async => ConnectionKind.wifi, mobileData: false,
        clock: () => clock, drainLog: () {},
        sleep: (d) async {
          clock = clock.add(d);
          if (clock.second == 2) core.cursor++;
        },
        applyGroups: (_, update) async => updates.add(update),
      );
      expect(result, contains('out of time'));
      expect(core.closed, isTrue);
      expect(updates.first.full, isTrue);
      expect(updates.last.changes.single.kind, kind);
      expect(updates.last.snapshot.checkpoint!.cursor, 2);
      expect(await readGroupAppCheckpoint(dir.path, 'device'), isNull,
          reason: 'the foreground still needs to apply and acknowledge the delegated changes');
    });
  }

  test('exchange off performs no group inventory work in either driver or background', () async {
    final core = _Catalogue()..exchange = false;
    final local = make(core);
    final web = make(core, native: false);
    addTearDown(local.dispose);
    addTearDown(web.dispose);
    await local.setUp();
    await web.init();
    expect(local.groupSync, isNull);
    expect(web.groupSync, isNull);
    expect(core.bridgeCalls, isEmpty);
    await writeSyncConfig(dir.path, {'group_exchange': true, 'groups_off': true});
    expect(await syncBackgroundJob(support: dir.path, opener: (_) => throw StateError('must stay closed')),
        contains('not available'));
  });

  test('phone supplies the trusted root map and keeps it for the background engine', () async {
    final root = Directory('${dir.path}/models')..createSync();
    final roots = {'models': root.path};
    Map<String, Object?>? configuration;
    final sharing = SharingState(
      policy: testPolicy(), kinds: const [], supportDir: () async => dir, groupExchange: true,
      groupInventoryRoots: () async => roots,
      opener: (config) async { configuration = config; return _Catalogue(); },
    );
    addTearDown(sharing.dispose);
    await sharing.setUp();
    expect(configuration?['group_inventory_roots'], roots);
    expect(readSyncConfig(dir.path)?['group_inventory_roots'], roots);
  });

  test('installed model deletion holds once and leaves a replacement at the original path', () async {
    final path = '${dir.path}/model.gguf';
    final file = File(path)..writeAsStringSync('original');
    final held = File('${dir.path}/held.gguf');
    final calls = <String>[];
    var guardError = false;
    final deletion = GroupDeletion((method, args) async {
      calls.add(method);
      if (method == 'group_item_for_path') {
        expect(args, {'path': path});
        if (guardError) throw const CacheSearchException('contains_group_items', 'contains_group_items');
        return {
          'enabled': true,
          'item': {'id': 'native-id', 'active_circles': [{'group': 'a', 'kind': 'models'}]},
        };
      }
      expect(args, {'id': 'native-id'});
      await file.rename(held.path);
      await file.writeAsString('a new file');
      return {'ok': true};
    }, enabled: () => true);
    final app = AppState(settingsDirOverride: dir, modelsDirOverride: dir);
    addTearDown(app.dispose);
    app.holdGroupModel = (m) => deletion.hold('models', m.fileName, path: m.path);
    await app.init();
    final model = app.models.single;
    expect(await app.deleteModel(model), isTrue);
    expect(calls, ['group_item_for_path', 'group_delete_item']);
    expect(file.readAsStringSync(), 'a new file');
    expect(held.readAsStringSync(), 'original');
    guardError = true;
    calls.clear();
    expect(await app.deleteModel(model), isFalse);
    expect(calls, ['group_item_for_path']);
    expect(file.readAsStringSync(), 'a new file');
  });

  test('batch deletion rejects directory lookup errors before any hold and holds each ID once', () async {
    const a = (folder: 'videos', name: 'site/video', path: '/docs/videos/downloads/site/video/movie.mp4');
    const b = (folder: 'videos', name: 'site/other', path: '/docs/videos/downloads/site/other/movie.mp4');
    var fail = true;
    final held = <String>[];
    final deletion = GroupDeletion((method, args) async {
      if (method == 'group_delete_item') {
        held.add(args['id'] as String);
        return {'ok': true};
      }
      if (fail && args['path'] == b.path) {
        throw const CacheSearchException('contains_group_items', 'contains_group_items');
      }
      return {
        'enabled': true,
        'item': {'id': 'same-native-id', 'active_circles': [{'group': 'a', 'kind': 'videos'}]},
      };
    }, enabled: () => true);
    await expectLater(deletion.holdAll([a, b]), throwsA(isA<CacheSearchException>()));
    expect(held, isEmpty);
    fail = false;
    expect(await deletion.holdAll([a, b]), {a, b});
    expect(held, ['same-native-id']);
    await deletion.checkEdit('videos', a.name, path: a.path);
    expect(held, ['same-native-id']);
  });

  test('a malformed lookup never authorizes ordinary deletion', () async {
    final deletion = GroupDeletion((_, _) async => jsonDecode('{"enabled":true}'), enabled: () => true);
    await expectLater(deletion.hold('libraries', 'built-library'), throwsFormatException);
  });

  test('a committed library hold prunes empty shards and obsolete own-library metadata', () {
    final root = Directory('${dir.path}/libraries')..createSync();
    final full = Directory('${root.path}/new/shard')..createSync(recursive: true);
    final empty = Directory('${root.path}/old/shard/deeper')..createSync(recursive: true);
    final own = File('${root.path}/my-books/shard/derived')..createSync(recursive: true);
    File('${full.path}/new.zip').writeAsStringSync('new content');
    GroupSyncChange hold(String name) => GroupSyncChange.fromJson({
      'epoch': _epoch, 'cursor': 2, 'kind': 'library', 'id': name,
      'type': 'hold', 'group': null, 'files': [],
      'previous_files': [
        {'folder': 'libraries', 'relative_path': '$name/cache-library.json', 'path': '${root.path}/$name/cache-library.json'},
      ],
    });
    final catalogue = _Catalogue()..action = 'hold';
    final update = GroupSyncUpdate(GroupSyncSnapshot.fromJson(catalogue.snapshot),
        [hold('old'), hold('my-books'), hold('new')], full: false);
    cleanHeldLibraryMetadata(update, root);
    expect(empty.existsSync(), isFalse);
    expect(own.existsSync(), isFalse);
    expect(File('${full.path}/new.zip').readAsStringSync(), 'new content');
  });
}
