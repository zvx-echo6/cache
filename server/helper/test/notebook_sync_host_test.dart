// Notebook sync on the server (L4 slice 6b): the helper keeps the notebooks in the core and `<support>/notebook-share` the same with
// no browser open, through the phone's engine over a CoreNotebookStore. A phone is simulated by the same engine over its own notebooks
// and the same folder. The sharing host runs on a fake engine, so what it tells the engine (off lists, photo gate, history) is read
// from the calls.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import '../../../app/lib/notebook/notebook_model.dart';
import '../../../app/lib/notebook/sync/folder.dart';
import '../../../app/lib/notebook/sync/sync_engine_core.dart';
import '../../../app/lib/notebook/templates_model.dart';
import '../../../packages/cache_search/lib/src/errors.dart';
import '../bin/core_notebook_store.dart';
import '../bin/notebook_sync_host.dart';
import '../bin/sharing_host.dart';
import 'sharing_host_test.dart' show FakeCore, FakeDisk, until;

/// The core's notebook ops in memory (cache_notebook): enough of them for the engine, with a rev that goes up at every save.
class FakeNotebookCore {
  final Map<String, Map<String, dynamic>> books = {};
  final Map<String, Map<String, dynamic>> entries = {};
  final List<String> ops = [];
  final List<Map<String, dynamic>> held = [];
  static int _next = 0;

  Map<String, dynamic> call(String op, Map<String, dynamic> a) {
    ops.add(op);
    switch (op) {
      case 'notebooks':
        return {'notebooks': books.values.toList()};
      case 'notebook':
        return books[a['id']] ?? (throw const CacheSearchException('not_found', 'no such notebook'));
      case 'notebook_save':
        final id = (a['id'] as String?) ?? 'nb${++_next}';
        final old = books[id];
        return books[id] = {
          'id': id,
          'template': a['template'] ?? old?['template'] ?? 'notes',
          'def': a['def'],
          'private': a['private'] ?? old?['private'] ?? false,
          'map': a['map'] ?? old?['map'] ?? true,
          'template_ref': a['template_ref'] ?? old?['template_ref'],
        };
      case 'entries':
        return {'entries': [for (final e in entries.values) if (e['notebook_id'] == a['notebook_id']) e]};
      case 'entry':
        return entries[a['id']] ?? (throw const CacheSearchException('not_found', 'no such entry'));
      case 'entry_save':
        final id = (a['id'] as String?) ?? 'e${++_next}';
        return entries[id] = {
          'id': id,
          'notebook_id': a['notebook_id'],
          'occurred_at': a['occurred_at'],
          'title': a['title'],
          'body': a['body'],
          'values': a['values'] ?? {},
          'place': a['place'],
          'photos': a['photos'] ?? [],
          'files': a['files'] ?? [],
          'draft': a['draft'] == true,
          'private': a['private'] == true,
          'rev': ((entries[id]?['rev'] as int?) ?? 0) + 1,
          'props': a['props'] ?? {},
        };
      case 'entry_delete':
      case 'notebook_delete':
        final id = a['id'];
        final whole = op == 'notebook_delete';
        final entry = whole ? null : entries[id]!;
        final book = books[whole ? id : entry!['notebook_id']]!;
        final batch = <String, dynamic>{
          'id': 'batch-$id', 'kind': whole ? 'notebook' : 'entry', 'object_id': id,
          'title': whole ? book['def']['name'] : entry!['title'], 'private': false,
          'deleted_at': 0, 'expires_at': (a['retention_days'] as int? ?? 30) * Duration.millisecondsPerDay,
          'entry_count': whole ? entries.values.where((e) => e['notebook_id'] == id).length : 1, 'bytes': 0,
          if (a['attribution'] != null) 'attribution': a['attribution'],
        };
        held.add(batch);
        if (whole) {
          books.remove(id);
          entries.removeWhere((_, e) => e['notebook_id'] == id);
        } else {
          entries.remove(id);
        }
        return {'batch': batch};
      case 'entry_delete_permanent':
        entries.remove(a['id']);
        return {'ok': true};
      case 'recovery_list':
        return {'batches': held};
      case 'recovery_effects':
        return {'effects': []};
    }
    throw CacheSearchException('unsupported', 'unknown notebook op $op');
  }
}

NotebookDef _def(String name) => NotebookDef(name: name, fields: const [], sort: NotebookSort.recent);

/// One device's notebooks: a fake core behind the store the engine uses, with a media folder of its own.
class Device {
  Device(Directory root, {String name = 'dev'})
      : core = FakeNotebookCore(),
        media = Directory('${root.path}/$name-media')..createSync(recursive: true),
        state = File('${root.path}/$name-state.json') {
    store = CoreNotebookStore(call: core.call, mediaDir: media);
  }

  final FakeNotebookCore core;
  final Directory media;
  final File state;
  late final CoreNotebookStore store;

  Future<Notebook> book(String name, {bool private = false}) => store.saveNotebook(template: 'notes', def: _def(name), private: private);

  Future<NbEntry> entry(Notebook b, String title, {List<String> photos = const [], bool draft = false, bool private = false, String? body}) => store.saveEntry(
        notebookId: b.id,
        occurredAt: '2026-11-17T09:00:00-07:00',
        title: title,
        body: body,
        photos: [for (final p in photos) NbPhoto(id: p)],
        draft: draft,
        private: private,
      );

  void photo(String id, List<int> bytes) {
    File('${media.path}/photos/$id.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
  }

  /// This device runs the notebook sync with [share] (as the phone does): everything but the private notebooks.
  Future<SyncReport> run(Directory share, {Set<String> include = const {}}) {
    share.createSync(recursive: true);
    return _run(share, include);
  }

  Future<SyncReport> _run(Directory share, Set<String> include) => NotebookSyncCore(
        notebook: store,
        kind: SyncKind.share,
        folder: IoFolder(share.path),
        stateFile: state,
        includePrivate: false,
        privateBooks: include,
        templates: () async => const Templates([], []),
      ).run();
}


void main() {
  late Directory tmp, data, support, docs;
  late FakeDisk disk;
  late List<FakeCore> opened;
  late List<SharingHost> hosts;
  late List<NotebookSyncHost> nbs;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('notebook_sync_host_test');
    data = Directory('${tmp.path}/data')..createSync();
    support = Directory('${data.path}/app/support')..createSync(recursive: true);
    docs = Directory('${data.path}/app/docs')..createSync(recursive: true);
    disk = FakeDisk();
    opened = [];
    hosts = [];
    nbs = [];
  });
  tearDown(() async {
    for (final n in nbs) {
      n.stop();
    }
    for (final h in hosts) {
      await h.stop();
    }
    tmp.deleteSync(recursive: true);
  });

  Directory shareDir() => Directory('${support.path}/notebook-share');

  /// The server: its sharing host on a fake engine and its notebook sync, wired as the helper does.
  ({SharingHost sharing, NotebookSyncHost nb, Device server}) rig({bool shareOnAlways = false, Device? server,
      Future<Map<String, dynamic>> Function()? readShareVersions, bool hostRetention = false, void Function(String)? log}) {
    final dev = server ?? Device(tmp, name: 'server');
    final h = SharingHost(
      dataDir: data,
      supportDir: support,
      docsDir: docs,
      deviceName: 'Test box',
      pollEvery: const Duration(milliseconds: 20),
      opener: (cfg) async {
        final c = FakeCore(disk, cfg);
        opened.add(c);
        return c;
      },
    );
    hosts.add(h);
    final nb = NotebookSyncHost(
      support: support,
      store: hostRetention ? CoreNotebookStore(mediaDir: dev.media,
        call: NotebookRecoveryHost(support: support, dispatch: dev.core.call).call) : dev.store,
      shareOn: () => shareOnAlways || (h.running && h.shareOf('notebooks') != null),
      prepareShare: h.refreshGate,
      offChanged: h.refreshOff,
      readShareVersions: readShareVersions,
      onHeldDelete: h.addNotebookActivity,
      log: log,
      debounce: const Duration(milliseconds: 30),
      every: const Duration(hours: 1),
    );
    nbs.add(nb);
    attachNotebookSync(h, nb);
    h.onShareChanged = (ids) => nb.shareChanged(ids);
    return (sharing: h, nb: nb, server: dev);
  }

  List<String> files(Directory d) => d.existsSync()
      ? [for (final f in d.listSync(recursive: true).whereType<File>()) f.path.substring(d.path.length + 1)].where((p) => !p.startsWith('.') && !p.contains('/.')).toList()
      : [];

  Map<String, dynamic> flag() => jsonDecode(File('${data.path}/sharing.json').readAsStringSync()) as Map<String, dynamic>;

  test('the host captures the live preferences, retries their write, and restores them', () async {
    final prefs = File('${support.path}/preferences.json')
      ..writeAsStringSync(jsonEncode({
        'deletedItemRetentionDays': 7,
        'weatherWatch': {'format': 1, 'here': false, 'regions': ['Idaho'], 'places': ['cabin', 'home']},
        'seenSavedPlaces': [],
      }));
    final alerts = File('${support.path}/place_alerts.json')
      ..writeAsStringSync(jsonEncode({'place:cabin': {'mode': 'off'}}));
    final queue = <Map<String, dynamic>>[];
    late Map payload;
    var interrupted = true;
    Map<String, dynamic> core(String op, Map<String, dynamic> args) {
      switch (op) {
        case 'recovery_effects':
          return {'effects': queue.toList()};
        case 'recovery_ack_effect':
          if (interrupted) throw const FileSystemException('interrupted before acknowledgement');
          queue.removeWhere((e) => e['id'] == args['id'] && e['action'] == args['action']);
          return {'acknowledged': true};
        case 'place_delete':
          expect(args['retention_days'], 7, reason: 'the current host choice wins over a stale tab');
          payload = args['effects'] as Map;
          queue.add({'id': 'batch', 'action': 'delete', 'payload': {'place_key': 'cabin'}});
          return {'deleted': 'cabin'};
        case 'recovery_restore':
          queue.add({'id': 'batch', 'action': 'restore', 'payload': payload});
          return {'restored': 'cabin'};
        default:
          throw StateError(op);
      }
    }
    final host = NotebookRecoveryHost(support: support, dispatch: core);
    host.call('place_delete', {'id': 'cabin', 'retention_days': 90});
    expect(queue, hasLength(1));
    expect((jsonDecode(prefs.readAsStringSync()) as Map)['weatherWatch']['places'], ['home']);
    expect(jsonDecode(alerts.readAsStringSync()), isEmpty);
    interrupted = false;
    final restarted = NotebookRecoveryHost(support: support, dispatch: core);
    restarted.replay();
    expect(queue, isEmpty);
    restarted.call('recovery_restore', {'id': 'batch'});
    expect(jsonDecode(prefs.readAsStringSync()), containsPair('seenSavedPlaces', ['place:cabin']));
    expect((jsonDecode(prefs.readAsStringSync()) as Map)['weatherWatch']['places'], ['cabin', 'home']);
    expect(jsonDecode(alerts.readAsStringSync()), {'place:cabin': {'mode': 'off'}});
  });

  test('invalid files and a failed replay do not prevent a host delete', () {
    for (final file in ['layout.json', 'preferences.json', 'place_alerts.json']) {
      File('${support.path}/$file').writeAsStringSync('invalid JSON');
    }
    final log = <String>[];
    final ops = <String>[];
    final host = NotebookRecoveryHost(support: support, log: log.add, dispatch: (op, args) {
      ops.add(op);
      if (op == 'recovery_effects') throw const FileSystemException('replay is unavailable');
      expect(args['retention_days'], 30);
      if (op == 'place_delete') {
        expect(args['effects'], {'place_key': 'cabin', 'watched': null, 'alert_rule': null});
      } else {
        expect(args['effects'], {'notebook_id': 'book', 'capture_shortcuts': true});
      }
      return {'deleted': args['id']};
    });
    expect(host.handle('placeDelete', {'key': 'cabin'}), {'deleted': 'cabin'});
    expect(host.call('notebook_delete', {'id': 'book'}), {'deleted': 'book'});
    expect(ops, containsAll(['place_delete', 'notebook_delete']));
    expect(log.any((line) => line.contains('preferences will retry (FileSystemException)')), isTrue);
    expect(log.any((line) => line.contains('replay is unavailable')), isFalse);
    expect(log.any((line) => line.contains('place_alerts.json')), isTrue);
  });

  test('the browser request hook reads current host retention for each notebook delete', () {
    final prefs = File('${support.path}/preferences.json');
    final host = NotebookRecoveryHost(support: support, dispatch: (_, _) => {'effects': []});
    final hook = NotebookWriteHook(() {}, recovery: host);
    Map prepared(String op) => hook.before('notebook', {
      'op': op,
      'args': {'id': 'target', 'retention_days': 30},
    })['args'] as Map;
    prefs.writeAsStringSync('{"deletedItemRetentionDays":7}');
    expect(prepared('notebook_delete')['retention_days'], 7);
    prefs.writeAsStringSync('{"deletedItemRetentionDays":90}');
    expect(prepared('notebook_delete')['retention_days'], 90);
    expect(prepared('place_delete')['retention_days'], 90);
  });

  test('recovery adapters reload after live changes and only those changes trigger sharing', () async {
    final summary = {
      'id': 'batch', 'kind': 'entry', 'object_id': 'e1', 'title': 'Camp',
      'private': true, 'deleted_at': 0, 'expires_at': 604800000,
      'entry_count': 1, 'bytes': 12,
    };
    final ops = <String>[];
    final store = CoreNotebookStore(mediaDir: tmp, call: (op, args) {
      ops.add(op);
      return switch (op) {
        'entry_delete' => {'batch': summary},
        'recovery_list' => {'batches': [summary]},
        'recovery_restore' => {'restored': summary},
        'recovery_purge' || 'recovery_purge_expired' || 'recovery_purge_all' => {'purged': 1},
        'notebooks' => {'notebooks': []},
        _ => throw StateError(op),
      };
    });
    final deleted = await store.deleteEntryToBatch('e1');
    expect(deleted.id, 'batch');
    expect(deleted.private, isTrue);
    expect(deleted.expiresAt.difference(deleted.deletedAt), const Duration(days: 7));
    expect((await store.listDeletedBatches()).single.bytes, 12);
    expect((await store.restoreDeletedBatch(deleted.id)).objectId, 'e1');
    expect(await store.purgeDeletedBatch(deleted.id), 1);
    expect(await store.purgeExpiredDeletedBatches(), 1);
    expect(await store.purgeAllDeletedBatches(), 1);
    expect(ops, ['entry_delete', 'notebooks', 'recovery_list', 'recovery_restore', 'notebooks',
      'recovery_purge', 'recovery_purge_expired', 'recovery_purge_all']);
    var changes = 0;
    final hook = NotebookWriteHook(() => changes++);
    for (final op in ops) {
      hook.after('notebook', {'op': op});
    }
    expect(changes, 2);
  });

  test('notebook recovery removes and restores both Home shortcuts in their original order', () {
    final before = [
      {'kind': 'notebook', 'title': 'Journal', 'data': {'id': 'j'}},
      {'kind': 'module', 'title': 'Maps', 'data': {'module': 'maps'}},
      {'kind': 'notebook', 'title': 'New journal entry', 'data': {'id': 'j', 'newEntry': true}},
    ];
    final layout = File('${support.path}/layout.json')..writeAsStringSync(jsonEncode({'shortcuts': before}));
    final queue = <Map<String, dynamic>>[];
    final host = NotebookRecoveryHost(support: support, dispatch: (op, args) {
      if (op == 'recovery_effects') return {'effects': queue.toList()};
      queue.clear();
      return {};
    });
    final payload = host.prepare('notebook_delete', {'id': 'j'})['effects'];
    queue.add({'id': 'b', 'action': 'delete', 'payload': {'notebook_id': 'j'}});
    host.after('notebook_delete');
    expect((jsonDecode(layout.readAsStringSync()) as Map)['shortcuts'], [before[1]]);
    queue.add({'id': 'b', 'action': 'restore', 'payload': payload});
    host.after('recovery_restore');
    expect((jsonDecode(layout.readAsStringSync()) as Map)['shortcuts'], before);
  });

  test('a notebook deleted before the layout is readable captures shortcuts when replay can read it', () {
    final layout = File('${support.path}/layout.json')..writeAsStringSync('Unreadable');
    final shortcut = {'kind': 'notebook', 'title': 'Journal', 'data': {'id': 'j'}};
    final queue = <Map<String, dynamic>>[];
    Map? captured;
    final host = NotebookRecoveryHost(support: support, dispatch: (op, args) {
      switch (op) {
        case 'recovery_effects':
          return {'effects': queue.toList()};
        case 'recovery_capture_effect':
          captured = args['payload'] as Map;
          return {'captured': true};
        case 'recovery_ack_effect':
          queue.clear();
      }
      return {};
    });
    final deferred = host.prepare('notebook_delete', {'id': 'j'})['effects'];
    expect(deferred, {'notebook_id': 'j', 'capture_shortcuts': true});
    queue.add({'id': 'b', 'action': 'delete', 'payload': deferred});
    host.after('notebook_delete');
    expect(queue, hasLength(1));
    layout.writeAsStringSync(jsonEncode({'shortcuts': [shortcut]}));
    host.replay();
    expect(queue, isEmpty);
    expect(captured?['shortcuts'], [{'index': 0, 'value': shortcut}]);
    expect((jsonDecode(layout.readAsStringSync()) as Map)['shortcuts'], isEmpty);
    queue.add({'id': 'b', 'action': 'restore', 'payload': captured});
    host.replay();
    expect((jsonDecode(layout.readAsStringSync()) as Map)['shortcuts'], [shortcut]);
  });

  group('the core as the engine\'s NotebookStore', () {
    test('reads and writes through the core\'s ops; an existing notebook keeps its fields; a missing one is null', () async {
      final d = Device(tmp);
      final b = await d.book('Camp notes');
      expect(d.store.notebooks.map((n) => n.name), ['Camp notes'], reason: 'the list is read again after a write');
      expect(d.store.nameTaken(' camp  NOTES '), isTrue);
      expect(d.store.nameTaken('camp notes', exceptId: b.id), isFalse);
      final e = await d.entry(b, 'Water', body: 'six jugs');
      expect((await d.store.entry(e.id))?.title, 'Water');
      expect((await d.store.entries(b.id)).single.body, 'six jugs');
      expect(await d.store.entry('nope'), isNull);
      expect(d.core.ops, contains('entries'));
      await d.store.deleteEntry(e.id);
      expect(await d.store.entries(b.id), isEmpty);
      // a rename keeps the notebook (and, in the real core, its fields: the definition given has none)
      final renamed = await d.store.saveNotebook(id: b.id, def: _def('Camp'));
      expect(renamed.id, b.id);
      expect(d.store.journal, isNull);
    });

    test('a photo that came from a folder is stored where the browser\'s viewer reads it, with a thumbnail; copyPhoto gives a photo its own files', () async {
      final d = Device(tmp);
      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      await d.store.storePhoto('aaaa', bytes);
      expect(File('${d.media.path}/photos/aaaa.jpg').readAsBytesSync(), bytes, reason: 'notebook/photos/<id>.jpg under the support folder');
      expect(File('${d.media.path}/thumbs/aaaa.jpg').existsSync(), isTrue);
      expect(await d.store.photoBytes('aaaa'), bytes);
      expect(await d.store.photoBytes('zzzz'), isNull);
      expect(await d.store.copyPhoto('aaaa', 'bbbb'), isTrue);
      expect(File('${d.media.path}/photos/bbbb.jpg').readAsBytesSync(), bytes);
      expect(File('${d.media.path}/thumbs/bbbb.jpg').existsSync(), isTrue);
      expect(await d.store.copyPhoto('missing', 'cccc'), isFalse);
    });
  });

  group('the passes', () {
    test('peer markers hold an entry and a whole notebook with host retention and browser activity', () async {
      File('${support.path}/preferences.json').writeAsStringSync('{"deletedItemRetentionDays":7}');
      final log = <String>[];
      final r = rig(shareOnAlways: true, hostRetention: true, log: log.add, readShareVersions: () async {
        final files = await IoFolder(shareDir().path).list('_deleted');
        return {
          'files': {for (final f in files) f.path: [1, f.mtime, f.size]},
          'writers': {for (final f in files) f.path: ['phone-id', 'B']},
        };
      });
      final journal = await r.server.book('Journal');
      final entry = await r.server.entry(journal, 'Meeting');
      final trip = await r.server.book('Trip');
      final child = await r.server.entry(trip, 'Waypoint');
      await r.nb.run();
      final markerAt = DateTime.now().add(const Duration(seconds: 30)).millisecondsSinceEpoch;
      final folder = IoFolder(shareDir().path);
      await folder.writeText('_deleted/${entry.id}.json', jsonEncode({'id': entry.id, 'at': markerAt}));
      final bookMarker = jsonEncode({'name': trip.name, 'at': markerAt, 'entries': [child.id]});
      await folder.writeText('_deleted/${child.id}.json', jsonEncode({'id': child.id, 'at': markerAt,
        'book': ['remote-trip', sha256.convert(utf8.encode(bookMarker)).toString()],
      }));
      await folder.writeText('_deleted/notebook-remote-trip.json', bookMarker);
      await r.nb.shareChanged({'notebooks'});
      final held = await r.server.store.listDeletedBatches();
      expect(held.map((batch) => batch.kind), unorderedEquals(['entry', 'notebook']));
      for (final batch in held) {
        expect(batch.attribution?.parentText, 'Deleted by B');
        expect(batch.expiresAt.difference(batch.deletedAt), const Duration(days: 7));
        expect(log, contains(batch.incomingDeleteLog));
      }
      expect(await r.server.store.entry(entry.id), isNull);
      expect(await r.server.store.storedNotebook(trip.id), isNull);
      expect(r.server.core.ops, isNot(contains('entry_delete_permanent')));
      final activity = (r.sharing.snapshot()['status'] as Map)['log'] as List;
      expect(activity.map((line) => line['text']), unorderedEquals([
        'B deleted Meeting · Restore it from Recently deleted', 'B deleted Trip · Restore it from Recently deleted',
      ]));
      expect(activity.map((line) => line['recently_deleted_key']), unorderedEquals(held.map((batch) => batch.key)));
      await r.nb.run();
      expect((await r.server.store.listDeletedBatches()), hasLength(2));
    });

    test('one pass at start: the notebooks go out to <support>/notebook-share and what is there comes in, with no browser', () async {
      final r = rig(shareOnAlways: true);
      final book = await r.server.book('Journal');
      await r.server.entry(book, 'From the server');
      // a phone's notebook is already in the share folder
      final phone = Device(tmp, name: 'phone');
      final trail = await phone.book('Trail log');
      await phone.entry(trail, 'From the phone');
      expect((await phone.run(shareDir())).written, 1);

      await r.nb.start();
      expect(files(shareDir()).where((p) => p.endsWith('.md')), hasLength(2), reason: 'the server\'s entry went out beside the phone\'s');
      expect(r.server.store.notebooks.map((n) => n.name).toSet(), {'Journal', 'Trail log'});
      final got = r.server.store.notebooks.firstWhere((n) => n.name == 'Trail log');
      expect((await r.server.store.entries(got.id)).single.title, 'From the phone');
      expect(r.nb.last!.arrived, 1);
      // and the phone takes the server's entry on its next pass
      await phone.run(shareDir());
      final theirs = phone.store.notebooks.firstWhere((n) => n.name == 'Journal');
      expect((await phone.store.entries(theirs.id)).single.title, 'From the server');
    });

    test('nothing runs while the kind is off, and the folder is left alone', () async {
      final r = rig();
      final book = await r.server.book('Journal');
      await r.server.entry(book, 'Not yet');
      await r.nb.start();
      expect(r.nb.passes, 0);
      expect(files(shareDir()), isEmpty);
      expect(r.server.core.ops, isNot(contains('entries')), reason: 'the notebooks are not even read');
    });

    test('a share change renames an empty notebook in the headless store', () async {
      final r = rig(shareOnAlways: true);
      final serverBook = await r.server.book('Trail log');
      final phone = Device(tmp, name: 'phone');
      final phoneBook = await phone.book('Trail log');
      final phoneShare = await Directory('${tmp.path}/phone-share').create();
      await r.nb.run();
      await phone.run(phoneShare);

      await phone.store.saveNotebook(id: phoneBook.id, def: phoneBook.def.copyWith(name: 'Trips'));
      await phone.run(phoneShare);
      final received = IoFolder(shareDir().path);
      final sent = IoFolder(phoneShare.path);
      for (final file in await sent.list('')) {
        if (!file.path.startsWith('.')) await received.writeText(file.path, (await sent.readText(file.path))!);
      }
      await r.nb.shareChanged({'notebooks'});

      expect(r.server.store.notebooks.single.id, serverBook.id);
      expect(r.server.store.notebooks.single.name, 'Trips');
      expect(await r.server.store.entries(serverBook.id), isEmpty);
    });

    test('a share that settled with other contents for notebooks imports; another share does not', () async {
      final r = rig(shareOnAlways: true);
      final phone = Device(tmp, name: 'phone');
      final b = await phone.book('Trail log');
      await phone.entry(b, 'Arrived');
      await phone.run(shareDir());
      await r.nb.shareChanged({'models', 'library'});
      expect(r.nb.passes, 0);
      expect(r.server.store.notebooks, isEmpty);
      await r.nb.shareChanged({'notebooks'});
      expect(r.nb.passes, 1);
      expect(r.server.store.notebooks.single.name, 'Trail log');
    });

    test('a share change the engine reports reaches the host through the sharing host', () async {
      final r = rig();
      await r.sharing.setUp();
      await r.sharing.setKind('notebooks', true);
      await until(() => r.nb.passes >= 1);
      await r.nb.run();
      final phone = Device(tmp, name: 'phone');
      final b = await phone.book('Trail log');
      await phone.entry(b, 'Arrived');
      await phone.run(shareDir());
      final before = r.nb.passes;
      final n = disk.shares.firstWhere((s) => s['id'] == 'notebooks');
      n
        ..['files'] = 3
        ..['bytes'] = 99;
      await until(() => r.nb.passes > before && r.server.store.notebooks.isNotEmpty);
      expect(r.server.store.notebooks.single.name, 'Trail log');
    });

    test('a write to the core\'s notebooks (a browser\'s) exports after a moment, several writes one pass; a read does nothing', () async {
      final r = rig(shareOnAlways: true);
      final hook = NotebookWriteHook(r.nb.changed);
      hook.after('notebook', {'op': 'notebooks', 'args': {}});
      hook.after('notebook', {'op': 'entries', 'args': {}});
      hook.after('search', {'query': 'x'});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(r.nb.passes, 0, reason: 'reads and other ops are no change');

      final book = await r.server.book('Journal');
      await r.server.entry(book, 'Typed in a browser');
      hook.after('notebook', {'op': 'notebook_save', 'args': {}});
      hook.after('notebook', {'op': 'entry_save', 'args': {}});
      hook.after('notebook', {'op': 'entry_save', 'args': {}});
      // The counter records pass admission; last is set after export completes.
      await until(() => r.nb.last != null);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(r.nb.passes, 1);
      expect(files(shareDir()).where((p) => p.endsWith('.md')), hasLength(1));
    });

    test('an incoming photo is stored where the browser reads it (notebook/photos/<id>.jpg), and shows on the entry', () async {
      final r = rig(shareOnAlways: true);
      final phone = Device(tmp, name: 'phone');
      final b = await phone.book('Trail log');
      phone.photo('pppp', [9, 8, 7]);
      await phone.entry(b, 'With a photo', photos: ['pppp']);
      await phone.run(shareDir());
      expect(File('${shareDir().path}/photos/cache-pppp.jpg').readAsBytesSync(), [9, 8, 7]);

      await r.nb.run();
      expect(File('${r.server.media.path}/photos/pppp.jpg').readAsBytesSync(), [9, 8, 7]);
      expect(File('${r.server.media.path}/thumbs/pppp.jpg').existsSync(), isTrue);
      final got = r.server.store.notebooks.single;
      expect((await r.server.store.entries(got.id)).single.photos.map((p) => p.id), ['pppp']);
    });

    test('a photo added on the server goes out with its entry', () async {
      final r = rig(shareOnAlways: true);
      final b = await r.server.book('Journal');
      r.server.photo('qqqq', [5, 5]);
      await r.server.entry(b, 'Pic', photos: ['qqqq']);
      await r.nb.run();
      expect(File('${shareDir().path}/photos/cache-qqqq.jpg').readAsBytesSync(), [5, 5]);
    });

    test('an edit on the phone and an edit on the server travel both ways with the phone\'s merge rules', () async {
      final r = rig(shareOnAlways: true);
      final phone = Device(tmp, name: 'phone');
      final b = await phone.book('Trail log');
      final e = await phone.entry(b, 'Water', body: 'one\n\ntwo');
      await phone.run(shareDir());
      await r.nb.run();
      final mine = r.server.store.notebooks.single;
      final theirEntry = (await r.server.store.entries(mine.id)).single;
      // the server edits the first paragraph, the phone the second
      await r.server.store.saveEntry(id: theirEntry.id, notebookId: mine.id, occurredAt: theirEntry.occurredAt, title: 'Water', body: 'ONE\n\ntwo');
      await phone.store.saveEntry(id: e.id, notebookId: b.id, occurredAt: e.occurredAt, title: 'Water', body: 'one\n\nTWO');
      await phone.run(shareDir());
      await r.nb.run();
      await phone.run(shareDir());
      expect((await r.server.store.entries(mine.id)).single.body, 'ONE\n\nTWO');
      expect((await phone.store.entries(b.id)).single.body, 'ONE\n\nTWO');
    });

    test('a pass that fails is logged and the next trigger tries again', () async {
      final r = rig(shareOnAlways: true);
      final logged = <String>[];
      final broken = NotebookSyncHost(
        support: support,
        store: CoreNotebookStore(call: (op, args) => throw const CacheSearchException('not_configured', 'The search core is not available'), mediaDir: Directory('${tmp.path}/m')),
        shareOn: () => true,
        every: const Duration(hours: 1),
        log: logged.add,
      );
      nbs.add(broken);
      await broken.run();
      expect(logged.any((l) => l.contains('not available')), isTrue);
      expect(r.nb.passes, 0);
    });
  });

  group('the three sharing rules, on the server', () {
    test('photos leave only for shared entries: the engine\'s gate lists the photos an entry that goes out refers to', () async {
      final r = rig();
      final camp = await r.server.book('Camp notes');
      final off = await r.server.book('Quokka Log');
      final health = await r.server.book('Health', private: true);
      await r.server.entry(camp, 'shared', photos: ['aaaa']);
      await r.server.entry(off, 'in a notebook switched off', photos: ['bbbb']);
      await r.server.entry(camp, 'a draft', photos: ['cccc'], draft: true);
      await r.server.entry(camp, 'a private entry', photos: ['dddd'], private: true);
      await r.server.entry(health, 'in a private notebook', photos: ['eeee'], private: true);
      await r.sharing.setUp();
      await r.nb.start();
      final c = opened.single;
      Map<String, Object?> gate() => (c.argsOf('set_gate').isEmpty ? (c.config['gate'] as Map)['notebooks'] : c.argsOf('set_gate').last) as Map<String, Object?>;

      // switched off before the kind is on (the off list is given first, so the first round already leaves it out)
      await r.sharing.setKind('notebooks', true);
      await r.sharing.setItem('notebooks', 'notebooks/Quokka Log', false);
      await r.sharing.refreshGate();
      expect(gate()['dir'], 'photos');
      expect(gate()['allow'], ['photos/cache-aaaa.jpg'], reason: 'not the switched-off notebook\'s, a draft\'s, a private entry\'s, or a private notebook\'s');

      // the notebook switched on: its photo may go; the private notebook included: its photo may go
      await r.sharing.setItem('notebooks', 'notebooks/Quokka Log', true);
      expect(gate()['allow'], ['photos/cache-aaaa.jpg', 'photos/cache-bbbb.jpg']);
      await r.nb.setIncluded(health.id, true);
      expect(gate()['allow'], ['photos/cache-aaaa.jpg', 'photos/cache-bbbb.jpg', 'photos/cache-eeee.jpg']);
      // and the other way
      await r.sharing.setItem('notebooks', 'notebooks/Quokka Log', false);
      expect(gate()['allow'], ['photos/cache-aaaa.jpg', 'photos/cache-eeee.jpg']);
    });

    test('a gated share the host has no photo list for sends nothing from the folder, and the gate is in the engine\'s config from its start', () async {
      Map<String, Object?>? cfg;
      final h = SharingHost(dataDir: data, supportDir: support, docsDir: docs, pollEvery: const Duration(milliseconds: 20), opener: (c) async {
        cfg = c;
        return FakeCore(disk, c);
      });
      hosts.add(h);
      await h.setUp();
      expect(cfg!['gate'], {'notebooks': {'dir': 'photos', 'allow': <String>[]}});
    });

    test('per-item switches are kept through turning the kind off and on: a notebook switched off stays off, and a private notebook stays included', () async {
      final r = rig();
      final camp = await r.server.book('Camp notes');
      await r.server.book('Quokka Log');
      final health = await r.server.book('Health', private: true);
      await r.server.entry(camp, 'x');
      await r.sharing.setUp();
      await r.nb.start();
      await r.sharing.setKind('notebooks', true);
      await r.sharing.setItem('notebooks', 'notebooks/Quokka Log', false);
      await r.nb.setIncluded(health.id, true);
      final c = opened.single;
      expect(c.argsOf('set_off').last, {'id': 'notebooks', 'off': ['Quokka Log']});

      await r.sharing.setKind('notebooks', false);
      await r.sharing.setKind('notebooks', true);
      expect(c.argsOf('set_off').last, {'id': 'notebooks', 'off': ['Quokka Log']}, reason: 'the engine is not told anything else: the list stands');
      expect(flag()['off'], {'notebooks': ['notebooks/Quokka Log']});
      expect(r.nb.included(health.id), isTrue);
      expect(r.nb.privateOff(), isEmpty);
      expect(jsonDecode(File('${support.path}/notebook-sync/targets.json').readAsStringSync())['private_included'], [health.id]);

      // a restart (a new host over the same folders) reads both again
      final again = rig(server: r.server);
      expect(again.nb.included(health.id), isTrue);
      await again.sharing.init();
      expect(opened.last.config['off'], containsPair('notebooks', ['Quokka Log']));
    });

    test('turning the kind off keeps history: the engine is told to keep it, the folder and the sync record stay, nothing syncs while off, and on again carries on', () async {
      final r = rig();
      final b = await r.server.book('Journal');
      await r.server.entry(b, 'Before');
      await r.sharing.setUp();
      await r.nb.start();
      await r.sharing.setKind('notebooks', true);
      await until(() => r.nb.last != null);
      await r.nb.run();
      expect(files(shareDir()).where((p) => p.endsWith('.md')), hasLength(1));
      final c = opened.single;
      final record = File('${support.path}/notebook-sync/share.json');
      expect(record.existsSync(), isTrue);
      final recorded = record.readAsStringSync();

      await r.sharing.setKind('notebooks', false);
      expect(c.argsOf('share_remove').last, {'id': 'notebooks', 'keep_history': true});
      expect(files(shareDir()).where((p) => p.endsWith('.md')), hasLength(1), reason: 'the files stay');
      expect(record.readAsStringSync(), recorded, reason: 'the engine\'s record of what both sides had stays: that is the history');

      // an entry added while the kind is off is not written out
      await r.server.entry(b, 'While off');
      NotebookWriteHook(r.nb.changed).after('notebook', {'op': 'entry_save', 'args': {}});
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(files(shareDir()).where((p) => p.endsWith('.md')), hasLength(1));

      // on again: it goes out (the kind being switched on is a trigger)
      await r.sharing.setKind('notebooks', true);
      await until(() => files(shareDir()).where((p) => p.endsWith('.md')).length == 2);
    });

    test('a private notebook stays out of the share until its switch is on, and the switch survives a restart', () async {
      final r = rig(shareOnAlways: true);
      final health = await r.server.book('Health', private: true);
      await r.server.entry(health, 'Blood pressure', private: true);
      final notes = await r.server.book('Notes');
      await r.server.entry(notes, 'Public');
      await r.nb.run();
      expect(files(shareDir()).where((p) => p.endsWith('.md')), hasLength(1), reason: 'only Notes went out');
      expect(files(shareDir()).any((p) => p.startsWith('Health')), isFalse);
      expect(r.nb.privateOff(), ['Health']);

      await r.nb.setIncluded(health.id, true);
      await until(() => files(shareDir()).where((p) => p.endsWith('.md')).length == 2);
      expect(r.nb.privateOff(), isEmpty);
      await r.nb.setIncluded(health.id, false);
      expect(r.nb.privateOff(), ['Health']);
      expect(r.nb.includedIds, isEmpty);
    });

    test('a private notebook that a phone switched on stays on the server and on the phone: the server\'s own pass does not take its entry back out', () async {
      final r = rig(shareOnAlways: true);
      final phone = Device(tmp, name: 'phone');
      final health = await phone.book('Health', private: true);
      final bp = await phone.entry(health, 'Blood pressure', private: true);
      await phone.run(shareDir(), include: {health.id});
      expect(files(shareDir()).where((p) => p.endsWith('.md')), hasLength(1), reason: 'the phone sent it');
      await r.nb.run();
      expect(r.server.store.notebooks.map((n) => n.name), ['Health']);
      expect(files(shareDir()).where((p) => p.endsWith('.md')), hasLength(1), reason: 'the server\'s pass left the file in the share');
      await r.nb.run();
      expect(files(shareDir()).where((p) => p.endsWith('.md')), hasLength(1));
      await phone.run(shareDir(), include: {health.id});
      expect((await phone.store.entries(health.id)).map((e) => e.id), [bp.id], reason: 'the phone still has its entry');
    });

    test('phone to phone: a second phone that has not switched the private notebook on does not remove its file either (the phone\'s own behaviour)', () async {
      final a = Device(tmp, name: 'a');
      final b = Device(tmp, name: 'b');
      final health = await a.book('Health', private: true);
      final e = await a.entry(health, 'Blood pressure', private: true);
      await a.run(shareDir(), include: {health.id});
      await b.run(shareDir());
      await b.run(shareDir());
      expect(files(shareDir()).where((p) => p.endsWith('.md')), hasLength(1), reason: 'b did not take the file out');
      await a.run(shareDir(), include: {health.id});
      expect((await a.store.entries(health.id)).map((x) => x.id), [e.id]);
    });

    test('a browser reaches the switch through sharing.set_private, and the state says which are on', () async {
      final r = rig(shareOnAlways: true);
      final health = await r.server.book('Health', private: true);
      await r.sharing.setUp();
      expect(r.sharing.snapshot()['private_included'], <String>[]);
      final snap = await r.sharing.invoke('sharing.set_private', {'notebook': health.id, 'on': true, 'fresh_ok': true}) as Map;
      expect(snap['private_included'], [health.id]);
      expect(r.nb.included(health.id), isTrue);
      await expectLater(r.sharing.invoke('sharing.set_private', {'notebook': health.id}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'bad_args')));
      await expectLater(r.sharing.invoke('sharing.set_private', {'on': true, 'fresh_ok': true}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'bad_args')));
    });
  });

  test('the built-in templates are read from the web build\'s folder, once; without it there are none', () async {
    final load = serverTemplates('../../app/assets/notebook');
    final t = await load();
    expect(t.byId('journal'), isNotNull);
    expect(t.starters, isNotEmpty);
    expect(identical(await load(), t), isTrue, reason: 'read once');
    expect((await serverTemplates(null)()).notebooks, isEmpty);
    expect((await serverTemplates('${tmp.path}/nothing')()).notebooks, isEmpty);
  });
}
