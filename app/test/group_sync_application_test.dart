import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/app_state.dart';
import 'package:cache/background/sync_background.dart';
import 'package:cache/library/group_library_metadata.dart';
import 'package:cache/search/core_config.dart';
import 'package:cache/settings/damaged_files.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/settings/storage_usage.dart';
import 'package:cache/sharing/group_inventory_roots.dart';
import 'package:cache/sharing/groups_models.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache/sources/libraries_state.dart';
import 'package:cache/sources/sources_state.dart';
import 'package:cache/video/token_store.dart';
import 'package:cache/video/video_prefs.dart';
import 'package:cache/video/video_state.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'browse/fakes.dart';
import 'support/layers_native_fake.dart';
import 'support/sync_fake.dart';
import 'video_fake.dart';

const _epoch = '049074df18773a241721fff5522af049';
final _nativeLibrary = Platform.environment['CACHE_CORE_LIB'];
final _skipNative = (_nativeLibrary == null || _nativeLibrary!.isEmpty) &&
        Platform.environment['CACHE_REQUIRE_CORE'] != '1'
    ? 'CACHE_CORE_LIB is not set'
    : null;

class _NativeSync implements SyncCoreLike {
  _NativeSync(this.core);

  final SyncCore core;
  final calls = <String>[];
  final statuses = <Map<String, dynamic>>[];
  final lookups = <Map<String, dynamic>>[];

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) async {
    calls.add(method);
    final result = await core.call(method, args);
    if (method == 'status') statuses.add(result);
    if (method == 'group_item_for_path') lookups.add(result);
    return result;
  }

  @override
  Future<void> close() => core.close();
}

String _wire(GroupSyncKind kind) => kind == GroupSyncKind.apiKeys ? 'api_keys' : kind.name;

class _Catalogue extends FakeSync {
  bool exchange = true, groupsOff = false, unreadable = false, reset = false;
  String epoch = _epoch;
  int cursor = 1;
  GroupSyncKind kind = GroupSyncKind.models;
  String itemStatus = 'waiting_for_space';
  String action = 'update';
  String? wireKind;
  String? notebookRevision = '1:1';
  int groupsRevision = 1;
  String groupName = 'Weekend';
  String memberCompatibility = 'update_required';
  int? nextSnapshotCursor;
  Map<String, dynamic>? lookup;
  Future<void> Function()? pauseDelta;
  void Function()? onHold;
  final List<String> bridgeCalls = [];
  final List<int> requestedCursors = [];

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
        'group': 'weekend', 'name': groupName, 'on': !groupsOff,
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
        ...await super.call(method, args), 'id': id, 'groups_off': groupsOff, 'groups_rev': groupsRevision, 'rounds': 1,
        'group_notebooks_rev': ?notebookRevision,
      };
    }
    if (method == 'groups_set_enabled') {
      groupsOff = args['enabled'] != true;
      return {'ok': true};
    }
    if (method == 'group_snapshot') {
      bridgeCalls.add(method);
      if (nextSnapshotCursor case final next?) {
        cursor = next;
        nextSnapshotCursor = null;
      }
      return snapshot;
    }
    if (method == 'group_changes_since') {
      bridgeCalls.add(method);
      requestedCursors.add(args['cursor'] as int);
      final restart = reset || args['epoch'] != epoch;
      final reply = <String, dynamic>{
        ...availability,
        if (!unreadable) 'reset': restart,
        if (!unreadable) 'changes': [
          if (exchange && !restart && (args['cursor'] as int) < cursor)
            {
              'epoch': epoch, 'cursor': cursor, 'kind': wireKind ?? _wire(kind), 'id': 'local-catalogue-id',
              'type': action, 'group': null,
              'files': [if (action != 'hold') file], 'previous_files': [file],
            },
        ],
      };
      await pauseDelta?.call();
      return reply;
    }
    if (method == 'group_sync_status') {
      bridgeCalls.add(method);
      return {'members': [{'device': 'old-peer', 'compatibility': {'state': memberCompatibility}}]};
    }
    if (method == 'group_item_for_path') {
      bridgeCalls.add(method);
      return lookup ?? {'enabled': exchange, 'item': null};
    }
    if (method == 'group_delete_item') {
      bridgeCalls.add(method);
      onHold?.call();
      return {'ok': true};
    }
    return super.call(method, args);
  }
}

class _Web implements CoreTransport {
  _Web(this.engine, {this.configured = true});
  final _Catalogue engine;
  final bool configured;

  @override
  Future<dynamic> call(String op, Map<String, dynamic> args) async => switch (op) {
    'sharing.state' => {
      'enabled': configured, 'running': configured, 'group_exchange': engine.exchange,
      'sharing_configured': configured, 'status': configured ? await engine.call('status') : <String, dynamic>{},
    },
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

  Future<void> backgroundConfig({bool linked = true, bool groupsOff = false}) async {
    File('${dir.path}/sharing.json').writeAsStringSync('{"enabled":true}');
    File('${dir.path}/sync/sync.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode({'peers': [if (linked) {'id': 'peer'}]}));
    await writeSyncConfig(dir.path, {if (groupsOff) 'groups_off': true});
  }

  SharingState make(_Catalogue core, {bool native = true, bool? appFlag, void Function(String)? log}) => SharingState(
    policy: testPolicy(), kinds: const [], supportDir: () async => dir,
    groupExchange: appFlag ?? (native && core.exchange), opener: (_) async => core, remote: native ? null : _Web(core),
    log: log ?? (_) {},
  );

  Future<void> startWithInventory(SharingState sharing) async {
    await sharing.setUp();
    await sharing.refreshGroupSync();
  }

  for (final kind in GroupSyncKind.values) {
    test('${kind.name}: native and web cold start, sleep, rescan, unreadable, Groups off and converge without links', () async {
      final core = _Catalogue()
        ..kind = kind
        ..notebookRevision = null;
      final local = make(core);
      final web = make(core, native: false);
      addTearDown(local.dispose);
      addTearDown(web.dispose);
      final nativeApplied = <GroupSyncUpdate>[];
      final browserApplied = <GroupSyncUpdate>[];
      local.onGroupSyncApplied = (u) async => nativeApplied.add(u);
      web.onGroupSyncApplied = (u) async => browserApplied.add(u);

      await startWithInventory(local);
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

    test('${kind.name}: an admitted background run applies group changes after the linked round finishes', () async {
      backgroundSyncAvailable = true;
      addTearDown(() => backgroundSyncAvailable = false);
      final core = _Catalogue()..kind = kind;
      final updates = <GroupSyncUpdate>[];
      await backgroundConfig(linked: false);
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
      expect(await readGroupAppCheckpoint(dir.path, core.id), isNull,
          reason: 'the foreground still needs to apply and acknowledge the delegated changes');
    });
  }

  for (final native in [true, false]) {
    test('${native ? 'native' : 'web'} flag off preserves the legacy notebook signal, deletes and resume', () async {
      final core = _Catalogue()
        ..exchange = false
        ..groupsOff = true;
      final sharing = make(core, native: native, appFlag: !native);
      addTearDown(sharing.dispose);
      final signals = <String>[];
      sharing.onShareChanged = signals.addAll;
      if (native) {
        await sharing.setUp();
      } else {
        await sharing.init();
      }
      expect(sharing.groupNotebookRevision, '1:1');
      expect(signals, ['group-notebooks']);
      core
        ..groupsOff = false
        ..notebookRevision = '1:2';
      await sharing.refresh();
      expect(await sharing.groupDeletion.hold('libraries', 'built'), isFalse);
      core.calls.clear();
      await sharing.onFront();
      expect(core.calls, native ? ['network_changed'] : isEmpty);
      core.notebookRevision = null;
      await sharing.refresh();
      expect(signals, ['group-notebooks', 'group-notebooks', 'group-notebooks']);
      expect(sharing.groupSync, isNull);
      expect(core.bridgeCalls, isEmpty);
    });
  }

  for (final configured in [false, true]) {
    test('unavailable Linked background skips startup when ${configured ? 'Groups are off' : 'Sharing is unconfigured'}', () async {
      if (configured) await backgroundConfig(groupsOff: true);
      final core = _Catalogue()..groupsOff = true;
      var opens = 0;
      final result = await syncBackgroundJob(
        support: dir.path, opener: (_) async { opens++; return core; },
        budget: Duration.zero, battery: () async => null, connection: () async => ConnectionKind.wifi,
        mobileData: false, drainLog: () {},
      );
      expect(result, contains('not available'));
      expect(opens, 0);
      expect(core.calls, isEmpty);
    });
  }

  test('group-only background applies a native video hold with a saved Linked peer and no Linked round', () async {
    expect(_nativeLibrary, isNotEmpty);
    final videos = Directory('${dir.path}/videos');
    final video = Directory('${videos.path}/downloads/site/video')..createSync(recursive: true);
    for (final (name, contents) in [
      ('video.mp4', 'test video'),
      ('manifest.json', '{"title":"Offline video","instance":"site","uuid":"video","file":"video.mp4"}'),
    ]) {
      File('${video.path}/$name')
        ..writeAsStringSync(contents)
        ..setLastModifiedSync(DateTime.now().subtract(const Duration(seconds: 60)));
    }
    final config = <String, Object?>{
      'dir': '${dir.path}/sync', 'group_inventory_roots': {'videos': videos.path},
      'network': false, 'reticulum': true, 'interval_secs': 3600,
    };
    Future<SyncCore> open(Map<String, Object?> options) => SyncCore.open({
      ...options,
      // Keep the native engine isolated from public entry points.
      'default_entry': false,
      'rns_interfaces': const <String, Object?>{},
    }, libraryPath: _nativeLibrary);
    final peer = await open({...config, 'dir': '${dir.path}/peer-sync', 'group_inventory_roots': {}});
    final peerId = (await peer.call('status'))['id'];
    await peer.close();

    final foreground = await open(config);
    late final Map<String, dynamic> checkpoint;
    late final String groupId;
    late final Object? device;
    try {
      await foreground.call('register_circle_root', {'folder': 'videos', 'path': videos.path});
      groupId = (await foreground.call('group_create', {'name': 'Saved videos'}))['group'] as String;
      device = (await foreground.call('status'))['id'];
      await foreground.call('sync_now');
      checkpoint = await foreground.call('group_snapshot');
      expect(checkpoint['inventory'], hasLength(1));
    } finally {
      await foreground.close();
    }
    // Selection controls are outside A1. Use the persisted choice created by them.
    final catalogueFile = File('${dir.path}/sync/.circle-items/catalogue.json');
    final catalogue = jsonDecode(catalogueFile.readAsStringSync()) as Map;
    (catalogue['circles'] as List).add({
      'circle': {
        'audience': {'Group': [for (var i = 0; i < groupId.length; i += 2) int.parse(groupId.substring(i, i + 2), radix: 16)]},
        'kind': 'Videos',
      },
      'selection': {'enabled': true, 'items': {}, 'settings_mode': 'Off', 'settings': [], 'key_names': []},
      'counter': 0, 'revisions': {}, 'mirrors': {},
    });
    catalogueFile.writeAsStringSync(jsonEncode(catalogue));
    final engine = await open(config);
    try {
      final lookup = await engine.call('group_item_for_path', {'path': video.path});
      final item = lookup['item'] as Map;
      expect(item['active_circles'], [{'group': groupId, 'kind': 'videos'}]);
      await engine.call('group_delete_item', {'id': item['id']});
      expect((await engine.call('group_recovery_list'))['items'], hasLength(1));
    } finally {
      await engine.close();
    }
    expect(File('${video.path}/manifest.json').existsSync(), isFalse);
    final savedLinks = File('${dir.path}/sync/sync.json');
    final links = jsonDecode(savedLinks.readAsStringSync()) as Map;
    links['peers'] = [{'id': peerId, 'name': 'Linked fixture', 'linked': 0}];
    savedLinks.writeAsStringSync(jsonEncode(links));
    File('${dir.path}/sharing.json').writeAsStringSync('{"enabled":true}');
    await writeSyncConfig(dir.path, {...config, 'group_exchange': false});
    groupAppCheckpointFile(dir.path).writeAsStringSync(jsonEncode({
      'device': device, 'epoch': checkpoint['epoch'], 'cursor': checkpoint['cursor'],
    }));

    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => dir.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final prefsFile = File('${dir.path}/${VideoPrefs.fileName}');
    final prefs = VideoPrefs(file: prefsFile);
    final heldKey = VideoPrefs.keyOf(instance: 'site', uuid: 'video');
    final ordinaryKey = VideoPrefs.keyOf(instance: 'site', uuid: 'ordinary');
    const position = Duration(seconds: 20);
    prefs.setPosition(heldKey, position, const Duration(minutes: 5));
    prefs.setPosition(ordinaryKey, position, const Duration(minutes: 5));
    await prefs.flush();

    Map<String, Object?>? opened;
    _NativeSync? background;
    var now = DateTime.utc(2026, 12, 18);
    final result = await syncBackgroundJob(
      support: dir.path, budget: const Duration(seconds: 5), drainLog: () {},
      clock: () => now, sleep: (duration) async { now = now.add(duration); },
      battery: () async => null, connection: () async => ConnectionKind.wifi, mobileData: false,
      opener: (options) async {
        opened = options;
        return background = _NativeSync(await open(options));
      },
    );
    expect(opened, isNotNull, reason: 'the job must open the engine for Groups');
    expect(opened!.containsKey('group_exchange'), isFalse);
    expect(opened, containsPair('group_only', true));
    expect(result, contains('out of time'));
    expect(background!.calls, containsAll(['group_changes_since', 'group_snapshot']));
    expect(background!.statuses, everyElement(allOf(containsPair('rounds', 0), containsPair('last_round', isNull))));
    expect((background!.statuses.last['peers'] as List).single, containsPair('id', peerId));
    final after = VideoPrefs(file: prefsFile);
    await after.load();
    expect(after.positionOf(heldKey), isNull);
    expect(after.positionOf(ordinaryKey), position);
  }, skip: _skipNative);

  test('a throwing group callback leaves the admitted Linked round successful', () async {
    await backgroundConfig();
    backgroundSyncAvailable = true;
    addTearDown(() => backgroundSyncAvailable = false);
    final core = _Catalogue()..peers = [{'id': 'peer', 'live': true}];
    var now = DateTime.utc(2026, 12, 18);
    var attempted = 0;
    final result = await syncBackgroundJob(
      support: dir.path, opener: (_) async => core, budget: const Duration(seconds: 5),
      battery: () async => null, connection: () async => ConnectionKind.wifi, mobileData: false,
      clock: () => now, sleep: (duration) async { now = now.add(duration); }, drainLog: () {},
      applyGroups: (_, _) async { attempted++; throw StateError('private file path'); },
    );
    expect(attempted, 1);
    expect(result, contains('synced with 1 of 1 devices'));
    expect(core.closed, isTrue);
    expect(await readGroupAppCheckpoint(dir.path, core.id), isNull);
  });

  test('a failing background apply retries from the last successful observation', () async {
    await backgroundConfig();
    backgroundSyncAvailable = true;
    addTearDown(() => backgroundSyncAvailable = false);
    final core = _Catalogue()..shares.add({'id': 'models', 'pending_files': 1});
    var now = DateTime.utc(2026, 12, 18);
    var failed = false;
    final applied = <int>[];
    await syncBackgroundJob(
      support: dir.path, opener: (_) async => core, budget: const Duration(seconds: 4),
      battery: () async => null, connection: () async => ConnectionKind.wifi, mobileData: false,
      clock: () => now, sleep: (duration) async {
        now = now.add(duration);
        if (now.second == 2) core.cursor++;
      }, drainLog: () {},
      applyGroups: (_, update) async {
        final cursor = update.appliedCheckpoint!.cursor;
        if (cursor == 2 && !failed) {
          failed = true;
          throw StateError('write failed');
        }
        applied.add(cursor);
      },
    );
    expect(core.requestedCursors, [1, 1, 2]);
    expect(applied, [1, 2]);
  });

  test('a Linked background run with Groups off never asks for group data', () async {
    await backgroundConfig(groupsOff: true);
    backgroundSyncAvailable = true;
    addTearDown(() => backgroundSyncAvailable = false);
    final core = _Catalogue()
      ..groupsOff = true
      ..peers = [{'id': 'peer', 'live': true}];
    final result = await syncBackgroundJob(
      support: dir.path, opener: (_) async => core, budget: const Duration(seconds: 3),
      battery: () async => null, connection: () async => ConnectionKind.wifi, mobileData: false,
      sleep: (_) async {}, drainLog: () {},
      applyGroups: (_, _) async => fail('Group file apply ran with Groups off'),
    );
    expect(result, contains('synced with 1 of 1 devices'));
    expect(core.bridgeCalls, isEmpty);
  });

  test('a no-change resume makes no snapshot, compatibility calls, rescans or group notifications', () async {
    final core = _Catalogue();
    final sharing = make(core);
    addTearDown(sharing.dispose);
    var scans = 0;
    sharing.onGroupSyncApplied = (_) async { scans++; };
    await startWithInventory(sharing);
    final first = sharing.groupSync;
    var notices = 0;
    sharing.addListener(() => notices++);
    core.bridgeCalls.clear();
    await sharing.onFront();
    expect(scans, 1);
    expect(core.bridgeCalls, ['group_changes_since']);
    expect(sharing.groupSync, same(first));
    expect(notices, 0);
  });

  test('a hold during an earlier read runs another pass before acknowledging the hold', () async {
    final core = _Catalogue();
    final sharing = make(core);
    addTearDown(sharing.dispose);
    await startWithInventory(sharing);
    final reading = Completer<void>();
    final release = Completer<void>();
    final held = Completer<void>();
    core
      ..pauseDelta = () async {
        core.pauseDelta = null;
        reading.complete();
        await release.future;
      }
      ..lookup = {'enabled': true, 'item': {'id': 'local-catalogue-id'}}
      ..onHold = () {
        core.cursor++;
        core.action = 'hold';
        held.complete();
      };
    final earlier = sharing.refreshGroupSync();
    await reading.future;
    final result = sharing.groupDeletion.hold('models', 'item');
    await held.future;
    await Future<void>.delayed(Duration.zero);
    release.complete();
    await earlier;
    expect(await result, isTrue);
    expect(sharing.groupSync!.inventory, isEmpty);
    expect((await readGroupAppCheckpoint(dir.path, core.id))?.cursor, 2);
  });

  test('a roster-only state change refreshes compatibility once without a file pass', () async {
    final core = _Catalogue();
    final sharing = make(core);
    addTearDown(sharing.dispose);
    final applied = <GroupSyncUpdate>[];
    sharing.onGroupSyncApplied = (u) async => applied.add(u);
    await startWithInventory(sharing);
    core.bridgeCalls.clear();
    core.groupsRevision++;
    core.groupName = 'Trail group';
    await sharing.refresh();
    await sharing.refresh();
    expect(core.bridgeCalls, ['group_changes_since', 'group_snapshot', 'group_sync_status', 'group_changes_since']);
    expect(sharing.groupSync!.groups['weekend']!.name, 'Trail group');
    expect(applied, hasLength(1));
  });

  test('a compatibility-only group revision can reveal an older member at the same cursor', () async {
    final core = _Catalogue()..memberCompatibility = 'unknown';
    final sharing = make(core);
    addTearDown(sharing.dispose);
    final applied = <GroupSyncUpdate>[];
    sharing.onGroupSyncApplied = (u) async => applied.add(u);
    await startWithInventory(sharing);
    final prior = sharing.groupSync;
    expect(sharing.groupMemberCompatibility('weekend', 'old-peer'), GroupMemberCompatibility.unknown);
    core.bridgeCalls.clear();
    core
      ..memberCompatibility = 'update_required'
      ..groupsRevision = 2;
    await sharing.refresh();
    await sharing.refresh();
    expect(core.bridgeCalls, ['group_changes_since', 'group_snapshot', 'group_sync_status', 'group_changes_since']);
    expect(sharing.groupMemberCompatibility('weekend', 'old-peer'), GroupMemberCompatibility.updateRequired);
    expect(sharing.groupSync, isNot(same(prior)));
    expect(applied, hasLength(1));
    expect((await readGroupAppCheckpoint(dir.path, core.id))?.cursor, 1);
  });

  test('a snapshot ahead of the delta keeps the older acknowledgment until replay', () async {
    final core = _Catalogue();
    final sharing = make(core);
    addTearDown(sharing.dispose);
    final applied = <GroupSyncUpdate>[];
    sharing.onGroupSyncApplied = (u) async => applied.add(u);
    await startWithInventory(sharing);
    core
      ..cursor = 2
      ..nextSnapshotCursor = 3;
    await sharing.onFront();
    expect(applied.last.snapshot.checkpoint?.cursor, 3);
    expect(applied.last.appliedCheckpoint?.cursor, 2);
    expect((await readGroupAppCheckpoint(dir.path, core.id))?.cursor, 2);
    await sharing.onFront();
    expect(applied.map((u) => u.full), [true, false, false]);
    expect(applied.skip(1).map((u) => u.changes.single.checkpoint.cursor), [2, 3]);
    expect((await readGroupAppCheckpoint(dir.path, core.id))?.cursor, 3);
  });

  test('unknown kind and change type are skipped and their checkpoints are saved', () async {
    final core = _Catalogue();
    final lines = <String>[];
    final sharing = make(core, log: lines.add);
    addTearDown(sharing.dispose);
    final applied = <GroupSyncUpdate>[];
    sharing.onGroupSyncApplied = (u) async => applied.add(u);
    await startWithInventory(sharing);
    core.wireKind = 'future_kind';
    core.cursor++;
    await sharing.onFront();
    expect((await readGroupAppCheckpoint(dir.path, core.id))?.cursor, 2);
    core
      ..wireKind = null
      ..action = 'future_action';
    core.cursor++;
    await sharing.onFront();
    expect((await readGroupAppCheckpoint(dir.path, core.id))?.cursor, 3);
    expect(applied, hasLength(1));
    expect(lines.where((line) => line.startsWith('Group sync skipped')), [
      'Group sync skipped an unknown GroupSyncKind',
      'Group sync skipped an unknown GroupChangeType',
    ]);
  });

  test('metadata failure leaves the foreground cursor unsaved and replay retries it', () async {
    final core = _Catalogue();
    final sharing = make(core);
    addTearDown(sharing.dispose);
    await startWithInventory(sharing);
    core.cursor++;
    var attempts = 0;
    sharing.onGroupSyncApplied = (_) async {
      if (++attempts == 1) throw StateError('metadata write failed');
    };
    await sharing.onFront();
    expect((await readGroupAppCheckpoint(dir.path, core.id))?.cursor, 1);
    await sharing.onFront();
    expect(attempts, 2);
    expect((await readGroupAppCheckpoint(dir.path, core.id))?.cursor, 2);
  });

  test('first unreadable snapshot and a different unreadable device are unavailable', () async {
    final core = _Catalogue()..unreadable = true;
    final sharing = make(core);
    addTearDown(sharing.dispose);
    await startWithInventory(sharing);
    expect(sharing.groupSync?.available, isFalse);
    core.unreadable = false;
    await sharing.refresh();
    expect(sharing.groupSync?.available, isTrue);
    core..id = 'other-device'..unreadable = true;
    await sharing.refresh();
    expect(sharing.groupSync?.available, isFalse);
    expect(sharing.groupSync?.inventory, isEmpty);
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

  test('the phone launcher inventory matches the actual readers before and after they start', () async {
    final files = Directory('${dir.path}/files')..createSync();
    final support = Directory('${dir.path}/support')..createSync();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async => switch (call.method) {
      'getApplicationSupportDirectory' => support.path,
      'getApplicationDocumentsDirectory' || 'getExternalStorageDirectory' => files.path,
      _ => null,
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final extras = buildCoreExtras(filesDir: files, supportDir: support);
    final sources = SourcesState(coreExtras: extras, nativeFactory: makeLayersNative);
    final libraries = LibrariesState(sources: sources);
    final app = AppState(settingsDirOverride: support);
    final videos = VideoState(nativeFactory: fakeVideoNative, tokens: MemoryTokenStore());
    addTearDown(sources.dispose);
    addTearDown(libraries.dispose);
    addTearDown(app.dispose);
    addTearDown(videos.dispose);
    Future<Map<String, String>> roots() =>
        phoneGroupInventoryRoots(sources: sources, libraries: libraries, app: app, video: videos);

    final onStart = await roots();
    await Future.wait([sources.init(), libraries.init(), app.init(), videos.init()]);
    final fromReaders = {
      'library': sources.zimsDir!.path,
      'libraries': libraries.dir!.path,
      'models': app.modelsDir!.path,
      'videos': videos.dir!.path,
      'maps': sources.layersSection['dir'],
      'regions': (sources.openedExtra['regions'] as Map)['dir'],
      'indexes': sources.openedExtra['indexes_dir'],
    };
    expect((sources.openedExtra['video'] as Map)['dir'], videos.dir!.path);
    expect(onStart, fromReaders);
    expect(await roots(), fromReaders);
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

  test('a model no group uses is deleted as an ordinary file, with its vocabulary sidecar, not refused by group sync', () async {
    final model = File('${dir.path}/lfm2.5-2.6b-cache-r3.litertlm')..writeAsStringSync('model');
    final side = File('${model.path}.vocab')..writeAsStringSync('vocab');
    final calls = <String>[];
    final deletion = GroupDeletion((method, args) async {
      calls.add(method);
      if (method == 'group_item_for_path') {
        return {'enabled': true, 'item': {'id': 'native-id', 'active_circles': <Object>[]}};
      }
      // the engine finds no group that uses the item: nothing is held
      return {'ok': true, 'held': false};
    }, enabled: () => true);
    final app = AppState(settingsDirOverride: dir, modelsDirOverride: dir, liteRtEnabled: true);
    addTearDown(app.dispose);
    app.holdGroupModel = (m) => deletion.hold('models', m.fileName, path: m.path);
    await app.init();
    expect(await app.deleteModel(app.models.single), isTrue);
    expect(calls, ['group_item_for_path', 'group_delete_item']);
    expect(app.loadError, isNull);
    expect(model.existsSync(), isFalse);
    expect(side.existsSync(), isFalse);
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

  test('deleting a library still being published holds it by ID even with no active circles', () async {
    final file = File('${dir.path}/library/cache-library.json')..createSync(recursive: true);
    final held = File('${dir.path}/recently-deleted/library.json')..createSync(recursive: true);
    file.writeAsStringSync('published package');
    final methods = <String>[];
    final deletion = GroupDeletion((method, args) async {
      methods.add(method);
      if (method == 'group_item_for_path') {
        return {'enabled': true, 'item': {'id': 'publishing', 'active_circles': []}};
      }
      expect(args, {'id': 'publishing'});
      await file.rename(held.path);
      return {'ok': true};
    }, enabled: () => true);
    if (!await deletion.hold('libraries', 'library', path: file.parent.path)) await file.delete();
    expect(methods, ['group_item_for_path', 'group_delete_item']);
    expect(held.readAsStringSync(), 'published package');
  });

  test('a stopped configured engine refuses a delete when exchange remains enabled', () async {
    final sharing = make(_Catalogue());
    addTearDown(sharing.dispose);
    await writeSyncConfig(dir.path, {'group_exchange': true});
    await expectLater(sharing.groupDeletion.hold('libraries', 'built'), throwsA(isA<CacheSearchException>()));
  });

  test('a browser allows an ordinary delete when its host has never configured Sharing', () async {
    final core = _Catalogue();
    final sharing = SharingState(
      policy: testPolicy(), kinds: const [], supportDir: () async => dir,
      remote: _Web(core, configured: false),
    );
    addTearDown(sharing.dispose);
    await sharing.init();
    expect(await sharing.groupDeletion.hold('library', 'ordinary.zim'), isFalse);
    expect(core.bridgeCalls, isEmpty);
  });

  for (final groupsOff in [false, true]) {
    test(groupsOff
        ? 'the native engine lets the app delete ordinary files with Groups off'
        : 'without a Sharing configuration ZIMs, libraries, models and damaged packs delete normally', () async {
      final core = _Catalogue();
      _NativeSync? native;
      final roots = {
        'library': '${dir.path}/zims', 'libraries': '${dir.path}/libraries', 'models': '${dir.path}/models',
      };
      final sharing = groupsOff ? SharingState(
        policy: testPolicy(), kinds: const [], supportDir: () async => dir, groupExchange: true,
        groupInventoryRoots: () async => roots, log: (_) {},
        opener: (config) async => native = _NativeSync(await SyncCore.open({
          ...config, 'reticulum': true, 'default_entry': false, 'rns_interfaces': const <String, Object?>{},
        }, libraryPath: _nativeLibrary)),
      ) : make(core);
      addTearDown(() async => await native?.close());
      addTearDown(sharing.dispose);
      if (!groupsOff) {
        File('${dir.path}/sync/identity.key').createSync(recursive: true);
      }
      final zims = Directory('${dir.path}/zims')..createSync();
      final zim = File('${zims.path}/ordinary.zim')..writeAsStringSync('zim');
      final sources = SourcesState(
        zimsDirOverride: zims, indexesDirOverride: Directory('${dir.path}/indexes'),
        coreExtras: const {}, nativeFactory: makeLayersNative,
      )..holdGroupZim = (z) => sharing.groupDeletion.hold('library', z.fileName, path: z.path);
      addTearDown(sources.dispose);
      await sources.init();
      final libraryRoot = Directory('${dir.path}/libraries');
      final library = Directory('${libraryRoot.path}/ordinary')..createSync(recursive: true);
      final librarySettings = File('${library.path}/cache-library.json')
        ..writeAsStringSync('{"title":"Ordinary library","library_id":"ordinary"}');
      final libraries = LibrariesState(sources: sources)
        ..dir = libraryRoot
        ..holdGroupLibrary = (l) => sharing.groupDeletion.hold('libraries', l.folderName, path: l.path);
      addTearDown(libraries.dispose);
      final models = Directory('${dir.path}/models')..createSync();
      final model = File('${models.path}/ordinary.gguf')..writeAsStringSync('model');
      final app = AppState(settingsDirOverride: dir, modelsDirOverride: models)
        ..holdGroupModel = (m) => sharing.groupDeletion.hold('models', m.fileName, path: m.path);
      addTearDown(app.dispose);
      await app.init();
      final damaged = File('${dir.path}/regions/offroad/b/id/offroad.sqlite')
        ..createSync(recursive: true)
        ..writeAsStringSync('bad pack');
      final storage = StorageUsage(
        kinds: const [], freeIn: () => dir, manifests: () => [FileManifest(damaged.path, bytes: 1)],
        groupDeletion: sharing.groupDeletion, freeSpace: (_) => 1, totalSpace: (_) => 1,
      );
      addTearDown(storage.dispose);
      if (groupsOff) {
        expect(_nativeLibrary, isNotEmpty);
        final settled = DateTime.now().subtract(const Duration(seconds: 60));
        for (final file in [zim, librarySettings, model]) {
          file.setLastModifiedSync(settled);
        }
        await sharing.setUp();
        expect(sharing.running, isTrue, reason: sharing.error);
        for (final entry in roots.entries) {
          await native!.call('register_circle_root', {'folder': entry.key, 'path': entry.value});
        }
        await native!.call('sync_now');
        for (final path in [zim.path, library.path, model.path]) {
          final result = await native!.call('group_item_for_path', {'path': path});
          expect(result['item'], isA<Map>(), reason: path);
        }
        await sharing.setGroupsEnabled(false);
        expect((await native!.call('status'))['groups_off'], isTrue);
        native!.calls.clear();
        native!.lookups.clear();
      }
      await sources.remove(sources.zims.single);
      await libraries.remove(LibraryItem(dir: library));
      final modelRemoved = await app.deleteModel(app.models.single);
      await storage.cleanUp();
      expect([zim.existsSync(), library.existsSync(), model.existsSync(), damaged.existsSync()], [false, false, false, false]);
      expect(modelRemoved, isTrue);
      if (groupsOff) {
        expect(native!.lookups, List.filled(4, {'enabled': true, 'item': null}));
        expect(native!.calls, isNot(contains('group_delete_item')));
        expect((await native!.call('group_recovery_list'))['items'], isEmpty);
      } else {
        expect(core.bridgeCalls, isEmpty);
      }
    }, skip: groupsOff ? _skipNative : null);
  }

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

  test('a cold read keeps ordinary metadata whose deletion has never been confirmed', () {
    final root = Directory('${dir.path}/libraries')..createSync();
    final own = File('${root.path}/my-books/shard/stale')..createSync(recursive: true);
    final index = File('${root.path}/old/index/stale')..createSync(recursive: true);
    final kept = File('${root.path}/kept/index/current')..createSync(recursive: true);
    final ordinary = File('${root.path}/ordinary/index/current')..createSync(recursive: true);
    File('${root.path}/ordinary/cache-library.json').writeAsStringSync('{}');
    final snap = (_Catalogue()..kind = GroupSyncKind.library).snapshot;
    final row = (snap['inventory'] as List).single as Map;
    row['unit'] = {'folder': 'libraries', 'name': 'kept', 'path': '${root.path}/kept'};
    final update = GroupSyncUpdate(GroupSyncSnapshot.fromJson(snap), [], full: true);
    cleanHeldLibraryMetadata(update, root);
    expect(own.existsSync(), isTrue);
    expect(index.existsSync(), isTrue);
    expect(kept.existsSync(), isTrue);
    expect(ordinary.existsSync(), isTrue);
  });

  test('a reset prunes a confirmed hold and preserves an unavailable or Linked-arriving library', () async {
    final root = Directory('${dir.path}/libraries');
    File made(String name, String metadata) => File('${root.path}/$name/$metadata/data')..createSync(recursive: true);
    final heldShard = made('my-books-held', 'shard');
    final heldIndex = made('my-books-held', 'index');
    final unavailableShard = made('my-books-unavailable', 'shard');
    final unavailableIndex = made('my-books-unavailable', 'index');
    final linkedShard = made('my-books-linked-arriving', 'shard');
    final linkedIndex = made('my-books-linked-arriving', 'index');
    made('my-books-linked-arriving', 'packs');
    Map<String, dynamic> item(String id, String name) => {
      'id': id, 'kind': 'library', 'private': false, 'managed': false, 'active_circles': [],
      'unit': {'folder': 'libraries', 'name': name, 'path': '${root.path}/$name'},
      'files': [
        {'folder': 'libraries', 'relative_path': '$name/cache-library.json', 'path': '${root.path}/$name/cache-library.json'},
      ],
    };
    final core = _Catalogue()..kind = GroupSyncKind.library..itemStatus = 'unavailable';
    final previous = GroupSyncSnapshot.fromJson({
      ...core.snapshot,
      'inventory': [
        item('held', 'my-books-held'),
        item('local-catalogue-id', 'my-books-unavailable'),
        item('old-linked', 'my-books-linked-arriving'),
      ],
    });
    final current = {...core.snapshot, 'epoch': 'new-epoch', 'inventory': []};
    final update = await GroupSyncUpdate.read((method, _) async => switch (method) {
      'group_changes_since' => {...core.availability, 'epoch': 'new-epoch', 'reset': true, 'changes': []},
      'group_snapshot' => current,
      'group_recovery_list' => {'items': [{'itemId': 'held'}, {'itemId': 'local-catalogue-id'}, {'itemId': 'old-linked'}]},
      _ => throw StateError(method),
    }, previous.checkpoint, current: previous);
    cleanHeldLibraryMetadata(update!, root);
    expect([heldShard.existsSync(), heldIndex.existsSync()], [false, false]);
    expect([unavailableShard, unavailableIndex, linkedShard, linkedIndex].every((f) => f.existsSync()), isTrue);
  });
}
