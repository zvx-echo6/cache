import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../../app/test/support/group_preferences_rig.dart';
import '../../../app/lib/sharing/settings_log.dart';
import '../../../packages/cache_search/lib/src/errors.dart';
import '../bin/keystore.dart';
import '../bin/server_settings_sync.dart';
import '../bin/sharing_host.dart';

const keyName = 'search.kagi.key';
const beforeKey =
    'e8-test-fixture-'
    'server-old-key';
const afterKey =
    'e8-test-fixture-'
    'server-new-key';
const untickedKey =
    'e8-test-fixture-'
    'server-unticked-key';

void main() {
  late Directory root;
  late Directory support;
  late GroupPreferencesRig bridge;
  late KeyStore store;
  late ServerSettingsSync server;
  late File keyFile;
  final logs = <String>[];
  final appliedKeys = <String>[];
  final linkOffers = <Map<String, String>>[];
  final linkedInbox = <String, Map<String, String>>{};
  final peers = <Map<String, dynamic>>[
    {
      'id': 'linked',
      'linked': 1,
      'link': {'mode': 'match'},
    },
  ];
  File file(String path) => File('${support.path}/$path');
  void writeSettings(String theme) =>
      file('settings.json').writeAsStringSync(jsonEncode({'theme': theme}));

  ServerSettingsSync newServer() => ServerSettingsSync(
    support: support,
    running: () => true,
    myId: () => 'linux',
    peers: () => peers,
    askSince: () => null,
    now: () => DateTime.fromMillisecondsSinceEpoch(bridge.now),
    keys: store,
    log: logs.add,
    groupCall: bridge.call,
    onGroupKeyChanged: appliedKeys.add,
    setSecrets: (_, keys) async => linkOffers.add({...keys}),
    takeSecrets: () async {
      final batch = {...linkedInbox};
      linkedInbox.clear();
      return batch;
    },
  );

  setUp(() {
    root = Directory.systemTemp.createTempSync('e8-helper-');
    support = Directory('${root.path}/support')..createSync();
    keyFile = File('${root.path}/keystore.json');
    bridge = GroupPreferencesRig('linux');
    store = KeyStore(
      keyFile,
      log: logs.add,
      trackGroupKeys: true,
      now: () => DateTime.fromMillisecondsSinceEpoch(bridge.now),
    );
    logs.clear();
    appliedKeys.clear();
    linkOffers.clear();
    linkedInbox.clear();
    server = newServer();
  });
  tearDown(() {
    server.stop();
    root.deleteSync(recursive: true);
  });

  test(
    'E8 fix a Linked setting publishes to the group at its edit time',
    () async {
      const field = 'appearance.theme';
      writeSettings('dark');
      await server.start();
      await server.tick();
      bridge.now = 500;
      final log = file('settings-sync/log/linked.jsonl')
        ..createSync(recursive: true);
      log.writeAsStringSync(
        '${const SettingsEvent(at: 400, dev: 'linked', key: field, value: 'light').toLine()}\n',
      );
      await server.tick();
      expect(
        jsonDecode(file('settings.json').readAsStringSync())['theme'],
        'light',
      );
      expect(bridge.events[field]['value'], 'light');
      expect(bridge.events[field]['revision'], 400);
    },
  );

  test('E8 fix an already ticked key updates after Linked receipt', () async {
    store.set(keyName, beforeKey);
    bridge.keyNames = {keyName};
    await server.start();
    await server.tick();
    expect(bridge.offeredKeys, [keyName]);
    bridge.now = 400;
    linkedInbox['linked'] = {keyName: afterKey};
    await server.tick();
    expect(store.get(keyName) == afterKey, isTrue);
    expect(bridge.offeredKeys, [keyName]);
    expect(bridge.projected['keys'][keyName]['value'] == afterKey, isTrue);
  });

  test(
    'E8 fix an older keystore rewrite preserves held values and journal',
    () async {
      store.set(keyName, beforeKey);
      await server.start();
      final id = bridge.offer(keyName, afterKey, 300, key: true);
      await server.tick();
      expect(bridge.recovery, hasLength(1));
      expect(store.readGroupPrivate('state') != null, isTrue);
      server.stop();
      keyFile.writeAsStringSync(
        jsonEncode({
          'v': 1,
          'keys': {keyName: afterKey},
        }),
      );
      store = KeyStore(keyFile, trackGroupKeys: true);
      server = newServer();
      await server.start();
      final journalSurvived = store.readGroupPrivate('state') != null;
      final result = await server.groupBrowserCall(
        'group_key_recovery_restore',
        {'id': id},
      );
      expect(result['ok'], isTrue);
      expect(journalSurvived, isTrue);
      expect(store.get(keyName) == beforeKey, isTrue);
      if (!Platform.isWindows) {
        expect(
          File('${keyFile.path}.group-keys').statSync().mode & 0x1ff,
          0x180,
        );
      }
    },
  );

  test(
    'E8 fix orphaned vault slots expire under the normal retention',
    () async {
      const slot = 'held.orphan';
      store.writeGroupPrivate(slot, beforeKey);
      await server.start();
      await server.tick();
      expect(store.readGroupPrivate(slot) != null, isTrue);
      bridge.now += const Duration(days: 31).inMilliseconds;
      await server.tick();
      expect(store.readGroupPrivate(slot) == null, isTrue);
    },
  );

  test(
    'the headless helper seeds, applies the newest group setting and keeps the Linked log independent',
    () async {
      writeSettings('dark');
      await server.start();
      await server.tick();
      expect(bridge.events['appearance.theme']['value'], 'dark');
      final revision = bridge.events['appearance.theme']['revision'];
      bridge.offer('appearance.theme', 'light', 800, from: 'A');
      bridge.offer('appearance.theme', 'dark', 600, from: 'B');
      bridge.offer('appearance.theme', 'parchment', 1000, from: 'C');
      bridge.offer('alerts.pop_up', 'all', 1001, from: 'C');
      await server.tick();
      expect(
        jsonDecode(file('settings.json').readAsStringSync())['theme'],
        'parchment',
      );
      expect(server.applied, 1);
      await server.fileChanged('settings.json');
      await server.tick();
      final linked = file('settings-sync/log/linux.jsonl').readAsLinesSync();
      expect(SettingsEvent.fromLine(linked.single)?.value, 'parchment');
      expect(bridge.events['appearance.theme']['revision'], revision);
      expect(bridge.events['appearance.theme']['value'], 'dark');
      expect(peers.single['link'], {'mode': 'match'});
      bridge.mode = 'SendMine';
      bridge.offer('appearance.theme', 'light', 1500);
      await server.tick();
      expect(
        jsonDecode(file('settings.json').readAsStringSync())['theme'],
        'parchment',
      );
    },
  );

  test(
    'the host keystore retains a replaced group key privately and the browser can restore it by ID',
    () async {
      store.set(keyName, beforeKey);
      bridge.keyNames = {keyName};
      await server.start();
      await server.setKeyOn('linked', keyName, true);
      await server.tick();
      expect(bridge.offeredKeys, [keyName]);
      bridge.now = 150;
      store.set('live.key.not-ticked', untickedKey);
      await server.tick();
      expect(bridge.offeredKeys, [keyName]);
      bridge.now = 300;
      bridge.offer(keyName, afterKey, 260, key: true);
      await server.tick();
      expect(store.get(keyName) == afterKey, isTrue);
      expect(appliedKeys, [keyName]);
      final rows = await server.groupBrowserCall('group_key_recovery_list', {});
      final held = (rows['items'] as List).single as Map;
      expect(held['title'], keyName);
      expect(store.names(), [keyName, 'live.key.not-ticked']..sort());
      expect(
        () => store.handle('keys.get', {'name': keyName}),
        throwsA(isA<CacheSearchException>()),
      );
      expect(
        store.handle('keys.get', {'name': 'held.${held['id']}.user'}),
        isNull,
      );
      final safe = [
        await server.groupBrowserCall('group_settings_preview', {
          'group': GroupPreferencesRig.group,
        }),
        rows,
        logs,
        bridge.logs,
        store.names(),
        server.keyNames(),
      ];
      for (final line in support.listSync(recursive: true).whereType<File>()) {
        safe.add(line.readAsStringSync());
      }
      for (final value in [beforeKey, afterKey, untickedKey]) {
        expect(
          jsonEncode(safe).contains(value),
          isFalse,
          reason: 'a key escaped the private keystore',
        );
      }
      await server.tick();
      expect(
        bridge.offeredKeys,
        isEmpty,
        reason: 'the receiving host does not echo the replacement',
      );
      expect(
        linkOffers.last.containsKey(keyName),
        isFalse,
        reason:
            'a group replacement does not silently expand the existing link',
      );
      expect(
        server.keyOn('linked', keyName),
        isTrue,
        reason: 'the existing Linked tick is unchanged',
      );
      server.stop();
      bridge.now = 450;
      store = KeyStore(
        keyFile,
        trackGroupKeys: true,
        now: () => DateTime.fromMillisecondsSinceEpoch(bridge.now),
      );
      server = newServer();
      await server.start();
      final restored = await server.groupBrowserCall(
        'group_key_recovery_restore',
        {'id': held['id']},
      );
      expect(restored['ok'], isTrue);
      expect(store.get(keyName) == beforeKey, isTrue);
      expect(bridge.recovery, hasLength(1));
    },
  );

  test(
    'a browser cannot call the group transport or sink methods even with forged arguments',
    () async {
      final host = SharingHost(
        dataDir: root,
        supportDir: support,
        docsDir: root,
        deviceName: 'fixture',
        libraryPath: 'fixture',
      );
      for (final method in [
        'group_preference_publish',
        'group_preference_inbox',
        'group_preference_hold',
        'group_preference_hold_local',
        'group_preference_hold_ids',
        'group_preference_hold_commit',
      ]) {
        await expectLater(
          host.call(method, {'trusted': true, 'keys': true}),
          throwsA(
            isA<CacheSearchException>().having(
              (e) => e.code,
              'code',
              'forbidden',
            ),
          ),
        );
      }
      expect(
        SharingHost.browserMethods,
        containsAll([
          'group_settings_preview',
          'group_key_recovery_list',
          'group_key_recovery_restore',
          'group_key_recovery_purge',
        ]),
      );
    },
  );

  test(
    'switching the feature off keeps the helper on the existing Linked path',
    () async {
      bridge.enabled = false;
      writeSettings('dark');
      await server.start();
      bridge.offer('appearance.theme', 'light', 999);
      await server.tick();
      expect(
        jsonDecode(file('settings.json').readAsStringSync())['theme'],
        'dark',
      );
      expect(bridge.calls, ['group_preference_status']);
      expect(file('.group-preferences/state.json').existsSync(), isFalse);
    },
  );
}
