import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../../app/test/support/group_notebook_fixture.dart';
import '../../../app/test/support/native_group_notebook_fixture.dart';
import '../bin/core_notebook_store.dart';
import '../bin/notebook_sync_host.dart';
import '../bin/sharing_host.dart';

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

  test('a newer group edit wins after an entry is held', skip: groupNotebookCoreSkip, () async {
    final root = await Directory.systemTemp.createTemp('group-notebook-late-edit');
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
    final before = (await editor.store.entry(sender.entry.id))!;
    await sender.delete(GroupDeletionCase.entry);
    await receiver.pass();
    expect(await receiver.store.entry(before.id), isNull);
    expect((await receiver.store.listDeletedBatches()).single.attribution?.toJson()['member_id'], 'member');

    final marker = network.offers['member']!.values
        .map((offer) => jsonDecode(offer['body'] as String)['entries'][before.id])
        .whereType<Map>()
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
    await editor.pass();
    await receiver.pass();
    expect(
      (await receiver.store.entry(before.id))?.body,
      'Edited after the deletion',
      reason: receiver.logs.join('\n'),
    );
  });
}
