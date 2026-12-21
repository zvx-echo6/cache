import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import '../../files.dart';
import '../notebook_model.dart';
import '../notebook_store.dart';
import '../templates_model.dart';
import 'folder.dart';
import 'formats.dart';
import 'merge.dart';

/// Where the engine reports what failed (the app passes its log's `logError`; the Dart helper passes its own, or none).
typedef SyncErrorLog = void Function(String what, {Object? error, String? detail});

void _noLog(String what, {Object? error, String? detail}) {}

/// Where notebooks are kept outside Cache:
/// - [obsidian]: one Markdown file per entry, two-way;
/// - [logseq]: one block per entry on its day's journal page of a classic (file-based) Logseq graph, two-way;
/// - [logseqExport]: the same blocks for Logseq 2.x, which imports Markdown: written, never read back;
/// - [share]: Cache's own folder that notebook sync keeps the same on the linked devices, two-way, in the Obsidian format.
enum SyncKind { obsidian, logseq, logseqExport, share }

/// A sync report item that needs a decision or explains why an incoming file was left for another pass.
enum ConflictKind { removedOutside, unreadable, heldNotebook }

class SyncConflict {
  const SyncConflict({required this.entryId, required this.kind, required this.title, required this.path});

  final String entryId;
  final ConflictKind kind;
  final String title;
  final String path;

  Map<String, dynamic> toJson() => {'entry': entryId, 'kind': kind.name, 'title': title, 'path': path};

  /// A stored question; null for one a build before this rule kept (`bothChanged`): it is dropped, and the entry is found and
  /// handled again.
  static SyncConflict? fromJson(Map j) {
    final kind = ConflictKind.values.where((k) => k.name == j['kind']).firstOrNull;
    if (kind == null) return null;
    return SyncConflict(entryId: '${j['entry']}', kind: kind, title: '${j['title'] ?? ''}', path: '${j['path'] ?? ''}');
  }
}

/// What one run did.
class SyncReport {
  int written = 0;
  int read = 0;

  /// Of [read], the entries that came new from a file (notebook sync: from another device).
  int arrived = 0;
  int deleted = 0;

  /// Notebook sync: entries removed here because the other device removed their file.
  int removedHere = 0;
  final List<DeletedNotebookBatch> heldDeletes = [];

  /// Entries changed in both places whose changes were merged (the person is told, not asked).
  final List<String> merged = [];

  /// Entries both sides changed in the same words: one version stays on the entry, the other is kept as a new entry in the same
  /// notebook (their titles).
  final List<String> keptAsTwo = [];
  final List<String> keptDeletedEdits = [];
  int failed = 0;

  String status(String completed) {
    final notes = [
      if (conflicts > 0) conflicts == 1 ? '1 change needs a decision' : '$conflicts changes need a decision',
      if (failed > 0) failed == 1 ? '1 item could not sync' : '$failed items could not sync',
      if (keptDeletedEdits.isNotEmpty) keptDeletedEdits.length == 1
          ? '1 edit to a deleted entry saved as a draft'
          : '${keptDeletedEdits.length} edits to deleted entries saved as drafts',
    ];
    return notes.isEmpty ? completed : notes.join('. ');
  }

  /// Photos of such a kept-as-new version whose bytes were not on this device (nor in the folder): left out of that new entry.
  int photosLeftOut = 0;
  int conflicts = 0;

  /// Notes imported by their tag in this run (their titles), and the notebooks they went to.
  final List<String> imported = [];
  final Set<String> importedBooks = {};

  /// The entries those notes became (so one note added can be opened).
  final List<String> importedIds = [];

  /// Tagged notes Cache could not import (it could not write its id into them: a read-only folder).
  int notAdded = 0;

  /// Imported notes whose entry was deleted in Cache: their id was taken out of them.
  int released = 0;
}

/// One entry's state at the last sync: where it is, the text it had there, and the entry's rev then.
class _Item {
  _Item(this.path, this.base, this.rev, {this.extra = const [], this.imp, this.w0, this.uk = const [], this.ht = false, this.ch, this.releasedAround, this.releaseHash});

  String path;
  String base;
  int rev;
  List<String> extra;

  /// A note the person made that Cache imported by its tag: `note` (Obsidian), `page` or `block` (Logseq); null for Cache's own.
  final String? imp;

  /// The time Cache gave an imported note (its own date and time, or the import's).
  final String? w0;

  /// An imported Obsidian note's property names from before the import: kept as they are, never read as Cache's.
  final List<String> uk;

  /// An imported Obsidian note had a `title` property: it is always written (else only when it is not the file's name).
  final bool ht;

  /// When a pass last wrote out a change made to the entry on this device (this device's clock, ms since epoch); null when
  /// none was recorded (or the record is from before it was kept). Weighed against a delete marker's `at`: the later wins.
  final int? ch;
  ({String? before, String? after})? releasedAround;
  String? releaseHash;

  Map<String, dynamic> toJson() => {
        'path': path, 'base': base, 'rev': rev, if (extra.isNotEmpty) 'extra': extra, if (imp != null) 'imp': imp, if (w0 != null) 'w0': w0, if (uk.isNotEmpty) 'uk': uk,
        if (ht) 'ht': true, if (ch != null) 'ch': ch,
        if (releasedAround case final a?) 'releasedAround': [a.before, a.after],
        if (releaseHash != null) 'releaseHash': releaseHash,
      };

  static _Item fromJson(Map j) => _Item('${j['path']}', '${j['base']}', (j['rev'] as num?)?.toInt() ?? 0,
      extra: [for (final l in (j['extra'] as List? ?? const [])) '$l'], imp: j['imp'] as String?, w0: j['w0'] as String?, uk: [for (final k in (j['uk'] as List? ?? const [])) '$k'], ht: j['ht'] == true, ch: (j['ch'] as num?)?.toInt(),
      releasedAround: switch (j['releasedAround']) {
        [final String? before, final String? after] => (before: before, after: after),
        _ => null,
      }, releaseHash: j['releaseHash'] as String?);
}

/// A note the person made with the import tag and no Cache id, found by the scan.
class _Cand {
  _Cand(this.kind, this.path, this.text, this.notebook, {this.private = false});

  /// `note`, `page` or `block` (see [_Item.imp]).
  final String kind;
  final String path;

  /// The file (note, page) or the block, as found.
  final String text;

  /// The notebook its `#cachesync/<notebook>` names; null for the plain tag.
  final String? notebook;
  final bool private;
}

/// The notebook a note with the plain import tag goes to when there is no Journal (the Journal is Cache's default notebook).
const String kImportFallbackNotebook = 'Notes';

/// One entry as the folder has it now.
class _Unit {
  _Unit(this.path, this.text, this.doc, {this.origId, this.listing});

  final String path;
  final String text;
  final EntryDoc doc;
  final FolderFile? listing;

  /// Set on a second file that carries entry [origId] (the share file sync's "(conflict, ...)" copy): another version of it.
  final String? origId;
}

class _BookRename {
  const _BookRename(this.at, this.before, this.book);

  final int at;
  final List<String> before;
  final Map book;

  String get id => book['id'] as String;
  String get name => (book['def'] as Map)['name'] as String;

  bool hasDeleteIdentity(_BookMarker delete) => delete.id == id || delete.renameId == id;

  bool isDeletedBy(_BookMarker delete) {
    if (hasDeleteIdentity(delete)) return true;
    final created = book['created'];
    return at <= delete.at && (created is! int || created <= delete.at) &&
        (name == delete.name || before.contains(delete.name));
  }

  int compareTo(_BookRenameState state, String localName) {
    final time = at.compareTo(state.at);
    if (time != 0) return time;
    final marker = id.compareTo(state.id);
    return marker == 0 ? name.compareTo(state.name ?? localName) : marker;
  }
}

/// The last rename of a local notebook, including all current marker ids that identify it.
class _BookRenameState {
  _BookRenameState(this.id, this.at, this.name, {this.written = false, Set<String>? aliases}) : aliases = {...?aliases, id};

  final String id;
  final int at;
  final String? name;
  final bool written;
  final Set<String> aliases;

  Map<String, dynamic> toJson() => {'id': id, 'at': at, 'name': name, 'written': written, 'aliases': aliases.toList()};
}

typedef _BookMarker = ({String id, String? renameId, String name, int at, String text, FolderFile file, Set<String>? entries});
typedef _BookDelete = ({String localId, String text, bool pending, int? retiredAt});
typedef _BookLink = ({String id, String version});
typedef _BookRestore = ({_BookLink link, Set<String> entries, Set<String> bookIds});
typedef _BookRestoreTarget = ({_BookLink link, String text});
typedef _EntryMarker = ({String text, int at, _BookLink? book});

/// The two-way sync of the notebooks with one folder, with the rules of the notebook spec (5.4, 6.3): what changed on one side
/// since the last sync goes to the other; changed on both sides, the changes are merged word by word and the person is told;
/// when both changed the same words, one version stays on the entry and the other is kept as a new entry in the same notebook
/// ("<title> (other version)"; the version whose text hashes lower stays, so every device decides the same). The person is
/// told, never asked. Cache creates, changes or deletes only files and blocks that
/// carry its `cache_id` and the photos it wrote.
///
/// Obsidian and Logseq work on Cache's own files only, always (owner, 2026-10-31): a file or block Cache wrote (it carries
/// Cache's id and Cache has a record of it) is two-way; a note made in Obsidian or Logseq is never read, even inside Cache's
/// folder; and a Cache file deleted there is written back, because Cache is the source of truth (the entry is not deleted).
/// Notebook sync between the person's devices ([SyncKind.share]) keeps the full two-way rules.
///
/// Import by tag (1.0.30, owner-approved): a note the person made with the import tag ([importTag], `#cachesync`) and no Cache
/// id is imported once, into the notebook `#cachesync/<notebook>` names (made when there is none) or the Journal, and Cache
/// writes its id into it. From then on the id decides, as for Cache's own files: the tag is never read again. When its entry is
/// deleted in Cache, or the person chooses "Stop syncing this note" ([stopSyncing]), the id goes out of the note and
/// `cachesync: off` takes its place, so it is never imported or written again; the note's text stays as it is.
class NotebookSyncCore {
  NotebookSyncCore({
    required this.notebook,
    required this.kind,
    required this.folder,
    required this.stateFile,
    this.includePrivate = true,
    this.privateBooks = const {},
    this.logseqConfig,
    this.importTag = kDefaultImportTag,
    this.readShareVersions,
    DateTime Function()? clock,
    required this.templates,
    SyncErrorLog? onError,
    this.onInfo,
    this.onHeldDelete,
  })  : _now = clock ?? DateTime.now,
        _logError = onError ?? _noLog;

  final SyncErrorLog _logError;
  final void Function(String message)? onInfo;
  final void Function(DeletedNotebookBatch batch)? onHeldDelete;

  /// The built-in templates (and starter logs): a notebook that arrives without its definition is made from the one its files name.
  final Future<Templates> Function() templates;

  /// The tag that imports a note (Obsidian and two-way Logseq).
  final String importTag;

  final NotebookStore notebook;
  final SyncKind kind;
  final SyncFolder folder;
  final File stateFile;
  final Future<Map<String, dynamic>> Function()? readShareVersions;

  /// Private items go to the folder (Obsidian and Logseq: yes; notebook sync: only when the person chose to include them).
  final bool includePrivate;

  /// Private notebooks that go to the folder anyway (their "Include in sync and sharing").
  final Set<String> privateBooks;

  /// A Logseq graph's `logseq/config.edn` (read once when it is connected).
  final ({String format, String dir, bool org})? logseqConfig;
  final DateTime Function() _now;

  Map<String, _Item> _items = {};
  Map<String, Map<String, String>> _props = {};
  List<SyncConflict> _conflicts = [];
  final Set<String> _ignored = {};
  final Map<String, _BookRenameState> _bookRenames = {};
  final Map<String, Set<String>> _bookAliasNames = {};

  /// Entries the person stopped syncing with this folder: kept in Cache, never written here again.
  final Set<String> _stopped = {};
  final _releasedImports = <String>{};
  final _consumed = <String, ({String? marker, Set<String> hashes})>{};
  final _liveFromPeer = <String>{};
  final _bookDeletes = <String, _BookDelete>{};
  final _seenBookLinks = <_BookLink>{};

  List<SyncConflict> get conflicts => List.unmodifiable(_conflicts);
  Set<String> _heldPhotoIds = {};
  Set<String> _heldNotebookIds = {};


  bool get _logseq => kind == SyncKind.logseq || kind == SyncKind.logseqExport;

  /// Obsidian and Logseq: only Cache's own files and blocks are synced (see the class comment).
  bool get _ownFilesOnly => kind != SyncKind.share;
  String get _attachments => _logseq ? 'assets' : (kind == SyncKind.share ? 'photos' : 'attachments');
  String get _journals => logseqConfig?.dir ?? 'journals';
  String get _format => logseqConfig?.format ?? 'yyyy_MM_dd';

  // ---- state ----

  Future<void> _load() async {
    try {
      if (!await stateFile.exists()) return;
      final j = jsonDecode(await stateFile.readAsString()) as Map;
      _items = {for (final e in (j['items'] as Map? ?? const {}).entries) '${e.key}': _Item.fromJson(e.value as Map)};
      _consumed
        ..clear()
        ..addEntries((j['consumed'] as Map? ?? const {}).entries.map((e) {
          final value = e.value;
          return MapEntry(e.key as String, (
            marker: value is Map ? value['marker'] as String? : null,
            hashes: (value is Map ? value['hashes'] as List : value as List).cast<String>().toSet(),
          ));
        }));
      _liveFromPeer
        ..clear()
        ..addAll((j['liveFromPeer'] as List? ?? const []).cast<String>());
      _bookDeletes
        ..clear()
        ..addAll({
          for (final e in (j['bookDeletes'] as Map? ?? const {}).entries)
            if ((e.key, e.value) case (final String id, [final String localId, final String text, final bool pending, ...final extra]))
              id: (localId: localId, text: text, pending: pending, retiredAt: switch (extra) {[final int at] => at, _ => null}),
        });
      _seenBookLinks
        ..clear()
        ..addAll([
          for (final link in (j['seenBookLinks'] as List? ?? const []))
            if (link case [final String id, final String version]) (id: id, version: version),
        ]);
      _props = {for (final e in (j['props'] as Map? ?? const {}).entries) '${e.key}': (e.value as Map).cast<String, String>()};
      _bookRenames.clear();
      for (final e in (j['bookRenames'] as Map? ?? const {}).entries) {
        final saved = e.value;
        if (saved is! Map || saved['at'] is! int) continue;
        final id = saved['id'];
        if (id is String) {
          _bookRenames['${e.key}'] = _BookRenameState(id, saved['at'] as int, saved['name'] as String?,
              written: saved['written'] == true, aliases: (saved['aliases'] as List?)?.whereType<String>().toSet());
        } else if (saved['local'] case final String local) {
          // The original marker ledger was keyed by marker id.
          _bookRenames[local] = _BookRenameState('${e.key}', saved['at'] as int, null);
        }
      }
      _conflicts = [for (final c in (j['conflicts'] as List? ?? const [])) ?SyncConflict.fromJson(c as Map)];
      _ignored
        ..clear()
        ..addAll([for (final x in (j['ignored'] as List? ?? const [])) '$x']);
      _stopped
        ..clear()
        ..addAll([for (final x in (j['stopped'] as List? ?? const [])) '$x']);
      _releasedImports
        ..clear()
        ..addAll((j['releasedImports'] as List? ?? const []).cast<String>());
    } catch (e) {
      _logError('Notebook sync: state unreadable', error: e.runtimeType);
    }
  }

  Future<void> _save() async {
    await stateFile.parent.create(recursive: true);
    await writeStringAtomic(
      stateFile,
      jsonEncode({
        'items': {for (final e in _items.entries) e.key: e.value.toJson()},
        'props': _props,
        if (_bookRenames.isNotEmpty) 'bookRenames': {for (final e in _bookRenames.entries) e.key: e.value.toJson()},
        'conflicts': [for (final c in _conflicts) c.toJson()],
        'ignored': [..._ignored],
        if (_stopped.isNotEmpty) 'stopped': [..._stopped],
        if (_releasedImports.isNotEmpty) 'releasedImports': _releasedImports.toList(),
        if (_consumed.isNotEmpty) 'consumed': {
          for (final e in _consumed.entries) e.key: {'marker': e.value.marker, 'hashes': e.value.hashes.toList()},
        },
        if (_liveFromPeer.isNotEmpty) 'liveFromPeer': _liveFromPeer.toList(),
        if (_bookDeletes.isNotEmpty) 'bookDeletes': {
          for (final e in _bookDeletes.entries) e.key: [e.value.localId, e.value.text, e.value.pending, ?e.value.retiredAt],
        },
        if (_seenBookLinks.isNotEmpty) 'seenBookLinks': [for (final link in _seenBookLinks) [link.id, link.version]],
      }),
    );
  }

  // ---- entries as documents ----

  /// The field property names of a notebook: fixed per field id the first time a field is written (a label rename keeps
  /// the name, so old files stay readable).
  Map<String, String> _fieldProps(Notebook n) {
    final m = _props.putIfAbsent(n.id, () => {});
    for (final f in n.def.fields) {
      final fid = f.fid;
      if (fid == null || m.containsKey(fid)) continue;
      m[fid] = propName(f.label, taken: m.values);
    }
    return m;
  }

  Map<String, FieldType> _propTypes(Notebook n) {
    final m = _fieldProps(n);
    return {for (final f in n.def.fields) if (f.fid != null && m[f.fid] != null) m[f.fid]!: f.type};
  }

  EntryDoc _docOf(Notebook n, NbEntry e) {
    final m = _fieldProps(n);
    return EntryDoc(
      id: e.id,
      notebook: n.name,
      when: wallTime(e.occurredAt),
      title: e.title,
      body: e.body ?? '',
      place: e.place == null ? null : NbPlace(lat: e.place!.lat, lon: e.place!.lon, label: e.place!.label),
      photos: [for (final p in e.photos) p.id],
      fields: {for (final f in n.def.fields) if (f.fid != null && e.values.containsKey(f.fid) && m[f.fid] != null) m[f.fid]!: e.values[f.fid]},
      private: e.private,
      template: kind == SyncKind.share ? templateKeyOf(n) : null,
      extra: e.syncExtras[kind.name] ?? _items[e.id]?.extra ?? const [],
      // Only the Cache-to-Cache share carries them: a person's own Obsidian vault or Logseq graph gets no Cache properties it
      // did not have.
      props: kind != SyncKind.share || e.props.isEmpty ? null : {for (final k in const ['color', 'icon', 'on_map']) if (e.props[k] != null) k: e.props[k]},
    );
  }

  String _render(EntryDoc d) => _logseq ? renderLogseq(d) : renderObsidian(d);

  static String _baseName(String path) {
    final n = path.split('/').last;
    return n.endsWith('.md') ? n.substring(0, n.length - 3) : n;
  }

  /// Entry [id] as its file or block holds it: an imported note in its own shape, else Cache's.
  String _renderFor(String id, EntryDoc d) {
    final it = _items[id];
    return switch (it?.imp) {
      'note' => renderObsidian(d, imported: true, skip: it!.uk.toSet(), titleDefault: it.ht ? null : _baseName(it.path), whenDefault: it.w0),
      'page' => renderLsPage(d, pageTitle: lsPageTitle(it!.path)),
      'block' => renderLsBlock(d),
      _ => _render(d),
    };
  }

  /// [text] (entry [id]'s file or block) read back; [when] is the entry's time now (an imported note that does not say its time
  /// keeps it).
  EntryDoc? _parseAs(String id, String text, Notebook book, {required String when}) {
    final it = _items[id];
    switch (it?.imp) {
      case 'note':
        return parseObsidian(text, fallbackId: id, fallbackNotebook: book.name, fieldProps: _propTypes(book), fallbackWhen: when, userKeys: it!.uk.toSet(), fallbackTitle: _baseName(it.path));
      case 'page':
        return parseLsPage(text, pageTitle: lsPageTitle(it!.path), when: when, notebook: book.name);
      case 'block':
        return parseLsBlock(splitPage(text).blocks.firstOrNull ?? lsBlockOf(text), when: when, notebook: book.name);
    }
    return _logseq
        ? parseLogseq(splitPage(text).blocks.firstOrNull ?? LsBlock([text]), day: when.substring(0, 10), fallbackNotebook: book.name, fieldProps: _propTypes(book))
        : parseObsidian(text, fallbackId: id, fallbackNotebook: book.name, fieldProps: _propTypes(book));
  }

  /// Records entry [id]'s state, keeping what it is (imported or Cache's own).
  /// Records entry [id]'s file. [local]: the pass is writing out a change made to the entry on this device (the change time is
  /// kept, see [_Item.ch]); otherwise the last one recorded stays.
  void _rec(String id, String path, String base, int rev, {List<String>? extra, bool local = false}) {
    final old = _items[id];
    _items[id] = _Item(path, base, rev, extra: extra ?? old?.extra ?? const [], imp: old?.imp, w0: old?.w0, uk: old?.uk ?? const [], ht: old?.ht ?? false,
        ch: local ? _now().millisecondsSinceEpoch : old?.ch);
  }

  String get _nowWall => wallTime(_now().toIso8601String());

  bool _included(Notebook n, NbEntry e) =>
      !n.tracksBook && e.track == null && !e.draft && (kind != SyncKind.share || e.groupOrigin == null) && (includePrivate || !e.private || privateBooks.contains(n.id));

  bool _participatingBook(Notebook n) => !n.tracksBook && (kind != SyncKind.share || n.groupOrigin == null);

  bool _bookIncluded(Notebook n) =>
      _participatingBook(n) && (includePrivate || !n.private || privateBooks.contains(n.id));

  // ---- the folder ----

  Future<Map<String, _Unit>> _scan(Map<String, Notebook> byName, List<_Unit> newOutside, List<SyncConflict> unreadable,
      {Map<String, (Notebook, NbEntry)> cache = const {}, List<_Cand>? candidates}) async {
    final out = <String, _Unit>{};
    if (kind == SyncKind.logseqExport) return out;
    // An imported note's notebook and time are its entry's (the note does not say them).
    String nbOf(String id) => cache[id]?.$1.name ?? '';
    String whenOf(String id) => cache[id] == null ? _nowWall : wallTime(cache[id]!.$2.occurredAt);
    final importing = _ownFilesOnly && candidates != null;
    if (_logseq) {
      for (final dir in [_journals, 'pages']) {
        for (final f in await folder.list(dir)) {
          if (!f.path.endsWith('.md')) continue;
          final text = await folder.readText(f.path);
          if (text == null) continue;
          final day = dayOfJournal(f.path.split('/').last, format: _format);
          final page = splitPage(text);
          final headId = lsPageId(text);
          if (headId != null && _items[headId]?.imp == 'page') {
            out.putIfAbsent(headId, () => _Unit(f.path, text, parseLsPage(text, pageTitle: lsPageTitle(f.path), when: whenOf(headId), notebook: nbOf(headId))));
            continue;
          }
          if (importing && dir == 'pages' && headId == null && !page.head.trimLeft().startsWith('---') && !page.blocks.any((b) => b.cacheId != null)) {
            final head = lsProps(page.head.split('\n'));
            final tag = lsSyncOff(head) ? null : importTagIn(lsTagValues(head['tags']), importTag);
            if (tag != null) {
              candidates.add(_Cand('page', f.path, text, tag.notebook, private: lsPrivate(head)));
              continue;
            }
          }
          for (final b in page.blocks) {
            final id = b.cacheId;
            if (id != null && _items[id]?.imp == 'block') {
              out.putIfAbsent(id, () => _Unit(f.path, b.text, parseLsBlock(b, when: whenOf(id), notebook: nbOf(id))));
              continue;
            }
            if (id == null && importing) {
              final bp = lsBlockProps(b);
              final tag = lsSyncOff(bp) ? null : importTagIn(lsBlockTags(b), importTag);
              if (tag != null) {
                candidates.add(_Cand('block', f.path, b.text, tag.notebook, private: lsPrivate(bp)));
                continue;
              }
            }
            final nbName = RegExp(r'^\s+notebook::\s*(.+)$', multiLine: true).firstMatch(b.text)?.group(1)?.trim();
            final book = nbName == null ? null : byName[nbName.replaceAll('"', '')];
            if (id == null && book == null) continue; // the person's own blocks
            final doc = parseLogseq(b, day: day ?? _now().toIso8601String().substring(0, 10), fallbackNotebook: book?.name ?? nbName ?? '', fieldProps: book == null ? const {} : _propTypes(book));
            final u = _Unit(f.path, b.text, doc);
            if (id == null) {
              newOutside.add(u);
            } else if (!out.containsKey(id)) {
              out[id] = u;
            }
          }
        }
      }
      return out;
    }
    void put(_Unit u) {
      final prev = out[u.doc.id];
      if (prev == null) {
        out[u.doc.id] = u;
      } else {
        // A duplicated file: the one Cache knows keeps the id; the other becomes a new entry.
        final keep = _items[u.doc.id]?.path == prev.path ? prev : u;
        final other = identical(keep, prev) ? u : prev;
        out[u.doc.id] = keep;
        final id = u.doc.id;
        newOutside.add(_Unit(other.path, other.text, EntryDoc(id: '', notebook: other.doc.notebook, when: other.doc.when, title: other.doc.title, body: other.doc.body, place: other.doc.place, photos: other.doc.photos, fields: other.doc.fields, private: other.doc.private, extra: other.doc.extra, props: other.doc.props, template: other.doc.template),
            origId: kind == SyncKind.share ? id : null));
      }
    }

    for (final f in await folder.list('')) {
      if (!f.path.endsWith('.md') || f.path.startsWith('Conflicts/') || f.path.startsWith('.cache/')) continue;
      final text = await folder.readText(f.path);
      if (text == null) continue;
      final folderName = f.path.contains('/') ? f.path.substring(0, f.path.indexOf('/')) : '';
      final book = byName.values.where((n) => folderNameOf(n) == folderName).firstOrNull;
      final probe = parseObsidian(text, fallbackId: '', fallbackNotebook: book?.name ?? '', fieldProps: const {});
      if (probe == null) {
        final known = _items.entries.where((e) => e.value.path == f.path).firstOrNull;
        // A note that is not Cache's is never Cache's business, readable or not.
        if (_ownFilesOnly && known == null) continue;
        if (!_ignored.contains(f.path)) {
          unreadable.add(SyncConflict(entryId: known?.key ?? '', kind: ConflictKind.unreadable, title: f.path.split('/').last, path: f.path));
        }
        continue;
      }
      final it = probe.id.isEmpty ? null : _items[probe.id];
      if (it?.imp == 'note') {
        final c = cache[probe.id];
        final doc = parseObsidian(text,
            fallbackId: '', fallbackNotebook: nbOf(probe.id), fieldProps: c == null ? const {} : _propTypes(c.$1), fallbackWhen: whenOf(probe.id), userKeys: it!.uk.toSet(), fallbackTitle: _baseName(f.path))!;
        put(_Unit(f.path, text, doc));
        continue;
      }
      if (probe.id.isEmpty && _ownFilesOnly) {
        // The person's own note: imported when it has the import tag (and not `cachesync: off`), else never read.
        if (importing && kind == SyncKind.obsidian && !obsidianSyncOff(text)) {
          final tag = importTagIn(obsidianTags(text), importTag);
          if (tag != null) candidates.add(_Cand('note', f.path, text, tag.notebook, private: probe.private));
        }
        continue;
      }
      final owner = byName[probe.notebook] ?? book;
      final doc = parseObsidian(text, fallbackId: '', fallbackNotebook: owner?.name ?? '', fieldProps: owner == null ? const {} : _propTypes(owner))!;
      final u = _Unit(f.path, text, doc, listing: f);
      if (doc.id.isEmpty) {
        if (owner != null) newOutside.add(u);
        continue;
      }
      put(u);
    }
    return out;
  }

  static String folderNameOf(Notebook n) => folderName(n.name);

  /// Where notebook sync's folder (the share) keeps photo [id]: every notebook's photos live in this one folder.
  static String photoPath(String id) => 'photos/cache-$id.jpg';

  Future<String> _newPath(EntryDoc d, Notebook n) async {
    final dir = folderNameOf(n);
    final base = noteFileName(d);
    var name = '$dir/$base.md';
    var i = 2;
    while (await folder.exists(name) || _items.values.any((x) => x.path == name)) {
      name = '$dir/$base ${i++}.md';
    }
    return name;
  }

  Future<void> _copyPhotosOut(EntryDoc d) async {
    final ids = [...d.photos, for (final v in d.fields.values) if (v is List) ...v.whereType<String>()];
    for (final id in ids) {
      final path = '$_attachments/cache-$id.jpg';
      if (await folder.exists(path)) continue;
      final f = await notebook.photoFile(id);
      if (await f.exists()) await folder.writeBytes(path, await f.readAsBytes());
    }
  }

  /// Writes [text] as entry [id]'s file or block; returns where it is.
  Future<String> _write(String id, EntryDoc d, Notebook n, String text) async {
    final it = _items[id];
    if (it?.imp == 'block') {
      // An imported block stays where the person wrote it.
      final cur = await folder.readText(it!.path) ?? '';
      final p = splitPage(cur);
      final at = p.blocks.indexWhere((b) => b.cacheId == id);
      final sep = cur.isEmpty || cur.endsWith('\n') ? '' : '\n';
      await folder.writeText(it.path, at >= 0 ? p.head + [for (var i = 0; i < p.blocks.length; i++) i == at ? text : p.blocks[i].text].join() : '$cur$sep$text');
      return it.path;
    }
    if (it?.imp == 'page') {
      await folder.writeText(it!.path, text);
      return it.path;
    }
    await _copyPhotosOut(d);
    if (!_logseq) {
      final path = _items[id]?.path ?? await _newPath(d, n);
      await folder.writeText(path, text);
      return path;
    }
    final page = '$_journals/${journalFileName(d.when.substring(0, 10), format: _format)}';
    final old = _items[id]?.path;
    if (old != null && old != page) await _removeBlock(old, id);
    final cur = await folder.readText(page) ?? '';
    final p = splitPage(cur);
    final at = p.blocks.indexWhere((b) => b.cacheId == id);
    final String next;
    if (at >= 0) {
      next = p.head + [for (var i = 0; i < p.blocks.length; i++) i == at ? text : p.blocks[i].text].join();
    } else {
      final sep = cur.isEmpty || cur.endsWith('\n') ? '' : '\n';
      next = '$cur$sep$text';
    }
    await folder.writeText(page, next);
    return page;
  }

  Future<void> _removeBlock(String page, String id) async {
    final cur = await folder.readText(page);
    if (cur == null) return;
    final p = splitPage(cur);
    if (!p.blocks.any((b) => b.cacheId == id)) return;
    await folder.writeText(page, p.head + [for (final b in p.blocks) if (b.cacheId != id) b.text].join());
  }

  static const _markerDir = '_deleted';
  static const _booksFile = '.cache/notebooks.json';

  /// The ids of entries deleted in Cache on some device of the share (`_deleted/<id>.json`; a plain name, since hidden folders
  /// do not travel with the share). Markers are kept; one is removed only when its entry comes back.
  Map<String, FolderFile> _markers(List<FolderFile> files) {
    final out = <String, FolderFile>{};
    for (final f in files) {
      final n = f.path.substring(_markerDir.length + 1);
      if (n.endsWith('.json') && !n.contains('/') && !n.startsWith(_bookMarkerPrefix)) out[n.substring(0, n.length - 5)] = f;
    }
    return out;
  }

  /// A notebook deleted in Cache on some device of the share: `_deleted/notebook-<its id there>.json`, with its name and when.
  /// Notebook ids can differ between devices, so the marker names it by name. Kept, as entry markers are.
  static const _bookMarkerPrefix = 'notebook-';

  String _bookMarkerPath(String id) => '$_markerDir/$_bookMarkerPrefix$id.json';

  Future<({List<_BookMarker> deleted, List<_BookRestore> restored, List<_BookRestoreTarget> superseded})> _bookMarkers(List<FolderFile> files) async {
    final deleted = <_BookMarker>[];
    final restored = <_BookRestore>[];
    final superseded = <_BookRestoreTarget>[];
    for (final f in files) {
      final n = f.path.substring(_markerDir.length + 1);
      if (!n.startsWith(_bookMarkerPrefix) || !n.endsWith('.json') || n.contains('/')) continue;
      final id = n.substring(_bookMarkerPrefix.length, n.length - 5);
      try {
        final text = await folder.readText(f.path);
        if (text == null) continue;
        final j = jsonDecode(text);
        if (j is Map && j['name'] is String && j['at'] is num) {
          deleted.add((id: id, renameId: j['rename'] is String ? j['rename'] as String : null, name: j['name'] as String,
            at: (j['at'] as num).toInt(), text: text, file: f, entries: (j['entries'] as List?)?.whereType<String>().toSet()));
        } else if (j case {'restored': final String version, 'book': final Map book, 'entries': final List entries}) {
          final original = _bookDeletes[id]?.text;
          final savedMarker = original != null && _sha(original) == version ? _decodeMarker(original) : null;
          restored.add((link: (id: id, version: version), entries: entries.whereType<String>().toSet(), bookIds: {
            id, if (book['id'] case final String bookId) bookId,
            if (j['rename'] case final String renameId) renameId,
            if (savedMarker?['rename'] case final String renameId) renameId,
          }));
        } else if (j case {'superseded': final String version}) {
          superseded.add((link: (id: id, version: version), text: text));
        }
      } catch (_) {
        // Half-written or not one: read again next time.
      }
    }
    return (deleted: deleted, restored: restored, superseded: superseded);
  }

  // A peer can restore after this device purges its copy. Keep a bounded
  // grace period for that receipt, independent of the local batch deadline.
  static const _purgedBookLinkLifetime = Duration(days: 90);
  static const _maxPurgedBookLinks = 512;

  void _pruneBookDeletes(Set<String> live, Set<String> held) {
    final now = _now().millisecondsSinceEpoch;
    final cutoff = now - _purgedBookLinkLifetime.inMilliseconds;
    _bookDeletes.updateAll((_, deletion) => (
      localId: deletion.localId, text: deletion.text, pending: deletion.pending,
      retiredAt: live.contains(deletion.localId) || held.contains(deletion.localId) ? null : (deletion.retiredAt ?? now),
    ));
    _bookDeletes.removeWhere((_, deletion) => (deletion.retiredAt ?? now) <= cutoff);
    final retired = _bookDeletes.entries.where((entry) => entry.value.retiredAt != null).toList();
    if (retired.length <= _maxPurgedBookLinks) return;
    retired.sort((a, b) => a.value.retiredAt!.compareTo(b.value.retiredAt!));
    for (final entry in retired.take(retired.length - _maxPurgedBookLinks)) {
      _bookDeletes.remove(entry.key);
    }
  }

  /// The notebook definitions this device wrote at the end of its last pass.
  Future<List<Map>> _previousBooks() async {
    try {
      final t = await folder.readText(_booksFile);
      final j = t == null ? null : jsonDecode(t);
      final list = j is Map ? j['notebooks'] : null;
      return list is List ? list.whereType<Map>().toList() : const [];
    } catch (_) {
      return const [];
    }
  }

  /// Mark notebooks sent on the last pass that are now gone, checking the store in case the list read missed one.
  Future<void> _markDeletedBooks(List<Notebook> books, List<Map> sent, NotebookRecovery? recovery, Set<String> held) async {
    final have = {for (final n in books) n.id};
    final alreadyMarked = {for (final deletion in _bookDeletes.values) deletion.localId};
    Map<String, int>? deletedAt;
    for (final n in sent) {
      if (n['id'] is! String || n['def'] is! Map || (n['def'] as Map)['name'] is! String) continue;
      final id = n['id'] as String;
      final path = _bookMarkerPath(id);
      if (have.contains(id) || alreadyMarked.contains(id) || await notebook.storedNotebook(id) != null) continue;
      final previous = await folder.readText(path);
      final prior = previous == null ? null : _decodeMarker(previous);
      if (previous != null && prior?['restored'] == null && prior?['superseded'] is! String) continue;
      final name = (n['def'] as Map)['name'] as String;
      // A notebook of that name here now was made after the delete (names are unique): the delete is dated before it, so the
      // marker never takes it.
      var at = _now().millisecondsSinceEpoch;
      if (held.contains(id) && recovery != null) {
        deletedAt ??= {
          for (final batch in await recovery.listDeletedBatches())
            if (batch.kind == 'notebook') batch.objectId: batch.deletedAt.millisecondsSinceEpoch,
        };
        if (deletedAt[id] case final known?) at = min(at, known);
      }
      for (final x in books) {
        if (x.name == name && x.created <= at) at = x.created - 1;
      }
      final entries = [for (final item in _items.entries) if (item.value.path.startsWith('${folderName(name)}/')) item.key];
      final renameId = _bookMarkerId(id);
      final text = jsonEncode({
        'notebook': id, if (renameId != id) 'rename': renameId, 'name': name, 'at': at, 'entries': entries, 'event': _newId(),
      });
      await folder.writeText(path, text);
      _bookDeletes[id] = (localId: id, text: text, pending: false, retiredAt: null);
    }
  }

  Notebook? _homeOfBookDelete(_BookMarker marker, Map<String, String> previous, Iterable<Notebook> books) {
    final mapped = _bookDeletes[marker.id];
    if (mapped?.text == marker.text) return notebook.notebook(mapped!.localId);
    final identified = books.where((n) =>
        _bookRenames[n.id]?.aliases.any((id) => id == marker.id || id == marker.renameId) == true).firstOrNull;
    final eligible = books.where((n) {
      final rename = _bookRenames[n.id];
      return n.created <= marker.at && !(rename != null && rename.name == marker.name && rename.at > marker.at);
    });
    // An unlinked marker's raw ID belongs to the sending store. Confirm its name before preferring it.
    return identified ?? eligible.where((n) => (n.id == marker.id || n.id == marker.renameId) &&
        (previous[n.id] == marker.name || n.name == marker.name)).firstOrNull ??
        eligible.where((n) => previous[n.id] == marker.name).firstOrNull ??
        eligible.where((n) => n.name == marker.name).firstOrNull;
  }

  Map? _decodeMarker(String text) {
    try {
      final value = jsonDecode(text);
      return value is Map ? value : null;
    } on FormatException {
      return null;
    }
  }

  Future<_EntryMarker?> _entryMarker(String id) async {
    final text = await folder.readText('$_markerDir/$id.json');
    if (text == null) return null;
    final json = _decodeMarker(text);
    return (text: text, at: switch (json?['at']) {final num n => n.toInt(), _ => 0},
      book: switch (json?['book']) {[final String id, final String version] => (id: id, version: version), _ => null});
  }

  // Older readers skip nested marker paths. The local definitions file stays hidden and still records what this device sent.
  static const _bookRenameDir = '$_markerDir/notebook-renames';
  static const _bookRenameHistory = 4;

  String _bookMarkerId(String localId) => _bookRenames[localId]?.id ?? localId;

  static String _bookRenamePath(String id) => '$_bookRenameDir/$id.json';

  Future<_BookRename?> _readBookRename(String path) async {
    try {
      final j = jsonDecode(await folder.readText(path) ?? '');
      if (j is! Map || j['at'] is! int || j['before'] is! List || j['book'] is! Map) return null;
      final book = j['book'] as Map;
      final id = book['id'];
      final def = book['def'];
      if (id is! String || id.isEmpty || id.contains('/') || def is! Map || def['name'] is! String) return null;
      final filename = path.substring(_bookRenameDir.length + 1);
      final conflict = filename.startsWith('$id (conflict, ') && filename.endsWith(').json') && !filename.contains('/');
      if (path != _bookRenamePath(id) && !conflict) return null;
      return _BookRename(j['at'] as int, (j['before'] as List).whereType<String>().take(_bookRenameHistory).toList(), book);
    } on FormatException {
      return null;
    }
  }

  Future<Map<String, _BookRename>> _bookRenameFiles() async {
    final files = <String, _BookRename>{};
    for (final file in await folder.list(_bookRenameDir)) {
      final change = await _readBookRename(file.path);
      if (change != null) files[file.path] = change;
    }
    return files;
  }

  Map<String, _BookRename> _planBookRenames(List<Notebook> books, Map<String, String> previous, Map<String, _BookRename> files) {
    final pending = <String, _BookRename>{};
    for (final n in books) {
      final before = previous[n.id];
      if (before == null || before == n.name || !_bookIncluded(n)) continue;
      final id = _bookMarkerId(n.id);
      final prior = _bookRenames[n.id];
      final names = {before, ...?files[_bookRenamePath(id)]?.before}..remove(n.name);
      final at = max(_now().millisecondsSinceEpoch, (prior?.at ?? 0) + 1);
      pending[n.id] = _BookRename(at, names.take(_bookRenameHistory).toList(), {..._bookJson(n), 'id': id, 'created': n.created});
      _bookRenames[n.id] = _BookRenameState(id, at, n.name, written: true, aliases: prior?.aliases);
    }
    return pending;
  }

  void _rememberBookNames(String localId, _BookRename change) {
    _bookAliasNames.putIfAbsent(localId, () => {}).addAll([change.name, ...change.before]);
  }

  void _rememberLinkedBookNames(Iterable<_BookRename> changes) {
    for (final change in changes) {
      for (final e in _bookRenames.entries) {
        final localName = notebook.notebook(e.key)?.name;
        if (localName == change.name && change.compareTo(e.value, localName!) == 0) _rememberBookNames(e.key, change);
      }
    }
  }

  /// Two devices can both make their first proposal for a notebook before receiving its peer's marker.
  /// Only a locally authored first proposal from the same name can give way to a competing marker id.
  bool _competingBookRenames(Notebook home, _BookRename change, _BookRename? local) {
    final state = _bookRenames[home.id];
    return state != null && state.written && state.id == home.id && state.aliases.length == 1 &&
        local != null && local.name == home.name && local.before.length == 1 &&
        change.before.length == 1 && local.before.single == change.before.single;
  }

  Future<Set<_BookRename>> _applyBookRenames(Map<String, Notebook> byName, Map<String, String> previous,
      List<_BookMarker> deletes, Map<String, _BookRename> files, Map<String, _BookRename> pending, Set<String> retired,
      Map<String, Notebook> heldBooks) async {
    final retry = <_BookRename>{};
    final previouslyNamed = {for (final e in previous.entries) e.value: e.key};
    final liveMarkerIds = {for (final change in files.values) change.id};
    final ordered = files.values.toList()..sort((a, b) {
      final time = b.at.compareTo(a.at);
      if (time != 0) return time;
      final marker = b.id.compareTo(a.id);
      return marker == 0 ? b.name.compareTo(a.name) : marker;
    });
    for (final change in ordered) {
      if (retired.contains(change.id)) continue;
      final name = change.name;
      final linked = _bookRenames.entries.where((e) => e.value.aliases.contains(change.id)).firstOrNull?.key;
      final sameId = notebook.notebook(change.id);
      final heldId = (_heldNotebookIds.contains(linked) ? linked : null) ??
          (_heldNotebookIds.contains(change.id) ? change.id : null) ??
          deletes.where(change.hasDeleteIdentity).map((d) {
            final relation = _bookDeletes[d.id];
            return relation?.text == d.text && _heldNotebookIds.contains(relation?.localId) ? relation?.localId : null;
          }).nonNulls.firstOrNull ??
          (sameId == null && linked == null ? heldBooks.values.where((n) =>
            change.before.contains(n.name) && !byName.containsKey(n.name) && !byName.containsKey(name)).firstOrNull?.id : null);
      if (heldId != null) {
        // Keep a later marker available for restore. Its Markdown still belongs to the held notebook.
        _rememberBookNames(heldId, change);
        retry.add(change);
        continue;
      }
      String? previousHome;
      Notebook? home;
      var competing = false;
      if (linked != null) {
        home = notebook.notebook(linked);
      } else if (sameId != null && (sameId.name == name || change.before.contains(sameId.name))) {
        home = sameId;
      } else {
        for (final alias in change.before) {
          previousHome = previouslyNamed[alias];
          home = previousHome == null ? byName[alias] : notebook.notebook(previousHome);
          if (home != null || previousHome != null) break;
        }
        if (previousHome == null && home == null) {
          home = notebook.notebooks.where((n) => _competingBookRenames(n, change, pending[n.id] ?? files[_bookRenamePath(n.id)])).firstOrNull;
          competing = home != null;
          home ??= byName[name];
        }
      }
      final state = home == null ? null : _bookRenames[home.id];
      final deleted = deletes.any((d) => state?.aliases.any((id) => id == d.id || id == d.renameId) == true || change.isDeletedBy(d));
      if (deleted || (home == null && (linked != null || previousHome != null || sameId != null))) continue;
      if (home != null && (!_bookIncluded(home) || (linked == null && home.created > change.at && home.name != name))) continue;
      final otherLiveMarker = state != null && linked == null && state.aliases.any(liveMarkerIds.contains);
      if (otherLiveMarker && !competing) continue;
      if (state != null && change.compareTo(state, home!.name) <= 0) continue;
      if (notebook.nameTaken(name, exceptId: home?.id)) continue;
      try {
        final local = home == null ? await _saveSharedBook(name, byName, change.book) : (home.name == name ? home : await _renameBook(home, name, byName));
        if (otherLiveMarker) retired.add(state.id);
        _rememberBookNames(local.id, change);
        _bookRenames[local.id] = _BookRenameState(change.id, change.at, name, aliases: linked == null ? null : state?.aliases);
      } catch (e) {
        retry.add(change);
        _logError('Notebook sync: could not follow a notebook renamed on another device', error: e, detail: name);
      }
    }
    return retry;
  }

  /// A previously shared entry can carry the rename if its file actually made it out with the new name this pass.
  Future<bool> _entryCarriesRename(Notebook book, Iterable<String> sharedEntries) async {
    for (final id in sharedEntries) {
      final item = _items[id];
      if (item == null) continue;
      final doc = parseObsidian(item.base, fallbackId: '', fallbackNotebook: '', fieldProps: const {});
      if (doc?.notebook == book.name && await folder.readText(item.path) == item.base) return true;
    }
    return false;
  }

  Future<void> _writeBookRenames(Map<String, _BookRename> pending, Map<String, _BookRename> files,
      Set<String> linked, Map<String, List<String>> sharedEntries, List<_BookMarker> deletes, Set<_BookRename> retry,
      Set<String> retired, Set<String> receiptIds, {required bool reservationsRead}) async {
    final liveIds = <String>{
      for (final book in notebook.notebooks) book.id,
    };
    final gone = <String>{};
    for (final e in _bookRenames.entries) {
      if (notebook.notebook(e.key) != null || await notebook.storedNotebook(e.key) != null) {
        liveIds.addAll(e.value.aliases);
      } else {
        gone.add(e.key);
      }
    }
    bool superseded(_BookRename change) => deletes.any((d) {
      final relation = _bookDeletes[d.id];
      final state = relation?.text == d.text ? _bookRenames[relation?.localId] : null;
      // A version the held snapshot already reflects is also superseded. Leave later unseen versions for restore.
      final knownAt = state?.aliases.contains(change.id) == true ? state!.at : 0;
      return change.at <= max(d.at, knownAt) && change.isDeletedBy(d);
    });
    final stalePaths = {for (final e in files.entries)
      if (!liveIds.contains(e.value.id) && superseded(e.value)) e.key};
    final laterIds = {for (final e in files.entries)
      if (!stalePaths.contains(e.key) && deletes.any(e.value.hasDeleteIdentity)) e.value.id};
    final preserve = {...receiptIds};
    final discard = retired.difference(receiptIds);
    for (final e in _bookRenames.entries.toList()) {
      final book = notebook.notebook(e.key);
      final state = e.value;
      if (gone.contains(e.key) && !_heldNotebookIds.contains(e.key)) {
        if (!reservationsRead || receiptIds.contains(e.key) || state.aliases.any(receiptIds.contains)) {
          preserve.addAll(state.aliases);
        } else {
          discard.addAll(state.aliases.difference(laterIds));
          _bookRenames.remove(e.key);
        }
      }
      if (book == null || !_bookIncluded(book) || book.name != state.name) continue;
      final path = _bookRenamePath(state.id);
      final canonical = files[path];
      final local = pending[e.key];
      final isPending = local != null && state.written && local.compareTo(state, book.name) == 0;
      final overwritten = !isPending && state.written && canonical != null && canonical.name != book.name && canonical.compareTo(state, book.name) < 0;
      final winnerCopy = files.entries.where((f) => f.key != path && f.value.compareTo(state, book.name) == 0).firstOrNull?.value;
      if (discard.contains(state.id)) continue;
      if (isPending && !linked.contains(e.key) && canonical == null && state.aliases.length == 1 &&
          await _entryCarriesRename(book, sharedEntries[book.id] ?? const [])) {
        _bookRenames.remove(e.key);
        continue;
      }
      if (!isPending && !overwritten && (winnerCopy == null || canonical?.compareTo(state, book.name) == 0)) continue;
      final at = overwritten ? max(_now().millisecondsSinceEpoch, state.at + 1) : state.at;
      final before = {...?local?.before, ...?winnerCopy?.before, ?canonical?.name, ...?canonical?.before}..remove(book.name);
      await folder.writeText(path, jsonEncode({
        'at': at, 'before': before.take(_bookRenameHistory).toList(), 'book': {..._bookJson(book), 'id': state.id, 'created': book.created},
      }));
      _bookRenames[e.key] = _BookRenameState(state.id, at, book.name, written: state.written, aliases: state.aliases);
    }
    for (final e in files.entries) {
      if (preserve.contains(e.value.id)) continue;
      if (discard.contains(e.value.id) || stalePaths.contains(e.key) ||
          (e.key != _bookRenamePath(e.value.id) && !retry.contains(e.value))) {
        await folder.delete(e.key);
      }
    }
    final liveFileIds = {for (final f in files.values) if (!discard.contains(f.id)) f.id};
    for (final e in _bookRenames.entries) {
      if (!_heldNotebookIds.contains(e.key)) {
        e.value.aliases.removeWhere((id) => id != e.value.id && !liveFileIds.contains(id));
      }
    }
  }

  /// How far apart two devices' clocks may be. An edit recorded here less than this before a delete marker's `at` counts as
  /// made after the delete: the entry is kept (a lost edit is worse than a deleted entry coming back). Phones keep network
  /// time to well under a second, so 10 seconds covers ordinary drift and still lets a delete made a little after an edit
  /// win, as the person meant.
  static const deleteSkew = Duration(seconds: 10);

  /// Whether the delete marker for entry [id] (recorded here as [s]) is later than this device's last recorded change to it.
  /// No recorded change: the delete wins (as before change times were kept).
  bool _deleteIsLater(_EntryMarker marker, _Item s) => s.ch == null || s.ch! <= marker.at - deleteSkew.inMilliseconds;

  Future<void> _removeMarker(String id) async {
    if (await folder.exists('$_markerDir/$id.json')) await folder.delete('$_markerDir/$id.json');
  }

  Future<void> _clearBookEntryMarkers(_BookLink link, Set<String> entries, Set<String> marks) async {
    for (final id in entries.where(marks.contains)) {
      final marker = await _entryMarker(id);
      // A restore supersedes this whole-notebook delete. A later standalone
      // marker or a marker belonging to another deletion keeps its own rules.
      if (marker != null && marker.book == link && await folder.readText('$_markerDir/$id.json') == marker.text) {
        await _removeMarker(id);
        marks.remove(id);
      }
    }
  }

  Future<void> _deleteOutside(String id, {_BookLink? bookDelete}) async {
    final it = _items[id];
    if (it == null) return;
    if (kind == SyncKind.share) {
      await _writeDeleteMarker(id, bookDelete);
    }
    if (_logseq) {
      await _removeBlock(it.path, id);
    } else {
      await folder.delete(it.path);
    }
  }

  Future<void> _writeDeleteMarker(String id, [_BookLink? bookDelete]) =>
      folder.writeText('$_markerDir/$id.json', jsonEncode({
        'id': id, 'at': _now().millisecondsSinceEpoch, 'event': _newId(),
        if (bookDelete != null) 'book': [bookDelete.id, bookDelete.version],
      }));

  Future<void> _consumeSharedDelete(String id, _Unit file, _Item? previous, Set<String> marks, SyncReport report, {_BookLink? bookDelete}) async {
    if (!marks.contains(id)) {
      await _writeDeleteMarker(id, bookDelete);
      marks.add(id);
    }
    final marker = await folder.readText('$_markerDir/$id.json');
    if (marker == null) return; // A peer removed the marker before this pass could consume its file.
    final prior = _consumed[id];
    final hashes = prior?.marker == marker ? prior!.hashes : <String>{};
    if (previous != null) hashes.add(_sha(previous.base));
    hashes.add(_sha(file.text));
    _consumed[id] = (marker: marker, hashes: hashes);
    // Persist the consumed version before removing the file. A retry still
    // recognizes the file under this marker after the batch is purged.
    await _save();
    if (await folder.readText('$_markerDir/$id.json') != marker) return;
    final current = await folder.readText(file.path);
    if (current != null) {
      if (_sha(current) != _sha(file.text)) throw const FileSystemException('A shared entry changed during deletion');
      if (await folder.readText('$_markerDir/$id.json') != marker) return;
      await folder.delete(file.path);
      report.deleted++;
    }
    if (previous != null && previous.path != file.path && await folder.readText(previous.path) == previous.base) {
      await folder.delete(previous.path);
    }
    _items.remove(id);
  }

  DeviceDeleteAttribution _deleteWriter(FolderFile file, Map? versions, Map? writers) {
    // The share index vouches for the writer of the installed version. A
    // marker written locally or replaced since that version has no match.
    if (versions?[file.path] case [int _, final int mtime, final int size] when file.mtime == mtime && file.size == size) {
      if (writers?[file.path] case [final String id, final String name]) {
        return DeviceDeleteAttribution(id: id, name: name.trim().isEmpty ? null : name);
      }
    }
    return const DeviceDeleteAttribution();
  }

  Future<void> _holdIncoming(NotebookRecovery? recovery, String id, IncomingNotebookDeleteKind kind,
      DeviceDeleteAttribution attribution, SyncReport report, {Map<String, int>? expectedEntries}) async {
    if (recovery == null) {
      throw StateError('Incoming notebook deletes require recovery storage');
    }
    final batch = await recovery.holdIncomingDelete(id, kind: kind, attribution: attribution, expectedEntries: expectedEntries);
    // A concurrent local delete can return its original batch. It already
    // has local ownership and must keep its existing attribution and notice.
    if (batch.attribution == null) return;
    report.heldDeletes.add(batch);
    onInfo?.call(batch.incomingDeleteLog);
    onHeldDelete?.call(batch);
  }

  // Shared Markdown starts with these two properties. Compare the remaining bytes so an entry edit still wins.
  static final _sharedNotebookHeader = RegExp(r'^---\n(cache_id: [^\n]+)\nnotebook: [^\n]+\n');

  bool _onlyNotebookNameChanged(String before, String after) {
    final old = _sharedNotebookHeader.firstMatch(before);
    final incoming = _sharedNotebookHeader.firstMatch(after);
    return old != null && incoming != null && old[1] == incoming[1] &&
        before.substring(old.end) == after.substring(incoming.end);
  }

  /// Apply a whole-book marker only when every live entry would take its
  /// delete. Waiting for related markers keeps a whole delete in one batch
  /// even if the share delivered the entries and the book out of order.
  Future<({Set<String> gone, Set<String> deferred})> _holdWholeBooks({
    required List<_BookMarker> bookMarks, required Map<String, Notebook?> homes,
    required Map<String, List<NbEntry>> bookEntries, required Map<String, _Unit> outside,
    required Map<String, _EntryMarker> entryMarks, required Set<String> marks, required Set<String> blockedEntries,
    required NotebookRecovery? recovery, required Set<String> heldBooks, required Map? versions,
    required Map? writers, required SyncReport report,
  }) async {
    final gone = <String>{};
    final deferred = <String>{};
    for (final m in [...bookMarks]..sort((a, b) => b.at.compareTo(a.at))) {
      final n = homes[m.id];
      if (n == null || n.savedPlaces || n.created > m.at || gone.contains(n.id) || heldBooks.contains(n.id) ||
          _bookDeletes[m.id]?.text == m.text || !_bookIncluded(n)) {
        continue;
      }
      final entries = bookEntries[n.id] ?? const <NbEntry>[];
      final link = (id: m.id, version: _sha(m.text));
      _EntryMarker? markerFor(NbEntry e) {
        final marker = entryMarks[e.id];
        return marker?.book == null || marker?.book == link ? marker : null;
      }
      final waiting = entries.where((e) => m.entries?.contains(e.id) == true && markerFor(e) == null);
      final canHold = entries.every((e) {
        final previous = _items[e.id];
        final file = outside[e.id];
        final marker = markerFor(e);
        return !blockedEntries.contains(e.id) && _included(n, e) && previous != null && previous.rev == e.rev &&
            (file == null || file.text == previous.base ||
                ((file.doc.notebook == m.name || file.doc.notebook == n.name) && _onlyNotebookNameChanged(previous.base, file.text))) &&
            (m.entries?.contains(e.id) ?? true) &&
            (marker != null ? _deleteIsLater(marker, previous) : m.entries != null);
      });
      if (!canHold) continue;
      if (waiting.isNotEmpty) {
        deferred.addAll(entries.map((e) => e.id));
        continue;
      }
      try {
        if (await folder.readText(m.file.path) != m.text) continue;
        final markerChecks = await Future.wait(entries.map((e) async =>
          (await _entryMarker(e.id))?.text == entryMarks[e.id]?.text));
        if (markerChecks.contains(false)) continue;
        // Persist the marker identity before the transaction, so a restore
        // can supersede it even if the pass is interrupted after the hold.
        _bookDeletes[m.id] = (localId: n.id, text: m.text, pending: true, retiredAt: null);
        await _save();
        await _holdIncoming(recovery, n.id, IncomingNotebookDeleteKind.notebook, _deleteWriter(m.file, versions, writers), report,
          expectedEntries: {for (final e in entries) e.id: e.rev});
        _bookDeletes[m.id] = (localId: n.id, text: m.text, pending: false, retiredAt: null);
        gone.add(n.id);
        report.removedHere += entries.length;
        for (final e in entries) {
          final previous = _items.remove(e.id);
          final marker = entryMarks[e.id]!;
          _consumed[e.id] = (marker: marker.text, hashes: {if (previous != null) _sha(previous.base)});
        }
        await _save();
        for (final e in entries) {
          if (outside[e.id] case final file?) await _consumeSharedDelete(e.id, file, null, marks, report);
        }
      } catch (error) {
        deferred.addAll(entries.map((e) => e.id));
        report.failed++;
        _logError('Notebook sync: could not hold an incoming notebook delete', error: error.runtimeType);
      }
    }
    return (gone: gone, deferred: deferred);
  }

  /// A whole notebook can be empty. Publish its restore over the exact delete
  /// marker or its superseding record, alongside the returning Markdown files.
  Future<void> _publishBookRestores(List<_BookRestoreTarget> targets, List<Notebook> books, Set<String> heldBooks,
      Set<String> marks, Set<String> receiptIds) async {
    for (final target in targets) {
      final link = target.link;
      final deletion = _bookDeletes[link.id];
      if (deletion == null || _sha(deletion.text) != link.version || heldBooks.contains(deletion.localId)) continue;
      final book = books.where((n) => n.id == deletion.localId).firstOrNull;
      if (book == null || (book.private && !includePrivate && !privateBooks.contains(book.id))) continue;
      final entries = [for (final e in await notebook.entries(book.id)) if (_included(book, e)) e.id];
      // Wait for every entry's normal publish path, including its old marker
      // removal, before telling peers to restore their retained notebook.
      var ready = true;
      for (final id in entries) {
        final item = _items[id];
        if (item == null || await folder.exists('$_markerDir/$id.json') || !await folder.exists(item.path)) {
          ready = false;
          break;
        }
      }
      final path = _bookMarkerPath(link.id);
      if (!ready || await folder.readText(path) != target.text) continue;
      final original = _decodeMarker(deletion.text);
      final originalEntries = (original?['entries'] as List?)?.whereType<String>().toSet() ?? const <String>{};
      final renameId = original?['rename'];
      await _clearBookEntryMarkers(link, originalEntries, marks);
      if (await folder.readText(path) != target.text) continue;
      await folder.writeText(path, jsonEncode({
        'restored': link.version, 'entries': entries, 'book': _bookJson(book),
        if (renameId is String) 'rename': renameId,
        if (_bookRenames[book.id] case final rename? when rename.name == book.name) 'rename_at': rename.at,
      }));
      receiptIds.addAll({link.id, book.id, if (renameId is String) renameId});
      _bookDeletes.remove(link.id);
    }
  }

  Future<bool> _receiveBookRestores(NotebookRecovery recovery, Map<String, _Unit> outside, Set<String> marks, SyncReport report) async {
    var changed = false;
    List<DeletedNotebookBatch>? batches;
    for (final relation in _bookDeletes.entries.toList()) {
      final text = await folder.readText(_bookMarkerPath(relation.key));
      final receipt = text == null ? null : _decodeMarker(text);
      if (receipt?['restored'] != _sha(relation.value.text) || receipt?['book'] is! Map || receipt?['entries'] is! List) continue;
      try {
        final definition = Notebook.fromJson(receipt!['book'] as Map);
        final ids = (receipt['entries'] as List).cast<String>();
        if (ids.any((id) => marks.contains(id) || outside[id]?.doc.notebook != definition.name)) continue;
        final originalId = relation.value.localId;
        batches ??= await recovery.listDeletedBatches();
        final batch = batches.where((b) => b.kind == 'notebook' && b.objectId == originalId).firstOrNull;
        var book = notebook.notebook(originalId);
        final live = <String>{};
        for (final id in ids) {
          if (await notebook.entry(id) != null) live.add(id);
        }
        if (batch != null && batch.expiresAt.isAfter(_now())) {
          await recovery.restoreDeletedBatch(batch.id);
          book = notebook.notebook(originalId);
        } else if (book == null && !notebook.nameTaken(definition.name)) {
          if (batch != null) await recovery.purgeDeletedBatch(batch.id);
          book = await notebook.saveNotebook(id: originalId, template: definition.template, def: definition.def,
            private: definition.private, map: definition.map, templateRef: definition.templateRef, linkedImport: true);
        } else if (book == null && batch == null && ids.isNotEmpty && live.length == ids.length) {
          // A peer's Markdown can recreate a purged notebook before the
          // receipt arrives. Its returning entries already went through sync.
          _bookDeletes.remove(relation.key);
          continue;
        }
        if (book == null) continue;
        changed = true;
        final rename = _bookRenames[originalId];
        final receiptRenameAt = receipt['rename_at'];
        final receiptDeleteAt = _decodeMarker(relation.value.text)?['at'];
        final receiptAt = receiptRenameAt is num ? receiptRenameAt : (receiptDeleteAt is num ? receiptDeleteAt : 0);
        if (book.name != definition.name && (rename == null || rename.name != book.name || rename.at <= receiptAt) &&
            !notebook.nameTaken(definition.name, exceptId: originalId)) {
          book = await notebook.saveNotebook(id: originalId, def: book.def.copyWith(name: definition.name));
        }
        for (final id in ids) {
          _liveFromPeer.remove(id);
          if (live.contains(id)) continue;
          if (await notebook.entry(id) case final restored?) {
            // Use the restored snapshot as the base. The normal merge below
            // applies the peer's Markdown and preserves an independent edit.
            final file = outside[id]!;
            final base = _renderFor(id, _docOf(book, restored));
            _rec(id, file.path, base, restored.rev);
            if (base == file.text) report.read++;
          }
        }
        _bookDeletes.remove(relation.key);
      } catch (error) {
        report.failed++;
        _logError('Notebook sync: could not apply a restored notebook', error: error.runtimeType);
      }
    }
    return changed;
  }

  // ---- reading into Cache ----

  Future<Notebook> _bookFor(EntryDoc d, Map<String, Notebook> byName) async {
    final have = byName[d.notebook];
    if (have != null) return have;
    var shared = await _sharedBook(d.notebook);
    final oldId = shared?['id'];
    // With a marker, the old name is free for a new notebook. Don't use its previous owner's definition.
    if (oldId is String && _bookAliasNames.containsKey(oldId) && notebook.notebook(oldId)?.name != d.notebook) shared = null;
    if (_heldNotebookIds.contains(oldId)) shared = null;
    // No definition from this device's last sync, and the files say which built-in template the notebook was made from: made from
    // that template, with its fields, so every value lands in its field (the property names come from the labels, the same on both
    // devices). A template this build does not have is made as before.
    final built = shared == null && d.template != null ? _builtIn(await templates(), d.template!) : null;
    if (built != null) {
      final made = await notebook.saveNotebook(
        template: built.template,
        def: built.def.copyWith(name: d.notebook),
        map: built.map,
        templateRef: built.ref,
        linkedImport: kind == SyncKind.share,
      );
      byName[made.name] = made;
      return made;
    }
    return _saveSharedBook(d.notebook, byName, shared);
  }

  Future<Notebook> _saveSharedBook(String name, Map<String, Notebook> byName, Map? shared) async {
    final sharedId = shared?['id'] as String?;
    final existing = sharedId == null ? null : notebook.notebook(sharedId);
    final newBook = existing == null ? shared : null;
    // Keep the original ID available for recovery while a delete link can still produce a receipt.
    final reserved = kind == SyncKind.share && sharedId != null && existing == null &&
        _bookDeletes.values.any((deletion) => deletion.localId == sharedId);
    final made = await notebook.saveNotebook(
      id: reserved ? null : sharedId,
      template: (shared?['template'] as String?) ?? 'notes',
      def: shared?['def'] is Map ? NotebookDef.fromJson(_withoutFids(shared!['def'] as Map)) : NotebookDef(name: name, fields: const [], sort: NotebookSort.recent),
      private: shared?['private'] == true,
      map: newBook?['map'] as bool?,
      templateRef: newBook?['template_ref'] as String?,
      linkedImport: kind == SyncKind.share,
    );
    if (existing != null) byName.remove(existing.name);
    byName[made.name] = made;
    // The other device's property names, by label, so both write the same ones.
    final sharedProps = shared?['props'];
    final sharedFields = shared?['def'] is Map ? (shared!['def'] as Map)['fields'] as List? ?? const [] : const [];
    if (sharedProps is Map && existing == null) {
      final byLabel = {for (final f in sharedFields) '${(f as Map)['label']}': sharedProps['${f['fid']}']};
      _props[made.id] = {
        for (final f in made.def.fields)
          if (f.fid != null && byLabel[f.label] is String) f.fid!: byLabel[f.label] as String,
      };
    }
    return made;
  }

  /// Notebook sync: an entry this device has, in a file that names a notebook not here, is in a notebook renamed on the other
  /// device (an entry never moves to another notebook in Cache). Its notebook here takes the new name and keeps its fields and
  /// their property names, so the entry stays where it is and every value stays in its field. Before, a new notebook with no
  /// fields was made for the name and the entry went there, its values left out of every field (`.cache/notebooks.json`, which
  /// would have described the notebook, is a hidden file: it never leaves the device).
  Future<void> _followRename(String id, String name, Map<String, Notebook> byName) async {
    if (kind != SyncKind.share || name.trim().isEmpty || notebook.nameTaken(name)) return;
    final had = await notebook.entry(id);
    final home = had == null ? null : notebook.notebook(had.notebookId);
    if (home == null || home.name == name) return;
    try {
      await _renameBook(home, name, byName);
    } catch (e) {
      // Not renamed (the store refused the name): the entry is read as before this change.
      _logError('Notebook sync: could not follow a notebook renamed on another device', error: e, detail: name);
    }
  }

  Future<Notebook> _renameBook(Notebook home, String name, Map<String, Notebook> byName) async {
    final renamed = await notebook.saveNotebook(id: home.id, def: home.def.copyWith(name: name));
    byName.remove(home.name);
    byName[renamed.name] = renamed;
    return renamed;
  }

  static Map _withoutFids(Map def) => {
        ...def,
        'fields': [for (final f in (def['fields'] as List? ?? const [])) if ((f as Map)['hidden'] != true) {...f}..remove('fid')],
      };

  /// The built-in template or starter log a `cache_template` value names, or null (unknown here, or the Places template, whose
  /// notebooks hold the saved places and are made as before).
  static NotebookTemplate? _builtIn(Templates t, String key) {
    final m = RegExp(r'^(starters|templates)/(.+)@\d+$').firstMatch(key);
    if (m == null || m.group(2) == 'places') return null;
    return m.group(1) == 'starters' ? t.starters.where((x) => x.id == m.group(2)).firstOrNull : t.byId(m.group(2)!);
  }

  Map<String, dynamic>? _sharedBooks;

  Future<Map<String, dynamic>?> _sharedBook(String name) async {
    if (_sharedBooks == null) {
      try {
        final t = await folder.readText(_booksFile);
        final j = t == null ? null : jsonDecode(t);
        _sharedBooks = {for (final n in (j is Map ? j['notebooks'] as List? ?? const [] : const [])) '${(n as Map)['def']?['name']}': n};
      } catch (_) {
        _sharedBooks = {};
      }
    }
    final n = _sharedBooks![name];
    return n is Map ? n.cast<String, dynamic>() : null;
  }

  /// [d] into Cache as entry [id] (made or replaced); returns the entry as stored. Values that do not fit their field stay in
  /// the file as the person's own properties.
  Future<NbEntry> _apply(String id, EntryDoc d, Map<String, Notebook> byName, {String? text, Notebook? draftIn, HeldSyncEdit? syncEdit}) async {
    final existing = await notebook.entry(id);
    final ownId = existing?.notebookId;
    // Known entries stay with their notebook if Markdown under a former name arrives after its marker.
    final renamedHome = _bookAliasNames[ownId]?.contains(d.notebook) == true ? notebook.notebook(ownId!) : null;
    if (draftIn == null && renamedHome == null && !byName.containsKey(d.notebook)) await _followRename(id, d.notebook, byName);
    var book = draftIn ?? renamedHome ?? await _bookFor(d, byName);
    if (text != null) {
      // Read the fields again with the notebook's field names: the file was read before the notebook was here (the first entry of a
      // notebook that arrives made it just now; the entries after it in the same round were read before it existed, with no field
      // names, and kept only their names: found with three repeaters that arrived together on a phone with no such notebook).
      final again = _parseAs(id, text, book, when: d.when);
      if (again != null) d = again;
    }
    if (draftIn == null && book.savedPlaces == false && kind == SyncKind.share) {
      final shared = await _sharedBook(d.notebook);
      if (shared?['saved_places'] == true) book = await notebook.ensureSavedPlaces(linkedImport: true);
    }
    // An imported note keeps in Cache what its file does not hold (a Logseq page or block holds only its title and text).
    final keep = _items[id]?.imp != null && existing != null;
    final propToFid = {for (final e in _fieldProps(book).entries) e.value: e.key};
    final values = <String, dynamic>{};
    final extra = [...d.extra];
    for (final e in d.fields.entries) {
      final fid = propToFid[e.key];
      final f = fid == null ? null : book.def.field(fid);
      final v = e.value;
      final ok = switch (f?.type) {
        FieldType.number => v is num,
        FieldType.yesNo => v is bool,
        FieldType.text || FieldType.choice => v is String || v is num || v is bool,
        FieldType.place => v is Map,
        FieldType.photo => v is List,
        null => false,
      };
      if (ok) {
        values[fid!] = f!.type == FieldType.text || f.type == FieldType.choice ? '$v' : v;
      } else if (v != null) {
        extra.add('${e.key}: ${yamlText('$v')}');
      }
    }
    final photoIds = {...d.photos, for (final v in values.values) if (v is List) ...v.whereType<String>()};
    final replacements = <String, String?>{};
    for (final pid in photoIds) {
      if (_heldPhotoIds.contains(pid)) {
        final to = _derivedId(pid, id, variant: '8');
        replacements[pid] = await _copyIncomingPhoto(pid, to, preferIncoming: true) ? to : null;
        continue;
      }
      final f = await notebook.photoFile(pid);
      if (await f.exists()) continue;
      final bytes = await folder.readBytes('$_attachments/cache-$pid.jpg');
      if (bytes != null) await storePhotoBytes(pid, bytes);
    }
    String? photoId(String id) => replacements.containsKey(id) ? replacements[id] : id;
    for (final field in values.keys.toList()) {
      final value = values[field];
      if (value is List) values[field] = [for (final pid in value.whereType<String>()) ?photoId(pid)];
    }
    final incomingPhotos = [for (final pid in d.photos) ?photoId(pid)];
    final had = {for (final p in existing?.photos ?? const <NbPhoto>[]) p.id: p};
    final offset = offsetOf(existing?.occurredAt, now: _now());
    final place = d.place == null
        ? null
        : NbPlace(
            lat: d.place!.lat,
            lon: d.place!.lon,
            label: d.place!.label,
            key: existing?.place != null && existing!.place!.lat == d.place!.lat && existing.place!.lon == d.place!.lon ? existing.place!.key : existing?.place?.key,
          );
    final saved = await notebook.saveEntry(
      id: id,
      notebookId: book.id,
      occurredAt: existing != null && wallTime(existing.occurredAt) == d.when ? existing.occurredAt : withOffset(d.when, offset),
      title: (d.title ?? '').trim().isEmpty ? null : d.title!.trim(),
      body: d.body.trim().isEmpty ? null : d.body,
      values: keep ? {...existing.values, ...values} : values,
      place: place ?? (keep ? existing.place : null),
      photos: keep && d.photos.isEmpty
          ? existing.photos
          : [
              for (final pid in incomingPhotos)
                if (had[pid] != null) had[pid]! else if (await (await notebook.photoFile(pid)).exists()) NbPhoto(id: pid),
            ],
      files: existing?.files ?? const [],
      draft: draftIn != null,
      private: draftIn != null || (kind == SyncKind.share ? d.private : (existing?.private ?? d.private)),
      props: (kind == SyncKind.share ? d.props : null) ?? existing?.props ?? const {},
      syncEdit: syncEdit,
      syncExtra: syncEdit != null || existing?.syncExtras.containsKey(kind.name) == true
          ? (format: kind.name, lines: extra)
          : null,
    );
    _rec(id, _items[id]?.path ?? '', '', saved.rev, extra: extra);
    return saved;
  }

  /// Whether an entry that did not change by text still needs reading for a photo whose file was not here when the entry came: a
  /// photo its file names that the entry does not hold yet, and whose file is here now (or is in the folder, and is stored now).
  /// A photo field's photos are stored when they arrive; the entry holds them by id, so they need nothing more. Only photos that
  /// are missing cost a read of the folder.
  Future<bool> _photoArrived(EntryDoc d, NbEntry e) async {
    final held = {for (final p in e.photos) p.id};
    var attach = false;
    for (final pid in [for (final p in d.photos) if (!held.contains(p)) p]) {
      if (await (await notebook.photoFile(pid)).exists()) {
        attach = true;
        continue;
      }
      final bytes = await folder.readBytes('$_attachments/cache-$pid.jpg');
      if (bytes == null) continue;
      await storePhotoBytes(pid, bytes);
      if (await (await notebook.photoFile(pid)).exists()) attach = true;
    }
    for (final v in e.values.values) {
      if (v is! List) continue;
      for (final pid in v.whereType<String>()) {
        if (await (await notebook.photoFile(pid)).exists()) continue;
        final bytes = await folder.readBytes('$_attachments/cache-$pid.jpg');
        if (bytes != null) await storePhotoBytes(pid, bytes);
      }
    }
    return attach;
  }

  /// Writes a photo that came from the folder under its own id (the app stores it as a Notebook photo).
  Future<void> Function(String id, Uint8List bytes) storePhotoBytes = (id, bytes) async {};

  // ---- the run ----

  /// One sync. Errors reaching the folder are thrown (the status line shows them); nothing in Cache is lost.
  Future<SyncReport> run() async {
    final r = SyncReport();
    await _load();
    _bookAliasNames.clear();
    _sharedBooks = null;
    if (!await folder.reachable()) throw const FileSystemException("Can't reach the folder");
    await notebook.reload();
    final recovery = notebook is NotebookRecovery ? notebook as NotebookRecovery : null;
    var reservations = (
      entries: <String>{}, notebooks: <String>{}, attachments: <String>{},
      sharedPhotos: <String, String>{}, heldBooks: <String, Notebook>{},
    );
    var reservationsRead = false;
    if (recovery != null) {
      try {
        reservations = await recovery.heldSyncIds();
        reservationsRead = true;
      } on Exception catch (e) {
        _logError('Notebook sync: could not read held IDs', error: e);
      }
    }
    _heldPhotoIds = reservations.attachments;
    _heldNotebookIds = reservations.notebooks;
    final books = notebook.notebooks.where(_participatingBook).toList();
    if (reservationsRead && kind == SyncKind.share) {
      _bookDeletes.removeWhere((_, deletion) => deletion.pending && !reservations.notebooks.contains(deletion.localId));
      _bookDeletes.updateAll((_, deletion) => (
        localId: deletion.localId, text: deletion.text, pending: false, retiredAt: deletion.retiredAt,
      ));
    }
    final byName = {for (final n in books) n.name: n};
    final cache = <String, (Notebook, NbEntry)>{};
    final bookEntries = <String, List<NbEntry>>{};
    final groupEntries = <String>{};
    final localPhotos = <String>{};
    Future<void> readEntries(Notebook n) async {
      final entries = await notebook.entries(n.id);
      final groupBook = kind == SyncKind.share && n.groupOrigin != null;
      if (!groupBook) bookEntries[n.id] = entries;
      for (final e in entries) {
        if (kind == SyncKind.share && (groupBook || e.groupOrigin != null)) {
          groupEntries.add(e.id);
        } else if (_included(n, e)) {
          cache[e.id] = (n, e);
        }
        if (reservations.sharedPhotos.isNotEmpty) {
          localPhotos.addAll(e.photos.map((p) => p.id));
          localPhotos.addAll(e.values.values.whereType<List>().expand((ids) => ids.whereType<String>()));
        }
      }
    }
    for (final n in notebook.notebooks) {
      await readEntries(n);
    }
    final newOutside = <_Unit>[];
    final unreadable = <SyncConflict>[];
    final candidates = <_Cand>[];
    final outside = await _scan(byName, newOutside, unreadable, cache: cache, candidates: kind == SyncKind.share ? null : candidates);
    _stopped.removeWhere((id) => !cache.containsKey(id));
    final sent = kind == SyncKind.share ? await _previousBooks() : const <Map>[];
    final previous = <String, String>{
      for (final n in sent)
        if (n['id'] is String && n['def'] is Map && n['def']['name'] is String) n['id'] as String: n['def']['name'] as String,
    };
    if (kind == SyncKind.share) await _markDeletedBooks(books, sent, recovery, reservations.notebooks);
    final markerFiles = kind == SyncKind.share ? await folder.list(_markerDir) : const <FolderFile>[];
    final listedEntryMarks = _markers(markerFiles);
    final marks = listedEntryMarks.keys.toSet();
    final bookMarkers = await _bookMarkers(markerFiles);
    final bookMarks = bookMarkers.deleted;
    final bookMarkerVersions = {for (final m in bookMarks) m.id: _sha(m.text)};
    final presentBookMarkers = {for (final file in markerFiles) file.path};
    final receiptIds = {for (final receipt in bookMarkers.restored) ...receipt.bookIds};
    for (final receipt in bookMarkers.restored) {
      await _clearBookEntryMarkers(receipt.link, receipt.entries, marks);
    }
    final localBookDeletes = {
      for (final m in bookMarks)
        if (m.id == _bookDeletes[m.id]?.localId && _bookDeletes[m.id]?.text == m.text)
          for (final id in m.entries ?? const <String>{}) id: (id: m.id, version: bookMarkerVersions[m.id]!),
    };
    Map? shareVersions, markerWriters;
    if ((marks.any(cache.containsKey) || bookMarks.isNotEmpty) && readShareVersions != null) {
      try {
        final metadata = await readShareVersions!();
        shareVersions = metadata['files'] as Map?;
        markerWriters = metadata['writers'] as Map?;
      } catch (error) {
        _logError('Notebook sync: could not read shared file versions', error: error.runtimeType);
      }
    }
    if (kind == SyncKind.share && recovery != null && _bookDeletes.isNotEmpty && await _receiveBookRestores(recovery, outside, marks, r)) {
      reservations = await recovery.heldSyncIds();
      _heldPhotoIds = reservations.attachments;
      _heldNotebookIds = reservations.notebooks;
      books.clear();
      books.addAll(notebook.notebooks.where(_participatingBook));
      byName.clear();
      byName.addEntries(books.map((n) => MapEntry(n.name, n)));
      cache.clear();
      for (final n in books) {
        await readEntries(n);
      }
    }
    final entryMarks = <String, _EntryMarker>{};
    final awaitingBookMarkers = <String>{};
    final seenBookLinks = <_BookLink>{};
    for (final id in marks.where(cache.containsKey)) {
      final marker = await _entryMarker(id);
      if (marker == null) continue;
      final link = marker.book;
      if (link == null) {
        entryMarks[id] = marker;
        continue;
      }
      seenBookLinks.add(link);
      if (bookMarkerVersions[link.id] == link.version) {
        entryMarks[id] = marker;
      } else {
        // Give an out-of-order first arrival one pass to join its book. An
        // observed or replaced marker, or one still missing next pass, leaves
        // an ordinary entry delete with the usual edit-versus-delete check.
        if (!presentBookMarkers.contains(_bookMarkerPath(link.id)) &&
            !_bookDeletes.containsKey(link.id) && !_seenBookLinks.contains(link)) {
          awaitingBookMarkers.add(id);
          entryMarks[id] = marker;
        } else {
          entryMarks[id] = (text: marker.text, at: marker.at, book: null);
        }
      }
    }
    _seenBookLinks
      ..clear()
      ..addAll(seenBookLinks);
    _consumed.removeWhere((id, _) => !marks.contains(id) && !reservations.entries.contains(id) && !outside.containsKey(id));
    _liveFromPeer.removeWhere((id) => marks.contains(id) || !reservations.entries.contains(id));
    // A Cache file removed outside is written back now (Obsidian and Logseq); a question kept from an older build is dropped.
    if (_ownFilesOnly) _conflicts = [for (final c in _conflicts) if (c.kind != ConflictKind.removedOutside) c];
    final open = {for (final c in _conflicts) c.entryId};
    final conflicts = <SyncConflict>[...unreadable];
    // A Cache file that is there but cannot be read (asked about, or ignored by the person's choice) is not missing: it is never
    // written over.
    final unreadableIds = {
      for (final c in unreadable) if (c.entryId.isNotEmpty) c.entryId,
      for (final e in _items.entries) if (_ignored.contains(e.value.path)) e.key,
    };
    final renameFiles = kind == SyncKind.share ? await _bookRenameFiles() : const <String, _BookRename>{};
    final linked = _bookRenames.keys.toSet();
    final pending = _planBookRenames(books, previous, renameFiles);
    final sharedEntries = <String, List<String>>{};
    for (final id in outside.keys) {
      final local = cache[id];
      if (local != null) sharedEntries.putIfAbsent(local.$1.id, () => []).add(id);
    }
    final homes = {for (final marker in bookMarks) marker.id: _homeOfBookDelete(marker, previous, books)};
    final whole = await _holdWholeBooks(bookMarks: bookMarks, homes: homes, bookEntries: bookEntries,
      outside: outside, entryMarks: entryMarks, marks: marks, recovery: recovery, heldBooks: reservations.notebooks,
      blockedEntries: {...open, ..._stopped, ...unreadableIds.where((id) => !outside.containsKey(id))},
      versions: shareVersions, writers: markerWriters, report: r);
    _heldNotebookIds.addAll(whole.gone);
    final heldBooks = {
      for (final book in reservations.heldBooks.values)
        if (kind != SyncKind.share || book.groupOrigin == null) book.id: book,
      for (final book in books) if (whole.gone.contains(book.id)) book.id: book,
    };
    final retiredRenames = <String>{};
    var retryBookRenames = const <_BookRename>{};
    if (kind == SyncKind.share) {
      byName.removeWhere((_, book) => whole.gone.contains(book.id));
      _rememberLinkedBookNames([...renameFiles.values, ...pending.values]);
      final applicableDeletes = bookMarks.where((marker) {
        final deletion = _bookDeletes[marker.id];
        // A locally restored notebook is live before its receipt can be published at the end of the pass.
        return deletion?.text != marker.text || _heldNotebookIds.contains(deletion?.localId) ||
            notebook.notebook(deletion!.localId) == null;
      }).toList();
      retryBookRenames = await _applyBookRenames(byName, previous, applicableDeletes, renameFiles, pending, retiredRenames, heldBooks);
      final byId = {for (final book in byName.values) book.id: book};
      cache.updateAll((_, c) => (byId[c.$1.id] ?? c.$1, c.$2));
    }
    final survivingBooks = <String>{};
    final ids = {...cache.keys, ..._items.keys, ...outside.keys};
    // Notes whose id the person took out by hand in this run: never imported as new (see below).
    final held = <String>{};
    for (final id in ids) {
      try {
        if (groupEntries.contains(id)) continue;
        if (_stopped.contains(id)) continue;
        if (whole.gone.contains(cache[id]?.$1.id) || whole.deferred.contains(id)) continue;
        if (open.contains(id)) {
          conflicts.addAll(_conflicts.where((c) => c.entryId == id));
          continue;
        }
        if (unreadableIds.contains(id) && !outside.containsKey(id)) continue;
        final c = cache[id];
        var s = _items[id];
        var f = outside[id];
        if (s?.imp != null && _releasedImports.contains(id)) {
          if (c == null && f == null && reservations.entries.contains(id)) continue;
          if (c != null) {
            f ??= await _readopt(id, s!, c.$1);
            _releasedImports.remove(id);
            if (f == null) {
              // The original no longer exists at its import location.
              _items.remove(id);
              s = null;
            }
          }
        }
        if (c == null && f != null && _liveFromPeer.contains(id)) continue;
        final consumed = _consumed[id];
        if (c != null && consumed != null && marks.contains(id)) {
          final marker = await _entryMarker(id);
          if (marker != null && marker.text == consumed.marker) {
            await _removeMarker(id);
            marks.remove(id);
          } else if (marker != null) {
            _consumed.remove(id);
          }
        }
        if (kind == SyncKind.share && c == null && f != null && consumed != null) {
          final marker = marks.contains(id) ? await folder.readText('$_markerDir/$id.json') : null;
          if (marker == null || (consumed.marker != null && marker != consumed.marker)) {
            // The other device removed its delete marker and wrote a live
            // file. This can be byte-for-byte identical to the consumed file.
            if (marker == null && reservations.entries.contains(id)) {
              final snapshot = await recovery?.heldSyncEntry(id);
              if (snapshot != null) {
                if (reservations.notebooks.contains(snapshot.book.id)) {
                  // An entry restored on a peer does not also restore the
                  // entire local notebook. Keep its live file for that peer.
                  _consumed.remove(id);
                  _liveFromPeer.add(id);
                  continue;
                }
                if (snapshot.expiresAt?.isAfter(_now()) != false) {
                  await recovery!.restoreDeletedBatch(snapshot.batchId);
                  _consumed.remove(id);
                  r.read++;
                  continue;
                } else {
                  // This device's local copy can expire independently. The
                  // peer's returning file is live and can be imported below.
                  await recovery!.purgeDeletedBatch(snapshot.batchId);
                  reservations.entries.remove(id);
                }
              }
            }
            _consumed.remove(id);
          } else if (consumed.hashes.contains(_sha(f.text))) {
            await _consumeSharedDelete(id, f, s, marks, r);
            continue;
          }
        }
        if (c == null && f != null && recovery != null) {
          if (reservations.entries.contains(id)) {
            final snapshot = await recovery.heldSyncEntry(id);
            if (snapshot != null) {
              final before = _docOf(snapshot.book, snapshot.entry);
              final incoming = _parseAs(id, f.text, snapshot.book, when: before.when) ?? f.doc;
              if (s?.base != f.text && _render(incoming) != _render(before)) {
                await _keepHeldEdit(f, incoming, snapshot.book, byName, r,
                  originalTitle: snapshot.entry.title, batchId: snapshot.batchId);
                if (kind != SyncKind.share && s?.imp == null) continue;
              }
              if (kind == SyncKind.share) {
                await _consumeSharedDelete(id, f, s, marks, r, bookDelete: localBookDeletes[id]);
                continue;
              }
              if (s?.imp == null && (s == null || s.base != f.text)) continue;
            }
          } else if (heldBooks.isNotEmpty && !byName.containsKey(f.doc.notebook)) {
            final shared = await _sharedBook(f.doc.notebook);
            final name = f.doc.notebook;
            final mapped = bookMarks.where((m) => m.name == name && _bookDeletes[m.id]?.text == m.text)
                .map((m) => heldBooks[_bookDeletes[m.id]?.localId]).nonNulls.firstOrNull;
            final book = shared == null ? (kind == SyncKind.share ? mapped ?? heldBooks.values.where((n) =>
                n.name == name || _bookAliasNames[n.id]?.contains(name) == true).firstOrNull : null)
                : heldBooks[shared['id']];
            final listing = f.listing;
            final version = shareVersions?[f.path];
            final entryModified = switch (version) {
              [final int at, final int mtime, final int size] when listing?.mtime == mtime && listing?.size == size => at,
              _ => 0,
            };
            if (kind == SyncKind.share && book != null && bookMarks.isNotEmpty &&
                (readShareVersions == null || shareVersions == null || switch (version) {
                  [final int _, final int mtime, final int size] => listing?.mtime != mtime || listing?.size != size,
                  _ => true,
                })) {
              final title = book.private
                  ? 'A private notebook came from another device while a deleted notebook with that name is held'
                  : 'A notebook named ${book.name} came from another device while a deleted notebook with that name is held';
              if (!conflicts.any((c) => c.kind == ConflictKind.heldNotebook && c.title == title)) {
                conflicts.add(SyncConflict(entryId: '', kind: ConflictKind.heldNotebook, title: title, path: f.path));
              }
              continue;
            }
            // A matching name can belong to a new notebook. Only an entry
            // written under the old notebook's own marker can be consumed.
            if (book != null && entryModified > 0 && bookMarks.any((m) =>
                (m.id == book.id || (_bookDeletes[m.id]?.localId == book.id && _bookDeletes[m.id]?.text == m.text)) &&
                (m.name == book.name || _bookDeletes[m.id]?.text == m.text || _bookAliasNames[book.id]?.contains(m.name) == true) &&
                entryModified <= m.at + deleteSkew.inMilliseconds)) {
              await _keepHeldEdit(f, _parseAs(id, f.text, book, when: f.doc.when) ?? f.doc, book, byName, r);
              if (kind == SyncKind.share) await _consumeSharedDelete(id, f, s, marks, r);
              continue;
            }
          }
        }
        if (s != null && s.imp != null) {
          // An imported note moved or renamed outside: it is followed there.
          if (f != null && f.path != s.path) s.path = f.path;
          if (c == null) {
            // Its entry was deleted in Cache: the note stays, without Cache's id, and says `cachesync: off`.
            if (await notebook.entry(id) != null) continue;
            final recoverable = reservations.entries.contains(id);
            await _release(id, s, remember: recoverable);
            if (!recoverable) {
              _items.remove(id);
              _releasedImports.remove(id);
            }
            r.released++;
            continue;
          }
          if (f == null && await _takenOver(id, s)) {
            // The note is there but the person took Cache's id out of it by hand: the same as Stop syncing. The note says
            // `cachesync: off` (so it is not imported again, tag or not), the entry stays in Cache, unsynced. When the note
            // cannot be written, nothing changes and the note is not imported either (no duplicate); the next sync tries again.
            held.add(s.imp == 'block' ? '${s.path}\u0000${lsBlockKey(s.base.split('\n').first)}' : s.path);
            try {
              await _markOff(s);
            } catch (e) {
              _logError('Notebook sync: could not mark a note', error: e, detail: s.path);
              continue;
            }
            _items.remove(id);
            _stopped.add(id);
            continue;
          }
        }
        final cacheChanged = c != null && (s == null || c.$2.rev != s.rev);
        final fileChanged = kind != SyncKind.logseqExport && f != null && s != null && f.text != s.base;
        final missing = kind != SyncKind.logseqExport && f == null && s != null;
        if (marks.contains(id)) {
          // A delete marker is a delete made in Cache on some device. The marker and the file's removal are separate files and
          // can arrive in either order, so a marker with the entry here and nothing changed is the pending delete, file there or not.
          // Only an edit that raced the delete (here or in the file) keeps the entry; the marker is then removed (the file wins).
          // An edit already written out here (a phone's own pass runs right after the save, offline too) looks unchanged since the
          // last sync: the later action wins, by this device's change time against the marker's (near-ties keep the entry). A kept
          // entry is written out again below (its file is missing, or it is there and travels back) and its notebook stays.
          final marker = entryMarks[id];
          final home = c?.$1;
          final incomingName = f?.doc.notebook;
          final sameNotebook = home != null && incomingName != null && (incomingName == home.name ||
              incomingName == previous[home.id] || _bookAliasNames[home.id]?.contains(incomingName) == true);
          if (c != null && s != null && !cacheChanged && marker != null && _deleteIsLater(marker, s) &&
              (!fileChanged || (sameNotebook && _onlyNotebookNameChanged(s.base, f.text)))) {
            if (awaitingBookMarkers.contains(id)) continue;
            if (await folder.readText('$_markerDir/$id.json') != marker.text) continue;
            await _holdIncoming(recovery, id, IncomingNotebookDeleteKind.entry,
              _deleteWriter(listedEntryMarks[id]!, shareVersions, markerWriters), r, expectedEntries: {id: c.$2.rev});
            _items.remove(id);
            _consumed[id] = (marker: marker.text, hashes: {_sha(s.base)});
            await _save();
            if (f != null) {
              await _consumeSharedDelete(id, f, s, marks, r);
            } else {
              r.deleted++;
            }
            r.removedHere++;
            continue;
          }
          // Not in the store and the file is there: written again after the delete (no record, or changed against it): read back.
          if (c != null || (f != null && (s == null || fileChanged) && await notebook.entry(id) == null)) {
            await _removeMarker(id);
            marks.remove(id);
            if (c != null) survivingBooks.add(c.$1.id);
          }
        }
        if (c != null) {
          final doc = _docOf(c.$1, c.$2);
          final text = _renderFor(id, doc);
          if (s == null && f == null) {
            _items[id] = _Item(await _write(id, doc, c.$1, text), text, c.$2.rev, ch: _now().millisecondsSinceEpoch);
            r.written++;
          } else if (s == null && f != null) {
            // Both have it and Cache has no record (a folder connected again, or a second device joining).
            if (f.text != text) {
              final m = merge3('', text, f.text);
              if (m.clean) {
                _items[id] = _Item(await _write(id, doc, c.$1, text), text, c.$2.rev);
                r.written++;
              } else {
                await _keepBoth(id, doc, text, f, c.$1, c.$2.rev, byName, r);
              }
            } else {
              _items[id] = _Item(f.path, f.text, c.$2.rev);
            }
          } else if (missing) {
            // Cache is the source of truth, so its file or block is written back and the entry stays (a share: a file missing
            // never deletes; only a marker does, above).
            _rec(id, await _write(id, doc, c.$1, text), text, c.$2.rev, extra: s.extra, local: cacheChanged);
            r.written++;
          } else if (cacheChanged && !fileChanged) {
            _rec(id, await _write(id, doc, c.$1, text), text, c.$2.rev, extra: s?.extra ?? const [], local: true);
            r.written++;
          } else if (!cacheChanged && fileChanged) {
            final saved = await _apply(id, f.doc, byName, text: f.text);
            _rec(id, f.path, f.text, saved.rev);
            r.read++;
          } else if (kind == SyncKind.share && !cacheChanged && !fileChanged && f != null && f.doc.notebook != c.$1.name) {
            // The notebook was renamed here: its entries' files say so too, so the rename travels with the notebook's synced data.
            _rec(id, await _write(id, doc, c.$1, text), text, c.$2.rev, extra: s?.extra ?? const []);
            r.written++;
          } else if (kind == SyncKind.share && !cacheChanged && !fileChanged && f != null && await _photoArrived(f.doc, c.$2)) {
            // The text came first and a photo file arrived after it (a share folder fills file by file): the entry's text has not
            // changed, so it is read again here for the photo. Recorded at the rev it now has, so it is not sent back as an edit.
            final saved = await _apply(id, f.doc, byName, text: f.text);
            _rec(id, f.path, f.text, saved.rev);
            r.read++;
          } else if (cacheChanged && fileChanged) {
            final m = merge3(s.base, text, f.text);
            if (m.clean) {
              final mergedDoc = _parseAs(id, m.text, c.$1, when: doc.when);
              if (mergedDoc == null) {
                await _keepBoth(id, doc, text, f, c.$1, c.$2.rev, byName, r);
                continue;
              }
              final saved = await _apply(id, mergedDoc, byName);
              final path = await _write(id, mergedDoc, c.$1, m.text);
              _rec(id, path, m.text, saved.rev, local: true);
              r.merged.add(doc.title ?? doc.when);
            } else {
              await _keepBoth(id, doc, text, f, c.$1, c.$2.rev, byName, r);
            }
          }
        } else if (s != null) {
          // Not read is not deleted, and not included here is not deleted: an entry that is still in the store was left out of the
          // read, or is one this device does not send (a draft, or private and not switched on here: another device may have it
          // switched on), so nothing is removed or written for it this round. Only an entry gone from the store is deleted.
          final stored = await notebook.entry(id);
          final home = stored == null ? null : notebook.notebook(stored.notebookId);
          if (stored != null && home != null) continue;
          if (f == null || kind == SyncKind.logseqExport) {
            // Gone from Cache: gone from the folder too (unless only the folder had it, already gone).
            if (f == null && kind != SyncKind.logseqExport) {
              if (localBookDeletes[id] case final book? when !marks.contains(id)) {
                await _writeDeleteMarker(id, book);
              }
              _items.remove(id);
            } else {
              await _deleteOutside(id, bookDelete: localBookDeletes[id]);
              _items.remove(id);
              r.deleted++;
            }
          } else if (!fileChanged) {
            await _deleteOutside(id, bookDelete: localBookDeletes[id]);
            _items.remove(id);
            r.deleted++;
          } else {
            // Deleted in Cache but changed in the folder: the file wins (an edit outside is newer intent).
            final saved = await _apply(id, f.doc, byName, text: f.text);
            _rec(id, f.path, f.text, saved.rev);
            r.read++;
          }
        } else if (f != null && !_ownFilesOnly) {
          // A file or block with an id Cache does not know: read as that entry (notebook sync only; in Obsidian and Logseq a
          // file Cache has no record of is not Cache's).
          final saved = await _apply(id, f.doc, byName, text: f.text);
          _rec(id, f.path, f.text, saved.rev);
          r.read++;
          r.arrived++;
        }
      } catch (e) {
        r.failed++;
        final local = cache[id];
        final sensitive = reservations.entries.contains(id) || _releasedImports.contains(id) ||
            local?.$1.private == true || local?.$2.private == true || outside[id]?.doc.private == true;
        _logError('Notebook sync: could not process an entry', error: sensitive ? e.runtimeType : e,
            detail: sensitive ? null : outside[id]?.path);
      }
    }
    // Notes the person made with the import tag and no id: imported once, and Cache's id written into them.
    for (final u in candidates) {
      if (held.contains(u.kind == 'block' ? '${u.path}\u0000${lsBlockKey(u.text.split('\n').first)}' : u.path)) continue;
      try {
        await _import(u, byName, r);
      } catch (e) {
        r.failed++;
        _logError('Notebook sync: could not import a tagged note', error: e, detail: u.path);
      }
    }
    // New notes and blocks written outside (no id yet): read as new entries, and the id written into them (notebook sync only;
    // Obsidian and Logseq notes the person made are left alone).
    for (final u in _ownFilesOnly ? const <_Unit>[] : newOutside) {
      try {
        if (u.origId != null) {
          if (groupEntries.contains(u.origId)) continue;
          await _conflictCopy(u, byName, r);
          continue;
        }
        final id = _newId();
        final saved = await _apply(id, u.doc, byName, text: u.text);
        final book = notebook.notebook(saved.notebookId) ?? byName[u.doc.notebook]!;
        final doc = _docOf(book, saved);
        final text = _render(doc);
        if (_logseq) {
          final cur = await folder.readText(u.path) ?? '';
          final i = cur.indexOf(u.text);
          if (i >= 0) await folder.writeText(u.path, cur.replaceRange(i, i + u.text.length, text));
          _items[id] = _Item(u.path, text, saved.rev, extra: doc.extra);
        } else {
          _items[id] = _Item(u.path, text, saved.rev, extra: doc.extra);
          await folder.writeText(u.path, text);
        }
        r.read++;
      } catch (e) {
        r.failed++;
        _logError('Notebook sync: could not import a file', error: e, detail: u.path);
      }
    }
    _conflicts = conflicts;
    r.conflicts = conflicts.where((c) => c.kind != ConflictKind.heldNotebook).length;
    if (kind == SyncKind.share) {
      final activeDeletes = [...bookMarks];
      for (final marker in bookMarks) {
        final home = homes[marker.id];
        if (home == null || whole.gone.contains(home.id) || _bookDeletes[marker.id]?.text == marker.text) continue;
        final entries = await notebook.entries(home.id);
        if (entries.isEmpty || (!survivingBooks.contains(home.id) && !entries.any((entry) => (_items[entry.id]?.ch ?? 0) > marker.at))) continue;
        // A surviving entry edit supersedes the whole delete and lets later renames travel.
        if (await folder.readText(marker.file.path) != marker.text) continue;
        // With no name or timestamp, older readers also ignore this as a delete.
        await folder.writeText(marker.file.path, jsonEncode({'superseded': bookMarkerVersions[marker.id]}));
        activeDeletes.remove(marker);
      }
      await _publishBookRestores([
        for (final marker in activeDeletes) (link: (id: marker.id, version: bookMarkerVersions[marker.id]!), text: marker.text),
        ...bookMarkers.superseded,
      ], byName.values.toList(), _heldNotebookIds, marks, receiptIds);
      await _writeBookRenames(pending, renameFiles, linked, sharedEntries, activeDeletes, retryBookRenames, retiredRenames,
        receiptIds, reservationsRead: reservationsRead);
      if (reservationsRead) _pruneBookDeletes(notebook.notebooks.map((n) => n.id).toSet(), _heldNotebookIds);
    }
    if (!_logseq) await _writeBooks(kind == SyncKind.share ? byName.values : books);
    if (kind == SyncKind.share && recovery != null && reservations.sharedPhotos.isNotEmpty) {
      await _purgeSharedPhotos(recovery, reservations.sharedPhotos, {...localPhotos, ...reservations.attachments}, r);
    }
    await _save();
    return r;
  }

  Future<void> _purgeSharedPhotos(NotebookRecovery recovery, Map<String, String> photos, Set<String> local, SyncReport report) async {
    final liveLinks = <String>{};
    final link = RegExp(r'cache-([a-zA-Z0-9-]+)\.jpg');
    for (final file in await folder.list('')) {
      if (!file.path.endsWith('.md')) continue;
      final text = await folder.readText(file.path);
      if (text == null) return;
      liveLinks.addAll(link.allMatches(text).map((match) => match[1]!));
    }
    for (final photo in photos.entries) {
      try {
        if (local.contains(photo.key) || liveLinks.contains(photo.key)) continue;
        final path = '$_attachments/cache-${photo.key}.jpg';
        if (await folder.exists(path)) {
          // If the marker was cleared, its restored note may still be on the way.
          if (!await folder.exists('$_markerDir/${photo.value}.json')) continue;
          await folder.delete(path);
        }
        await recovery.recoveryCall('recovery_ack_shared_photo', {'id': photo.key});
      } catch (error) {
        report.failed++;
        _logError('Notebook sync: could not remove an expired photo', error: error);
      }
    }
  }

  /// `.cache/notebooks.json`: each notebook's definition, so a device that does not have it yet makes it the same way.
  Future<void> _writeBooks(Iterable<Notebook> books) async {
    final list = [for (final n in books) if (_bookIncluded(n)) _bookJson(n)];
    final text = '${const JsonEncoder.withIndent(' ').convert({'format': 'cache-notebooks', 'version': 1, 'notebooks': list})}\n';
    if (await folder.readText(_booksFile) != text) await folder.writeText(_booksFile, text);
  }

  Map<String, dynamic> _bookJson(Notebook n) => {
        'id': n.id, 'template': n.template, 'def': n.def.toJson(), 'private': n.private, 'map': n.map,
        if (n.templateRef != null) 'template_ref': n.templateRef,
        if (n.savedPlaces) 'saved_places': true, 'props': _fieldProps(n),
      };

  static String _sha(String s) => sha256.convert(utf8.encode(s)).toString();

  /// An id shaped like [_newId]'s, from [a] and [b] alone: the same on every device.
  static String _derivedId(String a, String b, {String variant = 'a'}) {
    final h = _sha('$a\n$b');
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-4${h.substring(13, 16)}-$variant${h.substring(17, 20)}-${h.substring(20, 32)}';
  }

  Future<void> _keepHeldEdit(_Unit file, EntryDoc doc, Notebook original, Map<String, Notebook> byName, SyncReport report,
      {String? originalTitle, String? batchId}) async {
    final idKey = batchId == null ? doc.id : '${doc.id}/$batchId';
    final copyId = _derivedId(idKey, file.text, variant: '9');
    if (await notebook.entry(copyId) != null) return;
    final title = originalTitle ?? (batchId == null ? doc.title : null);
    final label = title == null || title.trim().isEmpty ? 'Edit to a deleted entry' : 'Edit to a deleted entry: $title';
    var book = notebook.notebook(original.id);
    if (book == null) {
      final base = '${String.fromCharCodes(original.name.runes.take(50))} (sync edits)';
      List<Map<String, dynamic>> portableFields(Notebook n) => [
        for (final f in n.def.fields) {...f.toTemplate(), if (f.hidden) 'hidden': true},
      ];
      final fields = portableFields(original);
      bool matches(Notebook? other) => other != null && other.private && other.template == original.template &&
          jsonEncode(portableFields(other)) == jsonEncode(fields);
      var name = base;
      var suffix = 2;
      while (!matches(byName[name]) && notebook.nameTaken(name)) {
        name = '$base ${suffix++}';
      }
      book = byName[name] ?? await notebook.saveNotebook(
        template: original.template,
        def: original.def.copyWith(name: name, fields: [for (final field in fields) LogField.fromJson(field)!]),
        private: true,
        map: false,
      );
      byName[book.name] = book;
      final originalProps = _fieldProps(original);
      final draftProps = _fieldProps(book);
      for (var i = 0; i < book.def.fields.length && i < original.def.fields.length; i++) {
        final name = originalProps[original.def.fields[i].fid];
        final fid = book.def.fields[i].fid;
        if (name != null && fid != null) draftProps[fid] = name;
      }
    }
    await _makeCopy(copyId, doc, byName, report, draftIn: book, copyTitle: String.fromCharCodes(label.runes.take(200)), batchId: batchId);
    report.keptDeletedEdits.add(label);
  }

  Future<bool> _copyIncomingPhoto(String from, String to, {bool preferIncoming = false}) async {
    if (!preferIncoming && await notebook.copyPhoto(from, to)) return true;
    final bytes = await folder.readBytes('$_attachments/cache-$from.jpg');
    if (bytes != null) {
      await storePhotoBytes(to, bytes);
      if (await notebook.photoBytes(to) != null) return true;
    }
    return preferIncoming && await notebook.copyPhoto(from, to);
  }

  /// Both sides changed entry [id] in the same words ([doc] and [text] are this device's, [f] the folder's). The version whose
  /// text hashes lower stays on the entry, the same on every device; the other is kept as a new entry in the same notebook (its
  /// id comes from the entry's id and its text, so every device makes the same one). The person is told, not asked.
  Future<void> _keepBoth(String id, EntryDoc doc, String text, _Unit f, Notebook book, int rev, Map<String, Notebook> byName, SyncReport r) async {
    final keepFile = _sha(f.text).compareTo(_sha(text)) < 0;
    // The copy first: the version kept on the entry may drop photos this version still needs to copy.
    await _makeCopy(_derivedId(id, keepFile ? text : f.text), keepFile ? doc : f.doc, byName, r);
    if (keepFile) {
      final saved = await _apply(id, f.doc, byName, text: f.text);
      _rec(id, f.path, f.text, saved.rev);
    } else {
      final old = _items[id];
      if (old == null) _rec(id, f.path, f.text, rev);
      _rec(id, await _write(id, doc, book, text), text, rev, extra: old?.extra ?? const []);
    }
    r.keptAsTwo.add(doc.title ?? doc.when);
  }

  /// A second file with entry [u].origId's id (the share file sync's "(conflict, ...)" copy), after the entry itself was
  /// settled this pass. The same rule as [_keepBoth], so every device ends the same: of the two texts the one that hashes
  /// lower stays on the entry, the other is the new entry "<title> (other version)", whose id comes from the entry's id and its
  /// text alone (so it is made once, whichever way a device reaches it). The conflict file becomes the copy's file; when it
  /// only repeats a text the entry holds, or the copy exists already, it is removed.
  Future<void> _conflictCopy(_Unit u, Map<String, Notebook> byName, SyncReport r) async {
    final id = u.origId!;
    final held = _items[id];
    final e = await notebook.entry(id);
    final book = e == null ? null : notebook.notebook(e.notebookId);
    if (held == null || e == null || book == null) return; // left alone until the entry is known here
    if (u.text == held.base) {
      await folder.delete(u.path);
      return;
    }
    Future<bool> made(String cid) async => _items.containsKey(cid) || await notebook.entry(cid) != null;
    if (_sha(held.base).compareTo(_sha(u.text)) < 0) {
      final cid = _derivedId(id, u.text);
      if (await made(cid)) {
        await folder.delete(u.path);
        return;
      }
      await _makeCopy(cid, u.doc, byName, r, at: u.path);
    } else {
      // The conflict file's text hashes lower: it takes the entry, and the text the entry held is kept as the copy.
      final cid = _derivedId(id, held.base);
      if (!await made(cid)) {
        await _makeCopy(cid, _docOf(book, e), byName, r, at: u.path);
      } else {
        await folder.delete(u.path);
      }
      final saved = await _apply(id, u.doc, byName, text: u.text);
      await folder.writeText(held.path, u.text);
      _rec(id, held.path, u.text, saved.rev, extra: held.extra);
    }
    r.keptAsTwo.add(u.doc.title ?? u.doc.when);
    r.read++;
  }

  /// [d] as a new entry [copyId] in its notebook: titled "<title> (other version)", with its own copies of its photos.
  Future<void> _makeCopy(String copyId, EntryDoc d, Map<String, Notebook> byName, SyncReport r,
      {String? at, Notebook? draftIn, String? copyTitle, String? batchId}) async {
    if (_items.containsKey(copyId) || await notebook.entry(copyId) != null) return;
    final missingBefore = r.photosLeftOut;
    // A photo belongs to one entry (deleting an entry deletes its photos' files), so the copy gets its own under a new id.
    Future<String?> own(String pid) async {
      final to = _derivedId(pid, copyId, variant: '8');
      if (await _copyIncomingPhoto(pid, to, preferIncoming: draftIn != null)) return to;
      r.photosLeftOut++;
      return null;
    }

    final fields = <String, Object?>{};
    for (final e in d.fields.entries) {
      final v = e.value;
      fields[e.key] = v is List ? [for (final x in v) if (x is String) ?await own(x)] : v;
    }
    final named = (d.title ?? '').trim().isEmpty ? null : '${d.title!.trim()} (other version)';
    final copy = EntryDoc(
      id: copyId,
      notebook: d.notebook,
      when: d.when,
      title: copyTitle ?? named,
      body: d.body,
      place: d.place,
      photos: [for (final p in d.photos) ?await own(p)],
      fields: fields,
      private: d.private,
      extra: d.extra,
      props: d.props,
      template: d.template,
    );
    final saved = await _apply(copyId, copy, byName, draftIn: draftIn, syncEdit: batchId == null ? null : (
      entryId: d.id,
      batchId: batchId,
      title: (d.title ?? '').trim().isEmpty ? null : String.fromCharCodes(d.title!.trim().runes.take(200)),
      fullContent: _items[d.id]?.imp == null,
      completePhotos: r.photosLeftOut == missingBefore,
    ));
    if (draftIn != null) {
      _items.remove(copyId);
      return;
    }
    final book = notebook.notebook(saved.notebookId) ?? byName[d.notebook]!;
    final out = _docOf(book, saved);
    final text = _render(out);
    final extra = _items[copyId]?.extra ?? const <String>[];
    // _apply recorded it with no place yet: it is written as a new file or block.
    _items.remove(copyId);
    // A conflict copy's own file is taken over (it carries the new id now), as notes written outside are.
    if (at != null) _items[copyId] = _Item(at, '', saved.rev);
    final path = await _write(copyId, out, book, text);
    _items[copyId] = _Item(path, text, saved.rev, extra: extra);
  }

  String _newId() {
    final rnd = DateTime.now().microsecondsSinceEpoch.toRadixString(16).padLeft(12, '0');
    final h = (rnd + rnd.split('').reversed.join() + rnd).substring(0, 32);
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-4${h.substring(13, 16)}-a${h.substring(17, 20)}-${h.substring(20, 32)}';
  }

  /// The person's decision on a question. Removed outside: [keepCache] writes it again, else deletes it here. Unreadable:
  /// [keepCache] = ignore the file from now on.
  Future<String?> resolve(SyncConflict c, {required bool keepCache}) async {
    await _load();
    await notebook.reload();
    final e = c.entryId.isEmpty ? null : await notebook.entry(c.entryId);
    final book = e == null ? null : notebook.notebook(e.notebookId);
    String? deleted;
    switch (c.kind) {
      case ConflictKind.heldNotebook:
        _conflicts.removeWhere((item) => item.kind == c.kind && item.path == c.path);
        await _save();
        return null;
      case ConflictKind.unreadable:
        _ignored.add(c.path);
      case ConflictKind.removedOutside:
        if (keepCache && e != null && book != null) {
          final doc = _docOf(book, e);
          final text = _render(doc);
          _items.remove(c.entryId);
          _items[c.entryId] = _Item(await _write(c.entryId, doc, book, text), text, e.rev);
        } else {
          if (e != null) {
            final store = notebook;
            if (store is NotebookRecovery) {
              deleted = (await (store as NotebookRecovery).deleteEntryToBatch(c.entryId)).id;
            } else {
              await store.deleteEntry(c.entryId);
            }
          }
          _items.remove(c.entryId);
        }
    }
    _conflicts = [for (final x in _conflicts) if (!(x.entryId == c.entryId && x.path == c.path && x.kind == c.kind)) x];
    await _save();
    return deleted;
  }

  // ---- import by tag ----

  /// The notebook a tagged note goes to: the one `#cachesync/<name>` names (by name or as a slug, `camping-trip` is "Camping
  /// trip"), made when there is none; the plain tag's is the Journal (Cache's default notebook), else "Notes".
  Future<Notebook> _importBook(String? name, Map<String, Notebook> byName) async {
    if (name == null) {
      final j = notebook.journal;
      if (j != null) return j;
      name = kImportFallbackNotebook;
    }
    final want = tagSlug(name);
    final have = byName.values.where((n) => !n.isPlaces && (n.name.toLowerCase() == name!.toLowerCase() || tagSlug(n.name) == want)).firstOrNull;
    if (have != null) return have;
    final shown = name.replaceAll(RegExp(r'[-_]+'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    final made = await notebook.saveNotebook(template: 'notes', def: NotebookDef(name: shown.isEmpty ? name : shown, fields: const [], sort: NotebookSort.recent));
    byName[made.name] = made;
    return made;
  }

  static final Random _rnd = Random.secure();

  String _freshId() {
    String hex(int n) => [for (var i = 0; i < n; i++) _rnd.nextInt(16).toRadixString(16)].join();
    return '${hex(8)}-${hex(4)}-4${hex(3)}-a${hex(3)}-${hex(12)}';
  }

  /// Imports one tagged note: Cache's id goes into the note first (nothing else in it changes), then the entry is made; when
  /// the id cannot be written (a read-only folder) nothing is made, and when the entry cannot be made the note is put back.
  Future<void> _import(_Cand u, Map<String, Notebook> byName, SyncReport r) async {
    final cur = await folder.readText(u.path);
    if (cur == null) return;
    final id = _freshId();
    final now = _nowWall;
    final String newText;
    final String unitText;
    final String w0;
    var uk = const <String>[];
    var ht = false;
    EntryDoc? doc;
    late final Notebook book;
    switch (u.kind) {
      case 'note':
        if (cur != u.text || obsidianSyncOff(cur)) return; // changed while syncing: the next sync
        final t = withCacheId(cur, id);
        final probe = parseObsidian(cur, fallbackId: '', fallbackNotebook: '', fieldProps: const {}, fallbackWhen: now);
        if (t == null || probe == null) return;
        book = await _importBook(u.notebook, byName);
        // The note's own properties stay its own; only a text `title` becomes the entry's title (Cache keeps it up to date).
        final fm = splitFrontMatter(cur);
        uk = [
          for (final (k, lines) in fm?.props ?? const <(String, List<String>)>[])
            if (k != 'cache_id' && !(k == 'title' && propValue(lines) is String)) k,
        ];
        ht = fm?.props.any((p) => p.$1 == 'title') ?? false;
        // The note's own date and time when it gives them as Obsidian writes them, else now.
        w0 = RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d$').hasMatch(probe.when) && DateTime.tryParse(probe.when) != null ? probe.when : now;
        newText = t;
        unitText = t;
        doc = parseObsidian(t, fallbackId: id, fallbackNotebook: book.name, fieldProps: _propTypes(book), fallbackWhen: w0, userKeys: uk.toSet(), fallbackTitle: _baseName(u.path));
      case 'page':
        if (cur != u.text || lsSyncOff(lsProps(splitPage(cur).head.split('\n')))) return;
        book = await _importBook(u.notebook, byName);
        w0 = now;
        newText = 'cache-id:: $id\n$cur';
        unitText = newText;
        doc = parseLsPage(newText, pageTitle: lsPageTitle(u.path), when: w0, notebook: book.name);
      default:
        final at = cur.indexOf(u.text);
        if (at < 0) return;
        book = await _importBook(u.notebook, byName);
        final day = dayOfJournal(u.path.split('/').last, format: _format);
        w0 = day == null ? now : '$day${now.substring(10)}';
        unitText = lsBlockWithId(lsBlockOf(u.text), id);
        newText = cur.replaceRange(at, at + u.text.length, unitText);
        doc = parseLsBlock(lsBlockOf(unitText), when: w0, notebook: book.name);
    }
    if (doc == null) return;
    doc = EntryDoc(
        id: id, notebook: book.name, when: doc.when, title: doc.title, body: doc.body, place: doc.place, photos: doc.photos, fields: doc.fields, private: u.private, extra: doc.extra);
    try {
      await folder.writeText(u.path, newText);
    } catch (e) {
      _logError('Notebook sync: could not import a note', error: e, detail: u.path);
      r.notAdded++;
      return;
    }
    _items[id] = _Item(u.path, unitText, 0, extra: doc.extra, imp: u.kind, w0: w0, uk: uk, ht: ht);
    String? savedId;
    try {
      final saved = await _apply(id, doc, byName);
      savedId = saved.id;
      _items[id] = _Item(u.path, unitText, saved.rev, extra: _items[id]?.extra ?? doc.extra, imp: u.kind, w0: w0, uk: uk, ht: ht);
    } catch (e) {
      _items.remove(id);
      try {
        if (await folder.readText(u.path) == newText) await folder.writeText(u.path, cur);
      } catch (_) {}
      _logError('Notebook sync: could not import a note', error: e, detail: u.path);
      r.notAdded++;
      return;
    }
    r.imported.add((doc.title ?? '').trim().isEmpty ? _baseName(u.path) : doc.title!.trim());
    r.importedBooks.add(book.id);
    r.importedIds.add(savedId);
    await _save();
  }

  /// The note or block that holds Cache's id [id] now: where it was, else found by its id (moved since).
  Future<String?> _pathOf(String id, _Item s) async {
    bool has(String t) => s.imp == 'note' ? parseObsidian(t, fallbackId: '', fallbackNotebook: '', fieldProps: const {})?.id == id : (s.imp == 'page' ? lsPageId(t) == id : splitPage(t).blocks.any((b) => b.cacheId == id));
    final at = await folder.readText(s.path);
    if (at != null && has(at)) return s.path;
    for (final dir in s.imp == 'note' ? [''] : [_journals, 'pages']) {
      for (final f in await folder.list(dir)) {
        if (!f.path.endsWith('.md')) continue;
        final t = await folder.readText(f.path);
        if (t != null && t.contains(id) && has(t)) return f.path;
      }
    }
    return null;
  }

  /// Takes Cache's id out of imported note [id] and writes `cachesync: off` in its place; its text and the file stay.
  Future<void> _release(String id, _Item s, {bool remember = false}) async {
    final path = await _pathOf(id, s);
    final cur = path == null ? null : await folder.readText(path);
    if (remember) {
      if (path != null) s.path = path;
      if (cur != null && s.imp == 'block') {
        final blocks = splitPage(cur).blocks;
        final index = blocks.indexWhere((block) => block.cacheId == id);
        if (index >= 0) s.releasedAround = _aroundBlock(blocks, index);
      }
      _releasedImports.add(id);
      await _save();
    }
    if (path == null || cur == null) return;
    final String? next;
    String? releasedText;
    switch (s.imp) {
      case 'note':
        next = releasedObsidian(cur);
        releasedText = next;
      case 'page':
        next = lsPageReleased(cur);
        releasedText = next;
      default:
        final p = splitPage(cur);
        final blocks = <String>[];
        for (final b in p.blocks) {
          if (b.cacheId == id) {
            releasedText = lsBlockReleased(b);
            blocks.add(releasedText);
          } else {
            blocks.add(b.text);
          }
        }
        next = p.head + blocks.join();
    }
    if (next != null && next != cur) {
      await folder.writeText(path, next);
      if (remember) {
        if (releasedText != null) s.releaseHash = _sha(_releaseComparable(releasedText, s.imp!));
        await _save();
      }
    }
  }

  ({String? before, String? after}) _aroundBlock(List<LsBlock> blocks, int index) {
    String? key(int i) => i < 0 || i >= blocks.length ? null : lsBlockKey(blocks[i].lines.first);
    return (before: key(index - 1), after: key(index + 1));
  }

  /// Reverse release at the recorded location. Use the note's current text so
  /// normal sync can reconcile edits made while it was released.
  Future<_Unit?> _readopt(String id, _Item item, Notebook book) async {
    final cur = await folder.readText(item.path);
    if (cur == null) return null;
    String? unit;
    String? next;
    switch (item.imp) {
      case 'note':
        if (item.releaseHash != null && _sha(_releaseComparable(cur, 'note')) != item.releaseHash) return null;
        next = unit = readoptObsidian(cur, id);
      case 'page':
        if (item.releaseHash != null && _sha(_releaseComparable(cur, 'page')) != item.releaseHash) return null;
        next = unit = readoptLsPage(cur, id);
      case 'block':
        final page = splitPage(cur);
        final key = lsBlockKey(item.base.split('\n').first);
        bool released(LsBlock b) => b.cacheId == null && lsSyncOff(lsBlockProps(b));
        var candidates = page.blocks.where((b) => released(b) && lsBlockKey(b.lines.first) == key).toList();
        if (candidates.isEmpty && item.releasedAround != null) {
          // A changed first line can still be matched between its neighbors.
          candidates = [
            for (var i = 0; i < page.blocks.length; i++)
              if (released(page.blocks[i]) && _aroundBlock(page.blocks, i) == item.releasedAround) page.blocks[i],
          ];
        }
        if (candidates.isEmpty) return null;
        final old = lsBlockReleased(lsBlockOf(item.base));
        final exact = candidates.where((b) => b.text == old).toList();
        final matches = exact.isEmpty ? candidates : exact;
        if (matches.length != 1) return null;
        final block = matches.single;
        if (item.releaseHash != null && _sha(_releaseComparable(block.text, 'block')) != item.releaseHash) return null;
        unit = readoptLsBlock(block, id);
        next = page.head + [for (final b in page.blocks) identical(b, block) ? unit : b.text].join();
    }
    if (unit == null || next == null) return null;
    final doc = _parseAs(id, unit, book, when: item.w0 ?? _nowWall);
    if (doc == null) throw const FileSystemException('Could not read the released note');
    await folder.writeText(item.path, next);
    return _Unit(item.path, unit, doc);
  }

  String _releaseComparable(String text, String kind) {
    if (kind == 'note') {
      final t = text.replaceAll('\r\n', '\n');
      final end = t.indexOf('\n---', 3);
      if (end < 0) return t;
      final properties = t.substring(0, end + 1).replaceFirst(
          RegExp(r'^[ \t]*cachesync:[ \t]*off[ \t]*\n', multiLine: true, caseSensitive: false), '');
      return properties + t.substring(end + 1);
    }
    final off = RegExp(r'^[ \t]*cachesync::[ \t]*off[ \t]*\r?\n', multiLine: true, caseSensitive: false);
    if (kind == 'page') {
      final page = splitPage(text);
      return page.head.replaceFirst(off, '') + page.blocks.map((block) => block.text).join();
    }
    return text.replaceFirst(off, '');
  }

  /// An imported note that is still there without Cache's id (the person took it out): a file or page at its place, a block
  /// with the same first line (tags aside) on its page.
  Future<bool> _takenOver(String id, _Item s) async {
    final cur = await folder.readText(s.path);
    if (cur == null) return false;
    if (s.imp != 'block') return true;
    final key = lsBlockKey(s.base.split('\n').first);
    return splitPage(cur).blocks.any((b) => b.cacheId == null && lsBlockKey(b.lines.first) == key);
  }

  /// Writes `cachesync: off` into a note the person took Cache's id out of (its text and tags stay as they are).
  Future<void> _markOff(_Item s) async {
    final cur = await folder.readText(s.path);
    if (cur == null) return;
    final String? next;
    switch (s.imp) {
      case 'note':
        next = obsidianWithOff(cur);
      case 'page':
        next = lsPageWithOff(cur);
      default:
        final key = lsBlockKey(s.base.split('\n').first);
        final p = splitPage(cur);
        final at = p.blocks.indexWhere((b) => b.cacheId == null && lsBlockKey(b.lines.first) == key);
        next = at < 0 ? null : p.head + [for (var i = 0; i < p.blocks.length; i++) i == at ? lsBlockWithOff(p.blocks[i]) : p.blocks[i].text].join();
    }
    if (next != null && next != cur) await folder.writeText(s.path, next);
  }

  /// "Stop syncing this note" (an imported note): Cache's id goes out of the note, `cachesync: off` takes its place, and the
  /// entry stays in Cache as an entry of its own; neither changes the other again. False when the folder cannot be reached
  /// (nothing is changed).
  Future<bool> stopSyncing(String id) async {
    await _load();
    final s = _items[id];
    if (s == null || s.imp == null) return true;
    if (!await folder.reachable()) return false;
    await _release(id, s);
    _items.remove(id);
    _releasedImports.remove(id);
    _stopped.add(id);
    _conflicts = [for (final c in _conflicts) if (c.entryId != id) c];
    await _save();
    return true;
  }

  /// What a connection's record says of the entries: the ones imported by their tag and syncing, and the ones that stopped.
  static Future<({Set<String> imported, Set<String> stopped})> links(File stateFile) async {
    try {
      if (!await stateFile.exists()) return (imported: <String>{}, stopped: <String>{});
      final j = jsonDecode(await stateFile.readAsString()) as Map;
      return (
        imported: {for (final e in (j['items'] as Map? ?? const {}).entries) if ((e.value as Map)['imp'] != null) '${e.key}'},
        stopped: {for (final x in (j['stopped'] as List? ?? const [])) '$x'},
      );
    } catch (_) {
      return (imported: <String>{}, stopped: <String>{});
    }
  }

  /// Drops the record of what was synced (the folder was disconnected): the next connection starts fresh.
  Future<void> forget() async {
    try {
      if (await stateFile.exists()) await stateFile.delete();
    } catch (_) {}
  }
}

/// What a notebook's files say about its template (`cache_template`): its template ref when it was made from a starter log or a
/// built-in template, else null. The Places template is left out (see NotebookSyncCore._builtIn).
String? templateKeyOf(Notebook n) {
  final r = n.templateRef;
  if (r == null || !RegExp(r'^(starters|templates)/.+@\d+$').hasMatch(r) || r.startsWith('templates/places@')) return null;
  return r;
}
