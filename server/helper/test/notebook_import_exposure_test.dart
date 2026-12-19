import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:test/test.dart';

import '../../../app/lib/notebook/notebook_model.dart';
import '../../../app/lib/notebook/sync/group_notebook_sync.dart';
import '../../../app/lib/notebook/sync/sync_engine_core.dart';
import '../../../app/lib/sharing/group_share_choices.dart';
import '../../../app/lib/sharing/groups_models.dart';
import '../../../packages/cache_search/lib/src/core_dispatch.dart';
import '../../../packages/cache_search/lib/src/errors.dart';
import '../../../packages/cache_search/lib/src/native_io.dart';
import '../bin/core_notebook_store.dart';
import '../bin/folder_connections.dart';
import '../bin/notebook_sync_host.dart';
import '../bin/sharing_host.dart';

class _Rig {
  _Rig(this.library) {
    final media = Directory('${support.path}/notebook')..createSync();
    core = CoreDispatcher(() => FfiCsNative(DynamicLibrary.open(library)));
    core.handle('open', {
      'sources': [],
      'extra': {'notebook': {'db_path': '${media.path}/notebook.sqlite', 'media_dir': media.path}},
    });
    sharing = _openSharing();
    final recovery = NotebookRecoveryHost(support: support, dispatch: read, log: logs.add);
    store = CoreNotebookStore(call: (op, args) => recovery.syncWrite(sharing, op, args), mediaDir: media);
    linked = NotebookSyncHost(support: support, store: store, shareOn: () => true, log: logs.add);
    folders = FolderConnections(support: support, store: store, log: logs.add);
    addTearDown(() async {
      folders.stop();
      linked.stop();
      await sharing.stop();
      core.handle('close', const {});
      root.deleteSync(recursive: true);
    });
  }

  SharingHost _openSharing() => SharingHost(
    dataDir: Directory('${root.path}/data')..createSync(),
    supportDir: support,
    docsDir: Directory('${root.path}/docs')..createSync(),
    libraryPath: library,
    log: logs.add,
    engineConfig: {
      'group_exchange': true, 'reticulum': true, 'rns_interfaces': <String, Object?>{},
      'relay': false, 'dht': false, 'mdns': false, 'lookup': false,
    },
  )..notebookShareIdentity = identity;

  Future<void> restartSharing() async {
    await sharing.stop();
    sharing = _openSharing();
    await sharing.setUp();
  }

  final String library;
  final root = Directory.systemTemp.createTempSync('notebook-import-exposure');
  late final support = Directory('${root.path}/support')..createSync();
  final logs = <String>[];
  late final CoreDispatcher core;
  late final CoreNotebookStore store;
  late SharingHost sharing;
  late final NotebookSyncHost linked;
  late final FolderConnections folders;

  Map<String, dynamic> read(String op, Map<String, dynamic> args) =>
      (core.handle('notebook', {'op': op, 'args': args}) as Map).cast<String, dynamic>();

  Future<String> identity(String local) async => (read('group_sync_identities', {})['identities'] as List)
      .cast<Map>().singleWhere((row) => row['local_id'] == local)['sync_id'] as String;

  Future<String> makeGroup({String? includePrivate}) async {
    final group = (await sharing.call('group_create', {'name': 'Fixture group'}))['group'] as String;
    await commit(group, GroupShareDraft(enabled: true, includePrivate: [?includePrivate]), proof: true);
    return group;
  }

  Map<String, dynamic> select(String group, GroupShareDraft draft) =>
      {'group': group, 'kind': 'notebooks', 'draft': draft.toJson()};

  Future<GroupShareKindChoices> choices(String group) async => GroupShareChoices.fromJson(
    await sharing.call('group_share_state', {'group': group}),
  ).kinds[GroupSyncKind.notebooks]!;

  Future<Map<String, dynamic>> commit(String group, GroupShareDraft draft, {bool proof = false}) async {
    final args = select(group, draft);
    final preview = await sharing.call('group_share_preview', args);
    return sharing.call('group_share_commit', {...args, 'preview': preview['preview']}, fresh: proof);
  }

  Future<Notebook> book(String name, {bool private = false}) => store.saveNotebook(
    template: 'notes', def: NotebookDef(name: name, fields: const [], sort: NotebookSort.recent), private: private,
  );

  Future<NbEntry> note(Notebook book) => store.saveEntry(
    notebookId: book.id, occurredAt: '2026-12-19T09:00:00-07:00', title: 'Fixture private note', private: true,
  );

  File markdown(Directory folder) => folder.listSync(recursive: true).whereType<File>()
      .singleWhere((file) => file.path.endsWith('.md'));

  Future<Set<String>> publish(String group) async {
    final publications = <String>{};
    await GroupNotebookSync(
      notebooks: store, core: store.groupSyncCall, directory: Directory('${support.path}/notebook-sync'),
      exchange: (method, args) async {
        final result = await sharing.groupNotebookCall(method, args);
        if (method == 'group_notebook_publish' && args['group'] == group) publications.add(args['uuid'] as String);
        return result;
      },
      storePhoto: store.storePhoto,
    ).run();
    return publications;
  }

  Future<void> expectExcludedThenShare(String group, String id, {bool includePrivate = false}) async {
    final choicesAfter = await choices(group);
    expect(choicesAfter.draft.items[id], false);
    expect(choicesAfter.items.where((item) => item.id == id), isEmpty);
    expect(await publish(group), isNot(contains(id)));
    final draft = GroupShareDraft(enabled: true, items: {...choicesAfter.draft.items, id: true},
      includePrivate: {...choicesAfter.draft.includePrivate, if (includePrivate) id});
    await expectLater(commit(group, draft), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'proof_required')));
    await commit(group, draft, proof: true);
    expect((await choices(group)).items.singleWhere((item) => item.id == id).wouldSend, true);
    expect(await publish(group), contains(id));
  }
}

void main() {
  final library = Platform.environment['CACHE_CORE_LIB'];
  final skip = library == null && Platform.environment['CACHE_REQUIRE_CORE'] != '1' ? 'CACHE_CORE_LIB is not set' : null;

  test('A3 fix Notebook Off applies even with an unresolved background exclusion', () async {
    final rig = _Rig(library!);
    await rig.sharing.setUp();
    await rig.book('Existing notebook');
    final group = await rig.makeGroup();
    final queue = File('${rig.root.path}/data/notebook-import-exclusions.json');
    final pending = jsonEncode([
      {'before': {'local_id': 'missing'}, 'after': {'local_id': 'missing'}},
    ]);
    queue.writeAsStringSync(pending);
    await rig.restartSharing();
    await expectLater(rig.sharing.call('group_share_preview', rig.select(group, GroupShareDraft(enabled: true))),
        throwsStateError);
    final reply = await rig.sharing.call('group_share_narrow', rig.select(group, GroupShareDraft(enabled: false)));
    final notebooks = GroupShareChoices.fromJson(reply).kinds[GroupSyncKind.notebooks]!;
    expect(notebooks.draft.enabled, isFalse);
    expect(queue.readAsStringSync(), pending);
  }, skip: skip);

  for (final groupOn in [true, false]) {
    test('Linked import applies ${groupOn ? 'with a Group exclusion' : 'without a Group exclusion on a Linked-only server'}', () async {
      final r = _Rig(library!);
      await r.sharing.setUp();
      final book = await r.book('Imported');
      final note = await r.note(book);
      final id = await r.identity(book.id);
      final group = groupOn ? await r.makeGroup() : null;
      await r.sharing.setKind('notebooks', true);
      await r.linked.setIncluded(book.id, true);
      await r.linked.run();
      final file = r.markdown(r.linked.shareDir);
      final original = file.readAsStringSync();
      expect(original, contains('private: true'));
      file.writeAsStringSync(original.replaceFirst('private: true', 'private: false'));
      await r.linked.run();
      final saved = (await r.store.entry(note.id))!;
      expect(saved.private, false);
      if (group != null) expect((await r.choices(group)).draft.items[id], false);
      await r.linked.run();
      expect((await r.store.entry(note.id))!.rev, saved.rev);
      expect(r.linked.last!.read, 0);
      expect(r.linked.last!.failed, 0);
      expect(r.logs.where((line) => line.contains('excluded from Group sharing')), hasLength(groupOn ? 1 : 0));
      expect(r.logs.join('\n'), isNot(contains('Fixture private note')));
      if (group != null) {
        await r.expectExcludedThenShare(group, id);
      } else {
        expect(File('${r.root.path}/data/notebook-import-exclusions.json').existsSync(), false);
      }
    }, skip: skip);
  }

  test('a whole-notebook import saved while sharing is stopped is excluded before Group publishing resumes', () async {
    final r = _Rig(library!);
    await r.sharing.setUp();
    final book = await r.book('Offline import', private: true);
    final id = await r.identity(book.id);
    final group = await r.makeGroup();
    await r.sharing.stop();
    final saved = await r.store.saveNotebook(id: book.id, def: book.def, private: false);
    expect(saved.private, false);
    await r.restartSharing();
    expect(await r.publish(group), isNot(contains(id)));
    await r.expectExcludedThenShare(group, id);
    expect(r.logs.where((line) => line.contains('excluded from Group sharing')), hasLength(1));
  }, skip: skip);

  test('folder import moves the private entry and excludes the receiving notebook from its Group', () async {
    final r = _Rig(library!);
    await r.sharing.setUp();
    final source = await r.book('Source', private: true);
    final destination = await r.book('Destination');
    final note = await r.note(source);
    final id = await r.identity(destination.id);
    final group = await r.makeGroup(includePrivate: id);
    final vault = Directory('${r.root.path}/vault')..createSync();
    expect(await r.folders.connect(SyncKind.obsidian, vault.path), isNull);
    await r.folders.syncAll();
    final file = r.markdown(vault);
    final original = file.readAsStringSync();
    file.writeAsStringSync(original.replaceFirst(RegExp(r'^notebook: .*$', multiLine: true), 'notebook: Destination'));
    await r.folders.syncAll();
    final saved = (await r.store.entry(note.id))!;
    expect(saved.notebookId, destination.id);
    expect(saved.private, true);
    expect((await r.choices(group)).draft.items[id], false);
    final before = (await r.folders.handle('nbfolders.state', {}) as Map)['targets'];
    await r.folders.syncAll();
    expect((await r.store.entry(note.id))!.rev, saved.rev);
    final after = (await r.folders.handle('nbfolders.state', {}) as Map)['targets'];
    expect((after as List).single['not_added'], (before as List).single['not_added']);
    expect(r.logs.where((line) => line.contains('excluded from Group sharing')), hasLength(1));
    expect(r.logs.join('\n'), isNot(contains('Fixture private note')));
    await r.expectExcludedThenShare(group, id, includePrivate: true);
  }, skip: skip);
}
