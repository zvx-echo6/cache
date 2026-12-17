import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show BuildContext;

import '../../chat/ask_focus.dart';
import '../../files.dart';
import '../notebook_state.dart';
import 'folder.dart';
import 'folder_access.dart';
import 'formats.dart';
import 'group_notebook_media.dart';
import 'group_notebook_recovery.dart';
import 'group_notebook_sync.dart';
import 'sync_engine.dart';
import '../../platform/app_log.dart';

export '../../sharing/share_rules.dart' show kNotebookShareDir;

/// One connected folder: an Obsidian vault, a Logseq graph (two-way, or export-only for Logseq 2.x), or notebook sync's own
/// folder (kind share, id `share`). Private items go to Obsidian and Logseq (decided 2026-10-29); notebook sync leaves private
/// notebooks out unless each one's "Include in sync and sharing" is on.
class SyncTargetConfig {
  const SyncTargetConfig({required this.id, required this.kind, required this.path, this.paused = false, this.display, this.importTag});

  final String id;
  final SyncKind kind;
  final String path;
  final bool paused;

  /// The tag that imports a note into Cache (Obsidian and Logseq); null is [kDefaultImportTag].
  final String? importTag;
  String get tag => importTag ?? kDefaultImportTag;

  /// The folder's name as the picker gave it (the path is a URI or a bookmark on phones).
  final String? display;

  String get name => display ?? (path.split(RegExp(r'[\\/]')).where((p) => p.isNotEmpty).lastOrNull ?? path);

  SyncTargetConfig copyWith({bool? paused, String? importTag}) =>
      SyncTargetConfig(id: id, kind: kind, path: path, paused: paused ?? this.paused, display: display, importTag: importTag ?? this.importTag);

  Map<String, dynamic> toJson() => {'id': id, 'kind': kind.name, 'path': path, 'paused': paused, 'display': ?display, 'import_tag': ?importTag};

  static SyncTargetConfig? fromJson(Object? j) {
    if (j is! Map || j['path'] is! String) return null;
    final kind = SyncKind.values.where((k) => k.name == j['kind']).firstOrNull;
    if (kind == null) return null;
    final tag = j['import_tag'];
    return SyncTargetConfig(
        id: '${j['id']}', kind: kind, path: j['path'] as String, paused: j['paused'] == true, display: j['display'] as String?, importTag: tag is String && validImportTag(tag) ? tag : null);
  }
}

/// What the Connections page needs of the notebooks' connections: the phone's [NotebookConnections] (folders on the phone, synced
/// by the app) or, in a browser, [ServerConnections] (folders of the computer Cache runs on, synced by Cache there).
abstract interface class SyncConnections implements Listenable {
  List<SyncTargetConfig> get targets;
  SyncTargetConfig? target(SyncKind kind);
  bool get syncing;

  /// "Synced 4:20 PM", "Syncing...", "Can't reach the folder.", "Paused.", "2 changes need a decision".
  String? status(String id);
  List<SyncConflict> conflicts(String id);
  List<String> merged(String id);
  List<String> keptAsTwo(String id);
  int notAdded(String id);

  /// Null when connected, else what is wrong ("Cache can write to Markdown graphs only.").
  Future<String?> connect(SyncKind kind, String path, {String? display});
  Future<void> disconnect(String id);
  Future<void> setPaused(String id, bool paused);
  Future<void> setImportTag(String id, String tag);
  Future<void> syncAll();
  Future<String?> resolve(String id, SyncConflict c, {required bool keepCache});
  FutureOr<String?> importedFrom(String entryId);

  /// Cache's own folder picker, when the system has none to offer (a browser): opens in the page's navigator and gives the folder
  /// chosen, or null. Null here: the phone's system picker is used.
  Future<({String path, String display})?> Function(BuildContext context)? get ownPicker;
}

/// The notebooks' connections: the folders they are kept in step with, when they sync (on opening Notebooks, 2 s after a
/// change, when Cache comes back to the screen; never in the background), their status lines and the decisions they wait for.
/// Errors never block Notebooks.
class NotebookConnections extends ChangeNotifier implements PrivateSharing, SyncConnections {
  NotebookConnections({required this.notebook, required this.dir, this.shareFolder, this.shareOn, this.storePhoto, this.folderFor,
      this.onActivity, this.onHeldDelete, this.prepareShare, this.readShareVersions,
      this.groupExchange, this.holdGroupDelete, this.onGroupDeleteActivity, DateTime Function()? clock})
    : _now = clock ?? DateTime.now;

  /// The time now: for the "Synced" line and for what each sync stamps (a fixed clock in tests and the guide's pictures).
  final DateTime Function() _now;

  final NotebookState notebook;

  /// Told one short line when notebook entries arrive, change or are removed by a sync with the other devices (the Sharing page's
  /// Activity); the app log gets the same line.
  final void Function(String line)? onActivity;
  final void Function(String line, String itemKey)? onHeldDelete;

  /// Run before the sync with the other devices' folder writes anything: the share's list of photos that may be sent is made
  /// current, so a photo that is not for sharing is never offered in the time between its writing and the next update.
  final Future<void> Function()? prepareShare;
  final Future<Map<String, dynamic>> Function()? readShareVersions;

  /// Where the connections and each one's record live (`<support>/notebook-sync`).
  final Future<Directory> Function() dir;

  /// Notebook sync's folder (a sharing kind), and whether Notebooks is shared with linked devices now.
  final Directory? Function()? shareFolder;
  final bool Function()? shareOn;

  /// Stores a photo that came from a folder under its own id.
  final StoreGroupNotebookPhoto? storePhoto;
  final GroupNotebookCall? groupExchange;
  final HoldGroupNotebookDelete? holdGroupDelete;
  final void Function(String text, String key)? onGroupDeleteActivity;

  @override
  Future<({String path, String display})?> Function(BuildContext context)? get ownPicker => null;

  /// The folder object for a path (tests give an in-memory one).
  final SyncFolder Function(String path)? folderFor;

  List<SyncTargetConfig> _targets = [];
  bool _read = false;
  bool _running = false;
  bool _again = false;
  Completer<void>? _passDone;
  Timer? _debounce;
  final Map<String, String> _status = {};
  final Map<String, List<SyncConflict>> _conflicts = {};
  final Map<String, List<String>> _merged = {};
  final Map<String, List<String>> _keptTwo = {};
  final Map<String, int> _notAdded = {};
  final Map<String, ({Set<String> imported, Set<String> stopped})> _links = {};

  /// Notes imported by their tag in the last sync: the app's name ("Obsidian") and their titles. Read and cleared by
  /// [takeImported] (the snack bar "2 notes added from Obsidian").
  final List<({String app, String target, List<String> titles, Set<String> books, List<String> ids})> _news = [];

  @override
  List<SyncTargetConfig> get targets => [for (final t in _targets) if (t.kind != SyncKind.share) t];
  @override
  SyncTargetConfig? target(SyncKind kind) => _targets.where((t) => t.kind == kind || (kind == SyncKind.logseq && t.kind == SyncKind.logseqExport)).firstOrNull;
  @override
  bool get syncing => _running;

  /// "Synced 4:20 PM", "Syncing...", "Can't reach the folder.", "Paused.", "2 changes need a decision".
  @override
  String? status(String id) => _status[id];
  @override
  List<SyncConflict> conflicts(String id) => _conflicts[id] ?? const [];

  /// Entries changed in both places whose changes were merged in the last run (told, not asked).
  @override
  List<String> merged(String id) => _merged[id] ?? const [];

  /// Entries both places changed in the same words in the last run: one version stays, the other is kept as a new entry (told, not
  /// asked).
  @override
  List<String> keptAsTwo(String id) => _keptTwo[id] ?? const [];

  /// Tagged notes the last sync could not import (Cache could not write its id into them).
  @override
  int notAdded(String id) => _notAdded[id] ?? 0;

  /// The app's name of a connection kind.
  static String appName(SyncKind kind) => kind == SyncKind.obsidian ? 'Obsidian' : 'Logseq';

  SyncTargetConfig? _linkTarget(String entryId, bool stopped) {
    for (final t in _targets) {
      final l = _links[t.id];
      if (l != null && (stopped ? l.stopped : l.imported).contains(entryId)) return t;
    }
    return null;
  }

  /// The app an entry was imported from by its tag and still syncs with ("Obsidian", "Logseq"), or null.
  @override
  String? importedFrom(String entryId) => switch (_linkTarget(entryId, false)) { final t? => appName(t.kind), null => null };

  /// The app an entry stopped syncing with (kept in Cache, unsynced), or null.
  String? stoppedWith(String entryId) => switch (_linkTarget(entryId, true)) { final t? => appName(t.kind), null => null };

  /// The notes imported since the last call, by connection.
  List<({String app, String target, List<String> titles, Set<String> books, List<String> ids})> takeImported() {
    final out = [..._news];
    _news.clear();
    return out;
  }

  /// Sets a connection's import tag (`#cachesync` when [tag] is the default). Notes already in Cache keep syncing; the next
  /// sync looks for the new tag.
  @override
  Future<void> setImportTag(String id, String tag) async {
    await init();
    if (!validImportTag(tag)) return;
    _targets = [
      for (final t in _targets)
        t.id == id ? SyncTargetConfig(id: t.id, kind: t.kind, path: t.path, paused: t.paused, display: t.display, importTag: tag == kDefaultImportTag ? null : tag) : t,
    ];
    await _saveTargets();
    notifyListeners();
    unawaited(syncAll());
  }

  /// "Stop syncing this note": Cache's id goes out of the note in Obsidian or Logseq (it says `cachesync: off` instead), the
  /// entry stays in Cache, unsynced. Null when done, else what is wrong ("Cache cannot reach Obsidian right now. ...").
  Future<String?> stopSyncing(String entryId) async {
    await init();
    final t = _linkTarget(entryId, false);
    if (t == null) return null;
    final unreachable = 'Cache cannot reach ${appName(t.kind)} right now. Try again when it is connected.';
    try {
      final e = await _engine(t);
      if (!await e.stopSyncing(entryId)) return unreachable;
      _links[t.id] = await NotebookSync.links(e.stateFile);
    } catch (x) {
      logError('Notebook sync stopped', error: x, detail: t.id);
      return unreachable;
    }
    notifyListeners();
    return null;
  }

  Future<void> _readLinks() async {
    for (final t in _targets) {
      if (t.kind == SyncKind.share) continue;
      _links[t.id] = await NotebookSync.links(File('${(await dir()).path}/${t.id}.json'));
    }
  }

  Set<String> _privateBooks = {};

  /// Notebook sync leaves private notebooks out unless the notebook's "Include in sync and sharing" is on.
  @override
  bool included(String notebookId) => _privateBooks.contains(notebookId);

  @override
  Future<void> setIncluded(String notebookId, bool on) async {
    await init();
    on ? _privateBooks.add(notebookId) : _privateBooks.remove(notebookId);
    await _saveTargets();
    notifyListeners();
    unawaited(syncAll());
  }

  Future<File> _targetsFile() async => File('${(await dir()).path}/targets.json');

  Future<void> init() async {
    if (_read) return;
    _read = true;
    try {
      final f = await _targetsFile();
      if (await f.exists()) {
        final j = jsonDecode(await f.readAsString());
        final list = j is Map ? j['targets'] : j;
        _targets = [for (final t in (list is List ? list : const [])) ?SyncTargetConfig.fromJson(t)];
        if (j is Map && j['private_included'] is List) _privateBooks = {for (final x in j['private_included'] as List) '$x'};
      }
    } catch (e) {
      logError('Notebook connections', error: e);
    }
    try {
      await _readLinks();
    } catch (_) {}
    notifyListeners();
  }

  Future<void> _saveTargets() async {
    final f = await _targetsFile();
    await f.parent.create(recursive: true);
    await writeStringAtomic(f, jsonEncode({'targets': [for (final t in _targets) t.toJson()], 'private_included': [..._privateBooks]..sort()}));
  }

  Future<SyncFolder> _folder(String path) async => folderFor?.call(path) ?? await openSyncFolder(path);

  /// Connects a folder for [kind]. Null when connected, else what is wrong ("Cache can write to Markdown graphs only.").
  @override
  Future<String?> connect(SyncKind kind, String path, {String? display}) async {
    await init();
    final SyncFolder folder;
    try {
      folder = await _folder(path);
    } catch (_) {
      return "Can't reach the folder.";
    }
    if (!await folder.reachable()) return "Can't reach the folder.";
    if (kind == SyncKind.logseq || kind == SyncKind.logseqExport) {
      final cfg = readLogseqConfig(await folder.readText('logseq/config.edn'));
      if (cfg.org) return 'Cache can write to Markdown graphs only.';
    }
    final id = kind == SyncKind.obsidian ? 'obsidian' : 'logseq';
    _targets = [for (final t in _targets) if (t.id != id) t, SyncTargetConfig(id: id, kind: kind, path: path, display: display)];
    await _saveTargets();
    notifyListeners();
    unawaited(syncAll());
    return null;
  }

  @override
  Future<void> disconnect(String id) async {
    await init();
    final t = _targets.where((x) => x.id == id).firstOrNull;
    if (t == null) return;
    await (await _engine(t)).forget();
    _targets = [for (final x in _targets) if (x.id != id) x];
    _status.remove(id);
    _conflicts.remove(id);
    _merged.remove(id);
    _keptTwo.remove(id);
    _links.remove(id);
    _notAdded.remove(id);
    await _saveTargets();
    notifyListeners();
  }

  @override
  Future<void> setPaused(String id, bool paused) async {
    _targets = [for (final t in _targets) t.id == id ? t.copyWith(paused: paused) : t];
    await _saveTargets();
    if (paused) _status[id] = 'Paused.';
    notifyListeners();
    if (!paused) unawaited(syncAll());
  }

  SyncTargetConfig? _shareTarget() {
    final have = _targets.where((t) => t.kind == SyncKind.share).firstOrNull;
    final d = shareFolder?.call();
    if (have != null) {
      // The app's folder path changes across iOS installs and updates: the saved one is re-rooted at the current folder.
      if (d == null || d.path == have.path) return have;
      final moved = SyncTargetConfig(id: have.id, kind: have.kind, path: d.path, paused: have.paused, display: have.display, importTag: have.importTag);
      _targets = [for (final t in _targets) t.id == have.id ? moved : t];
      return moved;
    }
    if (d == null) return null;
    final t = SyncTargetConfig(id: 'share', kind: SyncKind.share, path: d.path);
    _targets = [..._targets, t];
    return t;
  }

  Future<NotebookSync> _engine(SyncTargetConfig t) async {
    final folder = await _folder(t.path);
    ({String format, String dir, bool org})? ls;
    if (t.kind == SyncKind.logseq || t.kind == SyncKind.logseqExport) ls = readLogseqConfig(await folder.readText('logseq/config.edn'));
    final e = NotebookSync(
      notebook: notebook,
      kind: t.kind,
      folder: folder,
      stateFile: File('${(await dir()).path}/${t.id}.json'),
      includePrivate: t.kind != SyncKind.share,
      privateBooks: t.kind == SyncKind.share ? {..._privateBooks} : const {},
      logseqConfig: ls,
      importTag: t.tag,
      readShareVersions: t.kind == SyncKind.share ? readShareVersions : null,
      onHeldDelete: (batch) {
        if (batch.incomingDeleteActivity case final line?) onHeldDelete?.call(line, batch.key);
      },
      clock: _now,
    );
    final sp = storePhoto;
    if (sp != null) e.storePhotoBytes = sp;
    return e;
  }

  /// A change was saved: sync in 2 seconds (several changes, one sync).
  void changed() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(seconds: 2), () => unawaited(syncAll()));
  }

  /// For the Sync now buttons: waits for a pass already running, then runs one fresh pass and waits for it to finish, so the
  /// notebook changes saved up to the tap are in the share folder before the round with the other devices starts.
  Future<void> syncAllAndWait() async {
    await init();
    while (_running) {
      await _passDone?.future;
    }
    await syncAll();
    while (_running) {
      await _passDone?.future;
    }
  }

  /// Syncs every connected folder that is not paused, one after the other (a call while one runs runs again after it).
  @override
  Future<void> syncAll() async {
    await init();
    if (_running) {
      _again = true;
      return;
    }
    _running = true;
    final done = _passDone = Completer<void>();
    try {
      do {
        _again = false;
        final exchange = groupExchange;
        final photo = storePhoto;
        if (exchange != null && photo != null) {
          try {
            await GroupNotebookSync(
              notebooks: notebook, core: notebook.groupSyncCall, exchange: exchange,
              directory: await dir(), linkedFolder: shareFolder?.call(), storePhoto: photo,
              holdDelete: holdGroupDelete, activity: onGroupDeleteActivity, log: logInfo, clock: _now,
            ).run();
          } catch (error) {
            logError('Group notebook sync', error: error);
          }
        }
        final share = shareOn?.call() == true ? _shareTarget() : null;
        for (final t in [..._targets.where((t) => t.kind != SyncKind.share), ?share]) {
          // While Ask answers, the next folder waits (the one syncing finishes); sync goes on where it left off.
          await askIdle(worker: 'Notebook sync');
          if (t.paused) {
            _status[t.id] = 'Paused.';
            continue;
          }
          _status[t.id] = 'Syncing...';
          notifyListeners();
          try {
            if (t.kind == SyncKind.share) {
              try {
                await prepareShare?.call();
              } catch (x) {
                logError('Notebook sync: could not update the photos that may be sent', error: x);
              }
            }
            final e = await _engine(t);
            final r = await e.run();
            _conflicts[t.id] = e.conflicts;
            _merged[t.id] = r.merged;
            _keptTwo[t.id] = r.keptAsTwo;
            if (t.kind != SyncKind.share) {
              _notAdded[t.id] = r.notAdded;
              _links[t.id] = await NotebookSync.links(e.stateFile);
              if (r.imported.isNotEmpty) _news.add((app: appName(t.kind), target: t.id, titles: [...r.imported], books: {...r.importedBooks}, ids: [...r.importedIds]));
            }
            if (t.kind == SyncKind.share) say(r);
            _status[t.id] = r.status('Synced ${_clock(_now())}');
          } on FileSystemException catch (x) {
            _status[t.id] = (x.osError?.errorCode == 28 || x.osError?.errorCode == 112) ? "Can't write: storage is full." : "Can't reach the folder.";
          } catch (x) {
            _status[t.id] = "Can't reach the folder.";
            logError('Notebook sync', error: x, detail: t.id);
          }
          notifyListeners();
        }
      } while (_again);
    } finally {
      _running = false;
      done.complete();
      notifyListeners();
    }
  }

  /// The lines for what a notebook sync with the other devices did here (no ids, names or paths).
  @visibleForTesting
  void say(SyncReport r) {
    String entries(int n) => n == 1 ? '1 entry' : '$n entries';
    final changed = r.read - r.arrived;
    for (final line in [
      if (r.arrived > 0) 'Notebooks: ${entries(r.arrived)} arrived from your other devices',
      if (changed > 0) 'Notebooks: ${entries(changed)} updated from your other devices',
      if (r.removedHere > 0 && r.heldDeletes.isEmpty) 'Notebooks: ${entries(r.removedHere)} removed by your other devices',
      if (r.merged.isNotEmpty) 'Notebooks: ${entries(r.merged.length)} combined with changes from your other devices',
      for (final t in r.keptAsTwo) 'Notebooks: $t: both devices changed the same words; the other version is kept as a new entry',
      if (r.keptDeletedEdits.isNotEmpty) 'Notebooks: saved ${entries(r.keptDeletedEdits.length)} with edits to deleted entries as drafts',
      if (r.failed > 0) 'Notebooks: ${entries(r.failed)} could not sync',
    ]) {
      logInfo(line);
      onActivity?.call(line);
    }
  }

  @override
  Future<String?> resolve(String id, SyncConflict c, {required bool keepCache}) async {
    final t = _targets.where((x) => x.id == id).firstOrNull;
    if (t == null) return null;
    final e = await _engine(t);
    final batch = await e.resolve(c, keepCache: keepCache);
    _conflicts[id] = [for (final x in conflicts(id)) if (!(x.entryId == c.entryId && x.kind == c.kind && x.path == c.path)) x];
    notifyListeners();
    unawaited(syncAll());
    return batch;
  }

  static String _clock(DateTime t) {
    final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
    return '$h:${t.minute.toString().padLeft(2, '0')} ${t.hour < 12 ? 'AM' : 'PM'}';
  }

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }
}
