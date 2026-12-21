import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../../packages/cache_search/lib/src/core_dispatch.dart';
import '../../../packages/cache_search/lib/src/errors.dart';
import '../../../packages/cache_search/lib/src/sync_core_io.dart';
import '../../../app/lib/sharing/settings_log.dart';
import '../bin/keystore.dart';
import '../bin/line_protocol.dart';
import '../bin/server_settings_sync.dart';
import '../bin/sharing_host.dart';

/// Two real sync engines on this machine, linked through the sharing host: no relay, no Mainline DHT, no mDNS and no lookup
/// service (as packages/cache_search/native/cache_sync/tests/two_devices.rs), so the test needs no network.
///
/// Needs libcache_search.so: CACHE_CORE_LIB is its full path (the Linux build job sets it, with CACHE_REQUIRE_CORE=1 so that a missing
/// library fails the job instead of skipping). Without it the test is skipped, as `dart test` on a machine that has not built the core.
const _noNetwork = <String, Object?>{'relay': false, 'dht': false, 'mdns': false, 'lookup': false, 'interval_secs': 5};

/// Sync runs over Reticulum only, so each engine starts it, joined over loopback TCP as cache_sync's own tests do (tests/common/mod.rs): the
/// host listens on a free port and the second engine connects to it. No rnsd, no Wi-Fi discovery and no network are needed.
Future<({Map<String, Object?> host, Map<String, Object?> peer})> _loopback({bool nearby = false}) async {
  final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final addr = '127.0.0.1:${probe.port}';
  await probe.close();
  return (
    host: {..._noNetwork, 'reticulum': true, 'rns_interfaces': {'tcp_listen': addr, if (nearby) 'pair_local_tcp': true}},
    peer: {..._noNetwork, 'reticulum': true, 'rns_interfaces': {'tcp_connect': addr, if (nearby) 'pair_local_tcp': true}},
  );
}

Future<void> until(bool Function() ok, String what, {int secs = 90}) async {
  final end = DateTime.now().add(Duration(seconds: secs));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
}

void main() {
  final lib = Platform.environment['CACHE_CORE_LIB'];
  final required = Platform.environment['CACHE_REQUIRE_CORE'] == '1';
  final skip = (lib == null || lib.isEmpty) && !required ? 'CACHE_CORE_LIB is not set' : null;

  test('the real helper grants one Nearby attempt to the authenticated code page', () async {
    final tmp = Directory.systemTemp.createTempSync('browser_nearby');
    final net = await _loopback(nearby: true);
    var elapsed = Duration.zero;
    final host = SharingHost(
      dataDir: Directory('${tmp.path}/data')..createSync(),
      supportDir: Directory('${tmp.path}/support')..createSync(),
      docsDir: Directory('${tmp.path}/docs')..createSync(),
      libraryPath: lib,
      engineConfig: {...net.host, 'group_exchange': true},
      pairingElapsed: () => elapsed,
    );
    final peer = await SyncCore.open({'dir': '${tmp.path}/peer', 'name': 'Phone', ...net.peer}, libraryPath: lib);
    addTearDown(() async {
      await host.stop();
      await peer.close();
      tmp.deleteSync(recursive: true);
    });
    await host.setUp();
    final dispatcher = CoreDispatcher(() => throw StateError('sharing requests run through the host'));
    Future<Map> browser(String method, {String? page, String browser = 'signed-in-session',
        bool checked = false, Map<String, Object?> args = const {}}) async {
      final line = await handleLine(jsonEncode({
        'id': 1,
        'op': 'sharing.call',
        'args': {'method': method, 'browser_session': browser, if (checked) 'fresh_ok': true,
          'args': {...args, if (page != null) 'pairing_session': page}},
      }), dispatcher, handlers: [SharingOps(host)]);
      final reply = jsonDecode(line) as Map;
      if (reply['ok'] != true) {
        final error = reply['error'] as Map;
        throw CacheSearchException(error['code'] as String, error['message'] as String);
      }
      return reply['result'] as Map;
    }
    final refused = throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'proof_required'));
    await expectLater(browser('link_code'), refused);
    await expectLater(browser('nearby_link', args: {'id': 'not-listed'}), refused);
    await expectLater(browser('nearby_answer', args: {'ok': true}), refused);
    final first = (await browser('link_code', checked: true))['pairing_session'] as String;
    await expectLater(browser('pairing_open', page: first, browser: 'another-session'), refused);
    await browser('pairing_open', page: first);
    final page = (await browser('link_code', checked: true))['pairing_session'] as String;
    await expectLater(browser('nearby_state', page: first), refused);
    await browser('pairing_open', page: page);
    await peer.call('pairing_open');
    Future<T> poll<T>(Future<T?> Function() read) async {
      final deadline = DateTime.now().add(const Duration(seconds: 45));
      while (DateTime.now().isBefore(deadline)) {
        final found = await read();
        if (found != null) return found;
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      fail('Nearby did not reach the expected state');
    }
    final device = await poll(() async {
      final devices = (await browser('nearby_list', page: page))['devices'] as List;
      return devices.cast<Map>().where((row) => row['name'] == 'Phone').firstOrNull?['id'] as String?;
    });
    await browser('nearby_link', page: page, args: {'id': device});
    await expectLater(browser('nearby_link', page: page, args: {'id': device}), refused);
    final state = await poll(() async {
      final now = await browser('nearby_state', page: page);
      return now['state'] == 'words' ? now : null;
    });
    final peerWords = await poll(() async {
      final now = await peer.call('nearby_state');
      return now['state'] == 'words' ? now['words'] as List : null;
    });
    expect((state['words'] as List).join(' ') == peerWords.join(' '), isTrue);
    await browser('nearby_answer', page: page, args: {'ok': true});
    await expectLater(browser('nearby_answer', page: page, args: {'ok': true}), refused);
    await peer.call('nearby_answer', {'ok': true});
    await poll(() async => (await browser('nearby_state', page: page))['state'] == 'linked' ? true : null);
    await expectLater(browser('nearby_state', page: page), refused);
    await expectLater(browser('nearby_link', page: page, args: {'id': device}), refused);
    final expiring = (await browser('link_code', checked: true))['pairing_session'] as String;
    await browser('pairing_open', page: expiring);
    elapsed += const Duration(minutes: 3);
    await expectLater(browser('nearby_list', page: expiring), refused);

    const groupDiscovery = {'group_invites_only': true};
    await browser('pairing_open', args: groupDiscovery);
    expect((await browser('nearby_list', args: groupDiscovery))['devices'], isA<List>());
    await expectLater(browser('nearby_link', args: {...groupDiscovery, 'id': device}), refused);
    await expectLater(browser('nearby_answer', args: {...groupDiscovery, 'ok': true}), refused);
    await expectLater(browser('pairing_close', browser: 'another-session', args: groupDiscovery), refused);
    await browser('pairing_close', args: groupDiscovery);

    Future<Map> direct(String op, Map<String, Object?> args) async => jsonDecode(await handleLine(
      jsonEncode({'id': 2, 'op': op, 'args': args}), dispatcher, handlers: [SharingOps(host)],
    )) as Map;
    final code = (await peer.call('link_code'))['code'] as String;
    final denied = await direct('sharing.link_start', {'code': code});
    expect((denied['error'] as Map)['code'], 'proof_required');
    expect((await direct('sharing.link_start', {'code': code, 'fresh_ok': true}))['ok'], true);
    await until(() => (host.snapshot()['link'] as Map)['state'] == 'done', 'direct link to complete');
    for (final (op, args) in [
      ('sharing.set_kind', {'kind': 'models'}),
      ('sharing.set_item', {'kind': 'models', 'key': 'models/selected.gguf', 'all': ['models/selected.gguf']}),
      ('sharing.set_private', {'notebook': 'private-book'}),
    ]) {
      host.setPrivateIncluded = (_, _) async {};
      final denied = await direct(op, {...args, 'on': true});
      expect((denied['error'] as Map)['code'], 'proof_required', reason: op);
      expect((await direct(op, {...args, 'on': true, 'fresh_ok': true}))['ok'], true, reason: op);
      expect((await direct(op, {...args, 'on': false}))['ok'], true, reason: op);
    }
  }, timeout: const Timeout(Duration(minutes: 2)), skip: skip);

  test('the native FFI refuses inventory roots outside the app startup allowlist', () async {
    final tmp = Directory.systemTemp.createTempSync('group_inventory_allowlist');
    final models = Directory('${tmp.path}/models')..createSync();
    final videos = Directory('${tmp.path}/videos')..createSync();
    final home = Directory('${tmp.path}/home')..createSync();
    final engine = await SyncCore.open({
      ..._noNetwork,
      'dir': '${tmp.path}/sync',
      'reticulum': false,
      'group_exchange': true,
      'group_inventory_roots': {'models': models.path, 'videos': videos.path},
    }, libraryPath: lib);
    addTearDown(() async {
      await engine.close();
      tmp.deleteSync(recursive: true);
    });
    for (final (folder, denied) in [('models', '/etc'), ('videos', home.path), ('videos', models.path)]) {
      await expectLater(
        engine.call('register_circle_root', {'folder': folder, 'path': denied}),
        throwsA(isA<CacheSearchException>()),
        reason: denied,
      );
    }
    expect(await engine.call('register_circle_root', {'folder': 'models', 'path': models.path}), containsPair('ok', true));
  }, skip: skip);

  test('the browser reads native group inventory on a host with no linked peers', () async {
    expect(lib, isNotNull, reason: 'CACHE_CORE_LIB must name libcache_search.so');
    final tmp = Directory.systemTemp.createTempSync('group_inventory_bridge');
    final data = Directory('${tmp.path}/data')..createSync();
    final support = Directory('${data.path}/app/support')..createSync(recursive: true);
    final docs = Directory('${data.path}/app/docs')..createSync(recursive: true);
    const keyName = 'live.key.owm';
    final keyValue = '${DateTime.now().microsecondsSinceEpoch}-${Object().hashCode}';
    final logs = <String>[];
    final store = KeyStore(File('${data.path}/keystore.json'), log: logs.add)..set(keyName, keyValue);
    late ServerSettingsSync settings;
    SharingHost makeHost() {
      final host = SharingHost(
        dataDir: data, supportDir: support, docsDir: docs, libraryPath: lib, log: logs.add,
        engineConfig: {..._noNetwork, 'reticulum': true, 'rns_interfaces': <String, Object?>{}, 'group_exchange': true},
      );
      settings = ServerSettingsSync(
        support: support, running: () => host.running, myId: () => host.myId,
        peers: () => host.peers, askSince: () => host.askSince, keys: store, log: logs.add,
        groupCall: host.groupPreferenceCall,
      );
      host.keyNames = settings.keyNames;
      host.groupPreferenceBrowserCall = settings.groupBrowserCall;
      return host;
    }
    var host = makeHost();
    addTearDown(() async {
      settings.stop();
      await host.stop();
      tmp.deleteSync(recursive: true);
    });
    await host.setUp();
    await settings.start();
    Future<Map> call(String method, [Map<String, Object?> args = const {}, bool checked = false]) async {
      final line = await handleLine(
        jsonEncode({'id': 1, 'op': 'sharing.call', 'args': {'method': method, 'args': args, if (checked) 'fresh_ok': true}}),
        CoreDispatcher(() => throw StateError('sharing requests run through the host')),
        handlers: [SharingOps(host)],
        log: logs.add,
      );
      expect(line.contains(keyValue), isFalse, reason: 'browser replies must exclude key material');
      final reply = jsonDecode(line) as Map;
      if (reply['ok'] != true) {
        final error = reply['error'] as Map;
        throw CacheSearchException(error['code'] as String, error['message'] as String);
      }
      return reply['result'] as Map;
    }
    final group = (await call('group_create', {'name': 'Local test group'}))['group'];
    final otherGroup = (await call('group_create', {'name': 'Other test group'}))['group'];
    expect(
      ((await call('groups'))['groups'] as List).cast<Map>().singleWhere((row) => row['group'] == group)['location']['state'],
      'off',
      reason: 'choosing group items must not enable location sharing',
    );
    final preferences = await call('group_settings_preview', {
      'group': group, 'mode': 'SendMine', 'fields': ['appearance.theme'],
      'key_names': [keyName, 'live.key.not-installed'],
    });
    expect(preferences['enabled'], true);
    expect(preferences['preview_mode'], 'SendMine');
    expect(preferences['fields'], ['appearance.theme']);
    expect(preferences['key_names'], [keyName]);
    expect(preferences['available_key_names'], [keyName]);
    expect((await call('key_names'))['keys'], [{'name': keyName, 'on': <String>[]}]);
    final kinds = (await call('group_share_state', {'group': group}))['kinds'] as List;
    expect(kinds.map((row) => (row as Map)['kind']), unorderedEquals(['library', 'maps', 'models', 'videos', 'notebooks', 'settings', 'api_keys']));
    Map kindRow(Map state, String kind) => (state['kinds'] as List).cast<Map>().singleWhere((row) => row['kind'] == kind);
    for (final kind in ['library', 'maps', 'videos']) {
      final draft = {'group': group, 'kind': kind, 'draft': {'enabled': true}};
      final preview = await call('group_share_preview', draft);
      expect(preview['widening'], true, reason: '$kind preview describes an Add');
      final added = await call('group_share_commit', {...draft, 'preview': preview['preview']}, true);
      expect(kindRow(added, kind)['enabled'], true, reason: '$kind Add commits on the browser path');
      final narrowed = await call('group_share_narrow', {
        'group': group, 'kind': kind, 'draft': {'enabled': false},
      });
      expect(kindRow(narrowed, kind)['enabled'], false, reason: '$kind narrow takes effect on the browser path');
    }
    final settingsDraft = {
      'group': group,
      'kind': 'settings',
      'draft': {'enabled': true, 'settings_mode': 'SendMine', 'settings': ['appearance.theme']},
    };
    final settingsPreview = await call('group_share_preview', settingsDraft);
    expect(settingsPreview['widening'], true, reason: 'browser Settings preview describes an Add');
    final settingsAdded = await call(
      'group_share_commit',
      {...settingsDraft, 'preview': settingsPreview['preview']},
      true,
    );
    expect(kindRow(settingsAdded, 'settings')['settings_mode'], 'SendMine');
    expect(kindRow(settingsAdded, 'settings')['settings'], ['appearance.theme']);
    final settingsNarrowed = await call('group_share_narrow', {
      'group': group,
      'kind': 'settings',
      'draft': {'enabled': false},
    });
    expect(kindRow(settingsNarrowed, 'settings')['enabled'], false, reason: 'Settings narrow takes effect on the browser path');
    final before = await call('group_snapshot');
    expect(before['state'], 'ok');
    expect(before['groups'], contains(containsPair('group', group)));
    final path = '${data.path}/models/model.gguf';
    File(path)
      ..writeAsStringSync('test model bytes')
      ..setLastModifiedSync(DateTime.now().subtract(const Duration(seconds: 10)));
    await call('sync_now');
    final inventory = (await call('group_snapshot'))['inventory'] as List;
    final item = inventory.single as Map;
    expect(item, containsPair('kind', 'models'));
    expect(item, containsPair('active_circles', []));
    expect((await call('group_item_for_path', {'path': path}))['item'], {
      'id': item['id'], 'kind': 'models', 'active_circles': [], 'restored_locally': false,
    });
    final changes = await call('group_changes_since', {'epoch': before['epoch'], 'cursor': before['cursor']});
    expect((changes['changes'] as List).single, allOf(containsPair('id', item['id']), containsPair('type', 'install')));
    expect((await call('group_sync_status', {'group': group}))['members'], isEmpty);
    final status = host.snapshot()['status'] as Map;
    expect(status['peers'], isEmpty);
    expect((status['shares'] as List).map((share) => (share as Map)['id']), isNot(contains('models')));

    final other = File('${data.path}/models/not-selected.gguf')
      ..writeAsStringSync('model outside the group')
      ..setLastModifiedSync(DateTime.now().subtract(const Duration(seconds: 10)));
    await call('sync_now');
    final otherId = ((await call('group_item_for_path', {'path': other.path}))['item'] as Map)['id'];
    final choices = <String, dynamic>{
      'group': group,
      'kind': 'models',
      'draft': {'enabled': true, 'items': {otherId: false}},
    };
    final preview = await call('group_share_preview', choices);
    expect(preview['total_bytes'], 'test model bytes'.length);
    expect(preview['widening'], isTrue);
    final commit = {...choices, 'preview': preview['preview']};
    Future<void> rejects(Future<Map> result, String code) => expectLater(
      result, throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', code)),
    );
    await rejects(call('group_share_state', {'group': ''.padLeft(32, '0')}), 'not_member');
    await rejects(call('group_share_commit', {...commit, 'group': otherGroup}, true), 'stale');
    await expectLater(
      call('group_share_commit', commit),
      throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'proof_required')),
    );
    await expectLater(
      call('group_share_commit', {...commit, 'owner_checked': true}),
      throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'proof_required')),
    );
    await call('group_share_commit', commit, true);
    await expectLater(call('group_share_commit', commit), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'stale')));
    final keyDraft = {
      'group': group, 'kind': 'api_keys', 'draft': {'enabled': true, 'key_names': [keyName]},
    };
    final keys = await call('group_share_preview', keyDraft);
    expect(keys['key_names'], [keyName]);
    await call('group_share_commit', {...keyDraft, 'preview': keys['preview']}, true);
    Map keyRow(Map state) => kindRow(state, 'api_keys');
    expect(keyRow(await call('group_share_state', {'group': group}))['key_names'], [keyName]);
    expect(keyRow(await call('group_share_state', {'group': otherGroup}))['key_names'], isEmpty);
    final off = {'group': group, 'kind': 'api_keys', 'draft': {'enabled': false}};
    final disabled = keyRow(await call('group_share_narrow', off));
    expect(disabled['enabled'], false);
    expect(disabled['key_names'], [keyName]);
    final offPreview = await call('group_share_preview', off);
    expect(offPreview['widening'], false);
    await call('group_share_commit', {...off, 'preview': offPreview['preview']});
    // Re-selecting an excluded file is widening even though this kind is on.
    final more = {...choices, 'draft': {'enabled': true}};
    final morePreview = await call('group_share_preview', more);
    expect(morePreview['widening'], true);
    await expectLater(
      call('group_share_commit', {...more, 'preview': morePreview['preview']}),
      throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'proof_required')),
    );
    settings.stop();
    await host.stop();
    host = makeHost();
    await host.init();
    expect(
      ((await call('groups'))['groups'] as List).cast<Map>().singleWhere((row) => row['group'] == group)['location']['state'],
      'off',
      reason: 'the server restart keeps location off',
    );
    expect((await call('group_item_for_path', {'path': path}))['item'], containsPair('active_circles', [
      {'group': group, 'kind': 'models'},
    ]));
    expect((await call('group_item_for_path', {'path': other.path}))['item'], containsPair('active_circles', []));
    final persistedChoices = await call('group_share_state', {'group': group});
    expect(kindRow(persistedChoices, 'models')['enabled'], true);
    expect(kindRow(persistedChoices, 'api_keys')['key_names'], [keyName]);
    final response = await handleLine(
      jsonEncode({
        'id': 4, 'op': 'sharing.call',
        'args': {'method': 'group_item_for_path', 'args': {'path': other.parent.path}},
      }),
      CoreDispatcher(() => throw StateError('sharing requests run through the host')),
      handlers: [SharingOps(host)],
    );
    expect(jsonDecode(response), {
      'id': 4, 'ok': false,
      'error': {'code': 'contains_group_items', 'message': 'contains_group_items', 'items': [item['id']]},
    });
    final current = (await call('group_share_state', {'group': group}))['kinds'] as List;
    final modelBasis = current.cast<Map>().singleWhere((row) => row['kind'] == 'models');
    final narrowed = await call('group_share_narrow', {
      ...choices,
      'selection_generation': modelBasis['selection_generation'],
      'draft': {'enabled': true, 'items': {item['id']: false, otherId: false}},
    });
    final modelChoices = (narrowed['kinds'] as List).cast<Map>().singleWhere((row) => row['kind'] == 'models');
    expect(modelChoices['enabled'], true);
    expect(modelChoices['item_choices'], containsPair(item['id'], false));
    expect(logs.any((line) => line.contains(keyValue)), isFalse, reason: 'helper logs must exclude key material');
  }, timeout: const Timeout(Duration(minutes: 1)), skip: skip);

  test('the host links with a second engine and the two keep a shared kind the same; a download in progress is never offered', () async {
    expect(lib, isNotNull, reason: 'CACHE_CORE_LIB (and CACHE_REQUIRE_CORE=1) must name libcache_search.so');
    final tmp = Directory.systemTemp.createTempSync('sharing_loopback');
    final net = await _loopback();
    final hosts = <SharingHost>[];
    SyncCore? b;
    try {
      final data = Directory('${tmp.path}/data')..createSync();
      final support = Directory('${data.path}/app/support')..createSync(recursive: true);
      final docs = Directory('${data.path}/app/docs')..createSync(recursive: true);
      File('${data.path}/models/whole.gguf')
        ..createSync(recursive: true)
        ..writeAsBytesSync(List.generate(200000, (i) => i * 7 % 251));
      File('${data.path}/models/half.gguf.part').writeAsStringSync('a download in progress');
      File('${data.path}/models/.hidden').writeAsStringSync('never shared');

      final host = SharingHost(dataDir: data, supportDir: support, docsDir: docs, deviceName: 'Server', libraryPath: lib, engineConfig: net.host);
      hosts.add(host);
      await host.setUp();
      expect(host.snapshot()['running'], true, reason: '${host.snapshot()['error']}');
      await host.setKind('models', true);

      // The second device: a bare engine, sharing the same kind under the same id into its own folder.
      final bDir = Directory('${tmp.path}/b/sync');
      final bModels = Directory('${tmp.path}/b/models')..createSync(recursive: true);
      b = await SyncCore.open({'dir': bDir.path, 'name': 'Phone', ...net.peer}, libraryPath: lib);
      await b.call('share_add', {'id': 'models', 'name': 'Models', 'path': bModels.path});

      // Linked through the host: the second device shows its code, the host's link_start takes it and the snapshot reports it.
      final code = (await b.call('link_code'))['code'] as String;
      final first = await host.invoke('sharing.link_start', {'code': code, 'fresh_ok': true}) as Map;
      expect(first['state'], 'linking');
      await until(() => (host.snapshot()['link'] as Map)['state'] != 'linking', 'the link');
      expect(host.snapshot()['link'], containsPair('state', 'done'));
      expect((host.snapshot()['link'] as Map)['name'], 'Phone');
      await until(() => ((host.snapshot()['status'] as Map)['peers'] as List).isNotEmpty, 'the peer in the status');
      final peers = (host.snapshot()['status'] as Map)['peers'] as List;
      expect((peers.single as Map)['name'], 'Phone');

      await host.invoke('sharing.call', {'method': 'sync_now', 'args': <String, Object?>{}});
      await b.call('sync_now');
      await until(() => File('${bModels.path}/whole.gguf').existsSync() && File('${bModels.path}/whole.gguf').lengthSync() == 200000, 'the model on the second device');
      expect(File('${bModels.path}/whole.gguf').readAsBytesSync(), File('${data.path}/models/whole.gguf').readAsBytesSync());
      // Let another round pass: what must not travel has not.
      await host.invoke('sharing.call', {'method': 'sync_now', 'args': <String, Object?>{}});
      await Future<void>.delayed(const Duration(seconds: 8));
      expect(File('${bModels.path}/half.gguf.part').existsSync(), isFalse, reason: 'a download in progress is excluded');
      expect(File('${bModels.path}/.hidden').existsSync(), isFalse);

      // The host's own settings log share and the always-on indexes share are set up, and the keys cannot be reached from a browser.
      final shares = ((host.snapshot()['status'] as Map)['shares'] as List).map((s) => (s as Map)['id']).toSet();
      expect(shares, containsAll(['models', 'indexes', 'settings', 'bookshelves']));
      await expectLater(host.invoke('sharing.call', {'method': 'take_secrets', 'args': <String, Object?>{}}), throwsA(anything));

      // A restart of the host (the helper restarted): sharing starts again by itself and the link is still there.
      await host.stop();
      final again = SharingHost(dataDir: data, supportDir: support, docsDir: docs, deviceName: 'Server', libraryPath: lib, engineConfig: net.host);
      hosts.add(again);
      await again.init();
      expect(again.snapshot()['running'], true, reason: '${again.snapshot()['error']}');
      expect(((again.snapshot()['status'] as Map)['peers'] as List), hasLength(1));
      expect(((again.snapshot()['status'] as Map)['shares'] as List).map((s) => (s as Map)['id']), contains('models'));
    } finally {
      for (final h in hosts) {
        await h.stop();
      }
      await b?.close();
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  }, timeout: const Timeout(Duration(minutes: 4)), skip: skip);

  test('the identity sticks: a key gone from <data>/sync comes back from <data>/identity-keep (mode 600), so the id and the link stay', () async {
    expect(lib, isNotNull, reason: 'CACHE_CORE_LIB (and CACHE_REQUIRE_CORE=1) must name libcache_search.so');
    final tmp = Directory.systemTemp.createTempSync('sharing_loopback_identity');
    final hosts = <SharingHost>[];
    try {
      final data = Directory('${tmp.path}/data')..createSync();
      final support = Directory('${data.path}/app/support')..createSync(recursive: true);
      final docs = Directory('${data.path}/app/docs')..createSync(recursive: true);
      SharingHost make() {
        final h = SharingHost(dataDir: data, supportDir: support, docsDir: docs, deviceName: 'Server', libraryPath: lib, engineConfig: _noNetwork);
        hosts.add(h);
        return h;
      }

      final host = make();
      await host.setUp();
      expect(host.snapshot()['running'], true, reason: '${host.snapshot()['error']}');
      final id = host.myId;
      expect(id, isNotNull);
      final kept = File('${data.path}/identity-keep/identity.key');
      expect(kept.readAsBytesSync(), File('${data.path}/sync/identity.key').readAsBytesSync());
      final mode = (await Process.run('stat', ['-c', '%a', kept.path])).stdout.toString().trim();
      expect(mode, '600');
      await host.stop();

      File('${data.path}/sync/identity.key').deleteSync();
      final again = make();
      await again.init();
      expect(again.snapshot()['running'], true, reason: '${again.snapshot()['error']}');
      expect(again.myId, id, reason: 'the same device after its key went missing');
      await again.stop();

      // Both gone: only then a new device.
      File('${data.path}/sync/identity.key').deleteSync();
      kept.deleteSync();
      final fresh = make();
      await fresh.init();
      expect(fresh.snapshot()['running'], true, reason: '${fresh.snapshot()['error']}');
      expect(fresh.myId, isNot(id));
      expect(kept.readAsBytesSync(), File('${data.path}/sync/identity.key').readAsBytesSync());
    } finally {
      for (final h in hosts) {
        await h.stop();
      }
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  }, timeout: const Timeout(Duration(minutes: 2)), skip: skip);

  test('a file written again after the other device deleted it beats the delete and reaches the wiped side', () async {
    expect(lib, isNotNull, reason: 'CACHE_CORE_LIB (and CACHE_REQUIRE_CORE=1) must name libcache_search.so');
    final tmp = Directory.systemTemp.createTempSync('sharing_loopback_rewrite');
    final net = await _loopback();
    final hosts = <SharingHost>[];
    SyncCore? b;
    try {
      final data = Directory('${tmp.path}/data')..createSync();
      final support = Directory('${data.path}/app/support')..createSync(recursive: true);
      final docs = Directory('${data.path}/app/docs')..createSync(recursive: true);
      final note = File('${data.path}/models/note.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('first version\n');
      final host = SharingHost(dataDir: data, supportDir: support, docsDir: docs, deviceName: 'Server', libraryPath: lib, engineConfig: net.host);
      hosts.add(host);
      await host.setUp();
      expect(host.snapshot()['running'], true, reason: '${host.snapshot()['error']}');
      await host.setKind('models', true);
      final bDir = Directory('${tmp.path}/b/sync');
      final bModels = Directory('${tmp.path}/b/models')..createSync(recursive: true);
      b = await SyncCore.open({'dir': bDir.path, 'name': 'Phone', ...net.peer}, libraryPath: lib);
      await b.call('share_add', {'id': 'models', 'name': 'Models', 'path': bModels.path});
      final code = (await b.call('link_code'))['code'] as String;
      await host.invoke('sharing.link_start', {'code': code, 'fresh_ok': true});
      await until(() => (host.snapshot()['link'] as Map)['state'] != 'linking', 'the link');
      final onB = File('${bModels.path}/note.md');
      Future<void> round() async {
        await host.invoke('sharing.call', {'method': 'sync_now', 'args': <String, Object?>{}});
        await b!.call('sync_now');
      }

      Future<void> roundsUntil(bool Function() ok, String what) async {
        final end = DateTime.now().add(const Duration(seconds: 90));
        while (!ok()) {
          if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
          await round();
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }

      await roundsUntil(() => onB.existsSync(), 'the note on the second device');
      // The note goes missing on the host (a wiped folder), and the delete reaches the second device.
      note.deleteSync();
      await roundsUntil(() => !onB.existsSync(), 'the delete on the second device');
      // The host writes it again (what Cache does when a file is missing and no delete marker exists): it reaches the wiped side.
      note.writeAsStringSync('written again\n');
      await roundsUntil(() => onB.existsSync() && onB.readAsStringSync() == 'written again\n', 'the note written again on the second device');
      await round();
      await Future<void>.delayed(const Duration(seconds: 6));
      expect(note.existsSync(), isTrue, reason: 'and the delete does not come back to the host');
      expect(onB.readAsStringSync(), 'written again\n');
    } finally {
      for (final h in hosts) {
        await h.stop();
      }
      await b?.close();
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  }, timeout: const Timeout(Duration(minutes: 4)), skip: skip);

  test('the Bookshelves log: the server\'s own log stays whole and its own while a Match device syncs, the other device\'s log arrives beside it, and a restored older copy on the other side never replaces it', () async {
    expect(lib, isNotNull, reason: 'CACHE_CORE_LIB (and CACHE_REQUIRE_CORE=1) must name libcache_search.so');
    final tmp = Directory.systemTemp.createTempSync('sharing_loopback_log');
    final net = await _loopback();
    final hosts = <SharingHost>[];
    SyncCore? b;
    try {
      final data = Directory('${tmp.path}/data')..createSync();
      final support = Directory('${data.path}/app/support')..createSync(recursive: true);
      final docs = Directory('${data.path}/app/docs')..createSync(recursive: true);
      final host = SharingHost(dataDir: data, supportDir: support, docsDir: docs, deviceName: 'Server', libraryPath: lib, engineConfig: net.host);
      hosts.add(host);
      await host.setUp();
      expect(host.snapshot()['running'], true, reason: '${host.snapshot()['error']}');
      final serverId = (host.snapshot()['status'] as Map)['id'] as String;
      final serverLog = File('${data.path}/bookshelves/log/$serverId.jsonl');
      final lines = <String>[for (var i = 0; i < 5; i++) '{"ev":"place","n":$i}'];
      serverLog.createSync(recursive: true);
      serverLog.writeAsStringSync('${lines.join('\n')}\n', flush: true);

      // The second device: a phone's Bookshelves folder with its own log, shared under the same id.
      final bBook = Directory('${tmp.path}/b/bookshelves')..createSync(recursive: true);
      b = await SyncCore.open({'dir': '${tmp.path}/b/sync', 'name': 'Phone', ...net.peer}, libraryPath: lib);
      final phoneId = (await b.call('status'))['id'] as String;
      final phoneLogText = '${[for (var i = 0; i < 3; i++) '{"ev":"title","n":$i}'].join('\n')}\n';
      File('${bBook.path}/log/$phoneId.jsonl')
        ..createSync(recursive: true)
        ..writeAsStringSync(phoneLogText, flush: true);
      await b.call('share_add', {'id': 'bookshelves', 'name': 'Bookshelves', 'path': bBook.path});

      final code = (await b.call('link_code'))['code'] as String;
      await host.invoke('sharing.link_start', {'code': code, 'fresh_ok': true});
      await until(() => (host.snapshot()['link'] as Map)['state'] != 'linking', 'the link');
      expect(host.snapshot()['link'], containsPair('state', 'done'));
      await until(() => ((host.snapshot()['status'] as Map)['peers'] as List).isNotEmpty, 'the peer in the status');
      // A new link starts Off; the Bookshelves log goes to Match devices only.
      final peerOnServer = ((host.snapshot()['status'] as Map)['peers'] as List).map((p) => (p as Map)['id'] as String).single;
      await host.invoke('sharing.call', {'method': 'set_link', 'args': {'peer': peerOnServer, 'link': {'mode': 'match'}}, 'fresh_ok': true});
      final peerOnPhone = (((await b.call('status'))['peers']) as List).map((p) => (p as Map)['id'] as String).single;
      await b.call('set_link', {'peer': peerOnPhone, 'link': {'mode': 'match'}});

      Future<void> syncBoth() async {
        await host.invoke('sharing.call', {'method': 'sync_now', 'args': <String, Object?>{}});
        await b!.call('sync_now');
      }

      final phoneCopyOfServer = File('${bBook.path}/log/$serverId.jsonl');
      final serverCopyOfPhone = File('${data.path}/bookshelves/log/$phoneId.jsonl');

      // The server appends to its own log (one whole line at a time, as the Rust writer does) while the engines keep syncing.
      final seen = <String>[];
      for (var i = 5; i < 45; i++) {
        final line = '{"ev":"place","n":$i}';
        lines.add(line);
        serverLog.writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
        if (i % 5 == 0) await syncBoth();
        if (phoneCopyOfServer.existsSync()) seen.add(phoneCopyOfServer.readAsStringSync());
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
      final whole = '${lines.join('\n')}\n';
      final end = DateTime.now().add(const Duration(seconds: 120));
      while (!(phoneCopyOfServer.existsSync() && phoneCopyOfServer.readAsStringSync() == whole && serverCopyOfPhone.existsSync())) {
        if (DateTime.now().isAfter(end)) fail('timed out waiting for both logs on both devices');
        await syncBoth();
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      // Everything the other device saw of the server's log was a whole-line start of it.
      for (final s in [...seen, phoneCopyOfServer.readAsStringSync()]) {
        expect(whole.startsWith(s), isTrue, reason: 'a partial or foreign copy was offered: $s');
        expect(s.isEmpty || s.endsWith('\n'), isTrue, reason: 'a half line reached the other device');
      }

      // The server's file: every line intact, in order, only the server's.
      expect(serverLog.readAsLinesSync(), lines);
      expect(serverCopyOfPhone.readAsStringSync(), phoneLogText, reason: 'the phone\'s log arrives as log/<its id>.jsonl');
      expect(File('${bBook.path}/log/$phoneId.jsonl').readAsStringSync(), phoneLogText);
      final names = Directory('${data.path}/bookshelves/log').listSync().map((e) => e.uri.pathSegments.last).toSet();
      expect(names, {'$serverId.jsonl', '$phoneId.jsonl'}, reason: 'no conflict copy, nothing else');

      // Open question 6: the other side holds a restored, older copy of the server's own log (a backup put back). The server's own
      // log is never replaced by it, and no conflict copy appears beside it.
      final older = '${lines.take(12).join('\n')}\n';
      phoneCopyOfServer.writeAsStringSync(older, flush: true);
      for (var i = 0; i < 6; i++) {
        await syncBoth();
        await Future<void>.delayed(const Duration(seconds: 4));
      }
      expect(serverLog.readAsStringSync(), whole, reason: 'the server\'s own log was replaced by the other device\'s older copy');
      expect(Directory('${data.path}/bookshelves/log').listSync().map((e) => e.uri.pathSegments.last).toSet(), {'$serverId.jsonl', '$phoneId.jsonl'});
    } finally {
      for (final h in hosts) {
        await h.stop();
      }
      await b?.close();
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  }, timeout: const Timeout(Duration(minutes: 6)), skip: skip);

  test('settings: a phone-like device\'s event lands in the server\'s file, and a browser-style write of a server file arrives as a line on the other side', () async {
    expect(lib, isNotNull, reason: 'CACHE_CORE_LIB (and CACHE_REQUIRE_CORE=1) must name libcache_search.so');
    final tmp = Directory.systemTemp.createTempSync('sharing_loopback_settings');
    final net = await _loopback();
    final hosts = <SharingHost>[];
    ServerSettingsSync? sync;
    SyncCore? b;
    try {
      final data = Directory('${tmp.path}/data')..createSync();
      final support = Directory('${data.path}/app/support')..createSync(recursive: true);
      final docs = Directory('${data.path}/app/docs')..createSync(recursive: true);
      final host = SharingHost(dataDir: data, supportDir: support, docsDir: docs, deviceName: 'Server', libraryPath: lib, engineConfig: net.host);
      hosts.add(host);
      await host.setUp();
      expect(host.snapshot()['running'], true, reason: '${host.snapshot()['error']}');
      final serverId = (host.snapshot()['status'] as Map)['id'] as String;
      sync = ServerSettingsSync(
        support: support,
        running: () => host.running,
        myId: () => host.myId,
        peers: () => host.peers,
        askSince: () => host.askSince,
        every: const Duration(seconds: 2),
      );
      host.onShareChanged = (ids) => sync!.shareChanged(ids);
      await sync.start();

      final bSettings = Directory('${tmp.path}/b/settings-sync')..createSync(recursive: true);
      b = await SyncCore.open({'dir': '${tmp.path}/b/sync', 'name': 'Phone', ...net.peer}, libraryPath: lib);
      final phoneId = (await b.call('status'))['id'] as String;
      await b.call('share_add', {'id': 'settings', 'name': 'Settings', 'path': bSettings.path});
      final code = (await b.call('link_code'))['code'] as String;
      await host.invoke('sharing.link_start', {'code': code, 'fresh_ok': true});
      await until(() => (host.snapshot()['link'] as Map)['state'] != 'linking', 'the link');
      await until(() => ((host.snapshot()['status'] as Map)['peers'] as List).isNotEmpty, 'the peer in the status');
      final peerOnServer = ((host.snapshot()['status'] as Map)['peers'] as List).map((p) => (p as Map)['id'] as String).single;
      await host.invoke('sharing.call', {'method': 'set_link', 'args': {'peer': peerOnServer, 'link': {'mode': 'match'}}, 'fresh_ok': true});
      final peerOnPhone = (((await b.call('status'))['peers']) as List).map((p) => (p as Map)['id'] as String).single;
      await b.call('set_link', {'peer': peerOnPhone, 'link': {'mode': 'match'}});

      Future<void> syncBoth() async {
        await host.invoke('sharing.call', {'method': 'sync_now', 'args': <String, Object?>{}});
        await b!.call('sync_now');
      }

      // The phone-like side appends a settings event to its own log; it syncs; the server's file shows the value.
      await SettingsLog(dir: bSettings.path, device: phoneId)
          .append(SettingsEvent(at: DateTime.now().millisecondsSinceEpoch, dev: phoneId, key: 'appearance.theme', value: 'light'));
      final settingsFile = File('${support.path}/settings.json');
      final end = DateTime.now().add(const Duration(seconds: 120));
      while (!(settingsFile.existsSync() && settingsFile.readAsStringSync().contains('"light"'))) {
        if (DateTime.now().isAfter(end)) fail('timed out waiting for the setting in the server\'s file');
        await syncBoth();
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      expect(sync.applied, 1);

      // A browser writes a server file (fs.write), the host is told: a line in the server's own log arrives on the other side.
      File('${support.path}/layout.json').writeAsStringSync('{"pinned":["ask","library"]}');
      await sync.fileChanged('layout.json');
      final serverLogOnPhone = File('${bSettings.path}/log/$serverId.jsonl');
      final end2 = DateTime.now().add(const Duration(seconds: 120));
      while (!(serverLogOnPhone.existsSync() && serverLogOnPhone.readAsStringSync().contains('home.bar'))) {
        if (DateTime.now().isAfter(end2)) fail('timed out waiting for the server\'s line on the other side');
        await syncBoth();
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      final evs = [for (final l in serverLogOnPhone.readAsLinesSync()) SettingsEvent.fromLine(l)!];
      expect(evs.where((e) => e.key == 'home.bar').single.value, ['ask', 'library']);
      expect(evs.every((e) => e.dev == serverId), isTrue);
      expect(evs.where((e) => e.key == 'appearance.theme'), isEmpty, reason: 'what the host applied did not echo back');
    } finally {
      sync?.stop();
      for (final h in hosts) {
        await h.stop();
      }
      await b?.close();
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  }, timeout: const Timeout(Duration(minutes: 6)), skip: skip);

  test('keys: a key ticked on the server arrives on the other side, and a key from the other side lands in the server\'s keystore file', () async {
    expect(lib, isNotNull, reason: 'CACHE_CORE_LIB (and CACHE_REQUIRE_CORE=1) must name libcache_search.so');
    final tmp = Directory.systemTemp.createTempSync('sharing_loopback_keys');
    final net = await _loopback();
    final hosts = <SharingHost>[];
    ServerSettingsSync? sync;
    SyncCore? b;
    try {
      final data = Directory('${tmp.path}/data')..createSync();
      final support = Directory('${data.path}/app/support')..createSync(recursive: true);
      final docs = Directory('${data.path}/app/docs')..createSync(recursive: true);
      final host = SharingHost(dataDir: data, supportDir: support, docsDir: docs, deviceName: 'Server', libraryPath: lib, engineConfig: net.host);
      hosts.add(host);
      await host.setUp();
      expect(host.snapshot()['running'], true, reason: '${host.snapshot()['error']}');
      final keystoreFile = File('${data.path}/keystore.json');
      final store = KeyStore(keystoreFile);
      store.set('live.key.owm', 'SERVER-OWM-KEY');
      final logs = <String>[];
      sync = ServerSettingsSync(
        support: support,
        running: () => host.running,
        myId: () => host.myId,
        peers: () => host.peers,
        askSince: () => host.askSince,
        every: const Duration(seconds: 2),
        log: logs.add,
        keys: store,
        setSecrets: host.setSecrets,
        takeSecrets: host.takeSecrets,
      );
      host.onShareChanged = (ids) => sync!.shareChanged(ids);
      await sync.start();

      b = await SyncCore.open({'dir': '${tmp.path}/b/sync', 'name': 'Phone', ...net.peer}, libraryPath: lib);
      final code = (await b.call('link_code'))['code'] as String;
      await host.invoke('sharing.link_start', {'code': code, 'fresh_ok': true});
      await until(() => (host.snapshot()['link'] as Map)['state'] != 'linking', 'the link');
      await until(() => ((host.snapshot()['status'] as Map)['peers'] as List).isNotEmpty, 'the peer in the status');
      final peerOnServer = ((host.snapshot()['status'] as Map)['peers'] as List).map((p) => (p as Map)['id'] as String).single;
      await host.invoke('sharing.call', {'method': 'set_link', 'args': {'peer': peerOnServer, 'link': {'mode': 'match'}}, 'fresh_ok': true});
      final phoneStatus = await b.call('status');
      final peerOnPhone = (phoneStatus['peers'] as List).map((p) => (p as Map)['id'] as String).single;
      await b.call('set_link', {'peer': peerOnPhone, 'link': {'mode': 'match'}});

      Future<void> syncBoth() async {
        await host.invoke('sharing.call', {'method': 'sync_now', 'args': <String, Object?>{}});
        await b!.call('sync_now');
      }

      // server to phone: ticked on the server, the phone's take_secrets hands it over
      await sync.setKeyOn(peerOnServer, 'live.key.owm', true);
      Map<String, dynamic> taken = {};
      final end = DateTime.now().add(const Duration(seconds: 120));
      while (taken.isEmpty) {
        if (DateTime.now().isAfter(end)) fail('timed out waiting for the key on the other side');
        await syncBoth();
        final got = (await b.call('take_secrets'))['secrets'];
        if (got is Map && got.isNotEmpty) taken = got.cast<String, dynamic>();
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      expect((taken[peerOnPhone] as Map)['live.key.owm'], 'SERVER-OWM-KEY');

      // phone to server: the phone gives a key and a name the server does not keep; the keystore file gets the first only
      await b.call('set_secrets', {'peer': peerOnPhone, 'secrets': {'search.kagi.key': 'PHONE-KAGI-KEY', 'app.pin': 'NOT-A-SYNCED-KEY'}});
      final end2 = DateTime.now().add(const Duration(seconds: 120));
      while (store.get('search.kagi.key') == null) {
        if (DateTime.now().isAfter(end2)) fail('timed out waiting for the key in the server\'s keystore');
        await syncBoth();
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      final onDisk = KeyStore(keystoreFile);
      expect(onDisk.get('search.kagi.key'), 'PHONE-KAGI-KEY');
      expect(onDisk.get('app.pin'), isNull);
      expect(logs.where((l) => l.contains('app.pin')), isNotEmpty);
      expect(logs.join('\n'), isNot(contains('PHONE-KAGI-KEY')));
      expect(logs.join('\n'), isNot(contains('SERVER-OWM-KEY')));
    } finally {
      sync?.stop();
      for (final h in hosts) {
        await h.stop();
      }
      await b?.close();
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  }, timeout: const Timeout(Duration(minutes: 6)), skip: skip);
}
