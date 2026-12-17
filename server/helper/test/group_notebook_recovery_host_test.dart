import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:test/test.dart';

import '../../../app/lib/notebook/notebook_model.dart';
import '../../../app/lib/notebook/sync/group_notebook_state.dart';
import '../../../app/test/support/group_notebook_fixture.dart';
import '../../../app/test/support/native_group_notebook_fixture.dart';
import '../bin/core_notebook_store.dart';
import '../bin/notebook_sync_host.dart';
import '../bin/sharing_host.dart';

/// Set the test database's deadline in the past without changing the host clock.
void _expireHeldBatches(Directory support) {
  final sqlite = DynamicLibrary.open('libsqlite3.so.0');
  final open = sqlite
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Pointer<Pointer<Void>>),
        int Function(Pointer<Utf8>, Pointer<Pointer<Void>>)
      >('sqlite3_open');
  final exec = sqlite
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>, Pointer<Void>, Pointer<Void>),
        int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>, Pointer<Void>, Pointer<Void>)
      >('sqlite3_exec');
  final close = sqlite.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('sqlite3_close');
  final db = calloc<Pointer<Void>>();
  final path = '${support.path}/notebooks.sqlite'.toNativeUtf8();
  final sql = 'UPDATE recovery_batches SET expires_at=0'.toNativeUtf8();
  try {
    expect(open(path, db), 0);
    expect(exec(db.value, sql, nullptr, nullptr, nullptr), 0);
  } finally {
    if (db.value != nullptr) close(db.value);
    calloc.free(db);
    malloc.free(path);
    malloc.free(sql);
  }
}

void main() {
  for (final kind in GroupDeletionCase.values) {
    test('helper holds and restores a group-deleted ${kind.name}', skip: groupNotebookCoreSkip, () async {
      final root = await Directory.systemTemp.createTemp('group-notebook-helper-recovery');
      addTearDown(() => root.delete(recursive: true));
      final support = await Directory('${root.path}/helper').create();
      final network = GroupNotebookNetwork();
      final sender = NativeGroupNotebookPeer(root, network);
      addTearDown(sender.engine.close);
      final exchange = GroupNotebookExchange('helper', network);
      final engine = openGroupNotebookEngine(support);
      addTearDown(engine.close);
      final logs = <String>[];
      final recovery = NotebookRecoveryHost(support: support, dispatch: engine.notebook, log: logs.add);
      final store = CoreNotebookStore(call: recovery.call, mediaDir: Directory('${support.path}/notebook'));
      final sharing = SharingHost(dataDir: support, supportDir: support, docsDir: support);
      addTearDown(sharing.stop);
      final host = NotebookSyncHost(
        support: support,
        store: store,
        shareOn: () => false,
        groupExchange: exchange.exchange,
        holdGroupDelete: store.holdIncomingDelete,
        onHeldDelete: sharing.addNotebookActivity,
        log: logs.add,
      );
      addTearDown(host.stop);

      await sender.create(kind);
      await host.start();
      final entry = (await store.entry(sender.entry.id))!;
      expect(entry.title, kind.entryTitle);
      final localBook = store.notebook(entry.notebookId)!;
      if (kind == GroupDeletionCase.place) expect(engine.savedPlaces().single.name, kind.entryTitle);
      final senderBatch = await sender.delete(kind);
      await host.shareChanged({'group-notebooks'});
      await host.shareChanged({'group-notebooks'});
      expect(await store.entry(entry.id), isNull);
      expect(store.notebook(localBook.id) == null, kind == GroupDeletionCase.notebook);
      if (kind == GroupDeletionCase.place) expect(engine.savedPlaces(), isEmpty);

      final batch = (await store.listDeletedBatches()).single;
      expect(batch.kind, kind.name);
      expect(batch.objectId, kind == GroupDeletionCase.notebook ? localBook.id : entry.id);
      expect(batch.attribution!.toJson(), {
        'type': 'group',
        'member_id': 'member',
        'member_name': 'MEMBER',
        'group_id': 'family',
        'group_name': 'Family',
      });
      expect(batch.key, 'notebook:${batch.id}');
      final activity = (sharing.snapshot()['status']['log'] as List).single;
      expect(activity, containsPair('recently_deleted_key', batch.key));
      expect(activity['text'], 'MEMBER deleted ${kind.activityTitle} in Family · Restore it from Recently deleted');
      expect(logs, contains(batch.incomingDeleteLog));
      expect(batch.incomingDeleteLog, contains('member=member group=family'));

      await store.restoreDeletedBatch(batch.id);
      expect(await store.listDeletedBatches(), isEmpty);
      expect((await store.entry(entry.id))?.body, 'The original content');
      if (kind == GroupDeletionCase.place) expect(engine.savedPlaces().single.key, entry.place!.key);
      await host.run();
      await sender.pass();
      expect((await sender.store.entry(sender.entry.id))?.body, 'The original content', reason: sender.logs.join('\n'));
      expect((await sender.store.listDeletedBatches()).map((b) => b.key), isNot(contains(senderBatch.key)));
      if (kind == GroupDeletionCase.place) expect(sender.engine.savedPlaces().single.key, sender.entry.place!.key);
    });
  }

  test(
    'an edit already preserved as a private draft is not imported live after the hold expires',
    skip: !Platform.isLinux ? 'Linux SQLite fixture' : groupNotebookCoreSkip,
    () async {
      final root = await Directory.systemTemp.createTemp('group-notebook-expired-edit');
      addTearDown(() => root.delete(recursive: true));
      final network = GroupNotebookNetwork();
      final sender = NativeGroupNotebookPeer(root, network, clockLead: Duration.zero);
      final receiver = NativeGroupNotebookPeer(root, network, author: 'receiver');
      final editor = NativeGroupNotebookPeer(root, network, author: 'editor');
      for (final peer in [sender, receiver, editor]) {
        addTearDown(peer.engine.close);
      }
      await sender.create(GroupDeletionCase.entry);
      await receiver.pass();
      await editor.pass();
      final entry = (await editor.store.entry(sender.entry.id))!;
      final target = (await receiver.store.entry(entry.id))!.notebookId;
      await sender.delete(GroupDeletionCase.entry);
      await receiver.pass();
      await editor.store.saveEntry(
        id: entry.id,
        notebookId: entry.notebookId,
        occurredAt: entry.occurredAt,
        title: entry.title,
        body: 'After deletion',
      );
      await editor.pass();
      await receiver.pass();
      final draft = (await receiver.store.entries(target)).single;
      expect(draft.draft, isTrue);
      expect(draft.private, isTrue);
      expect(draft.body, 'After deletion');
      _expireHeldBatches(receiver.support);
      await receiver.store.purgeExpiredDeletedBatches();
      expect(await receiver.store.listDeletedBatches(), isEmpty);
      await receiver.pass();
      expect((await receiver.store.entries(target)).map((entry) => entry.id), [draft.id]);
      expect(await receiver.store.entry(entry.id), isNull);

      // The stored draft also suffices if the conflict marker was not saved.
      final state = GroupNotebookState(File('${receiver.support.path}/notebook-sync/group-v1.json'));
      await state.load();
      state.circles['family']!.books[target]!.entries[entry.id]!.conflictStamp = null;
      await state.save();
      await receiver.pass();
      expect((await receiver.store.entries(target)).map((entry) => entry.id), [draft.id]);
    },
  );

  for (final deleteKind in [GroupDeletionCase.entry, GroupDeletionCase.notebook]) {
    test(
      'an edit to a held ${deleteKind.name} is preserved in a private recovery draft',
      skip: groupNotebookCoreSkip,
      () async {
        final root = await Directory.systemTemp.createTemp('group-notebook-late-edit');
        addTearDown(() => root.delete(recursive: true));
        final network = GroupNotebookNetwork();
        final sender = NativeGroupNotebookPeer(root, network, clockLead: Duration.zero);
        final receiver = NativeGroupNotebookPeer(root, network, author: 'receiver');
        final editor = NativeGroupNotebookPeer(root, network, author: 'editor');
        for (final peer in [sender, receiver, editor]) {
          addTearDown(peer.engine.close);
        }
        await sender.create(deleteKind);
        await receiver.pass();
        await editor.pass();
        final before = (await editor.store.entry(sender.entry.id))!;
        final target = (await receiver.store.entry(before.id))!.notebookId;
        await sender.delete(deleteKind);
        await receiver.pass();
        expect(await receiver.store.entry(before.id), isNull);
        expect((await receiver.store.listDeletedBatches()).single.attribution?.toJson()['member_id'], 'member');

        final marker = network.offers['member']!.values
            .map((offer) => jsonDecode(offer['body'] as String))
            .map((body) => deleteKind == GroupDeletionCase.entry ? body['entries'][before.id] : body['definition'])
            .whereType<Map>()
            .where((mark) => mark['deleted'] == true)
            .single;
        final after = marker['at'] as int;
        final delay = after - DateTime.now().millisecondsSinceEpoch + 1;
        if (delay > 0) await Future<void>.delayed(Duration(milliseconds: delay));
        await editor.store.saveEntry(
          id: before.id,
          notebookId: before.notebookId,
          occurredAt: before.occurredAt,
          title: before.title,
          body: 'Edited after the deletion',
        );
        final following = await editor.store.saveEntry(
          notebookId: before.notebookId,
          occurredAt: before.occurredAt,
          title: 'Following entry',
        );
        await editor.pass();
        await receiver.pass();
        if (deleteKind == GroupDeletionCase.entry) {
          expect((await receiver.store.entry(following.id))?.title, 'Following entry');
        } else {
          expect(await receiver.store.storedNotebook(target), isNull);
        }
        expect(await receiver.store.entry(before.id), isNull);
        final held = (await receiver.store.listDeletedBatches()).single;
        final snapshot = (await receiver.store.heldSyncEntry(before.id))!;
        expect(snapshot.entry.body, 'The original content');
        Future<List<NbEntry>> drafts() async => [
          for (final book in receiver.store.notebooks)
            ...(await receiver.store.entries(book.id)).where((entry) => entry.draft),
        ];
        final draft = (await drafts()).single;
        expect(draft.body, 'Edited after the deletion');
        expect(draft.private, isTrue);
        await receiver.pass();
        expect(await drafts(), hasLength(1));
        await receiver.store.restoreDeletedBatch(held.id);
        expect((await receiver.store.entry(before.id))?.body, 'Edited after the deletion');
      },
    );
  }
}
