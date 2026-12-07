import 'dart:io';
import 'package:flutter/services.dart';
import 'package:cache/platform/multicast_lock.dart';

import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/settings/data_kinds.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/regions/regions_state.dart' show kMapLayersNotShared, kRegionsNotShared;
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache/sources/libraries_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_rig.dart';

void main() {
  testWidgets('set up, link with a code, and tick a folder to share', (tester) async {
    final r = await SettingsRig.create(tester);
    await r.show(tester, SharingPage(sharing: r.sharing));
    expect(find.text('Set up sharing'), findsOneWidget);
    expect(r.sync.calls, isEmpty, reason: 'nothing starts before it is set up');

    await tester.runAsync(() => r.sharing.setUp());
    await tester.pump();
    expect(find.text('Test phone'), findsOneWidget);
    expect(find.text('Show my link code'), findsOneWidget);
    expect(r.sync.calls, contains('set_policy'), reason: 'the network policy is applied at start');
    expect(File('${r.dir.path}/sharing.json').existsSync(), isTrue, reason: 'set up is remembered');

    // On mobile data sharing keeps its network whatever the setting for downloads says; with the setting off it is metered (notes and
    // files up to 10 MB only), with it on everything goes.
    r.probe.kind = ConnectionKind.mobile;
    r.settings.setMobileForDownloads(true);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    r.sync.calls.clear();
    r.settings.setMobileForDownloads(false);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    expect(r.sync.policies.last, {'network': true, 'metered': true});
    r.settings.setMobileForDownloads(true);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    expect(r.sync.policies.last, {'network': true, 'metered': false});

    // A move between Wi-Fi and mobile data: the engine gets the policy (and so `metered`) before `network_changed`, so what it looks at
    // again has the new rule already in force.
    r.settings.setMobileForDownloads(false);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    r.sync.calls.clear();
    r.probe.change(ConnectionKind.wifi);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    expect(r.sync.calls.indexOf('set_policy'), isNonNegative);
    expect(r.sync.calls.indexOf('set_policy'), lessThan(r.sync.calls.indexOf('network_changed')), reason: 'policy first, then network_changed');
    expect(r.sync.policies.last, {'network': true, 'metered': false});

    await tester.runAsync(() => r.sharing.link('CACHE1-TESTCODE'));
    await tester.pump();
    expect(find.text('Desk'), findsOneWidget);

    expect(r.sharing.shareOf('models'), isNull);
    expect(find.text('Not shared'), findsOneWidget);
    await tester.runAsync(() => r.sharing.setShared(r.sharing.kinds.single, true));
    await tester.pump();
    expect(r.sharing.shareOf('models')?['path'], r.modelsDir.path);
    expect(find.text('Shared · nothing yet'), findsOneWidget);

    await tester.runAsync(() => r.sharing.setShared(r.sharing.kinds.single, false));
    await tester.pump();
    expect(r.sharing.shareOf('models'), isNull);

    // A restart picks sharing up again without asking.
    final again = SharingState(policy: r.policy, supportDir: () async => r.dir, kinds: const [], opener: (_) async => r.sync);
    await tester.runAsync(again.init);
    expect(again.running, isTrue);
    again.dispose();
    await tester.pumpWidget(const SizedBox());
    await r.dispose(tester);
  });

  testWidgets("what each device builds or caches for itself never syncs: a library's index, the regions' caches", (tester) async {
    final r = await SettingsRig.create(tester);
    final libs = Directory('${r.dir.path}/libraries')..createSync();
    Map<String, Object?>? config;
    final sharing = SharingState(
      policy: r.policy,
      supportDir: () async => r.dir,
      kinds: [
        DataKind(id: 'library', label: 'Library', icon: Icons.menu_book_outlined, shared: () => {'libraries': libs}, notShared: const {'libraries': kLibraryNotShared}),
        DataKind(
          id: 'regions',
          label: 'Regions',
          icon: Icons.map_outlined,
          shared: () => {'maps': Directory('${r.dir.path}/maps'), 'regions': Directory('${r.dir.path}/regions')},
          notShared: const {'maps': kMapLayersNotShared, 'regions': kRegionsNotShared},
        ),
      ],
      opener: (c) async {
        config = c;
        return r.sync;
      },
    );
    await tester.runAsync(sharing.setUp);
    // The engine is told at its start, before its first round, so nothing of an index goes out or comes in even once.
    // The same patterns cache_sync's tests check (packages/cache_search/native/cache_sync/tests/derived_folders.rs): fetched
    // indexes, the viewed-tile cache and TileJSON, SQLite's -shm and -journal, and the live databases (one writer each; every device
    // shares a snapshot of its own instead: maps_two_writers.rs); the immutable downloaded parts still sync.
    expect(config?['exclude'], {
      'libraries': ['*/index', '*/index-snapshots', 'my-books*/shard*', 'my-books*/copies.jsonl', 'my-books*/documents.tsv', 'my-books*/SHA256SUMS'],
      'maps': ['tiles.sqlite*', 'tilejson', '**/*-shm', '**/*-journal', 'store/*.sqlite*', '**/* (conflict, *'],
      'regions': ['index', 'places/index', '**/*-shm', '**/*-journal', 'regions.sqlite*', 'places/*.sqlite*', 'places/*/common.sqlite*', 'places/CURRENT', '**/* (conflict, *'],
    });
    // The pattern names exactly where a library keeps its index: <libraries>/<library>/index.
    final item = LibraryItem(dir: Directory('${libs.path}${Platform.pathSeparator}first-aid'), size: 0);
    expect(item.indexPath.substring(libs.path.length + 1).replaceAll(Platform.pathSeparator, '/'), 'first-aid/index');
    sharing.dispose();
    await tester.pumpWidget(const SizedBox());
    await r.dispose(tester);
  });

  testWidgets('Reticulum Wi-Fi discovery is on where the engine has it, and Android holds the multicast lock while the engine runs', (tester) async {
    final r = await SettingsRig.create(tester);
    final calls = <String>[];
    final channel = MethodChannel('test/multicast');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (c) async {
      calls.add(c.method);
      return true;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    Future<Map<String, Object?>> open({required bool reticulum, MulticastLock? lock}) async {
      late Map<String, Object?> config;
      final s = SharingState(
        policy: r.policy,
        supportDir: () async => r.dir,
        kinds: const [],
        reticulum: reticulum,
        multicast: lock,
        opener: (c) async {
          config = c;
          // the lock is held before the engine opens
          if (lock != null) expect(calls, ['acquire']);
          return r.sync;
        },
      );
      await tester.runAsync(s.setUp);
      s.dispose();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      return config;
    }

    // Android: on, the lock taken before the engine opens and let go when it stops.
    expect((await open(reticulum: true, lock: MulticastLock(channel: channel)))['reticulum'], true);
    expect(calls, ['acquire', 'release']);
    // iOS and the browser: off, no lock.
    calls.clear();
    expect((await open(reticulum: false))['reticulum'], false);
    expect(calls, isEmpty);
    await tester.pumpWidget(const SizedBox());
    await r.dispose(tester);
  });

  testWidgets('the engine config carries device_kind only where the app has one (Android: phone or tablet)', (tester) async {
    final r = await SettingsRig.create(tester);
    Future<Map<String, Object?>> open(String? Function()? kind) async {
      late Map<String, Object?> config;
      final s = SharingState(
        policy: r.policy,
        supportDir: () async => r.dir,
        kinds: const [],
        deviceKind: kind,
        opener: (c) async {
          config = c;
          return r.sync;
        },
      );
      await tester.runAsync(s.setUp);
      s.dispose();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      return config;
    }

    expect((await open(() => 'tablet'))['device_kind'], 'tablet');
    expect((await open(() => 'phone'))['device_kind'], 'phone');
    expect((await open(() => null)).containsKey('device_kind'), isFalse, reason: 'other platforms omit it');
    expect(deviceKindForShortestSide(599.9), 'phone');
    expect(deviceKindForShortestSide(600), 'tablet');
    await tester.pumpWidget(const SizedBox());
    await r.dispose(tester);
  });

  testWidgets('the search indexes are always shared once sharing is set up, and fetch only what this device holds', (tester) async {
    final r = await SettingsRig.create(tester);
    final configs = <Map<String, Object?>>[];
    SharingState make() => SharingState(
      policy: r.policy,
      supportDir: () async => r.dir,
      kinds: const [],
      always: [
        AlwaysShared(
          id: 'indexes',
          name: 'Search indexes',
          dir: () => Directory('${r.dir.path}/search-indexes'),
          exclude: const ['**/.build', '**/*-shm'],
          localDeletes: const ['*/*/snap'],
          last: const ['*/*/snap/*/manifest.json'],
        ),
      ],
      opener: (c) async {
        configs.add(c);
        return r.sync;
      },
    );
    final sharing = make();
    await tester.runAsync(sharing.setUp);
    final c = configs.single;
    expect((c['exclude'] as Map)['indexes'], ['**/.build', '**/*-shm']);
    expect((c['local_deletes'] as Map)['indexes'], ['*/*/snap']);
    expect((c['last'] as Map)['indexes'], ['*/*/snap/*/manifest.json']);
    expect((c['only'] as Map)['indexes'], isEmpty, reason: 'nothing is fetched before the app says what this device holds');
    // Shared without any box ticked, its folder made.
    expect(r.sync.argsOf['share_add']!.single, {'id': 'indexes', 'name': 'Search indexes', 'path': '${r.dir.path}/search-indexes'});
    expect(Directory('${r.dir.path}/search-indexes').existsSync(), isTrue);

    await tester.runAsync(() => sharing.setOnly('indexes', ['zim/B', 'zim/A']));
    expect(r.sync.argsOf['set_only']!.single, {'id': 'indexes', 'only': ['zim/A', 'zim/B']});
    await tester.runAsync(() => sharing.setOnly('indexes', ['zim/A', 'zim/B']));
    expect(r.sync.argsOf['set_only'], hasLength(1), reason: 'the same list again is not sent');
    await tester.runAsync(() => sharing.setNeverFetch('indexes', ['zim/A/snap/bad']));
    expect(r.sync.argsOf['set_never_fetch']!.single, {'id': 'indexes', 'never_fetch': ['zim/A/snap/bad']});
    sharing.dispose();

    // A restart: already shared, so not added again; the engine starts with what was last set.
    final again = make();
    await tester.runAsync(() => again.setOnly('indexes', ['zim/A']));
    await tester.runAsync(again.init);
    expect((configs.last['only'] as Map)['indexes'], ['zim/A']);
    expect(r.sync.argsOf['share_add'], hasLength(1));
    again.dispose();

    // An update moved the app's container: the share still holds the old path, and the start points it at the new one.
    r.sync.shares.single['path'] = '/var/mobile/Containers/Data/Application/OLD/Library/Application Support/search-indexes';
    final moved = make();
    await tester.runAsync(moved.init);
    expect(r.sync.argsOf['share_add'], hasLength(2));
    expect(r.sync.argsOf['share_add']!.last, {'id': 'indexes', 'name': 'Search indexes', 'path': '${r.dir.path}/search-indexes'});
    expect(r.sync.shares.single['path'], '${r.dir.path}/search-indexes');
    moved.dispose();
    await tester.pumpWidget(const SizedBox());
    await r.dispose(tester);
  });
}
