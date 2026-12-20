// The native fixture uses the same store adapter as the headless helper.
// ignore_for_file: avoid_relative_lib_imports

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:cache_search/cache_search.dart'
    show CacheSearchException, SyncCore;
import 'package:flutter_test/flutter_test.dart';

import '../../packages/cache_search/lib/src/engine.dart';
import '../../packages/cache_search/lib/src/native_io.dart';
import '../../server/helper/bin/core_notebook_store.dart';
import '../lib/notebook/notebook_model.dart';
import '../lib/notebook/sync/folder.dart';
import '../lib/notebook/sync/group_notebook_sync.dart';
import '../lib/notebook/sync/sync_engine_core.dart';
import '../lib/notebook/templates_model.dart';
import 'support/native_group_notebook_fixture.dart';

const _linkedName = 'Linked field book';
const _localName = 'Local field book';
const _definitionPath = '.cache/notebooks.json';

void main() {
  late Directory root, receiver;
  late IoFolder folder;
  late CoreNotebookStore store, sender;
  late SyncCore sync;
  late String group;
  late Notebook incoming, local;
  late Map definition;
  late Map<String, String?> markdown;

  Future<void> linkedPass(CoreNotebookStore device, String id) async {
    final report = await NotebookSyncCore(
      notebook: device,
      kind: SyncKind.share,
      folder: folder,
      stateFile: File('${root.path}/$id.json'),
      templates: () async => const Templates([], []),
    ).run();
    expect(report.failed, 0);
  }

  Map wireDefinition(String text) => (jsonDecode(text)['notebooks'] as List)
      .cast<Map>()
      .singleWhere((row) => row['def']['name'] == _linkedName);

  Map<String, Object?> request(Map<String, Object?> draft) => {
    'group': group,
    'kind': 'notebooks',
    'draft': draft,
  };

  Map row(Map<String, dynamic> preview, String name) =>
      (preview['items'] as List).cast<Map>().singleWhere(
        (item) => item['name'] == name,
      );

  Future<Set<String>> project() async {
    final published = <String>{};
    await GroupNotebookSync(
      notebooks: store,
      core: store.groupSyncCall,
      exchange: (op, args) async {
        final reply = await sync.call(op, args);
        if (op == 'group_notebook_publish') {
          published.add(args['uuid'] as String);
        }
        return reply;
      },
      directory: Directory('${receiver.path}/group-sync'),
      storePhoto: store.storePhoto,
    ).run();
    return published;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('linked-notebook-origin');
    addTearDown(() => root.delete(recursive: true));
    CoreNotebookStore openStore(Directory support) {
      support.createSync();
      // The optional map store eagerly creates its own local Saved Places book.
      // Leave it out so this fixture can exercise the Linked creation path.
      final engine = SearchEngine.open(
        FfiCsNative(DynamicLibrary.open(groupNotebookCoreLibrary!)),
        const [],
        extra: groupNotebookCoreConfig(support)..remove('user'),
      );
      addTearDown(engine.close);
      return CoreNotebookStore(
        call: engine.notebook,
        mediaDir: Directory('${support.path}/notebook'),
      );
    }

    sender = openStore(Directory('${root.path}/sender'));
    receiver = Directory('${root.path}/receiver');
    store = openStore(receiver);
    final linked = Directory('${root.path}/linked')..createSync();
    folder = IoFolder(linked.path);
    final sent = await sender.saveNotebook(
      template: 'notes',
      def: const NotebookDef(name: _linkedName, fields: []),
    );
    await sender.saveEntry(
      notebookId: sent.id,
      occurredAt: '2026-12-19T09:00:00-07:00',
      title: 'Linked entry',
    );
    await linkedPass(sender, 'sender');
    definition = wireDefinition((await folder.readText(_definitionPath))!);
    markdown = {
      for (final file in await folder.list(''))
        if (file.path.endsWith('.md'))
          file.path: await folder.readText(file.path),
    };
    expect(markdown, isNotEmpty);
    local = await store.saveNotebook(
      template: 'notes',
      def: const NotebookDef(name: _localName, fields: []),
    );
    await linkedPass(store, 'receiver');
    incoming = store.notebooks.singleWhere((book) => book.name == _linkedName);
    expect((await store.entries(incoming.id)).single.title, 'Linked entry');
    sync = await SyncCore.open({
      'dir': '${receiver.path}/sync',
      'network': false,
      'reticulum': true,
      'rns_interfaces': <String, Object?>{},
      'group_exchange': true,
      'group_notebook_db': '${receiver.path}/notebooks.sqlite',
    }, libraryPath: groupNotebookCoreLibrary);
    addTearDown(sync.close);
    group =
        (await sync.call('group_create', {'name': 'Family'}))['group']
            as String;
  });

  test(
    'whole-kind preview and projection include local books and leave Linked imports off',
    skip: groupNotebookCoreSkip,
    () async {
      final on = request({'enabled': true});
      final shown = await sync.call('group_share_preview', on);
      expect(shown['new_items_note'], 'public_notebooks');
      expect(row(shown, _localName)['selected'], isTrue);
      expect(row(shown, _localName)['would_send'], isTrue);
      expect(row(shown, _linkedName)['selected'], isFalse);
      expect(row(shown, _linkedName)['would_send'], isFalse);
      await sync.call('group_share_commit', {
        ...on,
        'preview': shown['preview'],
        'owner_checked': true,
      });
      final offered = await project();
      expect(offered, contains(row(shown, _localName)['id']));
      expect(offered, isNot(contains(row(shown, _linkedName)['id'])));
    },
  );

  test(
    'an explicit Linked tick widens an already enabled kind and needs owner proof',
    skip: groupNotebookCoreSkip,
    () async {
      final on = request({'enabled': true});
      final initial = await sync.call('group_share_preview', on);
      await sync.call('group_share_commit', {
        ...on,
        'preview': initial['preview'],
        'owner_checked': true,
      });
      final id = row(initial, _linkedName)['id'] as String;
      final tick = request({
        'enabled': true,
        'items': {id: true},
      });
      final shown = await sync.call('group_share_preview', tick);
      expect(shown['widening'], isTrue);
      expect(row(shown, _linkedName)['would_send'], isTrue);
      final commit = {...tick, 'preview': shown['preview']};
      await expectLater(
        sync.call('group_share_commit', commit),
        throwsA(
          isA<CacheSearchException>().having(
            (e) => e.code,
            'code',
            'proof_required',
          ),
        ),
      );
      await sync.call('group_share_commit', {...commit, 'owner_checked': true});
      expect(await project(), contains(id));
    },
  );

  test(
    'the Linked origin stays local and survives a notebook edit',
    skip: groupNotebookCoreSkip,
    () async {
      expect(
        jsonEncode(wireDefinition((await folder.readText(_definitionPath))!)),
        jsonEncode({...definition, 'id': incoming.id}),
      );
      for (final file in markdown.entries) {
        expect(await folder.readText(file.key), file.value);
      }
      final name = 'Edited Linked field book';
      await store.saveNotebook(
        id: incoming.id,
        def: incoming.def.copyWith(name: name),
      );
      final snapshot = await store.groupSyncCall('group_sync_identities', {});
      final identities = (snapshot['identities'] as List).cast<Map>();
      final original = identities.singleWhere(
        (row) => row['local_id'] == local.id,
      );
      final edited = identities.singleWhere(
        (row) => row['local_id'] == incoming.id,
      );
      expect(original['linked_origin'], isNot(isTrue));
      expect(edited['linked_origin'], isTrue);
      final shown = await sync.call(
        'group_share_preview',
        request({'enabled': true}),
      );
      expect(row(shown, name)['selected'], isFalse);
    },
  );

  test(
    'Linked origin also covers a new Saved Places notebook',
    skip: groupNotebookCoreSkip,
    () async {
      final places = await sender.ensureSavedPlaces();
      final entry = await sender.saveEntry(
        notebookId: places.id,
        occurredAt: '2026-12-19T09:00:00-07:00',
        title: 'Linked campsite',
        place: const NbPlace(lat: 44.2, lon: -115.4),
      );
      await linkedPass(sender, 'sender');
      await linkedPass(store, 'receiver');
      final received = store.notebooks.singleWhere((book) => book.savedPlaces);
      expect((await store.entry(entry.id))?.notebookId, received.id);
      final on = request({'enabled': true});
      final shown = await sync.call('group_share_preview', on);
      final saved = (shown['items'] as List).cast<Map>().singleWhere(
        (row) => row['saved_places'] == true,
      );
      expect(saved['would_send'], isFalse);
      expect(shown['places_warning'], isFalse);
      final explicit = await sync.call(
        'group_share_preview',
        request({
          'enabled': true,
          'items': {saved['id'] as String: true},
        }),
      );
      expect(explicit['places_warning'], isTrue);
    },
  );
}
