import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/app_fs_base.dart';
import 'package:cache/app_fs_io.dart' show IoAppFs;
import 'package:cache/app_fs_web.dart' show WebAppFs;
import 'package:cache/notebook/recovery_preferences.dart';
import 'package:cache/history/conversation_store.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache/settings/damaged_files.dart';
import 'package:cache/settings/data_kinds.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/settings/retention.dart';
import 'package:cache/settings/recently_deleted.dart';
import 'package:cache/settings/space.dart';
import 'package:cache/settings/storage_usage.dart';
import 'package:cache/sharing/groups_models.dart';
import 'package:cache/update/update_ui.dart' show installedBuild;
import 'package:cache/version.dart';
import 'package:cache_files/temporary_cleanup.dart';
import 'package:cache_files/temporary_file.dart';
import 'package:cache_search/cache_search.dart' show CoreTransport;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';

import 'browse/fakes.dart';
import 'support/file_recovery_fake.dart';
import 'support/notebook_fake.dart';

class _SettingsHost implements CoreTransport {
  _SettingsHost(this.text);

  String text;

  @override
  Future<dynamic> call(String op, Map<String, dynamic> args) async {
    switch (op) {
      case 'fs.readString':
        return text;
      case 'fs.read':
        return utf8.encode(text);
      case 'fs.write':
        final next = args['string'] as String;
        text = args.containsKey('settingsBase')
            ? mergeSettingsSave(args['path'] as String, args['settingsBase'] as String?, next, text)
            : next;
        return null;
    }
    throw StateError('Unexpected file operation $op');
  }

  @override
  Future<void> close() async {}
}

class _PurgeProbe extends FakeNotebookBackend {
  _PurgeProbe({this.finish});

  final Completer<void>? finish;
  final started = Completer<void>();
  int attempts = 0;
  bool restored = false;

  @override
  Future<Map<String, dynamic>> call(String op, [Map<String, dynamic> a = const {}]) async {
    if (op == 'recovery_purge_expired') {
      if (attempts++ == 0) started.complete();
      if (finish != null) await finish!.future;
    }
    if (op == 'recovery_restore') restored = true;
    return super.call(op, a);
  }
}

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('settings-model'));
  tearDown(() => dir.deleteSync(recursive: true));

  RecentlyDeleted fileRecovery(FileRecoveryFake engine) {
    final recently = RecentlyDeleted(
      notebooks: fakeNotebook(FakeNotebookBackend()),
      history: () => null,
      restoreChat: (_, _) async => false,
      onPurged: () {},
      fileRecovery: engine.call,
      restoreFile: (key, {required reshares, askOwner}) => engine.call('group_recovery_restore', {'id': key}),
      now: engine.now,
    );
    addTearDown(recently.dispose);
    return recently;
  }

  test('file recovery maps the engine kinds and masks private book and map titles', () async {
    final engine = FileRecoveryFake(() => DateTime.utc(2026, 12, 19))
      ..hold('group:model', 'atlas.gguf', 'Deleted by Jo · Family', kind: 'Model', bytes: 500)
      ..hold('linked:book', 'guide.zim', 'Deleted by Tablet', kind: 'Book', private: true)
      ..hold('group:map', 'Trip', 'Deleted by Jo · Family', kind: 'Map area', private: true)
      ..hold('group:video', 'clip.mp4', 'Deleted by Jo · Family', kind: 'Video')
      ..hold('linked:notebook', 'photo.jpg', 'Deleted by Tablet', kind: 'Notebook file')
      ..hold('linked:item', 'Held item', 'Deleted by Tablet', kind: 'Item')
      ..hold('linked:file', 'Held file', 'Deleted by Tablet')
      ..hold('api_key:key', 'Key hold', '', kind: 'API key', bytes: 0);
    final recently = fileRecovery(engine);
    await recently.refresh();
    final items = {for (final item in recently.items) item.key: item};
    expect(items.map((key, item) => MapEntry(key, item.kind)), {
      'group:model': 'Model', 'linked:book': 'Book', 'group:map': 'Map area', 'group:video': 'Video',
      'linked:notebook': 'Notebook file', 'linked:item': 'Item', 'linked:file': 'File',
    });
    expect(items['group:model']?.title, 'atlas.gguf');
    expect(items['group:model']?.parent, 'Deleted by Jo · Family');
    expect(items['group:model']?.bytes, 500);
    expect(items['group:model']?.deletedAt, engine.now().subtract(const Duration(days: 23)));
    expect(items['group:model']?.expiresAt, engine.now().add(const Duration(days: 7)));
    expect(items['linked:book']?.title, 'Private book');
    expect(items['linked:book']?.parent, 'Deleted by Tablet');
    expect(items['group:map']?.title, 'Private map area');
    expect(items['group:map']?.private, isTrue);
  });

  test('a transient recovery list failure keeps held rows and bytes until the next successful read', () async {
    final engine = FileRecoveryFake(() => DateTime.utc(2026, 12, 19))
      ..hold('linked:hold', 'Held file', 'Deleted by Tablet');
    final recently = fileRecovery(engine);
    await recently.refresh();
    engine.failList = true;
    await recently.refresh();
    expect(recently.items.single.key, 'linked:hold');
    expect(recently.heldBytes, 1024);
    expect(recently.unavailable, isTrue);
    engine.failList = false;
    engine.rows.clear();
    await recently.refresh();
    expect(recently.items, isEmpty);
    expect(recently.heldBytes, 0);
    expect(recently.unavailable, isFalse);
  });

  for (final (failed, pending, warns) in [(null, true, true), (false, true, false), (true, false, true)]) {
    test('file purge warning uses files_failed=$failed with files_pending=$pending', () async {
      final engine = FileRecoveryFake(() => DateTime.utc(2026, 12, 19))
        ..filesFailed = failed
        ..filesPending = pending
        ..hold('linked:held', 'Held file', 'Deleted by Tablet', expired: true);
      final recently = fileRecovery(engine);
      for (final expired in [true, false]) {
        final purge = recently.purge(expired: expired);
        if (warns) {
          await expectLater(purge, throwsA(isA<Exception>()));
        } else {
          expect(await purge, 0);
        }
      }
      expect(recently.items.single.key, 'linked:held');
    });
  }

  for (final announced in [null, true, false]) {
    testWidgets('expiry sweep checks rows with announced=$announced', (tester) async {
      final engine = FileRecoveryFake(() => DateTime.utc(2026, 12, 19))
        ..hold('linked:held', 'Held file', 'Deleted by Tablet', expired: true, announced: announced);
      final recently = fileRecovery(engine);
      recently.resume();
      await tester.pump();
      expect(engine.calls.any((call) => call.$1 == 'group_recovery_purge_expired'), announced != false);
      expect(recently.items.map((item) => item.key), announced == false ? ['linked:held'] : isEmpty);
      expect(recently.hasDue, isFalse);
      recently.pause();
    });
  }

  test('heldBytes and hasDue include expired sync files', () async {
    final engine = FileRecoveryFake(() => DateTime.utc(2026, 12, 19))
      ..hold('linked:expired', 'Old file', 'Deleted by Tablet', bytes: 350, expired: true)
      ..hold('group:current', 'Current file', 'Deleted by Jo · Family', bytes: 650);
    final recently = fileRecovery(engine);
    await recently.refresh();
    expect(recently.heldBytes, 1000);
    expect(StorageUsage(kinds: const [], freeIn: () => null, recentlyDeleted: recently).usedBytes, 1000);
    expect(recently.hasDue, isTrue);
    expect(engine.calls.single.$1, 'group_recovery_list');
    expect(engine.calls.single.$2, {'includeExpired': true});
  });

  test('restoring a file sends its full recovery key', () async {
    final engine = FileRecoveryFake(() => DateTime.utc(2026, 12, 19))
      ..hold('linked:restore', 'guide.zim', 'Deleted by Tablet');
    final recently = fileRecovery(engine);
    await recently.refresh();
    expect(recently.items, hasLength(1));
    expect(await recently.restore(recently.items.single), (laterEdit: false, restoredLocally: false));
    expect(engine.calls.map((call) => call.$1), contains('group_recovery_restore'));
    expect(engine.calls.singleWhere((call) => call.$1 == 'group_recovery_restore').$2, {'id': 'linked:restore'});
    expect(recently.items, isEmpty);
    expect(recently.heldBytes, 0);
  });

  for (final fields in [
    {'restored_locally': true},
    {'rollback_abandoned': true, 'restored_locally': true},
  ]) {
    test('file restore reports local-only reply fields $fields', () async {
      final engine = FileRecoveryFake(() => DateTime.utc(2026, 12, 19))
        ..hold('linked:restore', 'guide.zim', 'Deleted by Tablet')
        ..restoreReplyFields = fields;
      final recently = fileRecovery(engine);
      await recently.refresh();
      expect(await recently.restore(recently.items.single), (laterEdit: false, restoredLocally: true));
    });
  }

  test('purge-expired and purge-all add file counts to the notebook and chat counts', () async {
    final now = DateTime.utc(2026, 12, 19);
    final engine = FileRecoveryFake(() => now)
      ..hold('linked:expired', 'Old file', 'Deleted by Tablet', expired: true)
      ..hold('group:kept', 'New file', 'Deleted by Jo · Family');
    final book = fakeNotebook(FakeNotebookBackend()..recoveryNow = () => now.millisecondsSinceEpoch);
    await book.start();
    final entry = await book.saveEntry(notebookId: book.journal!.id, occurredAt: now.toIso8601String(), title: 'Held note');
    await book.deleteEntryToBatch(entry.id);
    final history = ConversationStore.memory(now: () => now);
    addTearDown(history.close);
    await history.delete(history.create(title: 'Held chat').id);
    var purges = 0;
    final recently = RecentlyDeleted(
      notebooks: book, history: () => history, restoreChat: (_, _) async => false,
      onPurged: () => purges++, fileRecovery: engine.call, now: () => now,
    );
    addTearDown(recently.dispose);
    expect(await recently.purge(expired: true), 1);
    expect(recently.items, hasLength(3));
    expect(engine.rows.single['key'], 'group:kept');
    expect(await recently.purge(expired: false), 3);
    expect(engine.calls.map((call) => call.$1), containsAll(['group_recovery_purge_expired', 'group_recovery_purge_all']));
    expect(recently.items, isEmpty);
    expect(purges, 2);
  });

  testWidgets('the expiry sweep includes held files at their deadline', (tester) async {
    var now = DateTime.utc(2026, 12, 19);
    final engine = FileRecoveryFake(() => now)
      ..hold('linked:due', 'Old file', 'Deleted by Tablet');
    engine.rows.single['expiresAt'] = now.add(const Duration(seconds: 5)).millisecondsSinceEpoch;
    final recently = fileRecovery(engine);
    recently.resume();
    await tester.pump();
    expect(recently.items, hasLength(1));
    expect(recently.hasDue, isFalse);
    now = now.add(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 5));
    expect(engine.rows, isEmpty);
    expect(recently.heldBytes, 0);
    expect(recently.hasDue, isFalse);
    recently.pause();
  });

  test('a stopped engine gives an empty file source and leaves recovery available', () async {
    final engine = FileRecoveryFake(() => DateTime.utc(2026, 12, 19))
      ..hold('group:off', 'Held file', 'Deleted by Jo · Family');
    final recently = fileRecovery(engine);
    await recently.refresh();
    expect(recently.items, hasLength(1));
    engine.running = false;
    await recently.refresh();
    expect(recently.items, isEmpty);
    expect(recently.heldBytes, 0);
    expect(recently.unavailable, isFalse);
    expect(await recently.purge(expired: false), 0);
  });

  test('Storage and direct notebook recovery share one restore and purge queue', () async {
    final backend = _PurgeProbe(finish: Completer<void>());
    final book = fakeNotebook(backend);
    await book.start();
    final entry = await book.saveEntry(notebookId: book.journal!.id, occurredAt: '2026-12-16T09:00:00-07:00', title: 'Held');
    final batch = await book.deleteEntryToBatch(entry.id);
    final recently = RecentlyDeleted(notebooks: book, history: () => null, restoreChat: (_, _) async => false, onPurged: () {});
    addTearDown(recently.dispose);
    final purge = recently.purge(expired: true);
    await backend.started.future;
    final restore = book.restoreDeletedBatch(batch.id);
    await Future<void>.delayed(Duration.zero);
    final restoredEarly = backend.restored;
    backend.finish!.complete();
    await purge;
    expect((await restore).id, batch.id);
    expect(restoredEarly, isFalse);
  });

  testWidgets('failed recovery unlinks back off and do not trigger share passes', (tester) async {
    final backend = _PurgeProbe()..filesPending = 1;
    final book = fakeNotebook(backend);
    await book.start();
    var now = DateTime.utc(2026, 12, 16);
    var sharedPasses = 0;
    final recently = RecentlyDeleted(
      notebooks: book, history: () => null, restoreChat: (_, _) async => false, onPurged: () {},
      now: () => now, beforeExpiry: () async { sharedPasses++; },
    );
    addTearDown(recently.dispose);
    Future<void> minutes(int count) async {
      final delay = Duration(minutes: count);
      now = now.add(delay);
      await tester.pump(delay);
    }
    recently.resume();
    await tester.pump();
    expect(backend.attempts, 1);
    await minutes(1);
    expect(backend.attempts, 2);
    await minutes(1);
    expect(backend.attempts, 2);
    backend.filesPending = 0;
    await minutes(1);
    expect(recently.hasDue, isFalse);
    expect(sharedPasses, 0);
    backend.filesPending = 1;
    recently.resume();
    await tester.pump();
    final afterReset = backend.attempts;
    await minutes(1);
    expect(backend.attempts, afterReset + 1);
    recently.pause();
  });

  test('cleanup counts held files once, waits for downloads and retries a failed unlink', () async {
    final store = FakeNotebookBackend();
    final book = fakeNotebook(store);
    await book.start();
    final when = DateTime(2026, 12, 16, 9);
    var now = when;
    store.recoveryNow = () => now.millisecondsSinceEpoch;
    final entry = await book.saveEntry(notebookId: book.journal!.id, occurredAt: '2026-12-16T09:00:00-07:00', title: 'Held');
    final batch = await book.deleteEntryToBatch(entry.id);
    final history = ConversationStore.memory(now: () => now);
    addTearDown(history.close);
    final chat = history.create(title: 'Held chat').id;
    final heldChat = (await history.delete(chat))!;
    final recently = RecentlyDeleted(
      notebooks: book, history: () => history,
      restoreChat: (id, deletion) async => history.restoreDeletedConversation(id, deletion),
      onPurged: () {},
      now: () => now,
    );
    addTearDown(recently.dispose);
    final notes = Directory('${dir.path}/notebooks')..createSync();
    final file = File('${notes.path}/only-once')..writeAsBytesSync(List.filled(3000, 0));
    final db = File('${dir.path}/conversations.db')..writeAsBytesSync(List.filled(1024, 0));
    final wal = File('${dir.path}/conversations.db-wal')..writeAsBytesSync(List.filled(128, 0));
    var busy = false;
    var free = 50;
    final u = StorageUsage(
      kinds: [
        DataKind(id: 'notebooks', label: 'Notebooks', icon: Icons.book, local: () => [notes, notes]),
        DataKind(id: 'history', label: 'Ask history', icon: Icons.chat, localFiles: () => [file, db, wal]),
      ],
      recentlyDeleted: recently, freeIn: () => dir, busy: () => busy, freeSpace: (_) => free, totalSpace: (_) => 10000,
      recoverTemps: (delete) async {
        if (delete && store.filesPending == 0 && !now.isBefore(batch.expiresAt)) free += 15;
        return 0;
      },
    );
    await recently.refresh();
    await u.measure();
    expect(u.usedBytes, 4152);
    expect(recently.heldBytes, batch.bytes + heldChat.bytes);
    expect(u.cleanupBytes, 0);
    expect(await u.cleanUp(), 0);
    expect(store.recovery, hasLength(1));
    expect(history.listDeletedConversations(), hasLength(1));
    now = batch.expiresAt;
    expect(u.hasDue, isTrue);
    busy = true;
    final attempts = store.calls.where((op) => op == 'recovery_purge_expired').length;
    expect(await u.cleanUp(), 0);
    expect(store.calls.where((op) => op == 'recovery_purge_expired'), hasLength(attempts));
    busy = false;
    store.filesPending = 1;
    await expectLater(u.cleanUp(), throwsA(isA<Exception>()));
    expect(store.recovery, isEmpty);
    expect(u.hasDue, isTrue);
    store.filesPending = 0;
    expect(await u.cleanUp(), 15);
    expect(u.hasDue, isFalse);
    expect(u.freeBytes, 65);
  });

  testWidgets('expiry runs at the next deadline and catches up on resume', (tester) async {
    final backend = FakeNotebookBackend();
    final book = fakeNotebook(backend);
    await book.start();
    var now = DateTime(2026, 12, 16, 9);
    backend.recoveryNow = () => now.millisecondsSinceEpoch;
    Future<void> hold(String title) async {
      final row = await book.saveEntry(notebookId: book.journal!.id, occurredAt: '2026-12-16T09:00:00-07:00', title: title);
      final batch = await book.deleteEntryToBatch(row.id);
      backend.recovery[batch.id]!.summary['expires_at'] = now.add(const Duration(seconds: 5)).millisecondsSinceEpoch;
    }
    final recently = RecentlyDeleted(
      notebooks: book, history: () => null, restoreChat: (_, _) async => false, onPurged: () {}, now: () => now,
    );
    addTearDown(recently.dispose);
    await hold('First');
    recently.resume();
    await tester.pump();
    now = now.add(const Duration(seconds: 4));
    await tester.pump(const Duration(seconds: 4));
    expect(backend.recovery, hasLength(1));
    now = now.add(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(backend.recovery, isEmpty);
    await hold('Second');
    await recently.refresh();
    recently.pause();
    now = now.add(const Duration(seconds: 10));
    await tester.pump(const Duration(seconds: 10));
    expect(backend.recovery, hasLength(1));
    recently.resume();
    await tester.pump();
    expect(backend.recovery, isEmpty);
  });

  for (final web in [false, true]) {
    test('${web ? 'web' : 'device'} saves exactly the model and raw reads cannot replace its baseline', () async {
      const file = 'preferences.json';
      const root = AppRoot.support;
      const original = '{"webSearchOn":false,"watchedPlaces":["here","place:cabin"]}';
      const normal = '{ "webSearchOn": true, "watchedPlaces": ["here", "place:cabin"] }';
      const afterRecovery = '{"webSearchOn":true,"watchedPlaces":["here"]}';
      final disk = File('${dir.path}/$file');
      final host = _SettingsHost(original);
      final AppFs fs = web ? WebAppFs(transport: host) : IoAppFs(supportOverride: dir);
      void outside(String text) {
        if (web) {
          host.text = text;
        } else {
          disk.writeAsStringSync(text);
        }
      }

      outside(original);
      expect(await readSettingsString(fs, file), original);
      await fs.writeStringAtomic(root, file, normal);
      expect(await fs.readString(root, file), normal, reason: 'an ordinary save writes exactly the model JSON');

      outside(afterRecovery);
      expect(await fs.readString(root, file), afterRecovery);
      expect(utf8.decode((await fs.readBytes(root, file))!), afterRecovery);
      await fs.writeStringAtomic(root, file, '{"webSearchOn":false,"watchedPlaces":["here","place:cabin"]}');
      final result = jsonDecode((await fs.readString(root, file))!) as Map;
      expect(result['webSearchOn'], isFalse);
      expect(result['watchedPlaces'], ['here'], reason: 'the stale model must not bring back the removed watch');
    });
  }

  test('Clean up measures stranded temps and retired packs, protects live scratch and waits for downloads', () async {
    final docs = Directory('${dir.path}/Documents')..createSync();
    final retired = Directory('${docs.path}/packs')..createSync();
    File('${retired.path}/obsolete.pack').writeAsBytesSync(List.filled(300, 1));
    File('${docs.path}/saved.pdf').writeAsBytesSync(List.filled(20, 1));
    final temp = Directory('${dir.path}/temp')..createSync();
    final abandoned = Directory('${temp.path}/pdfindex-abandoned')..createSync();
    File('${abandoned.path}/.lease.cache-write-lock').writeAsStringSync('');
    File('${abandoned.path}/copy.pdf').writeAsBytesSync(List.filled(200, 1));
    final live = await TemporaryDirectory.create(temp, 'own-library');
    File('${live.directory.path}/active.pdf').writeAsBytesSync(List.filled(100, 1));
    File('${temp.path}/ordinary.tmp').writeAsStringSync('keep');
    var busy = true;
    final u = StorageUsage(kinds: [], freeIn: () => dir,
      retired: () => [retired], busy: () => busy,
      recoverTemps: (delete) async => recoverDartTemps(temp, delete: delete, scratchPrefixes: const ['pdfindex', 'own-library']),
      freeSpace: (_) => 10000, totalSpace: (_) => 100000);
    await u.measure();
    expect(u.cleanupBytes, 500);
    expect(abandoned.existsSync(), isTrue, reason: 'measurement never deletes');
    expect(await u.cleanUp(), 0);
    expect(retired.existsSync() && abandoned.existsSync(), isTrue);
    busy = false;
    expect(await u.cleanUp(), 500);
    expect(u.cleanupBytes, 0);
    expect(retired.existsSync() || abandoned.existsSync(), isFalse);
    expect(File('${live.directory.path}/active.pdf').lengthSync(), 100);
    expect(File('${docs.path}/saved.pdf').lengthSync(), 20);
    expect(File('${temp.path}/ordinary.tmp').readAsStringSync(), 'keep');
    await live.close();
    u.dispose();
  });

  Future<AppSettings> open() async {
    final s = AppSettings(settingsDirOverride: dir);
    await s.init();
    return s;
  }

  test('retention defaults, validates corrupt preferences, and survives restart', () async {
    final prefs = File('${dir.path}/preferences.json');
    expect((await open()).deletedItemRetention, DeletedItemRetention.month);
    for (final invalid in ['7', 7.0, 15, true, null]) {
      prefs.writeAsStringSync(jsonEncode({DeletedItemRetention.preferenceKey: invalid}));
      expect((await open()).deletedItemRetention, DeletedItemRetention.month);
    }
    final s = await open();
    await s.setDeletedItemRetention(DeletedItemRetention.week);
    final original = DateTime.parse('2026-12-16T04:15:00-07:00');
    final storedDeadline = s.deletedItemRetention.deadline(original);
    expect(storedDeadline.toIso8601String(), '2026-12-23T11:15:00.000Z');
    expect((await open()).deletedItemRetention, DeletedItemRetention.week);
    await s.setDeletedItemRetention(DeletedItemRetention.quarter);
    final restarted = await open();
    expect(restarted.deletedItemRetention, DeletedItemRetention.quarter);
    expect(storedDeadline.difference(original), const Duration(days: 7));
    expect(restarted.deletedItemRetention.deadline(original).difference(original), const Duration(days: 90));
  });

  test('observing a held place does not turn on its watch when its key returns', () async {
    final s = await open();
    s.noteSavedPlaces(const ['place:cabin']);
    s.noteSavedPlaces(const [], held: const ['place:cabin']);
    final again = await open();
    again.noteSavedPlaces(const ['place:cabin', 'place:new'], held: const ['place:cabin']);
    expect(again.watchedSavedPlaces, {'new'});
    again.noteSavedPlaces(const ['place:cabin', 'place:new']);
    expect(again.watchedSavedPlaces, {'new'});
  });

  test('saving other settings carries the recovered watch state and retention', () async {
    final s = await open();
    s.setWatched('place:cabin', true);
    s.applyRecoveryWatch('cabin', watched: false);
    final retention = s.setDeletedItemRetention(DeletedItemRetention.week);
    s.setWebSearchOn(true);
    await retention;
    expect((await open()).watchedSavedPlaces, isEmpty);
    s.applyRecoveryWatch('cabin', watched: true);
    s.setRegionWatched('Idaho', true);
    final restarted = await open();
    expect(restarted.watchedSavedPlaces, {'cabin'});
    expect(restarted.watchedRegions, {'Idaho'});
    expect(restarted.webSearchOn, isTrue);
    expect(restarted.deletedItemRetention, DeletedItemRetention.week);
  });

  test('a foreground recovery and a stale background save preserve both changes', () async {
    final foreground = await open();
    foreground.setWatched('place:cabin', true);
    final staleBackground = await open();
    foreground.applyRecoveryWatch('cabin', watched: false);
    staleBackground.setWebSearchOn(true);

    final restarted = await open();
    expect(restarted.webSearchOn, isTrue);
    expect(restarted.watchedSavedPlaces, isEmpty);

    foreground.applyRecoveryWatch('cabin', watched: true);
    restarted.setRegionWatched('Idaho', true);
    final afterRestore = await open();
    expect(afterRestore.watchedSavedPlaces, {'cabin'});
    expect(afterRestore.watchedRegions, {'Idaho'});
    expect(afterRestore.webSearchOn, isTrue);

    final unaware = await open();
    final otherDeviceState = await open();
    unaware.setWatched('place:cabin', false);
    otherDeviceState.applyRecoveryWatch('cabin', watched: true);
    unaware.applyRecoveryWatch('cabin', watched: false);
    expect((await open()).watchedSavedPlaces, isEmpty, reason: 'replay explicitly updates the key even when the local value matches');
  });

  test('the defaults: serious alerts pop up, quiet 10 PM to 6 AM, updates always on mobile data, downloads off, web search off', () async {
    final s = await open();
    expect(s.popUpFor, PopUpFor.serious);
    expect(s.quiet.on, isTrue);
    expect(s.quiet.label, '10 PM to 6 AM');
    expect(s.mobileForUpdates, isTrue);
    expect(s.mobileForDownloads, isFalse);
    expect(s.webSearchOn, isFalse);
  });

  test('every choice is saved and read back', () async {
    final s = await open();
    s.setPopUpFor(PopUpFor.all);
    s.setToldNoPopUps();
    s.setQuiet(const QuietHours(on: true, from: 21 * 60 + 30, to: 7 * 60));
    s.setMobileForDownloads(true);
    s.setWebSearchOn(true);
    final again = await open();
    expect(again.popUpFor, PopUpFor.all);
    expect(again.toldNoPopUps, isTrue);
    expect(again.quiet.from, 21 * 60 + 30);
    expect(again.quiet.to, 7 * 60);
    expect(again.quiet.label, '9:30 PM to 7 AM');
    expect(again.mobileForDownloads, isTrue);
    expect(again.webSearchOn, isTrue);
    again.setQuiet(again.quiet.copyWith(on: false));
    expect((await open()).quiet.on, isFalse);
  });

  test('a damaged file gives the defaults', () async {
    File('${dir.path}/preferences.json').writeAsStringSync('{not json');
    final s = await open();
    expect(s.mobileForDownloads, isFalse);
    expect(s.popUpFor, PopUpFor.serious);
  });

  test('a damaged file is kept beside it before anything is written over it', () async {
    File('${dir.path}/preferences.json').writeAsStringSync('{not json');
    final s = await open();
    s.setMobileForDownloads(true);
    expect(File('${dir.path}/preferences.json.unreadable').readAsStringSync(), '{not json');
  });

  test('an upgrade from 1.0.27 keeps every choice: weather sources, watched places, alerts, catalogues, keys it does not know', () async {
    // preferences.json as 1.0.27 and 1.0.28 wrote it (weather turned on in one tap, Home and a region watched)
    const old = {
      'popUpFor': 'all',
      'toldNoPopUps': true,
      'quiet': {'on': true, 'from': 1290, 'to': 420},
      'mobileForDownloads': true,
      'webSearchOn': false,
      'liveSourcesOn': ['alerts', 'nws-alerts-point', 'openmeteo-forecast', 'weather', 'wfigs-incidents-near', 'wfigs-perimeters-near'],
      'watchedPlaces': ['here', 'place:k1', 'region:Idaho'],
      'seenSavedPlaces': ['place:k1', 'place:k2'],
      'liveDefaultsSeen': ['ipaws-alerts-near'],
      'catalogueUrl': null,
      'extraCatalogues': ['https://example.org/catalogue.json'],
      'mobileForUpdates': true,
    };
    File('${dir.path}/preferences.json').writeAsStringSync(jsonEncode(old));
    void same(AppSettings s) {
      expect(s.popUpFor, PopUpFor.all);
      expect(s.toldNoPopUps, isTrue);
      expect((s.quiet.from, s.quiet.to), (1290, 420));
      expect(s.mobileForDownloads, isTrue);
      expect(s.liveSourcesOn, {'alerts', 'nws-alerts-point', 'openmeteo-forecast', 'weather', 'wfigs-incidents-near', 'wfigs-perimeters-near'});
      expect(s.watchedPlaces, {'here', 'place:k1', 'region:Idaho'});
      expect(s.watchHere, isTrue);
      expect(s.watchedRegions, {'Idaho'});
      expect(s.watchedSavedPlaces, {'k1'});
      expect(s.liveDefaultsSeen, {'ipaws-alerts-near'});
      expect(s.extraCatalogues, ['https://example.org/catalogue.json']);
    }

    final s = await open();
    same(s);
    // the first save writes the weather watch settings (1.0.29) and keeps the old list for an older build
    s.setWebSearchOn(true);
    final j = jsonDecode(File('${dir.path}/preferences.json').readAsStringSync()) as Map;
    expect(j['weatherWatch'], {'format': 1, 'here': true, 'regions': ['Idaho'], 'places': ['k1']});
    expect(j['watchedPlaces'], ['here', 'place:k1', 'region:Idaho']);
    expect(j['mobileForUpdates'], isTrue, reason: 'a key this build does not read is kept');
    same(await open());
    // a choice made in 1.0.29 reads back from the weather watch settings
    final t = await open();
    t.setWatchHere(false);
    t.setRegionWatched('Utah', true);
    final u = await open();
    expect(u.watchHere, isFalse);
    expect(u.watchedRegions, {'Idaho', 'Utah'});
    expect(u.watchedSavedPlaces, {'k1'});
  });

  test('one setting that cannot be read leaves the others as they were', () async {
    File('${dir.path}/preferences.json').writeAsStringSync(jsonEncode({
      'quiet': {'on': true, 'from': 'ten', 'to': 360},
      'liveSourcesOn': ['openmeteo-forecast', 'weather'],
      'watchedPlaces': ['here', 'region:Idaho'],
    }));
    final s = await open();
    expect(s.liveSourcesOn, {'openmeteo-forecast', 'weather'});
    expect(s.watchedPlaces, {'here', 'region:Idaho'});
  });

  test('the old pop-up switch reads as the one choice: off is None, on is Serious only', () async {
    File('${dir.path}/preferences.json').writeAsStringSync('{"alertPopups": false, "ringThroughExtreme": true}');
    expect((await open()).popUpFor, PopUpFor.none);
    File('${dir.path}/preferences.json').writeAsStringSync('{"alertPopups": true}');
    expect((await open()).popUpFor, PopUpFor.serious);
  });

  test('quiet hours cross midnight', () {
    const q = QuietHours();
    DateTime at(int h, int m) => DateTime(2026, 10, 26, h, m);
    expect(q.contains(at(22, 0)), isTrue);
    expect(q.contains(at(23, 59)), isTrue);
    expect(q.contains(at(0, 0)), isTrue);
    expect(q.contains(at(5, 59)), isTrue);
    expect(q.contains(at(6, 0)), isFalse);
    expect(q.contains(at(12, 0)), isFalse);
    expect(q.contains(at(21, 59)), isFalse);
    const day = QuietHours(from: 13 * 60, to: 15 * 60);
    expect(day.contains(at(14, 0)), isTrue);
    expect(day.contains(at(15, 0)), isFalse);
    expect(const QuietHours(on: false).contains(at(23, 0)), isFalse);
    expect(const QuietHours(from: 60, to: 60).contains(at(1, 0)), isFalse, reason: 'equal times are an empty window');
  });

  test('what an alert does when it arrives (read by the alert notification code)', () async {
    final s = await open();
    final night = DateTime(2026, 10, 26, 23, 30);
    final noon = DateTime(2026, 10, 26, 12);
    // Serious only (the default): only serious alerts pop up, and they ring in quiet hours too.
    expect(s.deliveryFor(serious: true, now: noon), AlertDelivery.normal);
    expect(s.deliveryFor(serious: true, now: night), AlertDelivery.normal, reason: 'serious still ring');
    expect(s.deliveryFor(serious: false, now: noon), AlertDelivery.none);
    // All alerts: the rest pop up too, silently in quiet hours.
    s.setPopUpFor(PopUpFor.all);
    expect(s.deliveryFor(serious: false, now: noon), AlertDelivery.normal);
    expect(s.deliveryFor(serious: false, now: night), AlertDelivery.silent);
    expect(s.deliveryFor(serious: true, now: night), AlertDelivery.normal);
    // None: nothing pops up.
    s.setPopUpFor(PopUpFor.none);
    expect(s.deliveryFor(serious: true, now: noon), AlertDelivery.none);
  });

  test('times are said the way people say them', () {
    expect(formatMinutes(0), '12 AM');
    expect(formatMinutes(12 * 60), '12 PM');
    expect(formatMinutes(6 * 60 + 5), '6:05 AM');
    expect(formatMinutes(22 * 60), '10 PM');
  });

  group('the mobile data rule', () {
    test('downloads are blocked on mobile data unless the switch is on, or the person says anyway', () async {
      final s = await open();
      final probe = FakeProbe(ConnectionKind.mobile);
      final p = DataPolicy(settings: s, probe: probe);
      expect(await p.blocksDownload(), isTrue);
      await expectLater(p.checkDownload(), throwsA(isA<MobileDataBlocked>()));
      await p.checkDownload(anyway: true);
      s.setMobileForDownloads(true);
      await p.checkDownload();
      s.setMobileForDownloads(false);
      probe.kind = ConnectionKind.wifi;
      await p.checkDownload();
      probe.kind = ConnectionKind.none;
      await p.checkDownload();
      probe.kind = ConnectionKind.other;
      await p.checkDownload();
    });

    test('the connection kinds from the system list', () {
      expect(ConnectivityProbe.kindOf([ConnectivityResult.wifi, ConnectivityResult.mobile]), ConnectionKind.wifi);
      expect(ConnectivityProbe.kindOf([ConnectivityResult.mobile]), ConnectionKind.mobile);
      expect(ConnectivityProbe.kindOf([ConnectivityResult.none]), ConnectionKind.none);
      expect(ConnectivityProbe.kindOf([ConnectivityResult.vpn]), ConnectionKind.other);
    });
  });

  test('sizes come from the files on disk', () async {
    final root = Directory('${dir.path}/tree')..createSync();
    File('${root.path}/a.bin').writeAsBytesSync(List.filled(1000, 1));
    Directory('${root.path}/sub/deeper').createSync(recursive: true);
    File('${root.path}/sub/b.bin').writeAsBytesSync(List.filled(2500, 1));
    File('${root.path}/sub/deeper/c.bin').writeAsBytesSync(List.filled(500, 1));
    expect(await directorySize(root), 4000);
    expect(await directorySize(Directory('${dir.path}/nothing')), 0);
    final leftovers = Directory('${dir.path}/partial')..createSync();
    File('${leftovers.path}/x.part').writeAsBytesSync(List.filled(300, 1));
    final u = StorageUsage(
      kinds: [
        DataKind(id: 'library', label: 'Library', icon: Icons.book, shared: () => {'library': root}, local: () => [null]),
        DataKind(id: 'regions', label: 'Regions', icon: Icons.map, shared: () => {'maps': Directory('${root.path}/sub')}),
        DataKind(id: 'models', label: 'Models', icon: Icons.memory),
        DataKind(id: 'videos', label: 'Videos', icon: Icons.movie, local: () => [Directory('${root.path}/sub/deeper')]),
      ],
      freeIn: () => dir,
      leftovers: () => [leftovers],
      freeSpace: (_) => 12345,
      totalSpace: (_) => 64 << 30,
    );
    await u.measure();
    expect(u.bytesOf('library'), 4000);
    expect(u.bytesOf('regions'), 0, reason: 'the files under this nested directory are counted in Library');
    expect(u.bytesOf('models'), 0);
    expect(u.bytesOf('videos'), 0);
    expect(u.usedBytes, 4000);
    expect(u.freeBytes, 12345);
    expect(u.reserveBytes, (64 << 30) ~/ 10, reason: '10% of a 64 GB phone');
    // Clean up empties the leftover folders and nothing else.
    expect(u.cleanupBytes, 300);
    expect(await u.cleanUp(), 300);
    expect(leftovers.existsSync(), isTrue);
    expect(leftovers.listSync(), isEmpty);
    expect(await directorySize(root), 4000);
  });

  test('a partial file of a download that can be carried on is not a leftover: not counted, not cleaned up', () async {
    final leftovers = Directory('${dir.path}/partial2')..createSync();
    final resumable = File('${leftovers.path}/ready.zim.part')..writeAsBytesSync(List.filled(800, 1));
    File('${leftovers.path}/junk.part').writeAsBytesSync(List.filled(200, 1));
    final u = StorageUsage(
      kinds: const [],
      freeIn: () => dir,
      leftovers: () => [leftovers],
      keep: () => {resumable.path},
      freeSpace: (_) => 1,
      totalSpace: (_) => 1,
    );
    await u.measure();
    expect(u.cleanupBytes, 200);
    expect(await u.cleanUp(), 200);
    expect(resumable.existsSync(), isTrue);
    expect([for (final f in leftovers.listSync()) f.uri.pathSegments.last], ['ready.zim.part']);
  });

  test('Clean up removes downloads that do not match their manifest (size or SHA-256), never a file without one', () async {
    final d = Directory('${dir.path}/packs')..createSync();
    File write(String name, List<int> bytes) => File('${d.path}/$name')..writeAsBytesSync(bytes);
    final good = write('good.sqlite', utf8.encode('pack'));
    final short = write('short.sqlite', utf8.encode('pac'));
    final wrong = write('wrong.sqlite', utf8.encode('pakc'));
    final mine = write('mine.sqlite', utf8.encode('saved by the person'));
    final sum = sha256Hex(utf8.encode('pack'));
    final manifests = [
      FileManifest(good.path, bytes: 4, sha256: sum),
      FileManifest(short.path, bytes: 4, sha256: sum),
      FileManifest(wrong.path, bytes: 4, sha256: sum),
      FileManifest('${d.path}/missing.sqlite', bytes: 4, sha256: sum),
    ];
    final u = StorageUsage(kinds: const [], freeIn: () => dir, manifests: () => manifests, freeSpace: (_) => 1, totalSpace: (_) => 1);
    await u.measure();
    // the size is known at once, the checksum soon after
    for (var i = 0; i < 100 && u.damagedFiles.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(u.damagedFiles.map((m) => m.path), [short.path, wrong.path]);
    expect(u.cleanupBytes, 7);
    expect(await u.cleanUp(), 7);
    expect([good.existsSync(), short.existsSync(), wrong.existsSync(), mine.existsSync()], [true, false, false, true]);
    expect(await DamagedFiles().find(manifests), isEmpty);
  });

  test('Clean up leaves a damaged group pack for repair and preserves packs on lookup failure', () async {
    final pack = File('${dir.path}/regions/offroad/build/id/offroad.sqlite')
      ..createSync(recursive: true)
      ..writeAsStringSync('broken');
    final calls = <String>[];
    var fail = true;
    final deletion = GroupDeletion((method, args) async {
      calls.add(method);
      if (method == 'group_item_for_path') {
        expect(args['path'], pack.path);
        if (fail) throw StateError('unreadable catalogue');
        return {'enabled': true, 'item': {'id': 'region-pack', 'active_circles': [{'group': 'g', 'kind': 'maps'}]}};
      }
      throw StateError('A damaged file must not hold the containing group item');
    }, enabled: () => true);
    final usage = StorageUsage(
      kinds: const [], freeIn: () => dir,
      manifests: () => [FileManifest(pack.path, bytes: 1)],
      groupDeletion: deletion,
      freeSpace: (_) => 1, totalSpace: (_) => 1,
    );
    addTearDown(usage.dispose);
    await expectLater(usage.cleanUp(), throwsStateError);
    expect(pack.readAsStringSync(), 'broken');
    fail = false;
    await usage.cleanUp();
    expect(calls, ['group_item_for_path', 'group_item_for_path']);
    expect(pack.readAsStringSync(), 'broken');
  });

  test('the space kept for the phone: 10% of storage, at least 5 GB, at most 20 GB', () {
    const gb = 1 << 30;
    expect(reserveFor(32 * gb), 5 * gb);
    expect(reserveFor(128 * gb), (128 * gb) ~/ 10);
    expect(reserveFor(512 * gb), 20 * gb);
    expect(reserveFor(null), 20 * gb, reason: 'unknown storage keeps the most');
    const s = Space(free: 30 * gb, reserve: 20 * gb);
    expect(s.usable, 10 * gb);
    expect(s.shortBy(4 * gb), 0);
    expect(s.shortBy(38 * gb), 28 * gb);
    expect(const Space(free: null, reserve: 5 * gb).shortBy(1 << 40), 0, reason: 'unknown free space does not block');
  });

  test('the version in the app is the version in pubspec.yaml', () {
    final line = File('pubspec.yaml').readAsLinesSync().firstWhere((l) => l.startsWith('version:'));
    expect(line.split(':').last.trim().split('+').first, kAppVersion);
    expect(kAppLicenceId, 'AGPL-3.0-or-later');
  });

  test('the version is <major>.<minor>.<patch>+<build>, the build number its own counter, and the version shown alone', () {
    final line = File('pubspec.yaml').readAsLinesSync().firstWhere((l) => l.startsWith('version:'));
    final m = RegExp(r'^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$').firstMatch(line);
    expect(m, isNotNull, reason: line);
    expect(m!.group(1), kAppVersion);
    expect(int.parse(m.group(2)!), kAppBuild, reason: 'the update check compares kAppBuild (the workflows read the same number)');
    expect(installedBuild, kAppBuild);
    expect(versionLabel('1.0.30', '31'), '1.0.30', reason: 'a test build shows its version, not its build number');
    expect(versionLabel('1.0.27', '27'), '1.0.27');
    expect(versionLabel('1.0.27', ''), '1.0.27');
    expect(versionLabel('', ''), kAppVersion);
  });

  test('preferences.json holds no key', () async {
    final s = await open();
    s.setWebSearchOn(true);
    final text = File('${dir.path}/preferences.json').readAsStringSync();
    expect((jsonDecode(text) as Map).keys, isNot(contains('key')));
  });
}

String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();
