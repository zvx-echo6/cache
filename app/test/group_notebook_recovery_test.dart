import 'dart:ffi';
import 'dart:io';

import 'package:cache/notebook/notebook_state.dart';
import 'package:cache/notebook/sync/connections.dart';
import 'package:cache/platform/app_log.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/group_notebook_fixture.dart';
import 'support/native_group_notebook_fixture.dart';

CsNative _openNative() => FfiCsNative(DynamicLibrary.open(groupNotebookCoreLibrary!));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final kind in GroupDeletionCase.values) {
    test('phone holds and restores a group-deleted ${kind.name}', skip: groupNotebookCoreSkip, () async {
      final root = await Directory.systemTemp.createTemp('group-notebook-recovery');
      addTearDown(() => root.delete(recursive: true));
      final support = await Directory('${root.path}/phone').create();
      final logDir = Directory('${support.path}/logs');
      await appLog.open(logDir);
      addTearDown(appLog.close);
      final network = GroupNotebookNetwork();
      final sender = NativeGroupNotebookPeer(root, network);
      addTearDown(sender.engine.close);
      final exchange = GroupNotebookExchange('phone', network);
      final core = await SearchCore.open(const [], native: _openNative, extra: groupNotebookCoreConfig(support));
      addTearDown(core.close);
      final state = NotebookState(
        backend: CoreNotebookBackend(() async => core),
        mediaDir: () async => Directory('${support.path}/notebook'),
      );
      addTearDown(state.dispose);
      final sharing = SharingState(
        policy: DataPolicy(settings: AppSettings()),
        supportDir: () async => support,
        kinds: const [],
      );
      addTearDown(sharing.dispose);
      final connections = NotebookConnections(
        notebook: state,
        dir: () async => Directory('${support.path}/notebook-sync'),
        shareOn: () => false,
        groupExchange: exchange.exchange,
        storePhoto: (id, bytes) async => fail('No photos expected'),
        holdGroupDelete: state.holdIncomingDelete,
        onHeldDelete: (line, key) => sharing.addActivity(line, recentlyDeletedKey: key),
      );
      addTearDown(connections.dispose);

      await sender.create(kind);
      await connections.syncAll();
      final entry = (await state.entry(sender.entry.id))!;
      expect(entry.title, kind.entryTitle);
      final localBook = state.notebook(entry.notebookId)!;
      if (kind == GroupDeletionCase.place) expect((await core.savedPlaces()).single.name, kind.entryTitle);
      final senderBatch = await sender.delete(kind);
      await connections.syncAll();
      await connections.syncAll();
      expect(await state.entry(entry.id), isNull);
      expect(state.notebook(localBook.id) == null, kind == GroupDeletionCase.notebook);
      if (kind == GroupDeletionCase.place) expect(await core.savedPlaces(), isEmpty);

      final batch = (await state.listDeletedBatches()).single;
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
      expect(sharing.activity.single, containsPair('recently_deleted_key', batch.key));
      expect(
        sharing.activity.single['text'],
        'MEMBER deleted ${kind.activityTitle} in Family · Restore it from Recently deleted',
      );
      await appLog.flush();
      expect(await File('${logDir.path}/cache.log').readAsLines(), contains(endsWith(batch.incomingDeleteLog)));
      expect(batch.incomingDeleteLog, contains('member=member group=family'));

      await state.restoreDeletedBatch(batch.id);
      expect(await state.listDeletedBatches(), isEmpty);
      expect((await state.entry(entry.id))?.body, 'The original content');
      if (kind == GroupDeletionCase.place) expect((await core.savedPlaces()).single.key, entry.place!.key);
      await connections.syncAll();
      await sender.pass();
      expect((await sender.store.entry(sender.entry.id))?.body, 'The original content', reason: sender.logs.join('\n'));
      expect((await sender.store.listDeletedBatches()).map((b) => b.key), isNot(contains(senderBatch.key)));
      if (kind == GroupDeletionCase.place) expect(sender.engine.savedPlaces().single.key, sender.entry.place!.key);
    });
  }
}
