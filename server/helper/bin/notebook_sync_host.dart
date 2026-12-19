import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../app/lib/notebook/notebook_model.dart' show Notebook;
import '../../../app/lib/files.dart' show writeStringAtomic, writeStringAtomicSync;
import '../../../app/lib/notebook/notebook_store.dart';
import '../../../app/lib/notebook/recovery_preferences.dart';
import '../../../app/lib/notebook/sync/folder.dart';
import '../../../app/lib/notebook/sync/group_notebook_sync.dart';
import '../../../app/lib/notebook/sync/photo_gate.dart';
import '../../../app/lib/notebook/sync/sync_engine_core.dart';
import '../../../app/lib/notebook/templates_model.dart';
import '../../../app/lib/sharing/share_rules.dart' show kNotebookShareDir;
import '../../../app/lib/settings/retention.dart';
import '../../../app/lib/weather/place_alert_rule.dart' show kPlaceAlertsFile;
import '../../../packages/cache_search/lib/src/errors.dart';
import 'core_notebook_store.dart';
import 'line_protocol.dart';
import 'pass_lock.dart';
import 'sharing_host.dart';

/// Cache for Linux's notebook sync, headless: the phone's `NotebookConnections` for the notebook share (kind `notebooks`), with no
/// Flutter and no tab open, run by the helper. It keeps the notebooks in the core and the folder `<support>/notebook-share` the same,
/// through the one engine the phone runs (sync_engine_core.dart, the phone's merge rules unchanged), over a [NotebookStore] backed by
/// the core ([CoreNotebookStore]).
///
///  * One writer: this host writes the share folder. A browser never does; it changes the notebooks in the core and this host exports.
///  * Triggers, as the phone's: one pass at [start]; [shareChanged] for kind `notebooks` (the engine settled a change from a linked
///    device: import); [changed] after any write to the core's notebooks (2 s later, several changes one pass: export); and a switch
///    of a private notebook's "Include in sync and sharing" ([setIncluded]). Nothing runs while the kind is off ([shareOn]).
///  * Private notebooks stay out of the share until their switch is on, as on the phone: the folder names of those not included are
///    the share's extra off list ([privateOff]), and no entry of theirs is written.
///  * Photos: an incoming photo is stored where the browser's viewer reads it (`<support>/notebook/photos/<id>.jpg`); an outgoing
///    one is offered to the engine only when an entry that goes out refers to it ([photosToSend], the engine's `gate`).
///
/// What the host keeps, in `<support>/notebook-sync` as on the phone: `targets.json` (`private_included`: the ids of the private
/// notebooks switched on) and `share.json` (the engine's record of the last pass).
class NotebookSyncHost {
  NotebookSyncHost({
    required this.support,
    required this.store,
    required this.shareOn,
    this.prepareShare,
    this.offChanged,
    this.readShareVersions,
    this.onHeldDelete,
    this.templates,
    this.clock,
    this.debounce = const Duration(seconds: 2),
    this.every = const Duration(minutes: 2),
    this.lock,
    this.log,
    this.groupExchange,
    this.holdGroupDelete,
  }) {
    // The switches are read at once (a file of a few ids): the sharing host asks for them as soon as it starts, before any pass.
    _readTargets();
  }

  final Directory support;
  final NotebookStore store;

  /// Whether the Notebooks kind is shared now (the sharing host's engine runs and shares `notebooks`).
  final bool Function() shareOn;

  /// Run before a pass writes anything: the engine's list of the photos that may be sent is made current.
  final Future<void> Function()? prepareShare;

  /// Told when the private notebooks left out changed: the engine's off list and photo gate are given again.
  final Future<void> Function()? offChanged;
  final Future<Map<String, dynamic>> Function()? readShareVersions;
  final void Function(String line, String itemKey)? onHeldDelete;

  /// The built-in templates (see [serverTemplates]); none when null.
  final Future<Templates> Function()? templates;
  final DateTime Function()? clock;
  final Duration debounce;

  /// A pass this often too while the kind is on (the phone's 2 minutes), for what no trigger told of.
  final Duration every;

  /// Shared with the notes folders' sync ([FolderConnections]): one pass at a time across both, as on the phone.
  final PassLock? lock;
  final void Function(String message)? log;
  final GroupNotebookCall? groupExchange;
  final HoldGroupNotebookDelete? holdGroupDelete;

  Directory get _dir => Directory('${support.path}/notebook-sync');
  File get _targets => File('${_dir.path}/targets.json');
  Directory get shareDir => Directory('${support.path}/$kNotebookShareDir');

  final Set<String> _included = {};
  List<String> _privateOff = const [];
  Timer? _debounce, _timer;
  int passes = 0;
  bool _stopped = false;
  Future<void>? _loop;
  bool _again = false;

  /// The last pass's report (tests read it).
  SyncReport? last;

  /// Notebooks that need a person's decision after the last pass (an entry removed outside; a file that cannot be read).
  List<SyncConflict> conflicts = const [];

  // ---- the private notebooks' switches ----

  /// The private notebooks switched on, by id (sorted).
  List<String> get includedIds => [..._included]..sort();

  bool included(String notebookId) => _included.contains(notebookId);

  /// The folder names (in the share) of the private notebooks that are not switched on: what the engine leaves out.
  List<String> privateOff() => _privateOff;

  void _readTargets() {
    try {
      if (!_targets.existsSync()) return;
      final j = jsonDecode(_targets.readAsStringSync());
      if (j is Map && j['private_included'] is List) {
        _included
          ..clear()
          ..addAll([for (final x in j['private_included'] as List) '$x']);
      }
    } catch (e) {
      log?.call('notebook sync: its switches are unreadable: $e');
    }
  }

  Future<void> _saveTargets() async {
    await _dir.create(recursive: true);
    // The phone's format (`targets` is its folders: the server has none but the share, which is not listed).
    await writeStringAtomic(_targets, jsonEncode({'targets': const <Object>[], 'private_included': includedIds}));
  }

  /// A private notebook's "Include in sync and sharing", on or off. Kept; the engine is told which notebooks are left out; a pass
  /// follows. A notebook that is not private is always in, so the switch is only kept.
  Future<void> setIncluded(String notebookId, bool on) async {
    on ? _included.add(notebookId) : _included.remove(notebookId);
    await _saveTargets();
    await _refreshPrivate();
    unawaited(run());
  }

  /// Reads the notebooks again and works out which private ones are left out; true when that list changed. The engine is not told (see
  /// [_refreshPrivate]): the sharing host calls this before it gives the engine the off list, from inside its own work.
  Future<bool> readPrivate() async {
    try {
      await store.reload();
    } catch (e) {
      log?.call('notebook sync: could not read the notebooks: $e');
      return false;
    }
    final now = ({for (final n in store.notebooks) if (n.private && !_included.contains(n.id)) NotebookSyncCore.folderNameOf(n)}).toList()..sort();
    final same = now.length == _privateOff.length && [for (var i = 0; i < now.length; i++) now[i] == _privateOff[i]].every((x) => x);
    _privateOff = now;
    return !same;
  }

  Future<void> _refreshPrivate() async {
    if (!await readPrivate()) return;
    try {
      await offChanged?.call();
    } catch (e) {
      log?.call('notebook sync: could not give the engine the notebooks left out: $e');
    }
  }

  /// The photos that may be sent, for the engine's gate: those an entry that goes out refers to ([off] is the share's off list).
  Future<List<String>> photosToSend(List<String> off) async {
    await store.reload();
    return notebookPhotosToSendFrom(store, off, included: _included.contains);
  }

  // ---- the passes ----

  /// The pass at start (the notebooks and the share folder are made the same): the helper calls it once sharing is up and again
  /// each time the core has opened, whichever comes last finds both ready; passes that find the kind off or the core not open yet
  /// do nothing.
  Future<void> start() {
    _timer ??= Timer.periodic(every, (_) => unawaited(run()));
    return run();
  }

  void stop() {
    _stopped = true;
    _debounce?.cancel();
    _debounce = null;
    _timer?.cancel();
    _timer = null;
  }

  /// A linked device's change settled in the shares [ids]: for `notebooks`, a pass (import).
  Future<void> shareChanged(Set<String> ids) async {
    if (ids.contains('notebooks') || ids.contains('group-notebooks')) await run();
  }

  /// The core's notebooks were written (by a browser): a pass in [debounce] (export).
  void changed() {
    if (_stopped) return;
    _debounce?.cancel();
    _debounce = Timer(debounce, () => unawaited(run()));
  }

  /// One pass; a call while one runs asks for another right after it. Completes when the passes are done.
  Future<void> run() {
    if (_stopped) return Future.value();
    final l = _loop;
    if (l != null) {
      _again = true;
      return l;
    }
    return _loop = () async {
      try {
        do {
          _again = false;
          await (lock?.run(_pass) ?? _pass());
        } while (_again && !_stopped);
      } finally {
        _loop = null;
      }
    }();
  }

  Future<void> _pass() async {
    final exchange = groupExchange;
    final coreStore = store;
    if (exchange != null && coreStore is CoreNotebookStore) {
      try {
        await GroupNotebookSync(
          notebooks: coreStore, core: coreStore.groupSyncCall, exchange: exchange,
          directory: _dir, linkedFolder: shareDir, storePhoto: coreStore.storePhoto,
          holdDelete: holdGroupDelete, activity: onHeldDelete, log: log, clock: clock,
        ).run();
      } catch (error) {
        log?.call('Group notebook sync deferred (${error.runtimeType})');
      }
    }
    if (!shareOn()) return;
    passes++;
    try {
      await _refreshPrivate();
      try {
        await prepareShare?.call();
      } catch (e) {
        log?.call('notebook sync: could not update the photos that may be sent: $e');
      }
      final core = NotebookSyncCore(
        notebook: store,
        kind: SyncKind.share,
        folder: IoFolder(shareDir.path),
        stateFile: File('${_dir.path}/share.json'),
        includePrivate: false,
        privateBooks: {..._included},
        readShareVersions: readShareVersions,
        clock: clock,
        templates: templates ?? () async => const Templates([], []),
        onError: (what, {Object? error, String? detail}) => log?.call('$what${detail == null ? '' : ' ($detail)'}${error == null ? '' : ': $error'}'),
        onInfo: log,
        onHeldDelete: (batch) {
          if (batch.incomingDeleteActivity case final line?) onHeldDelete?.call(line, batch.key);
        },
      );
      final s = store;
      if (s is CoreNotebookStore) core.storePhotoBytes = s.storePhoto;
      await shareDir.create(recursive: true);
      final r = await core.run();
      last = r;
      conflicts = core.conflicts;
      _say(r);
    } on FileSystemException catch (e) {
      log?.call('notebook sync: cannot use the share folder: ${e.message}');
    } catch (e) {
      log?.call('notebook sync: a pass failed: $e');
    }
  }

  void _say(SyncReport r) {
    String entries(int n) => n == 1 ? '1 entry' : '$n entries';
    final updated = r.read - r.arrived;
    for (final line in [
      if (r.arrived > 0) 'notebook sync: ${entries(r.arrived)} arrived from your other devices',
      if (updated > 0) 'notebook sync: ${entries(updated)} updated from your other devices',
      if (r.removedHere > 0 && r.heldDeletes.isEmpty) 'notebook sync: ${entries(r.removedHere)} removed by your other devices',
      if (r.merged.isNotEmpty) 'notebook sync: ${entries(r.merged.length)} combined with changes from your other devices',
      if (r.keptAsTwo.isNotEmpty) 'notebook sync: ${entries(r.keptAsTwo.length)} changed in the same words on both devices; the other version is kept as a new entry',
      if (r.keptDeletedEdits.isNotEmpty) 'notebook sync: saved ${entries(r.keptDeletedEdits.length)} with edits to deleted entries as drafts',
      if (r.failed > 0) 'notebook sync: ${entries(r.failed)} could not sync',
    ]) {
      log?.call(line);
    }
  }
}

/// The notebook ops that do not change the live items exported to sharing.
const Set<String> kNotebookReadOps = {
  'notebooks', 'notebook', 'entries', 'entry', 'search', 'pins', 'source_rows',
  'recovery_list', 'recovery_place_keys', 'recovery_effects', 'recovery_ack_effect', 'recovery_capture_effect',
  'recovery_sync_ids', 'recovery_sync_entry', 'recovery_ack_shared_photo',
  'recovery_purge', 'recovery_purge_expired', 'recovery_purge_all',
};

const _recoveryDeletes = {'notebook_delete', 'entry_delete', 'place_delete'};

/// Host-side preference capture. Requests from any tab use the host's current
/// preferences and clock. The core queues file changes with the batch so a
/// restart can retry them before notebook sync or weather uses the settings.
class NotebookRecoveryHost implements OpHandler {
  NotebookRecoveryHost({
    required this.support,
    required this.dispatch,
    this.changed,
    this.fileChanged,
    this.log,
  });

  final Directory support;
  final Map<String, dynamic> Function(String op, Map<String, dynamic> args) dispatch;
  final void Function()? changed;
  final void Function(String path)? fileChanged;
  final void Function(String message)? log;

  Map<String, dynamic> _read(String name) {
    final file = File('${support.path}/$name');
    if (!file.existsSync()) return {};
    return (jsonDecode(file.readAsStringSync()) as Map).cast<String, dynamic>();
  }

  Map<String, dynamic>? _readForCapture(String name) {
    try {
      return _read(name);
    } catch (e) {
      log?.call('notebook recovery: could not read $name (${e.runtimeType})');
      return null;
    }
  }

  void _write(String name, Map<String, dynamic> json) {
    writeStringAtomicSync(File('${support.path}/$name'), jsonEncode(json));
    fileChanged?.call(name);
  }

  Map<String, dynamic> prepare(String op, Map<String, dynamic> args) {
    if (!_recoveryDeletes.contains(op)) return args;
    replayAfterCommit();
    final id = args['id'];
    if (id is! String) return args;
    final prefs = _readForCapture('preferences.json');
    final retention = DeletedItemRetention.read(prefs?[DeletedItemRetention.preferenceKey]);
    Map<String, dynamic>? effects;
    if (op == 'notebook_delete') {
      final layout = _readForCapture('layout.json');
      effects = layout == null ? {'notebook_id': id, 'capture_shortcuts': true} : captureNotebookShortcuts(layout, id);
    } else {
      String? key = op == 'place_delete' ? id : null;
      if (op == 'entry_delete') {
        try {
          final entry = dispatch('entry', {'id': id});
          final place = entry['place'];
          if (entry['draft'] != true && place is Map && place['key'] is String &&
              dispatch('notebook', {'id': entry['notebook_id']})['saved_places'] == true) {
            key = place['key'] as String;
          }
        } on CacheSearchException catch (e) {
          // A retry can find the original batch even after the entry is gone.
          if (e.code != 'not_found') log?.call('notebook recovery: could not capture saved-place preferences (${e.code})');
        } catch (e) {
          log?.call('notebook recovery: could not capture saved-place preferences (${e.runtimeType})');
        }
      }
      if (key != null) {
        effects = capturePlacePreferences(prefs ?? {}, _readForCapture(kPlaceAlertsFile) ?? {}, key);
        if (prefs == null) effects['watched'] = null;
      }
    }
    return {
      ...args,
      'retention_days': retention.days,
      'effects': effects,
    };
  }

  void replay() {
    final result = dispatch('recovery_effects', const {});
    final failed = <(Object?, Object?)>{};
    for (final effect in result['effects'] as List) {
      final row = effect as Map;
      var payload = row['payload'] as Map;
      final restore = row['action'] == 'restore';
      final target = (payload['place_key'], payload['notebook_id']);
      if (failed.contains(target)) continue;
      try {
        if (payload['notebook_id'] is String) {
          final layout = _read('layout.json');
          if (!restore && payload['capture_shortcuts'] == true) {
            final id = payload['notebook_id'] as String;
            payload = captureNotebookShortcuts(layout, id) ?? {'notebook_id': id, 'shortcuts': []};
            dispatch('recovery_capture_effect', {'id': row['id'], 'payload': payload});
          }
          if (applyNotebookShortcuts(layout, payload, restore)) _write('layout.json', layout);
        }
        if (payload['place_key'] is String) {
          final prefs = _read('preferences.json');
          applyPlaceWatch(prefs, payload, restore);
          _write('preferences.json', prefs);
          final alerts = _read(kPlaceAlertsFile);
          if (applyPlaceAlert(alerts, payload, restore)) _write(kPlaceAlertsFile, alerts);
        }
        dispatch('recovery_ack_effect', {'id': row['id'], 'action': row['action']});
      } catch (e) {
        failed.add(target);
        log?.call('notebook recovery: preference write will retry (${e.runtimeType})');
      }
    }
  }

  void after(String op) {
    if (!_recoveryDeletes.contains(op) && op != 'recovery_restore') return;
    replayAfterCommit();
  }

  void replayAfterCommit() {
    try {
      replay();
    } catch (e) {
      log?.call('notebook recovery: preferences will retry (${e.runtimeType})');
    }
  }

  Map<String, dynamic> call(String op, Map<String, dynamic> args) {
    final out = dispatch(op, prepare(op, args));
    after(op);
    return out;
  }

  /// The import writes locally. Any new Group exposure becomes an exclusion.
  Future<Map<String, dynamic>> syncWrite(SharingHost? sharing, String op, Map<String, dynamic> args) async {
    if (sharing?.groupExchange != true || !notebookPrivacyWrites.contains(op)) return call(op, args);
    NotebookExposureChange? exposure() {
      try {
        return _notebookExposure(op, args, dispatch);
      } catch (_) {
        // These reads use the same local store as the write. A read failure
        // must not turn into an owner proof request during background sync.
        log?.call('notebook import: could not read prior privacy');
        return null;
      }
    }
    if (exposure() == null) return call(op, args);
    return sharing!.saveImportedNotebook(exposure, () => call(op, args));
  }

  @override
  bool handles(String op) => op == 'deleteSavedPlace' || op == 'placeDelete';

  @override
  Object? handle(String op, Map<String, dynamic> args) {
    final out = call('place_delete', {'id': args['key']});
    changed?.call();
    return op == 'placeDelete' ? {'deleted': out['deleted']} : null;
  }
}

/// Checks whether an edit makes existing private content available through sharing.
Future<Object?> saveNotebookFromBrowser(
  Map<String, dynamic> request,
  Object? Function(Map<String, dynamic>) save, {
  required Map<String, dynamic> Function(String, Map<String, dynamic>) read,
  required bool groupExchange,
  required SharingHost? sharing,
}) async {
  final raw = request['args'];
  if (raw is! Map) return save(request);
  Map<String, dynamic> withoutProof(Map source) => {...source.cast<String, dynamic>()}
    ..remove('fresh')
    ..remove('fresh_ok')
    ..remove('owner_checked');
  final clean = withoutProof(raw);
  final op = request['op'];
  Object? write() => save({'op': op, 'args': clean});
  if (op == 'source_merge' && clean['notebook'] is Map) clean['notebook'] = withoutProof(clean['notebook'] as Map);
  if (!groupExchange || request['fresh_ok'] == true || op is! String) return write();
  NotebookExposureChange? exposure() => _notebookExposure(op, clean, read);
  bool touchesPrivacy;
  try {
    // Both the ordinary read and write are synchronous. Only an exposure
    // candidate needs to wait for the sharing queue and recheck its choices.
    touchesPrivacy = exposure() != null;
  } catch (_) {
    touchesPrivacy = true;
  }
  if (!touchesPrivacy) return write();
  if (sharing == null) throw const CacheSearchException('proof_required', 'Enter your password again to do that');
  return sharing.saveNotebookContent(exposure, write);
}

NotebookExposureChange? _notebookExposure(
  String op, Map<String, dynamic> args, Map<String, dynamic> Function(String, Map<String, dynamic>) read,
) {
  Map<String, dynamic>? existing(String op, String id) {
    try {
      return read(op, {'id': id});
    } on CacheSearchException catch (error) {
      if (error.code == 'not_found') return null;
      rethrow;
    }
  }
  final edit = op == 'source_merge' ? args['notebook'] : args;
  if (edit is! Map || edit['id'] is! String) return null;
  final id = edit['id'] as String;
  if (op != 'entry_save') {
    if (edit['private'] != false) return null;
    final row = existing('notebook', id);
    if (row?['private'] != true) return null;
    final book = Notebook.fromJson(row!);
    return (before: (book: book, restricted: true, draft: false, entryOrigin: null),
      after: (book: book, restricted: false, draft: false, entryOrigin: null));
  }
  final target = args['notebook_id'];
  if (target is! String || args['draft'] == true) return null;
  final prior = existing('entry', id);
  if (prior?['private'] != true) return null;
  final source = prior!['notebook_id'] as String;
  if (source == target && args['private'] == true) return null;
  final row = existing('notebook', target);
  if (row == null) return null;
  final book = Notebook.fromJson(row);
  final restricted = book.private || args['private'] == true;
  if (source == target && restricted) return null;
  final home = source == target ? row : existing('notebook', source);
  if (home == null) return null;
  final origin = prior['group_origin'] as String?;
  return (before: (book: Notebook.fromJson(home), restricted: true, draft: prior['draft'] == true, entryOrigin: origin),
    after: (book: book, restricted: restricted, draft: false, entryOrigin: origin));
}

/// A look at the core's ops that tells the host when the notebooks were written (a browser's `notebook` op that is not a read), so
/// it exports. The sync's own writes go through [CoreNotebookStore] and never reach here.
class NotebookWriteHook implements CoreHook {
  NotebookWriteHook(this._changed, {this.then, this.recovery, this.recoveryPurged});

  final void Function() _changed;
  final CoreHook? then;
  final NotebookRecoveryHost? recovery;
  final void Function()? recoveryPurged;

  @override
  Map<String, dynamic> before(String op, Map<String, dynamic> args) {
    final next = then?.before(op, args) ?? args;
    final inner = next['op'];
    if (op != 'notebook' || inner is! String || !_recoveryDeletes.contains(inner) || recovery == null) return next;
    final innerArgs = (next['args'] as Map? ?? const {}).cast<String, dynamic>();
    return {...next, 'args': recovery!.prepare(inner, innerArgs)};
  }

  @override
  void after(String op, Map<String, dynamic> args) {
    then?.after(op, args);
    if (op == 'savePlace' || op == 'deleteSavedPlace' || op == 'placeSave' || op == 'placeDelete') {
      _changed();
      return;
    }
    if (op != 'notebook') return;
    final inner = args['op'];
    if (inner is String && inner.startsWith('recovery_purge')) recoveryPurged?.call();
    if (inner is String && !kNotebookReadOps.contains(inner)) {
      recovery?.after(inner);
      _changed();
    }
  }
}

/// Wires [nb] to [sharing] as the helper does: the host's off lists and photo gate know the private notebooks and the photos that
/// may go, share changes for `notebooks` import, and a browser can switch a private notebook's inclusion (`sharing.set_private`).
void attachNotebookSync(SharingHost sharing, NotebookSyncHost nb) {
  sharing.extraOff = (id) => id == 'notebooks' ? nb.privateOff() : const [];
  sharing.photosAllowed = (id, off) => nb.photosToSend(off);
  sharing.privateIncluded = () => nb.includedIds;
  sharing.setPrivateIncluded = nb.setIncluded;
  sharing.setPrivateNotebookItem = (key, on) async {
    await nb.store.reload();
    final book = nb.store.notebooks.where((book) =>
        book.private && book.groupOrigin == null && 'notebooks/${NotebookSyncCore.folderNameOf(book)}' == key).firstOrNull;
    if (book == null) throw const CacheSearchException('not_found', 'The private notebook is unavailable');
    await nb.setIncluded(book.id, on);
  };
  sharing.beforeKindOn = (kind) => kind == 'notebooks' ? nb.readPrivate().then((_) {}) : Future<void>.value();
  sharing.kindSet = (kind, on) => kind == 'notebooks' && on ? nb.run() : Future<void>.value();
}

/// The built-in notebook templates and starter logs from [dir] (the web build's `assets/notebook`: `templates.json`,
/// `starters.json`), read once. A notebook that arrives from a phone without its definition is made from the template its files
/// name; without them (a helper run by hand) it is made as a plain notebook.
Future<Templates> Function() serverTemplates(String? dir, {void Function(String message)? log}) {
  Templates? loaded;
  return () async {
    if (loaded != null) return loaded!;
    if (dir == null || dir.isEmpty) return const Templates([], []);
    try {
      return loaded = Templates.parse(await File('$dir/templates.json').readAsString(), await File('$dir/starters.json').readAsString());
    } catch (e) {
      log?.call('notebook sync: the built-in templates could not be read ($dir): $e');
      return const Templates([], []);
    }
  };
}
