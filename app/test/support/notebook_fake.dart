import 'dart:convert';
import 'dart:io';

import 'package:cache/notebook/notebook_state.dart';
import 'package:cache/notebook/notebook_model.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException;

/// cs_notebook in memory, with the core's rules that the screens rely on: a Journal on first use, field ids, most recently used
/// first, last entry and counts without drafts, names unique, deletes. Search is a plain substring match.
class FakeNotebookBackend implements NotebookBackend {
  FakeNotebookBackend({bool journal = true, this.syncRecovery = false}) {
    if (journal) {
      _save({'template': 'journal', 'def': {'name': 'Journal', 'due_every': null, 'fields': []}, 'map': true});
    }
  }

  final List<Map<String, dynamic>> notebooks = [];
  final List<Map<String, dynamic>> entries = [];
  final List<String> calls = [];
  final bool syncRecovery;
  final recovery = <String, ({Map<String, dynamic> summary, Map<String, dynamic> book, List<Map<String, dynamic>> entries})>{};
  int filesPending = 0;
  int Function() recoveryNow = () => DateTime.now().millisecondsSinceEpoch;

  /// When set, the fake does what the core does with photo files: an entry that no longer names a photo (or is deleted) takes the
  /// photo's files (`photos/<id>.jpg`, `thumbs/<id>.jpg`) with it, and a photo id belongs to the entry that saved it last.
  Directory? media;
  int _clock = 1000;
  int _ids = 0;

  /// Makes the next call fail with this code.
  String? failNext;

  @override
  Future<Map<String, dynamic>> call(String op, [Map<String, dynamic> args = const {}]) async {
    calls.add(op);
    if (failNext != null) {
      final c = failNext!;
      failNext = null;
      throw CacheSearchException(c, 'failed');
    }
    // A round trip through JSON, as the core's answers are.
    return (jsonDecode(jsonEncode(_run(op, jsonDecode(jsonEncode(args)) as Map<String, dynamic>))) as Map).cast<String, dynamic>();
  }

  Map<String, dynamic> _run(String op, Map<String, dynamic> a) => switch (op) {
        'notebooks' => {'notebooks': [for (final n in _ordered()) _nbJson(n)]},
        'notebook' => _nbJson(_nb(a['id'] as String)),
        'notebook_save' => _nbJson(_save(a)),
        'notebook_delete_permanent' => _deleteNb(a['id'] as String),
        'entries' => {'entries': _page(_entriesOf(_nb(a['notebook_id'] as String)['id'] as String), a['limit'] as int?)},
        'entry' => _entryJson(_entry(a['id'] as String)),
        'entry_save' => _entryJson(_saveEntry(a)),
        'entry_delete_permanent' => _deleteEntry(a['id'] as String),
        'entry_delete' || 'notebook_delete' || 'place_delete' => _hold(op, a),
        'recovery_list' => {'batches': [for (final row in recovery.values) row.summary], 'files_pending': filesPending},
        'recovery_restore' => _restore(a['id'] as String),
        'recovery_sync_ids' when syncRecovery => {
          'entries': [for (final batch in recovery.values) for (final entry in batch.entries) entry['id']],
          'notebooks': [for (final batch in recovery.values) if (batch.summary['kind'] == 'notebook') batch.book['id']],
          'notebook_defs': [for (final batch in recovery.values) if (batch.summary['kind'] == 'notebook') _nbJson(batch.book)],
        },
        'recovery_sync_entry' when syncRecovery => _syncEntry(a['id'] as String),
        'recovery_purge' when syncRecovery => _purge(expired: false, idOnly: a['id'] as String),
        'recovery_purge_all' || 'recovery_purge_expired' => _purge(expired: op == 'recovery_purge_expired'),
        'search' => _search(a),
        'pins' => {
            'entries': [
              for (final e in _byTime(entries))
                if (e['draft'] != true && e['place'] != null && (e['props'] as Map?)?['on_map'] != false &&
                    (a['notebook_id'] == null ? _nb(e['notebook_id'] as String)['map'] == true : e['notebook_id'] == a['notebook_id']))
                  _entryJson(e),
            ],
          },
        'saved_places' => _nbJson(_savedPlaces()),
        'import' => _import(a),
        'repeaters_import' => _repeatersImport(a),
        'repeaters_add_back' => {'added': repeatersAddBack},
        'source_rows' => {'rows': sourceRows},
        _ => throw CacheSearchException('unsupported', 'unknown notebook op $op'),
      };

  Map<String, dynamic> _hold(String op, Map<String, dynamic> args) {
    final id = args['id'] as String;
    final whole = op == 'notebook_delete';
    final entry = whole ? null : op == 'place_delete'
        ? entries.firstWhere((e) => (e['place'] as Map?)?['key'] == id)
        : _entry(id);
    final book = _nb(whole ? id : entry!['notebook_id'] as String);
    final bookId = book['id'];
    final contents = whole ? entries.where((e) => e['notebook_id'] == bookId).toList() : [entry!];
    final now = recoveryNow();
    final batch = <String, dynamic>{
      'id': 'batch-${++_ids}',
      'object_id': entry?['id'] ?? id,
      'kind': whole ? 'notebook' : book['saved_places'] == true ? 'place' : 'entry',
      'title': whole ? book['def']['name'] : entry!['title'] ?? '',
      'parent_id': whole ? null : bookId,
      'parent_title': whole || book['private'] == true ? null : book['def']['name'],
      'private': book['private'] == true || entry?['private'] == true,
      'deleted_at': now,
      'expires_at': now + (args['retention_days'] as int? ?? 30) * Duration.millisecondsPerDay,
      'entry_count': contents.length,
      'bytes': 2048,
      if (args['attribution'] != null) 'attribution': args['attribution'],
    };
    entries.removeWhere(contents.contains);
    if (whole) notebooks.remove(book);
    recovery[batch['id'] as String] = (summary: batch, book: book, entries: contents);
    return {'batch': batch, 'deleted': id, 'entries': contents.length};
  }

  Map<String, dynamic> _restore(String id) {
    final batch = recovery[id];
    if (batch == null) throw const CacheSearchException('not_found', 'The recovery batch is gone');
    if ((batch.summary['expires_at'] as int) <= recoveryNow()) {
      throw const CacheSearchException('expired', 'The recovery deadline has passed');
    }
    if (batch.entries.any((held) => entries.any((entry) => entry['id'] == held['id']))) {
      throw const CacheSearchException('conflict', 'An original entry ID is already in use');
    }
    if (!notebooks.any((b) => b['id'] == batch.book['id'])) notebooks.add(batch.book);
    entries.addAll(batch.entries);
    recovery.remove(id);
    return {'restored': batch.summary};
  }

  Map<String, dynamic> _syncEntry(String id) {
    for (final batch in recovery.values) {
      final entry = batch.entries.where((e) => e['id'] == id).firstOrNull;
      if (entry != null) {
        return {
          'entry': {...entry, 'private': entry['private'] == true || batch.book['private'] == true},
          'notebook': _nbJson(batch.book),
          'batch_id': batch.summary['id'], 'expires_at': batch.summary['expires_at'],
        };
      }
    }
    return {};
  }

  Map<String, dynamic> _purge({required bool expired, String? idOnly}) {
    final ids = [
      for (final item in recovery.entries)
        if ((idOnly == null || item.key == idOnly) && (!expired || (item.value.summary['expires_at'] as int) <= recoveryNow())) item.key,
    ];
    for (final id in ids) {
      for (final entry in recovery.remove(id)!.entries) {
        _dropPhotos(_photoIds(entry));
      }
    }
    return {'purged': ids.length, 'files_pending': filesPending};
  }

  /// Like the core: `entries` answers at most `limit` entries (1000 when the call gives none), and never more than [entryCap] when
  /// that is set (a page, a limit or a timeout: whatever stops a read short).
  int? entryCap;

  List<Map<String, dynamic>> _page(List<Map<String, dynamic>> all, int? limit) {
    var n = limit ?? 1000;
    if (entryCap != null && entryCap! < n) n = entryCap!;
    return [for (final e in all.take(n)) _entryJson(e)];
  }

  /// What the core answers to `repeaters_import` (the app's test decides: the merge itself is the core's, tested in Rust), and the
  /// arguments it was called with.
  Map<String, dynamic> repeatersAnswer = const {};
  final List<Map<String, dynamic>> repeatersCalls = [];

  /// What `repeaters_add_back` answers, and the ledger `source_rows` shows.
  int repeatersAddBack = 0;
  List<Map<String, dynamic>> sourceRows = [];

  Map<String, dynamic> _repeatersImport(Map<String, dynamic> a) {
    repeatersCalls.add(a);
    return repeatersAnswer;
  }

  /// The points the next `import` reads (name, lat, lon, notes), standing in for the file.
  List<Map<String, dynamic>> importPoints = const [];

  /// The lines and areas the next `import` reads, and the name of the map layer they become (a file with no points makes no notebook).
  int importLines = 0;
  int importAreas = 0;
  String? importLayer;

  Map<String, dynamic> _savedPlaces() {
    final have = notebooks.where((n) => n['saved_places'] == true).firstOrNull;
    if (have != null) return have;
    final n = _save({'template': 'places', 'def': {'name': 'Places', 'due_every': null, 'shape': {'sort': 'distance'}, 'fields': []}});
    n['saved_places'] = true;
    return n;
  }

  /// How many tracks the next `import` reads (they go to a "Tracks" notebook, made when there is none), the paths it was called
  /// with, and whether it fails as the core does for a file it cannot read.
  int importTracks = 0;
  final List<String> importPaths = [];
  bool importFails = false;

  Map<String, dynamic> _import(Map<String, dynamic> a) {
    importPaths.add(a['path'] as String);
    if (importFails) throw const CacheSearchException('bad_json', 'not a places file');
    final r = _importPlaces(a);
    if (importTracks == 0) return r;
    final book = notebooks.where((n) => n['tracks_book'] == true).firstOrNull ??
        (_save({'template': 'places', 'def': {'name': 'Tracks', 'due_every': null, 'shape': {'sort': 'recent'}, 'fields': []}})..['tracks_book'] = true);
    final ids = [
      for (var i = 0; i < importTracks; i++) _saveEntry({'notebook_id': book['id'], 'occurred_at': a['now'], 'title': 'Track ${++_ids}'})['id'],
    ];
    return {...r, 'tracks': importTracks, 'track_ids': ids, 'tracks_notebook_id': book['id']};
  }

  Map<String, dynamic> _importPlaces(Map<String, dynamic> a) {
    final shapes = importLines + importAreas;
    if (importPoints.isEmpty && (shapes > 0 || importTracks > 0) && a['notebook_id'] == null) {
      return {'notebook': null, 'places': 0, 'lines': importLines, 'areas': importAreas, 'skipped': 0, 'layer': importLayer};
    }
    final id = a['notebook_id'] as String? ??
        _save({'template': 'places', 'def': {'name': 'Imported places', 'due_every': null, 'shape': {'sort': 'distance'}, 'fields': []}})['id'] as String;
    for (final p in importPoints) {
      _saveEntry({'notebook_id': id, 'occurred_at': a['now'], 'title': p['name'], 'body': p['notes'], 'place': {'lat': p['lat'], 'lon': p['lon']}});
    }
    return {'notebook': _nbJson(_nb(id)), 'places': importPoints.length, 'lines': importLines, 'areas': importAreas, 'skipped': 0, 'layer': shapes > 0 ? importLayer : null};
  }

  Map<String, dynamic> _nb(String id) =>
      notebooks.firstWhere((n) => n['id'] == id, orElse: () => throw CacheSearchException('not_found', 'no notebook with id "$id"'));

  Map<String, dynamic> _entry(String id) =>
      entries.firstWhere((e) => e['id'] == id, orElse: () => throw CacheSearchException('not_found', 'no entry with id "$id"'));

  List<Map<String, dynamic>> _ordered() {
    final l = [...notebooks];
    l.sort((a, b) {
      final ua = a['last_used'] as int?, ub = b['last_used'] as int?;
      if (ua != null && ub != null && ua != ub) return ub.compareTo(ua);
      if (ua != null && ub == null) return -1;
      if (ua == null && ub != null) return 1;
      return (b['created'] as int).compareTo(a['created'] as int);
    });
    return l;
  }

  List<Map<String, dynamic>> _byTime(List<Map<String, dynamic>> l) {
    final out = [...l];
    out.sort((a, b) {
      final c = DateTime.parse(b['occurred_at'] as String).compareTo(DateTime.parse(a['occurred_at'] as String));
      return c != 0 ? c : (b['created'] as int).compareTo(a['created'] as int);
    });
    return out;
  }

  List<Map<String, dynamic>> _entriesOf(String nb) => _byTime([for (final e in entries) if (e['notebook_id'] == nb) e]);

  Map<String, dynamic> _nbJson(Map<String, dynamic> n) {
    final done = [for (final e in _entriesOf(n['id'] as String)) if (e['draft'] != true) e];
    return {
      ...n,
      'entries': done.length,
      'files': done.fold<int>(0, (s, e) => s + (e['files'] as List).length),
      'places': done.where((e) => e['place'] != null).length,
      'last_entry': done.isEmpty ? null : _entryJson(done.first),
    };
  }

  Map<String, dynamic> _entryJson(Map<String, dynamic> e) {
    final n = _nb(e['notebook_id'] as String);
    return {...e, 'private': e['private'] == true || n['private'] == true};
  }

  Map<String, dynamic> _save(Map<String, dynamic> a) {
    final def = (a['def'] as Map).cast<String, dynamic>();
    final name = '${def['name']}'.trim();
    final id = a['id'] as String? ?? 'nb${++_ids}';
    for (final n in notebooks) {
      if (n['id'] != id && '${n['def']['name']}'.toLowerCase() == name.toLowerCase()) {
        throw CacheSearchException('bad_json', 'a notebook named "$name" already exists');
      }
    }
    final old = notebooks.where((n) => n['id'] == id).firstOrNull;
    final oldFields = old == null ? const [] : (old['def']['fields'] as List);
    var next = 0;
    for (final f in oldFields) {
      next = [next, int.parse('${f['fid']}'.substring(1))].reduce((x, y) => x > y ? x : y);
    }
    final fields = <Map<String, dynamic>>[
      for (final f in (def['fields'] as List? ?? const []))
        {...(f as Map).cast<String, dynamic>(), 'fid': f['fid'] ?? 'f${++next}'},
    ];
    for (final f in oldFields) {
      final fid = f['fid'];
      if (fields.any((x) => x['fid'] == fid)) continue;
      if (entries.any((e) => e['notebook_id'] == id && (e['values'] as Map).containsKey(fid))) fields.add({...(f as Map).cast<String, dynamic>(), 'hidden': true});
    }
    final stored = {
      for (final k in const ['id', 'version', 'author', 'group']) if (def[k] != null) k: def[k],
      'name': name,
      if (def['icon'] != null) 'icon': def['icon'],
      if (def['color'] != null) 'color': def['color'],
      'due_every': def['due_every'],
      if (def['shape'] != null) 'shape': def['shape'],
      'fields': fields,
    };
    final now = ++_clock;
    if (old == null) {
      final n = {
        'id': id,
        'template': a['template'],
        'def': stored,
        'private': a['private'] ?? false,
        'map': a['map'] ?? true,
        'template_ref': a['template_ref'],
        'created': now,
        'updated': now,
        'last_used': null,
        'rev': 1,
      };
      notebooks.add(n);
      return n;
    }
    old
      ..['def'] = stored
      ..['template'] = a['template'] ?? old['template']
      ..['private'] = a['private'] ?? old['private']
      ..['map'] = a['map'] ?? old['map']
      ..['updated'] = now
      ..['rev'] = (old['rev'] as int) + 1;
    return old;
  }

  Map<String, dynamic> _deleteNb(String id) {
    _nb(id);
    final n = entries.where((e) => e['notebook_id'] == id).length;
    entries.removeWhere((e) => e['notebook_id'] == id);
    notebooks.removeWhere((x) => x['id'] == id);
    return {'deleted': id, 'entries': n};
  }

  Map<String, dynamic> _saveEntry(Map<String, dynamic> a) {
    final nb = _nb(a['notebook_id'] as String);
    final values = (a['values'] as Map? ?? const {}).cast<String, dynamic>();
    for (final k in values.keys) {
      if (!(nb['def']['fields'] as List).any((f) => f['fid'] == k)) throw CacheSearchException('bad_json', 'the notebook has no field "$k"');
    }
    final id = a['id'] as String? ?? 'e${++_ids}';
    final old = entries.where((e) => e['id'] == id).firstOrNull;
    final now = ++_clock;
    final e = <String, dynamic>{
      'id': id,
      'notebook_id': nb['id'],
      'occurred_at': a['occurred_at'],
      if (a['title'] != null) 'title': a['title'],
      if (a['body'] != null) 'body': a['body'],
      'values': values,
      if (a['place'] != null) 'place': _keyed(nb, a, old),
      'photos': a['photos'] ?? const [],
      'files': a['files'] ?? const [],
      'draft': a['draft'] == true,
      'private': a['private'] == true,
      'created': old?['created'] ?? now,
      'updated': now,
      'rev': ((old?['rev'] as int?) ?? 0) + 1,
      if (a['props'] != null) 'props': a['props'],
    };
    if (old != null) entries.remove(old);
    final named = _photoIds(e);
    for (final o in entries) {
      if (o['id'] == e['id']) continue;
      // a photo id is one row: the entry that saved it last has it
      o['photos'] = [for (final p in o['photos'] as List) if (!named.contains((p as Map)['id'])) p];
    }
    if (old != null) _dropPhotos(_photoIds(old).where((p) => !named.contains(p)));
    entries.add(e);
    if (e['draft'] != true) nb['last_used'] = now;
    return e;
  }

  /// A place of the saved-places notebook keeps its key (a moved pin comes back without it) or gets one from its title, as the
  /// core gives it.
  Map<String, dynamic> _keyed(Map<String, dynamic> nb, Map<String, dynamic> a, Map<String, dynamic>? old) {
    final p = (a['place'] as Map).cast<String, dynamic>();
    if (nb['saved_places'] != true || a['draft'] == true) return p;
    final key = (old?['place'] as Map?)?['key'] ?? p['key'] ?? '${a['title'] ?? 'place'}'.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-');
    return {...p, 'key': key};
  }

  static Set<String> _photoIds(Map<String, dynamic> e) => {
        for (final p in e['photos'] as List) (p as Map)['id'] as String,
        for (final v in (e['values'] as Map).values) if (v is List) ...v.whereType<String>(),
      };

  void _dropPhotos(Iterable<String> ids) {
    final m = media;
    if (m == null) return;
    for (final id in ids) {
      for (final f in ['photos', 'thumbs']) {
        final file = File('${m.path}/$f/$id.jpg');
        if (file.existsSync()) file.deleteSync();
      }
    }
  }

  Map<String, dynamic> _deleteEntry(String id) {
    final gone = _entry(id);
    _dropPhotos(_photoIds(gone));
    entries.remove(gone);
    return {'deleted': id};
  }

  Map<String, dynamic> _search(Map<String, dynamic> a) {
    final q = '${a['query']}'.toLowerCase().trim();
    final hits = <Map<String, dynamic>>[];
    for (final e in _byTime(entries)) {
      if (e['draft'] == true || q.isEmpty) continue;
      if (a['notebook_id'] != null && e['notebook_id'] != a['notebook_id']) continue;
      final nb = _nb(e['notebook_id'] as String);
      final text = [e['title'], e['body'], nb['def']['name'], ...(e['values'] as Map).values].whereType<Object>().join(' ');
      final i = text.toLowerCase().indexOf(q);
      if (i < 0) continue;
      hits.add({'entry': _entryJson(e), 'notebook': nb['def']['name'], 'snippet': '${text.substring(0, i)}\u0002${text.substring(i, i + q.length)}\u0003${text.substring(i + q.length)}'});
    }
    return {'hits': hits};
  }
}

/// A NotebookState on the fake, with a media folder in the system temp folder.
NotebookState fakeNotebook(FakeNotebookBackend backend, {Directory? media, Future<void> Function()? reloadRecoveryLayers,
    bool Function(Notebook, NbEntry?)? sharedDelete}) {
  backend.media = media;
  return NotebookState(backend: backend, reloadRecoveryLayers: reloadRecoveryLayers, sharedDelete: sharedDelete,
      mediaDir: () async => media ?? Directory('${Directory.systemTemp.path}/cache-notebook-test-media'));
}
