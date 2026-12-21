import 'dart:async';
import 'dart:io';

import 'package:cache/background/sync_background.dart';
import 'package:cache/groups/groups_controller.dart';
import 'package:cache/layout/layout_state.dart';
import 'package:cache/layout/modules.dart';
import 'package:cache/platform/app_log.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

import 'browse/fakes.dart';
import 'support/sync_fake.dart';

class _StartupCore extends FakeSync {
  _StartupCore(this.releaseInventory);

  final Future<void> releaseInventory;
  final inventoryStarted = Completer<void>();
  bool inventoryReady = false;
  String membershipName = 'Saved membership';
  static const _epoch = '049074df18773a241721fff5522af049';

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) async {
    if (method == 'groups') {
      return {'groups': [{'group': 'fixture', 'name': membershipName}]};
    }
    if (method == 'group_snapshot') {
      if (!inventoryStarted.isCompleted) inventoryStarted.complete();
      await releaseInventory;
      inventoryReady = true;
      return {'enabled': true, 'state': 'ok', 'epoch': _epoch, 'cursor': 1,
        'groups': [], 'inventory': []};
    }
    if (method == 'group_changes_since') {
      return {'enabled': true, 'state': 'ok', 'epoch': _epoch, 'cursor': 1, 'changes': []};
    }
    return super.call(method, args);
  }
}

class _StalledCarrier implements ConnectionProbe {
  final carrier = Completer<ConnectionKind>();
  @override
  Future<ConnectionKind> current() => carrier.future;
  @override
  Stream<ConnectionKind> get changes => const Stream.empty();
}

class _DelayedInvites extends _StartupCore {
  _DelayedInvites(super.releaseInventory);

  final invites = Completer<Map<String, dynamic>>();
  final invitesStarted = Completer<void>();

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) {
    if (method != 'group_invites') return super.call(method, args);
    if (!invitesStarted.isCompleted) invitesStarted.complete();
    return invites.future;
  }
}

class _NativeCore implements SyncCoreLike {
  _NativeCore(this.core, {this.inventoryDelay = Duration.zero});
  final SyncCore core;
  final Duration inventoryDelay;
  bool delayed = false;

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) async {
    if (method == 'group_snapshot' && !delayed) {
      delayed = true;
      await Future<void>.delayed(inventoryDelay);
    }
    return core.call(method, args);
  }

  @override
  Future<void> close() => core.close();
}

Future<void> _until(Future<bool> Function() condition, String reason) async {
  final elapsed = Stopwatch()..start();
  while (!await condition()) {
    if (elapsed.elapsed > const Duration(seconds: 25)) fail(reason);
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('groups-startup-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('slow inventory timing fixture publishes membership before the inventory is ready', () async {
    final gate = Completer<void>();
    final stopwatch = Stopwatch();
    final core = _StartupCore(gate.future);
    final sharing = SharingState(
      policy: testPolicy(), kinds: const [], supportDir: () async => dir, groupExchange: true,
      opener: (_) async {
        stopwatch.start();
        return core;
      },
    );
    final groups = GroupsController(sharing);
    addTearDown(sharing.dispose);
    addTearDown(groups.dispose);
    final published = Completer<({int micros, bool inventoryReady})>();
    groups.addListener(() {
      if (groups.loaded && groups.groups.isNotEmpty && !published.isCompleted) {
        published.complete((micros: stopwatch.elapsedMicroseconds, inventoryReady: core.inventoryReady));
      }
    });
    final starting = sharing.setUp();
    await core.inventoryStarted.future.timeout(const Duration(seconds: 5));
    final release = Future<void>.delayed(const Duration(milliseconds: 500), gate.complete);
    try {
      final result = await published.future.timeout(const Duration(seconds: 5));
      logInfo('GROUPS_TIMING slow_inventory ${result.micros} us inventory_ready=${result.inventoryReady}');
      expect(result.inventoryReady, isFalse); // Measured on main with this assertion omitted.
      expect(groups.groups.single.name, 'Saved membership');
    } finally {
      await release;
      await starting;
      await sharing.refreshGroupSync();
    }
    expect(sharing.groupSync?.available, isTrue);
  });

  test('membership publishes while carrier, inventory and invites are stalled', () async {
    final inventory = Completer<void>();
    final carrier = _StalledCarrier();
    final core = _DelayedInvites(inventory.future);
    final sharing = SharingState(
      policy: DataPolicy(settings: testPolicy().settings, probe: carrier),
      kinds: const [], supportDir: () async => dir, groupExchange: true, opener: (_) async => core,
    );
    final groups = GroupsController(sharing);
    addTearDown(sharing.dispose);
    addTearDown(groups.dispose);
    final published = Completer<void>();
    groups.addListener(() {
      if (groups.loaded && !published.isCompleted) published.complete();
    });
    final starting = sharing.setUp();
    try {
      await published.future.timeout(const Duration(seconds: 5));
      expect(groups.groups.single.name, 'Saved membership');
      await core.inventoryStarted.future.timeout(const Duration(seconds: 5));
      await core.invitesStarted.future.timeout(const Duration(seconds: 5));
      expect(core.inventoryReady, isFalse);
      expect(carrier.carrier.isCompleted, isFalse);
      expect(core.invites.isCompleted, isFalse);
      core.membershipName = 'Renamed membership';
      await groups.refresh().timeout(const Duration(seconds: 5));
      expect(groups.groups.single.name, 'Renamed membership');
    } finally {
      carrier.carrier.complete(ConnectionKind.none);
      if (core.invitesStarted.isCompleted) core.invites.completeError(StateError('invites unavailable'));
      inventory.complete();
      await starting;
      await sharing.refreshGroupSync();
    }
    expect(groups.loaded, isTrue);
    expect(groups.groups.single.name, 'Renamed membership');
    expect(sharing.groupSync?.available, isTrue);
  });

  test('a layout read error holds both engines until the saved choice can be read again', () async {
    final layout = LayoutState(settingsDirOverride: dir);
    await layout.init();
    layout.seedModules({OptionalModule.groups});
    final file = File('${dir.path}/layout.json');
    final saved = file.readAsStringSync();
    file.writeAsStringSync('{');
    await layout.reload();

    final core = FakeSync();
    Map<String, Object?>? opened;
    final sharing = SharingState(
      policy: testPolicy(), kinds: const [], supportDir: () async => dir,
      groupsOffAtStart: () => layout.groupsOffAtStart, groupsLayoutHold: () => !layout.ready,
      opener: (options) async {
        opened = options;
        return core;
      },
    );
    layout.addListener(sharing.groupsSwitchChanged);
    addTearDown(sharing.dispose);
    addTearDown(layout.dispose);
    await sharing.setUp();
    expect(layout.optionalOn(OptionalModule.groups), isTrue);
    expect(sharing.groupsHeldForLayout, isTrue);
    expect(opened, containsPair('groups_hold', true));
    expect(opened!.containsKey('groups_off'), isFalse);
    expect(readSyncConfig(dir.path), containsPair('groups_hold', true));
    expect(file.readAsStringSync(), '{');
    file.writeAsStringSync(saved);
    await layout.reload();
    await _until(() async => !sharing.groupsHeldForLayout && readSyncConfig(dir.path)?['groups_hold'] == null,
        'The foreground and background holds did not clear');
    expect(core.argsOf['groups_set_hold'], [{'hold': false}]);
    expect(layout.optionalOn(OptionalModule.groups), isTrue);
    expect(file.readAsStringSync(), saved);
  });

  test('foreground Groups publishes membership before admitting package maintenance', () async {
    final window = Completer<bool>();
    final carrier = _StalledCarrier();
    final core = _StartupCore(Future.value());
    final sharing = SharingState(
      policy: DataPolicy(settings: testPolicy().settings, probe: carrier),
      kinds: const [],
      supportDir: () async => dir,
      groupMaintenanceReady: () => window.future,
      opener: (options) async {
        expect(options['defer_group_inventory'], isTrue);
        expect(options['network'], isFalse);
        return core;
      },
    );
    final groups = GroupsController(sharing);
    addTearDown(sharing.dispose);
    addTearDown(groups.dispose);
    final start = sharing.setUp();
    await _until(() async => groups.loaded, 'Membership was not published');
    expect(groups.groups.single.name, 'Saved membership');
    expect(core.inventoryStarted.isCompleted, isFalse);
    window.complete(true);
    expect(core.argsOf['start_group_inventory'], isNull);
    carrier.carrier.complete(ConnectionKind.none);
    await start;
    await core.inventoryStarted.future.timeout(const Duration(seconds: 5));
    expect(core.argsOf['start_group_inventory'], hasLength(1));
    expect(readSyncConfig(dir.path)?.containsKey('defer_group_inventory'), isFalse);
  });

  final library = Platform.environment['CACHE_CORE_LIB'];
  // Run with a cache_search library built with --features cache_sync/test-hooks.
  final legacyDisabled = Platform.environment['CACHE_TEST_GROUP_HOOKS'] != '1';
  for (final backgroundFirst in [false, true]) {
    final order = backgroundFirst ? 'background_first' : 'foreground_first';
    test('exchange-off joined membership survives ${order.replaceAll('_', ' ')}', () async {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final endpoint = '127.0.0.1:${socket.port}';
      await socket.close();
      Future<SyncCore> open(Map<String, Object?> options) => SyncCore.open({
        ...options, 'default_entry': false, 'interval_secs': 3600,
        'rns_interfaces': options['rns_interfaces'] ?? const <String, Object?>{},
      }, libraryPath: library);
      final config = <String, Object?>{'dir': '${dir.path}/sync', 'reticulum': true, 'network': false};
      final owner = await open({
        ...config, 'dir': '${dir.path}/owner', 'network': true, 'group_exchange': false,
        'rns_interfaces': {'tcp_listen': endpoint, 'ingress_control': false},
      });
      late final String id;
      late final ({Map<String, dynamic> head, String key}) saved;
      late final String device;

      Future<({Map<String, dynamic> head, String key})> membership(SyncCore core) async {
        final rows = (await core.call('groups'))['groups'] as List;
        expect(rows.single, allOf(containsPair('group', id), containsPair('members', 2)));
        final state = await core.call('group_sync_status', {'group': id});
        final chain = await core.call('test_group_chain', {'group': id});
        final key = chain['key'] as Map;
        final rosterHead = (state['head'] as Map).cast<String, dynamic>();
        expect(key['epoch'], rosterHead['key_epoch']);
        final bytes = key['key'] as String;
        expect(bytes.length, 64);
        return (head: {...rosterHead, 'key_roster_hash': key['roster_hash']}, key: bytes);
      }

      try {
        final joiner = await open({
          ...config, 'network': true, 'group_exchange': false, 'name': 'Joined phone',
          'rns_interfaces': {'tcp_connect': endpoint, 'ingress_control': false},
        });
        try {
          expect((await owner.call('group_snapshot'))['enabled'], isFalse);
          expect((await joiner.call('group_snapshot'))['enabled'], isFalse);
          id = (await owner.call('group_create', {'name': 'Saved joined group'}))['group'] as String;
          final code = (await owner.call('group_invite_code', {'group': id}))['code'];
          final request = await joiner.call('group_join_code', {'code': code, 'wait_secs': 20});
          expect(request['pending'], isTrue);
          final req = request['request'];
          await _until(() async {
            final requests = (await owner.call('group_join_requests'))['requests'] as List;
            return requests.any((row) => row['request'] == req && row['state'] == 'pending');
          }, 'The owner did not receive the join request');
          await owner.call('group_join_answer', {'request': req, 'approve': true});
          await _until(() async => (await joiner.call('group_join_status', {'request': req}))['state'] == 'joined',
              'The old engine did not finish the approved join');
          saved = await membership(joiner);
          device = (await joiner.call('status'))['id'] as String;
        } finally {
          await joiner.close();
        }
      } finally {
        await owner.close();
      }

      File('${dir.path}/sharing.json').writeAsStringSync('{"enabled":true,"ask_since":0}');
      // The old app omitted group_exchange when exchange was off.
      await writeSyncConfig(dir.path, config);
      if (backgroundFirst) {
        var now = DateTime.utc(2026, 12, 21);
        ({Map<String, dynamic> head, String key})? background;
        final outcome = await syncBackgroundJob(
          support: dir.path, budget: const Duration(seconds: 2),
          connection: () async => ConnectionKind.wifi, battery: () async => null, mobileData: false,
          drainLog: () {}, clock: () => now, sleep: (duration) async => now = now.add(duration),
          applyGroups: (engine, _) async {
            final core = (engine as _NativeCore).core;
            expect((await core.call('status'))['id'], device);
            background = await membership(core);
          },
          opener: (options) async {
            final core = await open(options);
            return _NativeCore(core);
          },
        );
        expect(background?.head, saved.head, reason: outcome);
        expect(background?.key == saved.key, isTrue, reason: 'Background open retained the saved key');
      }

      _NativeCore? foreground;
      final stopwatch = Stopwatch();
      final sharing = SharingState(
        policy: testPolicy(), kinds: const [], supportDir: () async => dir, groupExchange: true,
        reticulum: true, opener: (options) async {
          final core = await open({...options, 'make_identity': false});
          stopwatch.start();
          return foreground = _NativeCore(core, inventoryDelay: const Duration(milliseconds: 500));
        },
      );
      final groups = GroupsController(sharing);
      final published = Completer<int>();
      groups.addListener(() {
        if (groups.loaded && groups.byId(id) != null && !published.isCompleted) {
          published.complete(stopwatch.elapsedMicroseconds);
        }
      });
      final starting = sharing.init();
      try {
        final micros = await published.future.timeout(const Duration(seconds: 10));
        logInfo('GROUPS_TIMING $order $micros us');
        expect(groups.groups.single.name, 'Saved joined group');
        final reopened = await membership(foreground!.core);
        expect(reopened.head, saved.head);
        expect(reopened.key == saved.key, isTrue, reason: 'Foreground open retained the saved key');
        expect((await foreground!.core.call('status'))['id'], device);
        await starting;
        await sharing.refreshGroupSync();
        expect(sharing.groupSync?.available, isTrue);
      } finally {
        groups.dispose();
        sharing.dispose();
        await foreground?.close();
      }
    }, skip: legacyDisabled || library == null ? 'Requires a CACHE_CORE_LIB build with cache_sync/test-hooks' : null,
        timeout: const Timeout(Duration(minutes: 2)));
  }
}
