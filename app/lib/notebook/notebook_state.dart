import 'dart:io';

import 'package:cache_search/cache_search.dart' show CacheSearchException, SearchCore;
import 'package:flutter/foundation.dart';

import 'notebook_model.dart';
import 'notebook_store.dart';
import '../app_fs.dart';
import '../platform.dart' as plat;
import '../platform/app_log.dart';
import '../settings/retention.dart';

/// A limit no notebook reaches: `entries` with it answers every entry.
const int kAllEntries = 100000000;

/// The core's Notebook calls (cs_notebook): one op with its arguments, the answer as JSON. Tests use an in-memory one.
abstract class NotebookBackend {
  Future<Map<String, dynamic>> call(String op, [Map<String, dynamic> args = const {}]);
}

/// The Notebook in the search core.
class CoreNotebookBackend implements NotebookBackend {
  CoreNotebookBackend(this.core);

  /// The core once it has opened (null when it failed to).
  final Future<SearchCore?> Function() core;

  @override
  Future<Map<String, dynamic>> call(String op, [Map<String, dynamic> args = const {}]) async {
    final c = await core();
    if (c == null) throw const CacheSearchException('not_configured', 'The search core is not available');
    return c.notebook(op, args);
  }
}

/// What reading a repeater file into a notebook did: how many repeaters were added, followed the file, were left as they were
/// ([unchanged]), kept a hand edit ([keptEdits]) or are no longer in the file ([notInFile], they stay), and which ones the person had
/// deleted ([deleted] titles: not made again; "Add them back").
class RepeaterUpdate {
  const RepeaterUpdate({
    required this.notebookId,
    this.added = 0,
    this.updated = 0,
    this.unchanged = 0,
    this.keptEdits = 0,
    this.notInFile = 0,
    this.deleted = const [],
    this.repeaters = 0,
    this.withoutPosition = 0,
  });

  final String notebookId;
  final int added, updated, unchanged, keptEdits, notInFile;
  final List<String> deleted;
  final int repeaters, withoutPosition;

  static RepeaterUpdate fromJson(Map j) {
    int n(String k) => (j[k] as num?)?.toInt() ?? 0;
    return RepeaterUpdate(
      notebookId: '${(j['notebook'] as Map?)?['id']}',
      added: n('added'),
      updated: n('updated'),
      unchanged: n('unchanged'),
      keptEdits: n('kept_edits'),
      notInFile: n('not_in_file'),
      deleted: [for (final d in (j['deleted'] as List? ?? const [])) '${(d as Map)['title'] ?? ''}'],
      repeaters: n('repeaters'),
      withoutPosition: n('without_position'),
    );
  }
}

/// A search hit: the entry, its notebook's name and the snippet with the matched words between U+0002 and U+0003.
class NbHit {
  const NbHit(this.entry, this.notebook, this.snippet);

  final NbEntry entry;
  final String notebook;
  final String snippet;
}

/// Which private notebooks go to sync and sharing anyway (each private notebook's "Include in sync and sharing", off by
/// default). Kept by notebook sync's connections.
abstract class PrivateSharing {
  bool included(String notebookId);
  Future<void> setIncluded(String notebookId, bool on);
}

/// What the Notebooks screens show: the notebooks, most recently used first. Every change goes through the core and the list is
/// read again; [revision] counts the changes (an open notebook reads its entries again), and [onChanged] runs after each one.
class NotebookState extends ChangeNotifier with NotebookRecovery implements NotebookStore, PermanentNotebookDeletion {
  NotebookState({
    required this.backend,
    required this.mediaDir,
    AppFs? fs,
    this.retention,
    this.refreshRetention,
    this.hostedRecovery = false,
    this.captureRecoveryEffects,
    this.capturePendingRecoveryEffect,
    this.applyRecoveryEffect,
    this.reloadRecoveryPreferences,
    this.reloadRecoveryLayers,
    this.sharedDelete,
    this.beforeFirstRead,
  }) : _fsOverride = fs;

  final AppFs? _fsOverride;

  /// How a browser reaches the media folder on Cache Server (`<support>/notebook`, the same folder the core and sync use).
  late final AppFs webFs = _fsOverride ?? createAppFs();

  final NotebookBackend backend;
  final DeletedItemRetention Function()? retention;
  final Future<void> Function()? refreshRetention;
  final bool hostedRecovery;
  final bool Function(Notebook, NbEntry?)? sharedDelete;
  final Future<Map<String, dynamic>?> Function(String op, String id)? captureRecoveryEffects;
  final Future<Map<String, dynamic>> Function(String notebookId)? capturePendingRecoveryEffect;
  final Future<void> Function(Map payload, bool restore)? applyRecoveryEffect;
  final Future<void> Function()? reloadRecoveryPreferences;
  final Future<void> Function()? reloadRecoveryLayers;

  bool get managesRecoveryEffects => applyRecoveryEffect != null || reloadRecoveryPreferences != null;

  Future<void> _recoveryTail = Future.value();

  Future<T> _serializeRecovery<T>(Future<T> Function() run) {
    final result = _recoveryTail.then((_) => run());
    _recoveryTail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  /// Retries interrupted writes to preferences after the core has opened.
  Future<void> replayRecoveryEffects() => _serializeRecovery(_replayRecoveryEffects);

  Future<void> _replayRecoveryEffects() async {
    final apply = applyRecoveryEffect;
    if (apply == null) return;
    try {
      final result = await backend.call('recovery_effects');
      final failed = <(Object?, Object?)>{};
      for (final effect in result['effects'] as List) {
        final row = effect as Map;
        var payload = row['payload'] as Map;
        final target = (payload['place_key'], payload['notebook_id']);
        if (failed.contains(target)) continue;
        try {
          if (row['action'] == 'delete' && payload['capture_shortcuts'] == true) {
            final capture = capturePendingRecoveryEffect ?? (throw StateError('Home shortcuts could not be read'));
            payload = await capture(payload['notebook_id'] as String);
            await backend.call('recovery_capture_effect', {'id': row['id'], 'payload': payload});
          }
          await apply(payload, row['action'] == 'restore');
          await backend.call('recovery_ack_effect', {'id': row['id'], 'action': row['action']});
        } catch (e) {
          failed.add(target);
          logError('Notebook recovery preferences will retry', error: e.runtimeType);
        }
      }
    } catch (e) {
      logError('Notebook recovery preferences could not be read', error: e.runtimeType);
    }
  }

  @override
  Future<Map<String, dynamic>> recoveryCall(String op, Map<String, dynamic> args) {
    if (op == 'recovery_purge' || op == 'recovery_purge_all' || op == 'recovery_purge_expired') {
      return _serializeRecovery(() => backend.call(op, args));
    }
    if (op == 'recovery_sync_ids') {
      return backend.call(op, args).onError<CacheSearchException>((e, _) {
        if (e.code == 'unsupported') return {};
        throw e;
      });
    }
    const deletes = {'entry_delete', 'notebook_delete', 'place_delete'};
    if (!deletes.contains(op) && op != 'recovery_restore') return backend.call(op, args);
    return _serializeRecovery(() async {
      final result = await _change(() async {
        await _replayRecoveryEffects();
        Map<String, dynamic>? effects;
        if (deletes.contains(op)) {
          try {
            effects = await captureRecoveryEffects?.call(op, args['id'] as String);
          } catch (e) {
            logError('Notebook recovery could not capture preferences', error: e.runtimeType);
          }
        }
        final choice = deletes.contains(op) && !hostedRecovery ? retention?.call() : null;
        final result = await backend.call(op, {
          ...args,
          'effects': ?effects,
          if (choice != null) 'retention_days': choice.days,
        });
        final kind = ((result['batch'] ?? result['restored']) as Map?)?['kind'];
        try {
          await _replayRecoveryEffects();
          if (kind == 'notebook' || kind == 'place') await reloadRecoveryPreferences?.call();
        } catch (e) {
          // The recovery operation committed. The preferences can retry.
          logError('Notebook recovery preferences could not be applied', error: e.runtimeType);
        }
        return result;
      });
      if ((result['restored'] as Map?)?['kind'] == 'notebook') {
        try {
          await reloadRecoveryLayers?.call();
        } catch (error) {
          logError('Notebook recovery could not refresh map layers', error: error.runtimeType);
        }
      }
      return result;
    });
  }

  /// The folder of `photos/`, `thumbs/` and `files/` (the core's `media_dir`).
  final Future<Directory> Function() mediaDir;

  /// After every change that went through.
  VoidCallback? onChanged;

  Future<int> retentionDays() async {
    try {
      await refreshRetention?.call();
    } catch (error) {
      logError('Notebook recovery retention could not be refreshed', error: error);
    }
    return (retention?.call() ?? DeletedItemRetention.defaultValue).days;
  }

  /// Private notebooks included in sync and sharing; null where there is no sync.
  PrivateSharing? privateSharing;

  List<Notebook> _notebooks = const [];
  bool _loading = true;
  Object? _error;
  bool _started = false;
  Future<void>? _starting;
  final Future<void> Function()? beforeFirstRead;
  int _revision = 0;

  @override
  List<Notebook> get notebooks => _notebooks;
  bool get loading => _loading;

  /// The last read failed ("Notebooks could not open").
  Object? get error => _error;

  /// Goes up with every change.
  int get revision => _revision;

  /// The Log notebooks, most recently used first.
  List<Notebook> get logs => [for (final n in _notebooks) if (n.isLog) n];

  @override
  Notebook? notebook(String id) {
    for (final n in _notebooks) {
      if (n.id == id) return n;
    }
    return null;
  }

  /// The Places notebook of the saved places, once the core made it (see [ensureSavedPlaces]).
  Notebook? get savedPlaces {
    for (final n in _notebooks) {
      if (n.savedPlaces) return n;
    }
    return null;
  }

  /// The saved places' notebook, made by the core the first time.
  @override
  Future<Notebook> ensureSavedPlaces({bool linkedImport = false}) async {
    final have = savedPlaces;
    if (have != null) return have;
    return _change(() async => Notebook.fromJson(await backend.call('saved_places', {
      if (linkedImport) 'linked_import': true,
    })));
  }

  /// Reads a map layer file (KML, KMZ, GPX, GeoJSON) into a Places notebook ([notebookId], else a new one named after the
  /// file): its points become places. The core's answer: `{"notebook","places","lines","areas","skipped"}`.
  Future<Map<String, dynamic>> importPlaces(String path, {String? notebookId, required String now}) =>
      _change(() => backend.call('import', {'path': path, 'notebook_id': ?notebookId, 'now': now}));

  /// The notebook `notebook.add_journal_entry` writes to: the most recently used one of the Journal template.
  @override
  Notebook? get journal {
    for (final n in _notebooks) {
      if (n.template == 'journal') return n;
    }
    return null;
  }

  /// Reads the list the first time; later calls do nothing.
  Future<void> start() => _started ? Future.value() : (_starting ??= _start().whenComplete(() => _starting = null));

  Future<void> _start() async {
    final prepare = beforeFirstRead;
    try {
      if (prepare != null) await prepare();
    } catch (e) {
      _error = e;
      _loading = false;
      logError('Notebook startup preparation failed', error: e);
      notifyListeners();
      return;
    }
    await reload();
    if (_error == null) await giveContactsFormats();
    _started = _error == null;
  }

  /// One-time migration (2026-12-27): Contacts notebooks made before the "format" hint existed get `tel` on Phone and `email` on
  /// Email. It is matched by the notebook's template (`contacts`) and by the fields' creation identity, never by label: the core
  /// gives a new notebook's fields the ids f1, f2, f3, f4 in the template's order, so a notebook still holding exactly four visible
  /// text fields with those ids in that order has Phone as f1 and Email as f2. Any other shape (a field added, hidden, retyped or
  /// moved) is a custom definition and is left alone, and so is a field that already has a format. The change is an ordinary
  /// definition save (it bumps the notebook's revision and syncs like any edit). It is idempotent: once the hints are there nothing
  /// matches, so no done-flag is kept. Returns how many notebooks it changed.
  Future<int> giveContactsFormats() async {
    var changed = 0;
    for (final book in List.of(_notebooks)) {
      if (book.template != 'contacts') continue;
      final fields = book.def.fields;
      const ids = ['f1', 'f2', 'f3', 'f4'];
      if (fields.length != ids.length) continue;
      var original = true;
      for (var i = 0; i < ids.length; i++) {
        if (fields[i].fid != ids[i] || fields[i].type != FieldType.text || fields[i].hidden) original = false;
      }
      if (!original) continue;
      final hints = {0: 'tel', 1: 'email'};
      if ([for (final e in hints.entries) fields[e.key].format == null ? e : null].nonNulls.isEmpty) continue;
      final next = [
        for (var i = 0; i < fields.length; i++)
          if (hints[i] != null && fields[i].format == null)
            LogField(fid: fields[i].fid, label: fields[i].label, type: fields[i].type, format: hints[i])
          else
            fields[i],
      ];
      try {
        await _change(() => backend.call('notebook_save', {'id': book.id, 'def': book.def.copyWith(fields: next).toJson()}));
        changed++;
      } catch (e) {
        logError('Contacts notebook could not get its tap-to-call hints', error: e);
      }
    }
    return changed;
  }

  @override
  Future<void> reload() async {
    try {
      final r = await backend.call('notebooks');
      _notebooks = [for (final n in r['notebooks'] as List) Notebook.fromJson(n as Map)];
      _error = null;
    } catch (e) {
      _error = e;
      logError('Notebooks could not be read', error: e);
    }
    _loading = false;
    notifyListeners();
  }

  Future<void> refreshFromSync() {
    _revision++;
    return reload();
  }

  Future<T> _change<T>(Future<T> Function() f) async {
    final r = await f();
    _revision++;
    await reload();
    onChanged?.call();
    return r;
  }

  Future<Map<String, dynamic>> groupSyncCall(String op, Map<String, dynamic> args) async {
    final result = await backend.call(op, args);
    if (op == 'group_sync_save_notebook' || op == 'group_sync_save_entry') {
      _revision++;
      await reload();
    }
    return result;
  }

  Future<String> groupShareIdentity(String notebookId) async {
    final reply = await groupSyncCall('group_sync_identities', const {});
    final row = (reply['identities'] as List).cast<Map>().where((row) => row['local_id'] == notebookId).firstOrNull;
    final identity = row?['sync_id'] as String?;
    if (identity == null || identity.isEmpty) throw const CacheSearchException('unavailable', 'The notebook’s group identity is unavailable');
    return identity;
  }

  // ---- notebooks ----

  /// Makes a notebook (no [id], or an id not used here yet) or replaces its definition and switches. A name another notebook has
  /// is refused by the core.
  ///
  /// A notebook's fields are fixed once it exists (1.1: there is no field editor, 2026-11-13): saving one that exists keeps the
  /// fields it has, hidden ones included, whatever [def] lists. Its name, icon, color, Due again and switches still change. A new
  /// notebook gets [def]'s fields.
  @override
  Future<Notebook> saveNotebook({String? id, String? template, required NotebookDef def, bool? private, bool? map, String? templateRef, String? fresh, bool linkedImport = false}) =>
      _change(() async {
        final have = id == null ? null : await _stored(id);
        return Notebook.fromJson(await backend.call('notebook_save', {
          'id': ?id,
          'template': ?template,
          'def': (have == null ? def : def.copyWith(fields: have.def.fields)).toJson(),
          'private': ?private,
          'map': ?map,
          'template_ref': ?templateRef,
          'fresh': ?fresh,
          if (linkedImport) 'linked_import': true,
        }));
      });

  /// Notebook [id] as the store has it now; null when there is none.
  Future<Notebook?> _stored(String id) async {
    try {
      return Notebook.fromJson(await backend.call('notebook', {'id': id}));
    } on CacheSearchException catch (e) {
      if (e.code == 'not_found') return null;
      rethrow;
    }
  }

  @override
  Future<Notebook?> storedNotebook(String id) => _stored(id);

  @override
  Future<void> deleteNotebook(String id) async {
    await recoveryCall('notebook_delete', {'id': id});
  }

  @override
  Future<void> deleteNotebookPermanently(String id) => _change(() => backend.call('notebook_delete_permanent', {'id': id}));

  /// Shows or hides a notebook's entries on the map.
  Future<void> setOnMap(Notebook n, bool on) => saveNotebook(id: n.id, def: n.def, map: on);

  /// True when another notebook than [exceptId] is called [name] (ignoring case and spacing).
  @override
  bool nameTaken(String name, {String? exceptId}) {
    final n = name.trim().split(RegExp(r'\s+')).join(' ').toLowerCase();
    return _notebooks.any((x) => x.id != exceptId && x.name.toLowerCase() == n);
  }

  // ---- entries ----

  /// A notebook's entries, newest first, drafts included: all of them. (The core answers 1000 when a call gives no limit, and
  /// notebook sync takes an entry it did not read for a deleted one, so the app always asks for every entry.)
  @override
  Future<List<NbEntry>> entries(String notebookId) async =>
      [for (final e in (await backend.call('entries', {'notebook_id': notebookId, 'limit': kAllEntries}))['entries'] as List) NbEntry.fromJson(e as Map)];

  @override
  Future<NbEntry?> entry(String id) async {
    try {
      return NbEntry.fromJson(await backend.call('entry', {'id': id}));
    } on CacheSearchException catch (e) {
      if (e.code == 'not_found') return null;
      rethrow;
    }
  }

  /// Saves the whole entry (a new one when [id] is null) and returns it as stored.
  @override
  Future<NbEntry> saveEntry({
    String? id,
    required String notebookId,
    required String occurredAt,
    String? title,
    String? body,
    Map<String, dynamic> values = const {},
    NbPlace? place,
    List<NbPhoto> photos = const [],
    List<NbFile> files = const [],
    bool draft = false,
    bool private = false,
    Map<String, dynamic> props = const {},
    HeldSyncEdit? syncEdit,
    ({String format, List<String> lines})? syncExtra,
    String? fresh,
  }) =>
      _change(() async => NbEntry.fromJson(await backend.call('entry_save', {
            'id': ?id,
            'notebook_id': notebookId,
            'occurred_at': occurredAt,
            'title': ?title,
            'body': ?body,
            'values': values,
            'place': place?.toJson(),
            'photos': [for (final p in photos) p.toJson()],
            'files': [for (final f in files) f.toJson()],
            'draft': draft,
            'private': private,
            'fresh': ?fresh,
            if (props.isNotEmpty) 'props': props,
            if (syncEdit != null) 'held_sync_edit': heldSyncEditJson(syncEdit),
            if (syncExtra != null) 'sync_extra': {'format': syncExtra.format, 'lines': syncExtra.lines},
          })));

  @override
  Future<void> deleteEntry(String id) async {
    await recoveryCall('entry_delete', {'id': id});
  }

  @override
  Future<void> deleteEntryPermanently(String id) => _change(() => backend.call('entry_delete_permanent', {'id': id}));

  // ---- repeater lists ----

  /// A RepeaterBook KML and/or a CHIRP CSV into a new Repeaters notebook, or (with [notebookId]) as an update of that one: the file's
  /// changes arrive, what the person changed stays (see RepeaterUpdate).
  Future<RepeaterUpdate> importRepeaters(List<String> paths, {String? notebookId, required String now}) =>
      _change(() async => RepeaterUpdate.fromJson(await backend.call('repeaters_import', {'paths': paths, 'notebook_id': ?notebookId, 'now': now})));

  /// The repeaters the person deleted that the file still has, made again; returns how many.
  Future<int> addBackRepeaters(String notebookId, {required String now}) =>
      _change(() async => ((await backend.call('repeaters_add_back', {'notebook_id': notebookId, 'now': now}))['added'] as num?)?.toInt() ?? 0);

  /// The entries of [notebookId] the latest file no longer lists ("Not in the latest file"), kept on this device only.
  Future<Set<String>> notInLatestFile(String notebookId) async {
    try {
      final r = await backend.call('source_rows', {'notebook_id': notebookId, 'brief': true});
      return {for (final x in (r['rows'] as List? ?? const [])) if ((x as Map)['state'] == 'gone' && x['entry_id'] is String) x['entry_id'] as String};
    } catch (_) {
      return const {};
    }
  }

  // ---- search and map ----

  Future<List<NbHit>> search(String query, {String? notebookId}) async {
    if (query.trim().isEmpty) return const [];
    final r = await backend.call('search', {'query': query, 'notebook_id': ?notebookId});
    return [
      for (final h in r['hits'] as List) NbHit(NbEntry.fromJson((h as Map)['entry'] as Map), '${h['notebook'] ?? ''}', '${h['snippet'] ?? ''}'),
    ];
  }

  /// The entries with a place of the notebooks on the map (or of [notebookId]).
  Future<List<NbEntry>> pins({String? notebookId}) async =>
      [for (final e in (await backend.call('pins', {'notebook_id': ?notebookId}))['entries'] as List) NbEntry.fromJson(e as Map)];

  // ---- photos and files ----

  @override
  Future<File> photoFile(String id) async => File('${(await mediaDir()).path}/photos/$id.jpg');
  /// The ~1600 px local preview of a photo (kept on this device only; a photo may not have one).
  Future<File> previewFile(String id) async => File('${(await mediaDir()).path}/previews/$id.jpg');
  Future<File> thumbFile(String id) async => File('${(await mediaDir()).path}/thumbs/$id.jpg');
  Future<File> attachedFile(String id) async => File('${(await mediaDir()).path}/files/$id');

  // A browser cannot open a File of the server; it reads the same media folder (`notebook/` under the support root) as bytes.
  static String photoRel(String id) => 'notebook/photos/$id.jpg';
  static String thumbRel(String id) => 'notebook/thumbs/$id.jpg';
  static String attachedRel(String id) => 'notebook/files/$id';

  /// A photo's thumbnail bytes, null when it is not there. Phone: the file; browser: the server's media folder.
  Future<Uint8List?> thumbBytes(String id) async {
    if (plat.isWeb) return webFs.readBytes(AppRoot.support, thumbRel(id));
    final f = await thumbFile(id);
    return f.existsSync() ? f.readAsBytes() : null;
  }

  /// A photo's full-size bytes, null when it is not there. Phone: the file; browser: the server's media folder.
  @override
  Future<Uint8List?> photoBytes(String id) async {
    if (plat.isWeb) return webFs.readBytes(AppRoot.support, photoRel(id));
    final f = await photoFile(id);
    return f.existsSync() ? f.readAsBytes() : null;
  }

  /// Gives photo [to] its own copy of photo [from]'s bytes and thumbnail (a photo belongs to one entry). False when [from] is not
  /// on this device.
  @override
  Future<bool> copyPhoto(String from, String to) async {
    final bytes = await photoBytes(from);
    if (bytes == null) return false;
    final thumb = await thumbBytes(from);
    if (plat.isWeb) {
      await webFs.writeBytesAtomic(AppRoot.support, photoRel(to), bytes);
      if (thumb != null) await webFs.writeBytesAtomic(AppRoot.support, thumbRel(to), thumb);
      return true;
    }
    final f = await photoFile(to);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(bytes, flush: true);
    if (thumb != null) {
      final t = await thumbFile(to);
      await t.parent.create(recursive: true);
      await t.writeAsBytes(thumb, flush: true);
    }
    return true;
  }

  /// An attached file's bytes, null when it is not there.
  Future<Uint8List?> attachedBytes(String id) async {
    if (plat.isWeb) return webFs.readBytes(AppRoot.support, attachedRel(id));
    final f = await attachedFile(id);
    return f.existsSync() ? f.readAsBytes() : null;
  }
}
