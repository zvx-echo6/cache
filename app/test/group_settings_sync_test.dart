import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/settings/app_settings.dart';
import 'package:cache/notebook/notebook_model.dart';
import 'package:cache/notebook/sync/group_notebook_state.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/sharing/group_place_references.dart';
import 'package:cache/sharing/group_settings_sync.dart';
import 'package:cache/sharing/settings_sync.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache/sharing/synced_settings.dart';
import 'package:cache/video/token_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'browse/fakes.dart';
import 'support/group_preferences_rig.dart';
import 'support/sync_fake.dart';

const theme = 'appearance.theme';
const watched = 'weather.watch_places';
const shortcuts = 'home.shortcuts';
const keyName = 'search.kagi.key';
const oldValue =
    'e8-test-fixture-'
    'app-old-key';
const newValue =
    'e8-test-fixture-'
    'app-new-key';
const laterValue =
    'e8-test-fixture-'
    'app-later-key';
const revokedValue =
    'e8-test-fixture-'
    'app-revoked-key';

class _Device {
  _Device(
    String writer,
    Directory root, {
    String mode = 'Match',
    String current = 'dark',
  }) {
    bridge = GroupPreferencesRig(writer)..mode = mode;
    settings = {theme: current, watched: <String>[]};
    path = '${root.path}/$writer/preferences.json';
    restart();
  }
  late final GroupPreferencesRig bridge;
  late final Map<String, Object?> settings;
  late final String path;
  late GroupSettingsSync sync;
  final keys = <String, String>{};
  final private = <String, String>{};
  final placeKeys = {
    for (final id in ['one', 'two', 'place', 'some-place']) id: id,
  };
  final output = <String>[];
  int applied = 0;
  bool failAfterWrite = false;
  bool failVaultRead = false;
  int? Function(String)? modifiedAt;

  void restart() {
    sync = GroupSettingsSync(
      call: bridge.call,
      fields: {theme, watched, shortcuts},
      read: (name) async =>
          settings.containsKey(name) ? canonical(settings[name]) : null,
      write: (name, value, _, _) async {
        settings[name] = value;
        applied++;
        return true;
      },
      statePath: () async => path,
      retentionDays: () => 30,
      now: () => DateTime.fromMillisecondsSinceEpoch(bridge.now),
      log: output.add,
      placeReferences: (group) async =>
          GroupPlaceReferences(placeKeys, generation: 'fixture-places'),
      vault: GroupKeyVault(
        names: () => keys.keys,
        read: (name) async {
          if (failVaultRead) throw StateError('fixture vault unavailable');
          return keys[name];
        },
        write: (name, value, expected, {current}) async {
          if ((current != null && !await current()) || keys[name] != expected) {
            return false;
          }
          if (value == null) {
            keys.remove(name);
          } else {
            keys[name] = value;
          }
          if (failAfterWrite) {
            throw StateError('fixture interrupted after secure storage write');
          }
          return true;
        },
        readPrivate: (id) async => private[id],
        writePrivate: (id, value) async => private[id] = value,
        deletePrivate: (id) async => private.remove(id),
        heldSlots: () async => private.keys,
        modifiedAt: (name) => modifiedAt?.call(name),
      ),
    );
  }
}

class _Core extends FakeSync {
  _Core(this.bridge) {
    id = bridge.writer;
  }

  final GroupPreferencesRig bridge;

  @override
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, Object?> args = const {},
  ]) {
    if (method.startsWith('group_preference_') ||
        method == 'group_settings_preview') {
      return bridge.call(method, args.cast<String, dynamic>());
    }
    return super.call(method, args);
  }
}

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('e8-app-'));
  tearDown(() => root.deleteSync(recursive: true));

  test(
    'E8 residual F1 app edits keep their date while Groups is off',
    () async {
      final d = _Device('dated-app', root);
      final storage = GroupTrackedTokenStore(MemoryTokenStore());
      d.bridge.groupsOn = false;
      final before = DateTime.now().millisecondsSinceEpoch;
      await storage.write(keyName, newValue);
      final stamp = await storage.modifiedAt(keyName);
      d.modifiedAt = (_) => stamp;
      d.keys[keyName] = (await storage.read(keyName))!;
      await d.sync.tick();
      d.bridge.groupsOn = true;
      d.bridge.now = before + 100;
      d.bridge.keyNames = {keyName};
      d.bridge.offer(keyName, oldValue, before - 3600000, key: true);
      await d.sync.tick();
      expect(d.keys[keyName] == newValue, isTrue);
      expect(
        d.bridge.projected['keys'][keyName]['revision'],
        greaterThanOrEqualTo(before),
      );
      expect(d.bridge.recovery, isEmpty);
    },
  );

  test(
    'E8 residual F4 an unreadable vault leaves the projection intact',
    () async {
      final d = _Device('projection', root);
      d.bridge.keyNames = {keyName};
      d.keys[keyName] = oldValue;
      await d.sync.tick();
      final publications = d.bridge.calls
          .where((method) => method == 'group_preference_publish')
          .length;
      d.failVaultRead = true;
      await d.sync.tick();
      expect(
        d.bridge.calls.where((method) => method == 'group_preference_publish'),
        hasLength(publications),
      );
      expect(d.bridge.offeredKeys, [keyName]);
      d.failVaultRead = false;
      await d.sync.tick();
      expect(d.bridge.offeredKeys, [keyName]);
    },
  );

  test(
    'E8 residual F6 skipped settings are acknowledged before taking resumes',
    () async {
      final d = _Device('receive-policy', root, mode: 'SendMine');
      d.bridge.offer(theme, 'light', 400, from: 'z-writer');
      await d.sync.tick();
      expect(d.bridge.inbox, isEmpty);
      await d.sync.tick();
      expect(d.bridge.inbox, isEmpty);
      expect(d.settings[theme], 'dark');
      d.bridge.mode = 'Match';
      d.bridge.offer(theme, 'light', 400, from: 'z-writer');
      await d.sync.tick();
      expect(d.settings[theme], 'light');
    },
  );

  test(
    'E8 residual F9 a Linked tick while Groups is off writes no journal',
    () async {
      final d = _Device('paused-link-choice', root);
      d.bridge.offer(keyName, oldValue, 300, key: true);
      await d.sync.tick();
      final journal = d.private['state'];
      d.bridge.groupsOn = false;
      await d.sync.allowLinkedKeys('linked', [keyName]);
      expect(d.private['state'] == journal, isTrue);
    },
  );

  test('E8 fix acknowledges every stale scalar in the same round', () async {
    final d = _Device('acks', root);
    await d.sync.tick();
    d.bridge.offer(theme, 'light', 300, from: 'newer');
    d.bridge.offer(theme, 'other', 200, from: 'older');
    await d.sync.tick();
    expect(d.settings[theme], 'light');
    expect(d.bridge.inbox, isEmpty, reason: 'both writer cursors advanced');
    await d.sync.tick();
    expect(d.applied, 1);
  });

  test('E8 fix a lost catalogue hold does not stall the next tick', () async {
    final d = _Device('lost-at-commit', root);
    d.keys[keyName] = oldValue;
    await d.sync.tick();
    final id = d.bridge.offer(keyName, newValue, 300, key: true);
    d.failAfterWrite = true;
    await d.sync.tick();
    expect(d.keys[keyName] == newValue, isTrue);
    d.bridge.holds.remove(id);
    d.restart();
    d.failAfterWrite = false;
    d.bridge.offer(theme, 'light', 400);
    await d.sync.tick();
    expect(d.settings[theme], 'light');
    expect(d.bridge.recovery, isEmpty);
    expect(d.output.any((line) => line.contains(keyName)), isTrue);
  });

  test('E8 fix a missing vault hold clears the dead recovery row', () async {
    final d = _Device('lost-at-restore', root);
    d.keys[keyName] = oldValue;
    final id = d.bridge.offer(keyName, newValue, 300, key: true);
    await d.sync.tick();
    expect(d.bridge.recovery, hasLength(1));
    d.private.remove('held.$id');
    expect(await d.sync.restoreKey(id), isFalse);
    expect(d.bridge.recovery, isEmpty);
    expect(d.output.any((line) => line.contains(keyName)), isTrue);
  });

  test('E8 fix restoring a held key first holds the current key', () async {
    final d = _Device('restore-replaces', root);
    d.keys[keyName] = oldValue;
    final first = d.bridge.offer(keyName, newValue, 300, key: true);
    await d.sync.tick();
    d.bridge.now = 500;
    d.keys[keyName] = laterValue;
    await d.sync.tick();
    expect(await d.sync.restoreKey(first), isTrue);
    expect(d.keys[keyName] == oldValue, isTrue);
    expect(d.bridge.recovery, hasLength(1));
    final displaced = d.bridge.recovery.single['id'];
    expect(d.private['held.$displaced'] == laterValue, isTrue);
  });

  test('E8 fix switching Groups off skips all preference writes', () async {
    final d = _Device('groups-switch', root);
    d.bridge.groupsOn = false;
    d.settings[theme] = 'other';
    d.keys[keyName] = oldValue;
    await d.sync.tick();
    expect(File(d.path).existsSync(), isFalse);
    expect(d.private.keys, isEmpty);
    expect(d.bridge.calls, ['group_preference_status']);

    d.bridge.groupsOn = true;
    await d.sync.tick();
    final disk = File(d.path).readAsStringSync();
    final journal = d.private['state'];
    d.bridge.groupsOn = false;
    d.settings[theme] = 'light';
    d.sync.settingEdited(theme, canonical('other'), canonical('light'));
    d.keys[keyName] = newValue;
    await d.sync.takeLinkedKey(keyName, newValue, () async => true);
    await d.sync.tick();
    expect(File(d.path).readAsStringSync() == disk, isTrue);
    expect(d.private['state'] == journal, isTrue);
  });

  test('E8 fix a group winner beats a late offline Linked edit', () async {
    final ten = DateTime(2026, 12, 19, 10).millisecondsSinceEpoch;
    final fiveLater = ten + const Duration(minutes: 5).inMilliseconds;
    final phone = GroupPreferencesRig('P')..now = ten - 1;
    final tablet = GroupPreferencesRig('T')..enabled = false;
    final group = _Device('A', root)..bridge.now = ten - 1000;
    final observer = _Device('Q', root, mode: 'TakeTheirs');
    await group.sync.tick();
    final applyingGroup = Completer<void>();
    final allowGroupWriteToFinish = Completer<void>();
    addTearDown(() {
      if (!allowGroupWriteToFinish.isCompleted) {
        allowGroupWriteToFinish.complete();
      }
    });

    Future<(SettingsSync, ValueNotifier<String>)> device(
      GroupPreferencesRig bridge,
      String peer,
    ) async {
      final dir = Directory('${root.path}/${bridge.writer}')..createSync();
      final core = _Core(bridge)
        ..peers = [
          {
            'id': peer,
            'linked': 1,
            'link': {'mode': 'match'},
          },
        ];
      final sharing = SharingState(
        policy: DataPolicy(
          settings: AppSettings(settingsDirOverride: dir),
          probe: FakeProbe(ConnectionKind.wifi),
        ),
        supportDir: () async => dir,
        kinds: const [],
        groupExchange: true,
        opener: (_) async => core,
      );
      await sharing.setUp();
      final value = ValueNotifier('dark');
      final sync = SettingsSync(
        sharing: sharing,
        settings: [
          SyncedSetting(
            key: theme,
            group: SettingsGroupId.appearance,
            label: 'Theme',
            listenable: value,
            read: () => value.value,
            write: (next) async {
              value.value = next as String;
              if (bridge == phone &&
                  next == 'light' &&
                  !applyingGroup.isCompleted) {
                applyingGroup.complete();
                await allowGroupWriteToFinish.future;
              }
              return true;
            },
          ),
        ],
        keys: () => [],
        storeKey: (_, _) async => false,
        dir: () async => Directory('${dir.path}/settings-sync'),
        now: () => DateTime.fromMillisecondsSinceEpoch(bridge.now),
      );
      addTearDown(() {
        sync.dispose();
        sharing.dispose();
        value.dispose();
      });
      await sync.start();
      await sync.tick();
      return (sync, value);
    }

    File log(String device, String writer) =>
        File('${root.path}/$device/settings-sync/log/$writer.jsonl');
    final (p, phoneValue) = await device(phone, 'T');
    final (t, tabletValue) = await device(tablet, 'P');
    tablet.now = ten;
    tabletValue.value = 'other';
    await t.flush();

    phone.now = fiveLater;
    group.bridge.now = fiveLater;
    group.settings[theme] = 'light';
    await group.sync.tick();
    phone.receiveSettings(group.bridge);
    final groupPass = () async {
      for (var i = 0; !applyingGroup.isCompleted && i < 50; i++) {
        await p.tick();
        if (!applyingGroup.isCompleted) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }
    }();
    await applyingGroup.future.timeout(const Duration(seconds: 2));
    expect(phoneValue.value, 'light');
    log('P', 'T').parent.createSync(recursive: true);
    await log('T', 'T').copy(log('P', 'T').path);
    await p.pull();
    expect(phoneValue.value, 'light', reason: 'the 10:00 edit is older');
    allowGroupWriteToFinish.complete();
    await groupPass;
    await p.pull();
    expect(phoneValue.value, 'light', reason: 'the write has now settled');
    for (var i = 0; !log('P', 'P').existsSync() && i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await p.flush();
    await log('P', 'P').copy(log('T', 'P').path);
    await t.pull();
    expect(tabletValue.value, 'light');
    await p.tick();
    group.bridge.receiveSettings(phone);
    await group.sync.tick();
    expect(group.settings[theme], 'light');
    observer.bridge.receiveSettings(phone);
    observer.bridge.receiveSettings(group.bridge);
    await observer.sync.tick();
    expect(observer.settings[theme], 'light');
  });

  test(
    'three writers seed once, use a stable latest winner, and never echo it',
    () async {
      final a = _Device('A', root, current: 'light');
      final b = _Device('B', root, current: 'dark');
      final c = _Device('C', root, current: 'parchment');
      final devices = [a, b, c];
      for (final d in devices) {
        await d.sync.tick();
        expect(d.bridge.events[theme]['value'], d.settings[theme]);
      }
      for (final d in devices) {
        final before = canonical(d.bridge.events);
        for (final sender in devices.reversed.where((other) => other != d)) {
          d.bridge.receiveSettings(sender.bridge);
        }
        await d.sync.tick();
        await d.sync.tick();
        expect(d.settings[theme], 'parchment');
        expect(
          canonical(d.bridge.events),
          before,
          reason: 'an import is never published as a new local event',
        );
      }

      a.bridge.now = 300;
      a.settings[theme] = 'light';
      a.sync.settingEdited(theme, canonical('parchment'), canonical('light'));
      await a.sync.tick();
      for (final d in [b, c]) {
        d.bridge.receiveSettings(a.bridge);
        d.bridge.offer(theme, 'dark', 110, from: 'B');
        await d.sync.tick();
        expect(d.settings[theme], 'light');
        d.restart();
        d.bridge.offer(theme, 'dark', 125, from: 'B');
        await d.sync.tick();
        expect(
          d.settings[theme],
          'light',
          reason: 'the winning stamp survives restart',
        );
      }
    },
  );

  test(
    'seeding newly included fields omits older exclusions and dependent shortcuts',
    () async {
      final d = _Device('sender', root, mode: 'SendMine');
      d.settings[shortcuts] = [
        {'kind': 'place', 'title': 'saved place'},
        {'kind': 'module', 'title': 'Maps'},
      ];
      d.settings[watched] = ['some-place'];
      await d.sync.tick();
      expect(d.bridge.events.keys, [theme]);
      final seed = (d.bridge.events[theme] as Map)['revision'];
      d.settings[watched] = [];
      d.bridge.places = true;
      d.bridge.fields = {theme, watched, shortcuts};
      d.bridge.now = 120;
      await d.sync.tick();
      expect(d.bridge.events[theme]['revision'], seed);
      expect(d.bridge.events[watched]['value'], isEmpty);
      expect(
        d.bridge.events[watched].containsKey('removed'),
        isFalse,
        reason: 'an excluded history was never offered',
      );
      expect(d.bridge.events[shortcuts]['value'], [
        {'kind': 'module', 'title': 'Maps'},
      ]);
    },
  );

  test(
    'concurrent list edits merge per ID, delete propagates and an older add cannot resurrect it',
    () async {
      final d = _Device('taker', root, mode: 'TakeTheirs');
      d.bridge.fields = {watched};
      d.bridge.places = true;
      await d.sync.tick();
      d.bridge.offer(watched, ['one'], 300, from: 'A', added: {'one': 300});
      d.bridge.offer(watched, ['two'], 200, from: 'B', added: {'two': 200});
      await d.sync.tick();
      expect(d.settings[watched], ['one', 'two']);
      d.bridge.offer(watched, [], 350, from: 'C', removed: {'one': 350});
      await d.sync.tick();
      expect(d.settings[watched], ['two']);
      d.restart();
      d.bridge.offer(watched, ['one'], 330, from: 'A', added: {'one': 330});
      await d.sync.tick();
      expect(d.settings[watched], ['two']);
      d.bridge.offer(watched, ['one'], 380, from: 'B', added: {'one': 380});
      await d.sync.tick();
      expect(d.settings[watched], ['one', 'two']);
    },
  );

  test(
    'watched saved places use portable IDs and wait for the local notebook mapping',
    () async {
      final sender = _Device('place-sender', root, mode: 'SendMine');
      final receiver = _Device('place-receiver', root, mode: 'TakeTheirs');
      for (final d in [sender, receiver]) {
        d.bridge.fields = {watched};
        d.bridge.places = true;
        d.placeKeys.clear();
      }
      sender.placeKeys['sender-local'] = 'known-portable';
      sender.settings[watched] = ['sender-local', 'private-local'];
      await sender.sync.tick();
      expect(sender.bridge.events[watched]['value'], ['known-portable']);
      receiver.bridge.receiveSettings(sender.bridge);
      await receiver.sync.tick();
      expect(receiver.settings[watched], isEmpty);
      receiver.placeKeys['receiver-local'] = 'known-portable';
      await receiver.sync.tick();
      expect(receiver.settings[watched], ['receiver-local']);
      sender.settings[watched] = ['private-local'];
      sender.bridge.now = 300;
      await sender.sync.tick();
      expect(sender.bridge.events[watched]['removed'], {'known-portable': 300});
      receiver.bridge.receiveSettings(sender.bridge);
      await receiver.sync.tick();
      expect(receiver.settings[watched], isEmpty);
    },
  );

  test(
    'group place references use current E6 visibility and revisions',
    () async {
      final state = GroupNotebookState(File('${root.path}/group-v1.json'));
      state.circles[GroupPreferencesRig.group] = GroupNotebookCircleState()
        ..books['book'] = GroupNotebookBinding(
          GroupNotebookVersion('book', visible: true),
          'portable-book',
          places: true,
          entries: {
            'public-portable': GroupNotebookVersion(
              'public',
              visible: true,
              rev: 2,
            ),
            'private-portable': GroupNotebookVersion(
              'private',
              visible: true,
              rev: 1,
            ),
            'stale-portable': GroupNotebookVersion(
              'stale',
              visible: true,
              rev: 1,
            ),
          },
        );
      await state.save();
      final references = await GroupPlaceReferences.read(
        directory: root,
        group: GroupPreferencesRig.group,
        exchange: (_, _) async => {
          'circles': [
            {
              'group': GroupPreferencesRig.group,
              'choices': {},
              'generation': 'fixture',
            },
          ],
        },
        entries: (_) async => const [
          NbEntry(
            id: 'public',
            notebookId: 'book',
            occurredAt: '2026-12-18',
            title: 'Public',
            rev: 2,
            place: NbPlace(lat: 45, lon: -116, key: 'public-local'),
          ),
          NbEntry(
            id: 'private',
            notebookId: 'book',
            occurredAt: '2026-12-18',
            title: 'Private',
            rev: 1,
            private: true,
            place: NbPlace(lat: 44, lon: -116, key: 'private-local'),
          ),
          NbEntry(
            id: 'stale',
            notebookId: 'book',
            occurredAt: '2026-12-18',
            title: 'Stale',
            rev: 3,
            place: NbPlace(lat: 43, lon: -116, key: 'stale-local'),
          ),
        ],
      );
      expect(references.keys, {'public-local': 'public-portable'});
      expect(
        references.includesShortcut({
          'title': 'Public',
          'data': {'lat': 45, 'lon': -116},
        }),
        isTrue,
      );
      expect(
        references.includesShortcut({
          'title': 'Private',
          'data': {'lat': 44, 'lon': -116},
        }),
        isFalse,
      );
    },
  );

  test(
    'Off, revoked or removed delivery leaves the last setting and keys in place',
    () async {
      final d = _Device('taker', root, mode: 'TakeTheirs');
      d.keys[keyName] = oldValue;
      await d.sync.tick();
      final id = d.bridge.offer(keyName, revokedValue, 300, key: true);
      d.bridge.revoked.add(id);
      d.bridge.offer(theme, 'light', 400);
      d.bridge.mode = 'Off';
      await d.sync.tick();
      expect(d.settings[theme], 'dark');
      expect(d.keys[keyName] == oldValue, isTrue);
      d.bridge.mode = 'TakeTheirs';
      // The new receive selection fetches the current row from its publisher.
      d.bridge.offer(theme, 'light', 400);
      await d.sync.tick();
      expect(d.settings[theme], 'light');
      expect(d.keys[keyName] == oldValue, isTrue);
      d.bridge.member = false;
      d.bridge.offer(keyName, newValue, 500, key: true);
      await d.sync.tick();
      expect(d.keys[keyName] == oldValue, isTrue);
      expect(d.bridge.recovery, isEmpty);
    },
  );

  test(
    'key ticks are independent, the newest key is kept, and the replaced key is restorable after interruption',
    () async {
      final d = _Device('key-device', root);
      d.keys[keyName] = oldValue;
      d.bridge.keyNames = {keyName};
      await d.sync.tick();
      expect(d.bridge.offeredKeys, [keyName]);
      d.keys['live.key.saved-later'] = laterValue;
      await d.sync.tick();
      expect(d.bridge.offeredKeys, [keyName]);
      final preview = await d.sync.preview({
        'group': GroupPreferencesRig.group,
      });
      expect(preview['key_names'], [keyName]);
      d.bridge.offer(keyName, newValue, 300, key: true);
      d.failAfterWrite = true;
      await d.sync.tick();
      expect(d.keys[keyName] == newValue, isTrue);
      expect(d.bridge.recovery, isEmpty);
      d.restart();
      d.failAfterWrite = false;
      await d.sync.tick();
      final held = (await d.sync.recoveryRows()).single;
      expect(held['title'], keyName);
      expect(
        d.bridge.offeredKeys,
        isEmpty,
        reason: 'a replacement does not bounce back through its existing tick',
      );
      expect(
        await d.sync.mayOfferLinkedKey('linked', keyName, newValue),
        isFalse,
      );
      await d.sync.allowLinkedKeys('linked', [keyName]);
      expect(
        await d.sync.mayOfferLinkedKey('linked', keyName, newValue),
        isTrue,
      );
      expect(
        await d.sync.mayOfferLinkedKey('elsewhere', keyName, newValue),
        isFalse,
      );
      d.bridge.offer(keyName, revokedValue, 200, key: true);
      await d.sync.tick();
      expect(d.keys[keyName] == newValue, isTrue);
      d.bridge.now = 400;
      expect(await d.sync.restoreKey(held['id'] as String), isTrue);
      expect(d.keys[keyName] == oldValue, isTrue);
      expect(await d.sync.recoveryRows(), hasLength(1));
      final retained = jsonEncode([
        d.bridge.logs,
        d.output,
        preview,
        held,
        File(d.path).readAsStringSync(),
      ]);
      for (final dummy in [oldValue, newValue, laterValue, revokedValue]) {
        expect(
          retained.contains(dummy),
          isFalse,
          reason: 'a dummy value reached a non-secret output',
        );
      }
      expect(d.bridge.logs, List.filled(2, 'API key held: $keyName'));
    },
  );

  test(
    'feature off does not read or publish settings or write group state',
    () async {
      final d = _Device('disabled', root);
      d.bridge.enabled = false;
      d.bridge.offer(theme, 'light', 999);
      await d.sync.tick();
      expect(d.settings[theme], 'dark');
      expect(d.bridge.calls, ['group_preference_status']);
      expect(File(d.path).existsSync(), isFalse);
    },
  );

  test(
    'a revoked key cannot be written after a hold has been prepared',
    () async {
      final d = _Device('revoke', root, mode: 'TakeTheirs');
      d.keys[keyName] = oldValue;
      await d.sync.tick();
      final id = d.bridge.offer(keyName, revokedValue, 300, key: true);
      d.bridge.remainingChecks[id] = 3;
      await d.sync.tick();
      expect(d.bridge.calls, contains('group_preference_hold'));
      expect(d.keys[keyName] == oldValue, isTrue);
      expect(d.bridge.recovery, isEmpty);
      expect(d.private.keys.where((slot) => slot.startsWith('held.')), isEmpty);
    },
  );

  test(
    'deleting a ticked key publishes a tombstone and an untick withdraws it',
    () async {
      final d = _Device('delete-writer', root, mode: 'SendMine');
      d.keys[keyName] = oldValue;
      d.bridge.keyNames = {keyName};
      await d.sync.tick();
      d.keys.remove(keyName);
      d.bridge.now = 120;
      await d.sync.tick();
      expect(d.bridge.offeredKeys, [keyName]);
      final tombstone = d.bridge.projected['keys'][keyName] as Map;
      expect(tombstone['value'], isNull);
      final taker = _Device('delete-taker', root, mode: 'TakeTheirs');
      taker.keys[keyName] = oldValue;
      await taker.sync.tick();
      taker.bridge.offer(
        keyName,
        null,
        tombstone['revision'] as int,
        key: true,
      );
      await taker.sync.tick();
      expect(taker.keys.containsKey(keyName), isFalse);
      expect((await taker.sync.recoveryRows()).single['title'], keyName);
      d.bridge.keyNames = {};
      await d.sync.tick();
      expect(d.bridge.offeredKeys, isEmpty);
    },
  );

  test(
    'a remove and re-add between passes preserves the latest ID revision',
    () async {
      final d = _Device('list-writer', root, mode: 'SendMine');
      d.bridge.fields = {watched};
      d.bridge.places = true;
      d.settings[watched] = ['place'];
      await d.sync.tick();
      d.bridge.now = 200;
      d.settings[watched] = [];
      d.sync.settingEdited(watched, '["place"]', '[]');
      d.bridge.now = 201;
      d.settings[watched] = ['place'];
      d.sync.settingEdited(watched, '[]', '["place"]');
      await d.sync.tick();
      expect(d.bridge.events[watched]['added'], {'place': 201});
      expect(d.bridge.events[watched].containsKey('removed'), isFalse);
    },
  );

  test(
    'SettingsSync applies a group field through its ordinary setter and relays its revision to a sending link',
    () async {
      final bridge = GroupPreferencesRig('app')..mode = 'TakeTheirs';
      final core = _Core(bridge)
        ..peers = [
          {
            'id': 'linked',
            'linked': 1,
            'link': {'mode': 'match'},
          },
        ];
      final appSettings = AppSettings(settingsDirOverride: root);
      final sharing = SharingState(
        policy: DataPolicy(
          settings: appSettings,
          probe: FakeProbe(ConnectionKind.wifi),
        ),
        supportDir: () async => root,
        kinds: const [],
        groupExchange: true,
        opener: (_) async => core,
      );
      final activeTheme = ValueNotifier('dark');
      await sharing.setUp();
      final sync = SettingsSync(
        sharing: sharing,
        settings: [
          SyncedSetting(
            key: theme,
            group: SettingsGroupId.appearance,
            label: 'Theme',
            listenable: activeTheme,
            read: () => activeTheme.value,
            write: (value) async {
              activeTheme.value = value as String;
              return true;
            },
          ),
        ],
        keys: () => [],
        storeKey: (_, _) async => false,
        dir: () async => Directory('${root.path}/settings-sync'),
      );
      addTearDown(() {
        sync.dispose();
        sharing.dispose();
        activeTheme.dispose();
      });
      bridge.offer(theme, 'light', 300);
      await sync.start();
      await sync.tick();
      // start() schedules its initial tick. Let that work settle if it is
      // already the coordinator's in-flight pass.
      for (var n = 0; activeTheme.value != 'light' && n < 20; n++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await sync.flush();
      expect(activeTheme.value, 'light');
      expect(sync.linkWith('linked'), SettingsLink.match);
      final log = File('${root.path}/settings-sync/log/app.jsonl');
      final event = SettingsEvent.fromLine(log.readAsLinesSync().single)!;
      expect(event.at, 300);
      expect(event.value, 'light');
    },
  );

  test(
    'the app token store guards a remote replace against an intervening local save',
    () async {
      final tokens = GroupTrackedTokenStore(MemoryTokenStore());
      await tokens.write(keyName, oldValue);
      await tokens.write(keyName, laterValue);
      expect(await tokens.replace(keyName, newValue, oldValue), isFalse);
      expect((await tokens.read(keyName)) == laterValue, isTrue);
      expect(await tokens.modifiedAt(keyName), isNotNull);
    },
  );
}
