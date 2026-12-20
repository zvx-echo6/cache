import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:test/test.dart';

import '../../../app/lib/notebook/notebook_store.dart';
import '../../../app/test/support/group_notebook_fixture.dart';
import '../../../packages/cache_search/lib/src/core_dispatch.dart';
import '../../../packages/cache_search/lib/src/native_io.dart';
import '../bin/line_protocol.dart';
import '../bin/notebook_sync_host.dart';
import '../bin/sharing_host.dart';

void main() {
  final library = Platform.environment['CACHE_CORE_LIB'];
  final requireCore = Platform.environment['CACHE_REQUIRE_CORE'] == '1';

  test('browser saves check current notebook and private-entry exposure against the native group choices', () async {
    final root = Directory.systemTemp.createTempSync('browser-notebook-owner');
    final support = Directory('${root.path}/support')..createSync();
    final notebook = Directory('${support.path}/notebook')..createSync();
    final core = CoreDispatcher(() => FfiCsNative(DynamicLibrary.open(library!)));
    core.handle('open', {
      'sources': [],
      'extra': {'notebook': {'db_path': '${notebook.path}/notebook.sqlite', 'media_dir': notebook.path}},
    });
    final host = SharingHost(
      dataDir: Directory('${root.path}/data')..createSync(),
      supportDir: support, docsDir: Directory('${root.path}/docs')..createSync(),
      libraryPath: library,
      engineConfig: {
        'group_exchange': true, 'reticulum': true, 'rns_interfaces': <String, Object?>{},
        'relay': false, 'dht': false, 'mdns': false, 'lookup': false,
      },
    );
    addTearDown(() async {
      await host.stop();
      core.handle('close', const {});
      root.deleteSync(recursive: true);
    });
    Map<String, dynamic> read(String op, Map<String, dynamic> args) =>
        (core.handle('notebook', {'op': op, 'args': args}) as Map).cast<String, dynamic>();
    host.notebookShareIdentity = (id) async => (read('group_sync_identities', {})['identities'] as List)
        .cast<Map>().singleWhere((row) => row['local_id'] == id)['sync_id'] as String;
    Future<Map> save(String op, Map<String, Object?> args, {bool checked = false}) async => jsonDecode(await handleLine(
      jsonEncode({'id': 1, 'op': 'notebook', 'args': {'op': op, 'args': args, if (checked) 'fresh_ok': true}}),
      core, notebookSave: (request, write) => saveNotebookFromBrowser(request, write, read: read, groupExchange: true, sharing: host),
    )) as Map;
    Future<Map<String, dynamic>> share(String method, Map<String, dynamic> args, {bool checked = false}) => host.call(method, args, fresh: checked);

    final definition = {'name': 'Local notebook', 'fields': <Object>[], 'shape': {'sort': 'recent'}};
    final book = read('notebook_save', {'template': 'notes', 'def': definition, 'private': true});
    final args = {'id': book['id'], 'def': definition};
    // The unopened helper can establish that there are no saved memberships.
    expect((await save('notebook_save', {...args, 'private': false}))['ok'], true);
    expect((await save('notebook_save', {...args, 'private': true}))['ok'], true);
    await host.setUp();
    final group = (await share('group_create', {'name': 'Family'}))['group'];
    final select = {'group': group, 'kind': 'notebooks', 'draft': {'enabled': true}};
    final preview = await share('group_share_preview', select);
    await share('group_share_commit', {...select, 'preview': preview['preview']}, checked: true);
    final refused = await save('notebook_save', {...args, 'private': false, 'owner_checked': true, 'fresh_ok': true});
    expect((refused['error'] as Map)['code'], 'proof_required');
    expect(read('notebook', {'id': book['id']})['private'], true);
    expect((await save('notebook_save', args))['ok'], true);
    final sourceMerge = {
      'notebook': {...args, 'private': false}, 'now': '2026-12-19T09:00:00-07:00', 'rows': <Object>[],
    };
    final deniedMerge = await save('source_merge', sourceMerge);
    expect(deniedMerge['error']?['code'], 'proof_required');
    expect(read('notebook', {'id': book['id']})['private'], true);

    final linkedDefinition = {...definition, 'name': 'Linked import'};
    final linked = read('notebook_save', {
      'template': 'notes', 'def': linkedDefinition, 'private': true, 'linked_import': true,
    });
    expect(linked['linked_origin'], true);
    final linkedEdit = {'id': linked['id'], 'def': linkedDefinition};
    // This exposure is only to Linked until the book is explicitly ticked in the group.
    expect((await save('notebook_save', {...linkedEdit, 'private': false}))['ok'], true);
    final linkedId = await host.notebookShareIdentity!(linked['id'] as String);
    final pickLinked = {...select, 'draft': {'enabled': true, 'items': {linkedId: true}}};
    final linkedPreview = await share('group_share_preview', pickLinked);
    await share('group_share_commit', {...pickLinked, 'preview': linkedPreview['preview']}, checked: true);
    expect((await save('notebook_save', {...linkedEdit, 'private': true}))['ok'], true);
    expect((await save('notebook_save', {...linkedEdit, 'private': false}))['error']?['code'], 'proof_required');

    await share('groups_set_enabled', {'on': false});
    final uncertain = await save('notebook_save', {...args, 'private': false});
    expect((uncertain['error'] as Map)['code'], 'proof_required');
    expect((await save('notebook_save', {...args, 'private': false}, checked: true))['ok'], true);
    await share('groups_set_enabled', {'on': true});
    expect((await save('notebook_save', {...args, 'private': true}))['ok'], true);
    expect((await save('source_merge', sourceMerge, checked: true))['ok'], true);

    final entryArgs = {'notebook_id': book['id'], 'occurred_at': '2026-12-19T09:00:00-07:00', 'title': 'Note'};
    final entry = read('entry_save', {...entryArgs, 'private': true});
    final unprivate = {...entryArgs, 'id': entry['id'], 'private': false};
    final deniedEntry = await save('entry_save', unprivate);
    expect((deniedEntry['error'] as Map)['code'], 'proof_required');
    expect(read('entry', {'id': entry['id']})['private'], true);
    expect((await save('entry_save', unprivate, checked: true))['ok'], true);
    expect(read('entry', {'id': entry['id']})['private'], false);

    final id = await host.notebookShareIdentity!(book['id'] as String);
    final allowPrivate = {...select, 'draft': {'enabled': true, 'include_private': [id]}};
    final privatePreview = await share('group_share_preview', allowPrivate);
    await share('group_share_commit', {...allowPrivate, 'preview': privatePreview['preview']}, checked: true);
    final other = read('notebook_save', {
      'template': 'notes', 'def': {...definition, 'name': 'Private source'}, 'private': true,
    });
    final inherited = read('entry_save', {...entryArgs, 'notebook_id': other['id'], 'private': false});
    final inheritedMove = {...entryArgs, 'id': inherited['id'], 'private': false};
    expect((await save('entry_save', inheritedMove))['error']?['code'], 'proof_required');
    expect(read('entry', {'id': inherited['id']})['notebook_id'], other['id']);
    expect((await save('entry_save', inheritedMove, checked: true))['ok'], true);

    final state = await share('group_share_state', {'group': group});
    final basis = (state['kinds'] as List).cast<Map>().singleWhere((row) => row['kind'] == 'notebooks');
    await share('group_share_narrow', {
      ...select,
      'selection_generation': basis['selection_generation'],
      'draft': {'enabled': true, 'items': {id: false}},
    });
    expect((await save('notebook_save', {...args, 'private': true}))['ok'], true);
    expect((await save('notebook_save', {...args, 'private': false}))['ok'], true);
  }, skip: library == null && !requireCore ? 'CACHE_CORE_LIB is not set' : null);

  test('browser requests cannot call the helper’s internal group notebook store operations', () async {
    final dispatcher = CoreDispatcher(() => throw StateError('An internal notebook op reached the browser dispatcher'));
    for (final op in ['group_sync_identities', 'group_sync_save_notebook', 'group_sync_save_entry']) {
      final reply =
          jsonDecode(
                await handleLine(
                  jsonEncode({
                    'id': 1,
                    'op': 'notebook',
                    'args': {'op': op, 'args': {}},
                  }),
                  dispatcher,
                ),
              )
              as Map;
      expect(reply['ok'], isFalse);
      expect(reply['error']['code'], 'forbidden');
    }
  });

  test('headless group notebook passes run with the linked share off and call recovery', () async {
    final root = Directory.systemTemp.createTempSync('group-notebook-helper');
    addTearDown(() => root.deleteSync(recursive: true));
    final network = GroupNotebookNetwork();
    final phone = GroupNotebookDevice(root, 'phone', network);
    final helper = GroupNotebookDevice(root, 'helper', network);
    final host = NotebookSyncHost(
      support: helper.support,
      store: helper.store,
      shareOn: () => false,
      groupExchange: helper.exchange,
      holdGroupDelete: helper.hold,
      onHeldDelete: (text, key) => helper.activities.add((text, key)),
      log: helper.logs.add,
      clock: () => DateTime.fromMillisecondsSinceEpoch(helper.clock, isUtc: true),
    );
    addTearDown(host.stop);
    final camp = phone.book('Camp');
    final entry = phone.entry(camp, 'Field entry', photos: ['image']);
    await phone.photo('image', [7, 8, 9]);
    await phone.pass();
    await host.start();
    expect(host.passes, 0);
    expect(helper.entries[entry.id]!['title'], 'Field entry');
    final photo = (helper.entries[entry.id]!['photos'] as List).single['id'] as String;
    expect(await helper.store.photoBytes(photo), [7, 8, 9]);
    phone.advance(1000);
    phone.entries.remove(entry.id);
    await phone.pass();
    await host.shareChanged({'group-notebooks'});
    expect(helper.entries.containsKey(entry.id), isFalse);
    expect(helper.held.single.kind, IncomingNotebookDeleteKind.entry);
    expect(helper.held.single.attribution.memberId, 'phone');
    expect(helper.activities.single, (
      'PHONE deleted held fixture in Family · Restore it from Recently deleted',
      'notebook:held-1',
    ));
    expect(helper.logs.any((line) => line.startsWith('delete held: key=linked:held-1 kind=entry ')), isTrue);
    expect(helper.hardDeletes, isEmpty);
  });
}
