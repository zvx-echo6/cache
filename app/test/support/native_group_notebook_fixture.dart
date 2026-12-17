// The headless helper uses the same native-store fixture.
// ignore_for_file: avoid_relative_lib_imports

import 'dart:ffi';
import 'dart:io';

import '../../../packages/cache_search/lib/src/engine.dart';
import '../../../packages/cache_search/lib/src/native_io.dart';
import '../../../server/helper/bin/core_notebook_store.dart';
import '../../lib/notebook/notebook_model.dart';
import '../../lib/notebook/notebook_store.dart';
import '../../lib/notebook/sync/group_notebook_sync.dart';
import 'group_notebook_fixture.dart';

final groupNotebookCoreLibrary = Platform.environment['CACHE_CORE_LIB'];
final groupNotebookCoreSkip =
    (groupNotebookCoreLibrary == null || groupNotebookCoreLibrary!.isEmpty) &&
        Platform.environment['CACHE_REQUIRE_CORE'] != '1'
    ? 'CACHE_CORE_LIB is not set'
    : null;

Map<String, dynamic> groupNotebookCoreConfig(Directory support) => {
  'notebook': {'db_path': '${support.path}/notebooks.sqlite', 'media_dir': '${support.path}/notebook'},
  'user': {'db_path': '${support.path}/user.sqlite'},
};

SearchEngine openGroupNotebookEngine(Directory support) => SearchEngine.open(
  FfiCsNative(DynamicLibrary.open(groupNotebookCoreLibrary!)),
  const [],
  extra: groupNotebookCoreConfig(support),
);

enum GroupDeletionCase {
  notebook('Camp', 'Field notes'),
  entry('Field notes', 'Field notes'),
  place('Trailhead', 'Trailhead');

  const GroupDeletionCase(this.activityTitle, this.entryTitle);
  final String activityTitle, entryTitle;
}

/// The publishing member and its native Recently deleted store. Only package
/// delivery is simulated, at the same boundary as GroupNotebookSync.
class NativeGroupNotebookPeer {
  NativeGroupNotebookPeer(
    Directory root,
    GroupNotebookNetwork network, {
    String author = 'member',
    this.clockLead = const Duration(minutes: 5),
  }) : support = Directory('${root.path}/$author')..createSync(),
       exchange = GroupNotebookExchange(author, network) {
    engine = openGroupNotebookEngine(support);
    store = CoreNotebookStore(call: engine.notebook, mediaDir: Directory('${support.path}/notebook'));
  }

  final Directory support;
  final Duration clockLead;
  final GroupNotebookExchange exchange;
  late final SearchEngine engine;
  late final CoreNotebookStore store;
  late Notebook book;
  late NbEntry entry;
  final logs = <String>[];

  Future<void> create(GroupDeletionCase kind) async {
    final place = kind == GroupDeletionCase.place;
    book = place
        ? await store.ensureSavedPlaces()
        : await store.saveNotebook(
            template: 'log',
            def: const NotebookDef(name: 'Camp', fields: []),
          );
    entry = await store.saveEntry(
      notebookId: book.id,
      occurredAt: '2026-12-17T10:00:00-07:00',
      title: kind.entryTitle,
      body: 'The original content',
      place: place ? const NbPlace(lat: 44.2, lon: -115.4, label: 'Trailhead') : null,
    );
    await pass();
  }

  Future<DeletedNotebookBatch> delete(GroupDeletionCase kind) async {
    final batch = switch (kind) {
      GroupDeletionCase.notebook => await store.deleteNotebookToBatch(book.id),
      GroupDeletionCase.entry => await store.deleteEntryToBatch(entry.id),
      GroupDeletionCase.place => await store.deleteSavedPlaceToBatch(entry.place!.key!),
    };
    await pass();
    return batch;
  }

  Future<void> pass() => GroupNotebookSync(
    notebooks: store,
    core: store.groupSyncCall,
    exchange: exchange.exchange,
    directory: Directory('${support.path}/notebook-sync'),
    storePhoto: store.storePhoto,
    holdDelete: store.holdIncomingDelete,
    log: logs.add,
    // The restoring member's wall clock is behind this deletion.
    clock: () => DateTime.now().add(clockLead),
  ).run();
}
