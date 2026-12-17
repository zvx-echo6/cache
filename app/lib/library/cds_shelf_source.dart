import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import '../app_fs.dart';

import '../browse/web/build_api.dart' show BuildBook;
import '../browse/web/build_compression.dart' show compressionOutcomeWords;
import '../browse/web/device_files.dart';
import '../sharing/settings_sync.dart' show kBookshelvesDir;
import '../sharing/share_rules.dart' show isOwnLibraryFolderName;
import '../sources/libraries_state.dart';
import 'cds.dart';
import 'library_device.dart';
import 'shelf_server.dart';
import 'shelf_source.dart';
import 'shelves_calls.dart';

/// The library's catalogue of books (written by cache-build library and kept at the library's root on install): `doc_id`, `version`,
/// `title`, `source_blake3`, `pieces`, `pages`.
const String kDocumentsFile = 'documents.tsv';

/// The book's packs and lists were deleted, but at least one local PDF could not be unlinked.
class PdfCopyNotRemoved implements Exception {
  PdfCopyNotRemoved(Iterable<String> paths) : paths = List.unmodifiable(paths);

  final List<String> paths;

  @override
  String toString() => 'One or more PDF copies could not be removed: ${paths.join(', ')}';
}

/// A library's folder of old per-device logs and its seed log (`log/*.jsonl`).
const String kLogDir = 'log';

/// The device id this device writes its Bookshelves log as (sync's identity when sharing is set up, else this install's own id); set
/// at start. Null: books cannot be placed on this device.
Future<String?> Function()? libraryDeviceIdShared;

/// The facts a book's pack holds (PACK-FORMAT.md, revision 4, the header's `book` and `samebook` blocks), as far as Bookshelves uses
/// them.
class PackFacts {
  const PackFacts({
    this.suggested = const [],
    this.filed,
    this.compression,
    this.sourceBytes,
    this.pages,
    this.sourceTitle,
    this.author,
    this.edition,
    this.year,
    this.originalBlake3,
    this.blake3,
    this.samebook,
  });

  /// The title the book had before a caller's title or a titles file replaced it (`book.source_title`).
  final String? sourceTitle;

  /// Read when the pack has them (`book.author`, `book.edition`, `book.year`), never guessed.
  final String? author;
  final String? edition;
  final String? year;

  /// The sorter's top divisions, best first (up to three): the pack's `book.suggested.suggestions`, else (an older pack) its `div`
  /// then `second_div`.
  final List<String> suggested;

  /// `book.suggested.filed`: the sorter was confident, so the book was filed in `suggested.first`. Null when the pack does not say
  /// (a pack written before the flag): that is "not confident", and a book is never shelved from a suggestion alone.
  final bool? filed;
  final Map<String, dynamic>? compression;
  final int? sourceBytes;
  final int? pages;

  /// `book.original_blake3`: the copy's key in the Bookshelves log (else the doc id).
  final String? originalBlake3;

  /// The content hash same-book detection compares: `book.original_blake3`, else `source.blake3`.
  final String? blake3;

  /// The pack's `samebook` block as written (its `minhash` and `mean_vector` go to detection untouched).
  final Map<String, dynamic>? samebook;

  /// The facts in a pack's first line; revision 3's `division` is read as `book.suggested`.
  static PackFacts fromHeader(Map<String, dynamic> h) {
    final book = h['book'] is Map ? (h['book'] as Map).cast<String, dynamic>() : null;
    final s = book?['suggested'] is Map ? (book!['suggested'] as Map).cast<String, dynamic>() : null;
    final old = h['division'] is Map ? (h['division'] as Map).cast<String, dynamic>() : null;
    final first = (s?['div'] ?? old?['division']) as String?;
    final second = (s?['second_div'] ?? old?['second_division']) as String?;
    final listed = [
      for (final x in (s?['suggestions'] is List ? s!['suggestions'] as List : const []))
        if (x is Map && x['div'] is String) x['div'] as String,
    ];
    final source = h['source'] is Map ? (h['source'] as Map).cast<String, dynamic>() : null;
    final original = _text(book?['original_blake3']);
    return PackFacts(
      suggested: {
        for (final d in (listed.isNotEmpty ? listed : [first, second]).take(3))
          if (d != null && cdsDivision(d) != null) d,
      }.toList(),
      filed: s?['filed'] is bool ? s!['filed'] as bool : null,
      compression: book?['compression'] is Map ? (book!['compression'] as Map).cast<String, dynamic>() : null,
      sourceBytes: (source?['size'] as num?)?.toInt(),
      pages: (h['page_count'] as num?)?.toInt(),
      sourceTitle: _text(book?['source_title']),
      author: _text(book?['author']),
      edition: _text(book?['edition']),
      year: _text(book?['year']),
      originalBlake3: original,
      blake3: original ?? _text(source?['blake3']),
      samebook: h['samebook'] is Map ? (h['samebook'] as Map).cast<String, dynamic>() : null,
    );
  }

  static String? _text(Object? v) {
    if (v is num) return '$v';
    if (v is! String) return null;
    final t = v.trim();
    return t.isEmpty ? null : t;
  }
}

/// The first line of a pack (gzip-compressed JSON Lines), read without the rest: the compressed file is read a piece at a time and
/// inflated until the header's line ends (a pack is mostly its vectors, after the header).
String? readPackHeaderLine(File pack) {
  RandomAccessFile? f;
  try {
    f = pack.openSync();
    final filter = RawZLibFilter.inflateFilter(gzip: true);
    final out = <int>[];
    var read = 0;
    while (read < (8 << 20)) {
      final chunk = f.readSync(64 << 10);
      if (chunk.isEmpty) break;
      read += chunk.length;
      filter.process(chunk, 0, chunk.length);
      List<int>? part;
      while ((part = filter.processed(flush: false)) != null) {
        out.addAll(part!);
      }
      final nl = out.indexOf(0x0A);
      if (nl >= 0) return utf8.decode(out.sublist(0, nl));
    }
    return null;
  } catch (_) {
    return null;
  } finally {
    f?.closeSync();
  }
}

/// A pack's facts (its first line).
PackFacts? readPackFacts(File pack, {String? docId, int? version}) {
  final line = readPackHeaderLine(pack);
  if (line == null) return null;
  try {
    final h = jsonDecode(line);
    if (h is! Map || (docId != null && h['doc_id'] != docId) || (version != null && h['doc_version'] != version)) return null;
    return PackFacts.fromHeader(h.cast<String, dynamic>());
  } catch (_) {
    return null;
  }
}

/// One book of a library's catalogue: its title, version, pages and the stored PDF's BLAKE3.
typedef _Doc = ({String title, int version, int? pages, String? hash});

/// One library's books as read from its folder.
class _LibraryBooks {
  _LibraryBooks(this.item);

  final LibraryItem item;

  /// The id the Bookshelves log knows the library by (in `loc`, `<library_id>/<doc_id>`); unique on this device.
  String id = '';

  /// doc id -> the catalogue's row, in catalogue order.
  final Map<String, _Doc> docs = {};

  final Map<String, PackFacts> facts = {};


}

/// One book of the resolved view (`books.<id>`), as far as the app reads it.
class _ViewBook {
  _ViewBook(this.id, this.j);

  final String id;
  final Map<String, dynamic> j;

  String get title => j['title'] as String? ?? id;
  String get reading => j['reading'] as String? ?? id;
  List<Map<String, dynamic>> get copies => [for (final c in (j['copies'] as List? ?? const [])) (c as Map).cast<String, dynamic>()];
  String? get shelf => j['shelf'] as String?;
  bool get shelved => j['shelved'] == true;
  bool get removed => j['removed'] == true;
  Map<String, dynamic>? get call => (j['call'] as Map?)?.cast<String, dynamic>();
  Map<String, dynamic>? get suggested => (j['suggested'] as Map?)?.cast<String, dynamic>();

  /// The sorter's top divisions the view stores (`suggested.suggestions`, best first); just `suggested.div` when it has no list
  /// (a pack from before the list, or a publisher's seed place).
  List<String> get suggestedDivs {
    final s = suggested;
    if (s == null) return const [];
    final listed = [
      for (final x in (s['suggestions'] is List ? s['suggestions'] as List : const []))
        if (x is Map && x['div'] is String && cdsDivision(x['div'] as String) != null) x['div'] as String,
    ];
    if (listed.isNotEmpty) return {...listed}.take(3).toList();
    final d = s['div'];
    return d is String && cdsDivision(d) != null ? [d] : const [];
  }

  /// The copy that holds the book's number (its own number is the book's), else the book's id.
  String get numbered {
    final c = call;
    if (c != null) {
      for (final cp in copies) {
        final o = (cp['own_call'] as Map?)?.cast<String, dynamic>();
        if (o != null && o['div'] == c['div'] && o['seq'] == c['seq'] && o['suffix'] == c['suffix']) return cp['copy'] as String;
      }
    }
    return id;
  }
}

/// Bookshelves by the Cache Decimal System, from the libraries on this device and the person's Bookshelves log
/// (`<app support>/bookshelves/`, server/builder/LIBRARY-LOG.md): which files are one book, the shelf, the call number, the title
/// and whether it is hidden all come from the view the core resolves from every one of the person's device logs; what was stored
/// comes from the book's pack, when the pack is on this device. Placing, moving, titles, hiding and the person's same-book
/// corrections are appended to this device's own log through the core.
///
/// Each read: this device's own old per-library logs are imported (once per library; the core keeps the record), the view is
/// resolved, every copy seen for the first time is checked against the others once and a match is written as the same book,
/// and a new book that matches nothing is shelved in its suggested division with the next free number.
///
/// In a browser ([server] given) the shelves are Cache Server's: the libraries' catalogues are read from the server's folders through
/// AppFs ([DeviceFiles]), the facts of the packs and the resolved view come from the server (server/BUILD-API.md "Bookshelves in the
/// browser"), and every change is sent to it to write into its own file of the log (the server is the one device that writes: it finds
/// the same books and shelves new ones itself when it builds). Nothing on this path touches dart:io; the phone's path above is unchanged.
class CdsShelfSource extends ChangeNotifier implements ShelfSource, ShelfPlacer, ShelfCopies, ShelfUnsorter {
  CdsShelfSource(
    this.libraries, {
    ShelvesCalls? calls,
    Future<String?> Function()? deviceId,
    Future<List<String>> Function()? ownIds,
    Future<Directory?> Function()? bookshelvesDir,
    Duration? pollEvery,
    int Function()? clock,
    ShelfServer? server,
    DeviceFiles? deviceFiles,
    void Function(String)? log,
  })  : _log = log ?? debugPrint,
        _calls = calls ?? (libraries == null ? null : CoreShelvesCalls(libraries.sources.whenCoreReady)),
        _server = server,
        _files = server == null ? null : (deviceFiles ?? DeviceFiles(createAppFs())),
        // ignore: prefer_initializing_formals
        _deviceId = deviceId,
        // ignore: prefer_initializing_formals
        _ownIds = ownIds,
        _dirOf = bookshelvesDir ?? _defaultDir,
        _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch) {
    libraries?.addListener(_onLibraries);
    if (pollEvery != null) _poll = Timer.periodic(pollEvery, (_) => _onLibraries());
    _onLibraries();
  }

  /// Null: no libraries on this device (the shelves show, empty).
  final LibrariesState? libraries;
  final ShelvesCalls? _calls;

  /// A browser: Cache Server's shelves, and its folders' files. Null on a phone and on desktop.
  final ShelfServer? _server;
  final DeviceFiles? _files;
  bool _serverDeletesOwnBooks = false;

  /// The libraries belong to a host, rather than this app's filesystem.
  bool get isServerBacked => _server != null;

  /// Older hosts do not expose the own-book delete operation. A failed view is
  /// read-only until the host has answered again.
  bool get canDeleteOwnBooks => !_readOnly && (_server == null || _serverDeletesOwnBooks);
  final Future<String?> Function()? _deviceId;
  final Future<List<String>> Function()? _ownIds;
  final Future<Directory?> Function() _dirOf;
  final int Function() _clock;
  final void Function(String) _log;
  Timer? _poll;

  static Future<Directory?> _defaultDir() async {
    try {
      return Directory('${await appSupportPath()}${Platform.pathSeparator}$kBookshelvesDir');
    } catch (_) {
      return null;
    }
  }

  List<_LibraryBooks> _libs = const [];
  final Map<String, ShelfBook> _books = {};

  /// The books the view has as removed (hidden from Bookshelves), by id.
  final Map<String, ShelfBook> _hidden = {};

  /// Every copy key of a shown book -> the book's id, so a page opened on a book finds it after a merge or a split.
  final Map<String, String> _byCopy = {};
  final Map<String, _ViewBook> _view = {};
  Map<String, int> _next = const {};
  bool _loading = true;
  bool _disposed = false;

  /// True when the view could not be made (no core): the books show from their catalogues, in Unsorted, and nothing can be placed.
  bool _readOnly = false;
  String _signature = '';
  Future<void>? _reading;

  /// A browser: the check of the server's stamp under way (it reads the books again when the stamp changed).
  Future<void>? _checking;
  bool _again = false;
  Directory? _dir;
  final Set<String> _imported = {};

  /// Ends when the books have been read again after the last change (tests).
  Future<void> whenRead() async {
    while (_reading != null || _checking != null) {
      await (_reading ?? _checking)!;
    }
  }

  static final List<Shelf> _tree = [
    for (final c in kCdsClasses)
      Shelf(
        id: c.number,
        number: c.number,
        name: c.name,
        children: [for (final d in c.assigned) Shelf(id: d.number, number: d.number, name: d.name)],
      ),
  ];

  @override
  String get scheme => 'Shelved by the Cache Decimal System';

  @override
  String? get shortName => 'CDS';

  @override
  List<Shelf> get shelves => _tree;

  @override
  Shelf? shelf(String id) {
    for (final c in _tree) {
      if (c.id == id) return c;
      for (final d in c.children) {
        if (d.id == id) return d;
      }
    }
    return null;
  }

  @override
  List<Shelf> pathTo(String id) {
    final s = shelf(id);
    if (s == null) return const [];
    if (s.children.isNotEmpty) return [s];
    return [shelf('${id[0]}00')!, s];
  }

  static int _seqOf(ShelfBook b) => int.tryParse(RegExp(r'-(\d+)').firstMatch(b.callNumber ?? '')?.group(1) ?? '') ?? 0;
  static int _suffixOf(ShelfBook b) => int.tryParse(RegExp(r'\.(\d+)$').firstMatch(b.callNumber ?? '')?.group(1) ?? '') ?? 0;

  @override
  List<ShelfBook> booksOn(String id) {
    final out = [for (final b in _books.values) if (b.shelf == id) b];
    out.sort((a, b) {
      final x = _seqOf(a).compareTo(_seqOf(b));
      if (x != 0) return x;
      final y = _suffixOf(a).compareTo(_suffixOf(b));
      if (y != 0) return y;
      return a.title.toLowerCase().compareTo(b.title.toLowerCase());
    });
    return out;
  }

  @override
  int countUnder(Shelf shelf) {
    if (shelf.children.isEmpty) return _books.values.where((b) => b.shelf == shelf.id).length;
    final ids = {for (final c in shelf.children) c.id};
    return _books.values.where((b) => ids.contains(b.shelf)).length;
  }

  @override
  List<ShelfBook> get unsorted {
    final out = [for (final b in _books.values) if (b.shelf == null) b];
    out.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    return out;
  }

  @override
  int get bookCount => _books.length;

  @override
  List<ShelfBook> get hidden {
    final out = _hidden.values.toList();
    out.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    return out;
  }

  @override
  ShelfBook? book(String id) => _books[id] ?? _books[_byCopy[id]];

  @override
  bool get loading => _loading;

  @override
  String? get goToHint => 'Go to a number, such as 530';

  @override
  ShelfTarget? goTo(String text) {
    final a = parseCdsAddress(text);
    if (a == null) return null;
    if (a.call != null) {
      final want = 'CDS ${a.call}';
      final b = _books.values.where((b) => b.callNumber == want).firstOrNull;
      return b == null ? ShelfTarget.shelf(a.division!) : ShelfTarget.book(b.id, shelfId: a.division);
    }
    return ShelfTarget.shelf(a.division ?? a.classNumber);
  }

  bool get _canWrite => !_readOnly && (_server != null || _deviceId != null || libraryDeviceIdShared != null);

  @override
  ShelfPlacer? get placer => _canWrite ? this : null;

  @override
  ShelfCopies? get copies => _canWrite ? this : null;

  List<ShelfGap> _gaps = const [];

  @override
  List<ShelfGap> get notShelved => _gaps;

  // ---- reading

  /// The libraries that hold books: every one but the guide with a catalogue of documents.
  List<LibraryItem> get _bookLibraries {
    final libs = libraries;
    if (libs == null) return const [];
    return [
      for (final l in libs.libraries)
        if (!libs.isGuide(l) && File('${l.path}${Platform.pathSeparator}$kDocumentsFile').existsSync()) l,
    ];
  }

  /// Whether [l] is a library of books (its rows go to Bookshelves).
  bool holdsBooks(LibraryItem l) => _libs.any((x) => x.item.path == l.path);

  /// How many books [l] holds, shelved or not, as Bookshelves counts books: a book of several files is one, and a catalogue document
  /// Bookshelves has no book for counts as one. A book with copies in two libraries counts in each.
  int booksIn(LibraryItem l) => documentsIn(l).length;

  /// Every book of [l], as Bookshelves resolves it: the shelf it is on, Unsorted or Hidden, one entry per BOOK (a book of several
  /// files, in this library or others, is one entry with its copies counted), and one entry for each document of the catalogue the
  /// view has no book for (no copy: "on no shelf"). Empty when [l] holds no books. In the catalogue's order.
  List<LibraryDoc> documentsIn(LibraryItem l) {
    final lb = _libs.where((x) => x.item.path == l.path).firstOrNull;
    if (lb == null) return const [];
    final at = <String, _ViewBook>{
      for (final vb in _view.values)
        for (final c in vb.copies)
          for (final loc in (c['locs'] as List? ?? const [])) '$loc': vb,
    };
    final out = <LibraryDoc>[];
    final seen = <String>{};
    for (final d in lb.docs.entries) {
      if (_readOnly) {
        final b = _books['${lb.item.folderName}/${d.key}'];
        if (b != null) out.add(LibraryDoc(docId: d.key, title: b.title, place: DocPlace.unsorted, book: b));
        continue;
      }
      final vb = at['${lb.id}/${d.key}'];
      final shown = vb == null ? null : (_books[vb.id] ?? _hidden[vb.id]);
      if (vb == null || shown == null) {
        final id = '${lb.id}/${d.key}';
        out.add(LibraryDoc(docId: d.key, title: d.value.title, place: DocPlace.none, book: _shelfBook(id: id, lb: lb, doc: d.key, title: d.value.title)));
        continue;
      }
      if (!seen.add(vb.id)) continue;
      out.add(LibraryDoc(
        docId: d.key,
        title: shown.title,
        place: vb.removed ? DocPlace.hidden : (shown.shelf == null ? DocPlace.unsorted : DocPlace.shelved),
        book: shown,
        copies: vb.copies.length,
      ));
    }
    return out;
  }

  static void _signFiles(StringBuffer b, Directory dir) {
    if (!dir.existsSync()) return;
    final files = [for (final e in dir.listSync()) if (e is File) e]..sort((a, c) => a.path.compareTo(c.path));
    for (final f in files) {
      try {
        final s = f.statSync();
        b.write('${f.uri.pathSegments.last}:${s.size}:${s.modified.millisecondsSinceEpoch}|');
      } catch (_) {}
    }
  }

  /// What changes when the books do: the libraries, their catalogues, packs and logs, and the Bookshelves log (a linked device's
  /// file arriving by sync).
  String _sign() {
    final sep = Platform.pathSeparator;
    final b = StringBuffer();
    for (final l in _bookLibraries) {
      b.write('${l.path}|');
      try {
        final s = File('${l.path}$sep$kDocumentsFile').statSync();
        b.write('${s.size}:${s.modified.millisecondsSinceEpoch}|');
      } catch (_) {}
      try {
        final s = Directory('${l.path}${sep}packs').statSync();
        b.write('${s.modified.millisecondsSinceEpoch}|');
      } catch (_) {}
      _signFiles(b, Directory('${l.path}$sep$kLogDir'));
      b.write(';');
    }
    final d = _dir;
    if (d != null) _signFiles(b, Directory('${d.path}$sep$kLogDir'));
    return b.toString();
  }

  void _onLibraries() {
    if (_disposed) return;
    if (_server != null) {
      final c = _checking = _checkServer();
      unawaited(c.catchError((Object _) {}).whenComplete(() {
        if (identical(_checking, c)) _checking = null;
      }));
      return;
    }
    String sig;
    try {
      sig = _sign();
    } catch (_) {
      sig = '';
    }
    if (sig == _signature && !_loading) return;
    _signature = sig;
    _read();
  }

  /// A browser: reads the books again when the libraries or the server's logs and catalogues changed (its stamp).
  Future<void> _checkServer() async {
    String sig;
    try {
      final libs = libraries?.libraries ?? const <LibraryItem>[];
      sig = '${[for (final l in libs) '${l.path}:${l.size}'].join('|')}#${await _server!.stamp()}';
    } catch (_) {
      sig = '';
    }
    // the same stamp: nothing to read, unless the first read has not started (one under way is reading it)
    if (_disposed || (sig == _signature && (!_loading || _reading != null))) return;
    _signature = sig;
    await _read();
  }

  /// Reads the books again (after a change), one read at a time.
  Future<void> _read() {
    final running = _reading;
    if (running != null) {
      _again = true;
      return running;
    }
    return _reading = () async {
      try {
        do {
          _again = false;
          await _readOnce();
        } while (_again && !_disposed);
      } finally {
        _reading = null;
      }
    }();
  }

  /// Each library's catalogue and the facts of its packs.
  List<_LibraryBooks> _readLibraries() {
    final sep = Platform.pathSeparator;
    final out = <_LibraryBooks>[];
    final ids = <String>{};
    for (final l in _bookLibraries) {
      final lb = _LibraryBooks(l);
      try {
        final lines = File('${l.path}$sep$kDocumentsFile').readAsLinesSync();
        for (final line in lines.skip(1)) {
          final f = line.split('\t');
          if (f.isEmpty || f[0].isEmpty) continue;
          final hash = f.length > 3 && RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(f[3]) ? f[3].toLowerCase() : null;
          lb.docs[f[0]] = (
            title: f.length > 2 && f[2].isNotEmpty ? f[2] : f[0],
            version: f.length > 1 ? int.tryParse(f[1]) ?? 1 : 1,
            pages: f.length > 5 ? int.tryParse(f[5]) : null,
            hash: hash,
          );
        }
      } catch (_) {
        continue;
      }
      var id = libraries?.idOf(l) ?? l.folderName;
      if (!ids.add(id)) {
        id = l.folderName;
        ids.add(id);
      }
      lb.id = id;
      // The catalogue and its packs may arrive in either order during sync.
      final packs = Directory('${l.path}${sep}packs');
      if (packs.existsSync()) {
        for (final e in lb.docs.entries) {
          final doc = e.key;
          if (doc.contains('/') || doc.contains('\\')) continue;
          final version = e.value.version;
          final file = File('${packs.path}$sep$doc@$version.cdoc');
          if (!file.existsSync()) continue;
          final f = readPackFacts(file, docId: doc, version: version);
          if (f != null) lb.facts[e.key] = f;
        }
      }
      out.add(lb);
    }
    return out;
  }

  List<Map<String, dynamic>> _refs(List<_LibraryBooks> libs) => [
        for (final lb in libs)
          {
            'library_id': lb.id,
            'dir': lb.item.path,
            'document_versions': {for (final doc in lb.docs.entries) doc.key: doc.value.version},
          },
      ];

  Future<String?> _devOrNull() async {
    final f = _deviceId ?? libraryDeviceIdShared;
    try {
      final id = f == null ? null : await f();
      return id != null && validDeviceId(id) ? id : null;
    } catch (_) {
      return null;
    }
  }

  /// A browser: each library's catalogue, read from the server's folder through AppFs. Packs are not read here; the server gives their
  /// facts. A library with no catalogue holds no books.
  Future<List<_LibraryBooks>> _readLibrariesServer() async {
    final out = <_LibraryBooks>[];
    final ids = <String>{};
    final libs = libraries;
    if (libs == null) return out;
    for (final l in libs.libraries) {
      if (libs.isGuide(l)) continue;
      String? text;
      try {
        text = await _files!.readText('${l.path}/$kDocumentsFile');
      } catch (_) {
        continue;
      }
      if (text == null) continue;
      final lb = _LibraryBooks(l);
      for (final line in const LineSplitter().convert(text).skip(1)) {
        final f = line.split('\t');
        if (f.isEmpty || f[0].isEmpty) continue;
        final hash = f.length > 3 && RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(f[3]) ? f[3].toLowerCase() : null;
        lb.docs[f[0]] = (
          title: f.length > 2 && f[2].isNotEmpty ? f[2] : f[0],
          version: f.length > 1 ? int.tryParse(f[1]) ?? 1 : 1,
          pages: f.length > 5 ? int.tryParse(f[5]) : null,
          hash: hash,
        );
      }
      var id = libs.idOf(l) ?? l.folderName;
      if (!ids.add(id)) {
        id = l.folderName;
        ids.add(id);
      }
      lb.id = id;
      out.add(lb);
    }
    return out;
  }

  /// A browser: the books from the server's view, and the packs' facts it gives. No view (the server did not answer): the books show
  /// from their catalogues, read-only, in Unsorted.
  Future<void> _readOnceServer() async {
    final server = _server!;
    final libs = await _readLibrariesServer();
    _libs = libs;
    try {
      try {
        final facts = await server.facts();
        for (final lb in libs) {
          for (final e in (facts[lb.id] ?? const <String, Map<String, dynamic>>{}).entries) {
            final doc = lb.docs[e.key];
            if (doc != null && e.value['doc_version'] == doc.version) {
              lb.facts[e.key] = PackFacts.fromHeader(e.value);
            }
          }
        }
      } catch (_) {
        // a book without its pack's facts shows what its catalogue has
      }
      final v = await server.view();
      if (_disposed) return;
      _serverDeletesOwnBooks = v.canDeleteOwnBooks;
      _apply(libs, v.view);
    } catch (_) {
      if (_disposed) return;
      _serverDeletesOwnBooks = false;
      _apply(libs, null);
    }
  }

  Future<void> _readOnce() async {
    if (_server != null) return _readOnceServer();
    final libs = _readLibraries();
    _libs = libs;
    final calls = _calls;
    final dir = _dir ??= await _dirOf();
    if (_disposed) return;
    if (calls == null || dir == null) {
      _apply(libs, null);
      return;
    }
    try {
      _dropOldStubs(dir);
      final refs = _refs(libs);
      final dev = await _devOrNull();
      // this device's own old per-library logs, once per library (the core records what it imported)
      if (dev != null) {
        final fresh = [for (final r in refs) if (!_imported.contains(r['library_id'])) r];
        if (fresh.isNotEmpty) {
          final ids = <String>{dev, ...?(await _ownIds?.call())};
          if (_ownIds == null) {
            final local = await libraryLocalDeviceId();
            if (local != null) ids.add(local);
          }
          for (final id in ids) {
            await calls.import({'dir': dir.path, 'dev': id, 'libraries': fresh});
          }
          _imported.addAll([for (final r in fresh) r['library_id'] as String]);
        }
      }
      var view = await calls.resolve({'dir': dir.path, 'libraries': refs});
      // the one-time return to Unsorted of what an earlier build shelved with no confidence, then the new copies
      if (dev != null && await _returnUnconfident(calls, dir, dev, libs, view)) {
        view = await calls.resolve({'dir': dir.path, 'libraries': refs});
      }
      if (dev != null && await _firstSeen(calls, dir, dev, libs, view)) {
        view = await calls.resolve({'dir': dir.path, 'libraries': refs});
      }
      // the core keeps the view in .local/view.json itself
      if (_disposed) return;
      _apply(libs, view);
    } catch (_) {
      if (_disposed) return;
      _apply(libs, null);
    }
  }

  static const String _checkedFile = 'detected.json';

  File _checked(Directory dir) => File('${dir.path}${Platform.pathSeparator}.local${Platform.pathSeparator}$_checkedFile');

  Set<String> _readChecked(Directory dir) {
    try {
      final j = jsonDecode(_checked(dir).readAsStringSync());
      return {for (final c in (j as Map)['copies'] as List) c as String};
    } catch (_) {
      return {};
    }
  }

  /// Removes the header stubs an earlier build of this page wrote under `.local/packs/` (the core reads copies.jsonl now).
  static void _dropOldStubs(Directory dir) {
    try {
      final old = Directory('${dir.path}${Platform.pathSeparator}.local${Platform.pathSeparator}packs');
      if (old.existsSync()) old.deleteSync(recursive: true);
    } catch (_) {}
  }

  /// Whether the sorter was confident about [b]: a publisher's seed `place` (the publisher filed it) or a pack that says `filed`
  /// (`book.suggested.filed`, which the view carries). Anything else, a pack from before the flag included, is not confident: the
  /// book stays in Unsorted with its suggestions offered.
  static bool _confident(_ViewBook b, List<_LibraryBooks> libs) {
    final s = b.suggested;
    if (s == null) return false;
    if (s['filed'] is bool) return s['filed'] == true;
    // a view that does not say: the pack's own flag, when its pack is on this device
    for (final c in b.copies) {
      for (final loc in (c['locs'] as List? ?? const [])) {
        final t = '$loc';
        final i = t.indexOf('/');
        if (i < 0) continue;
        for (final lb in libs) {
          if (lb.id == t.substring(0, i) && lb.facts[t.substring(i + 1)]?.filed == true) return true;
        }
      }
    }
    return false;
  }

  static const String _returnFile = 'unconfident-return.json';

  File _returnMarker(Directory dir) => File('${dir.path}${Platform.pathSeparator}.local${Platform.pathSeparator}$_returnFile');

  static bool _writeJson(File f, Map<String, dynamic> j) {
    try {
      f.parent.createSync(recursive: true);
      final tmp = File('${f.path}.tmp')..writeAsStringSync(jsonEncode(j), flush: true);
      tmp.renameSync(f.path);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Every event of every device's file in the Bookshelves log, with its (at, dev, line) stamp, as the resolver orders them.
  static List<({int at, String dev, int line, Map<String, dynamic> e})> _readEvents(Directory dir) {
    final out = <({int at, String dev, int line, Map<String, dynamic> e})>[];
    final logs = Directory('${dir.path}${Platform.pathSeparator}$kLogDir');
    if (!logs.existsSync()) return out;
    for (final f in logs.listSync().whereType<File>()) {
      if (!f.path.endsWith('.jsonl')) continue;
      var n = 0;
      try {
        for (final l in f.readAsLinesSync()) {
          final line = n++;
          if (l.trim().isEmpty) continue;
          try {
            final j = jsonDecode(l);
            if (j is Map && j['at'] is num && j['dev'] is String && j['ev'] is String) out.add((at: (j['at'] as num).toInt(), dev: j['dev'] as String, line: line, e: j.cast<String, dynamic>()));
          } catch (_) {}
        }
      } catch (_) {}
    }
    out.sort((a, b) => a.at != b.at ? a.at.compareTo(b.at) : (a.dev != b.dev ? a.dev.compareTo(b.dev) : a.line.compareTo(b.line)));
    return out;
  }

  /// A ONE-TIME return to Unsorted for the books an earlier build of this page shelved with no confidence: it shelved every new
  /// book that had any suggestion (`place ... by: auto` with a `loc`; the app's own add-time place has no `loc`).
  ///
  /// A book is returned only when all of these hold:
  /// - its library was built on a device (the library's settings say `"own": true`, as Add PDF makes them; a published or
  ///   server-built library has no such key);
  /// - its latest shelf event is an `auto` place with a `loc`, written by THIS device (so each place is returned by its writer,
  ///   once), dated before this device first ran the fix;
  /// - no copy of the book has ever been placed or unsorted by a person, and no copy has an auto place without a `loc` (that is the
  ///   add-time place: the sorter was confident, or another device's build placed it later);
  /// - its pack does not say `filed`.
  ///
  /// It writes `unsort` (by auto) and a `retire` of the number the book held, through the core's `unconfident-return` append: the
  /// ONLY write that keeps the `at` it is given instead of holding this device's clock. They are stamped one millisecond after the
  /// place they replace, so a person's move made on another device and not yet synced, whenever this device last wrote, always
  /// outranks them (the resolver orders by `at`, `dev`, position).
  ///
  /// Once: `.local/unconfident-return.json` (device-local, survives restarts) holds the time of this device's first run, written
  /// before anything else, and `done` when the events are written. Nothing runs again after `done`, so a device that syncs in later
  /// with old events is not acted on. Two devices that both run it agree: each returns only its own places, and a book either has
  /// already returned has an unsort as its latest event. Devices that stay on build 49 keep shelving guesses; those are not returned.
  Future<bool> _returnUnconfident(ShelvesCalls calls, Directory dir, String dev, List<_LibraryBooks> libs, Map<String, dynamic> view) async {
    final own = {for (final lb in libs) if (lb.item.settings?['own'] == true) lb.id};
    if (own.isEmpty) return false; // nothing built on a device is here yet: the one run is kept for when it is
    final marker = _returnMarker(dir);
    int? cutoff;
    if (marker.existsSync()) {
      try {
        final j = jsonDecode(marker.readAsStringSync());
        if (j is! Map || j['done'] == true) return false;
        cutoff = (j['first_run_at'] as num?)?.toInt();
      } catch (_) {
        return false; // a marker that cannot be read is never an invitation to run again
      }
    }
    if (cutoff == null) {
      cutoff = _clock();
      if (!_writeJson(marker, {'format': 1, 'first_run_at': cutoff, 'done': false})) return false;
    }
    final events = _readEvents(dir);
    // the ids this device has written its log under (the shared one, and this install's own before sharing was set up)
    final mine = <String>{dev};
    try {
      mine.addAll(await _ownIds?.call() ?? const <String>[]);
      if (_ownIds == null) {
        final local = await libraryLocalDeviceId();
        if (local != null) mine.add(local);
      }
    } catch (_) {}
    final books = (view['books'] as Map? ?? const {}).cast<String, dynamic>();
    final write = <Map<String, dynamic>>[];
    final said = <String>[];
    for (final key in books.keys.toList()..sort()) {
      final vb = _ViewBook(key, (books[key] as Map).cast<String, dynamic>());
      if (!vb.shelved || vb.shelf == null || vb.j['by'] != 'auto' || _confident(vb, libs)) continue;
      final copies = {for (final c in vb.copies) c['copy'] as String};
      final shelf = [for (final x in events) if ((x.e['ev'] == 'place' || x.e['ev'] == 'unsort') && copies.contains(x.e['copy'])) x];
      if (shelf.isEmpty) continue;
      // never a book a person has placed or unsorted on any of its copies, nor one with an add-time place (an auto place with no loc)
      if (shelf.any((x) => x.e['by'] == 'user')) continue;
      if (shelf.any((x) => x.e['ev'] == 'place' && x.e['by'] == 'auto' && !(x.e['loc'] is String && (x.e['loc'] as String).isNotEmpty))) continue;
      final last = shelf.last;
      if (last.e['ev'] != 'place' || last.e['by'] != 'auto' || last.at >= cutoff || !mine.contains(last.dev)) continue;
      final loc = last.e['loc'];
      if (loc is! String || !loc.contains('/') || !own.contains(loc.substring(0, loc.indexOf('/')))) continue;
      final copy = last.e['copy'] as String;
      write.add({'ev': 'unsort', 'copy': copy, 'by': 'auto', 'at': last.at + 1});
      final call = vb.call;
      if (call != null && call['div'] is String && call['seq'] is num) {
        write.add({'ev': 'retire', 'copy': vb.numbered, 'div': call['div'], 'seq': (call['seq'] as num).toInt(), 'at': last.at + 1});
      }
      said.add('Bookshelves: returned "${vb.title}" ($copy, $loc) from ${vb.shelf} to Unsorted: Cache shelved it with no confidence');
    }
    if (write.isNotEmpty) {
      try {
        await calls.append({'dir': dir.path, 'dev': dev, 'events': write, 'migration': 'unconfident-return'});
      } catch (e) {
        _log('Bookshelves: the return to Unsorted could not be written, it will be tried again: $e');
        return false;
      }
      said.forEach(_log);
    }
    _writeJson(marker, {'format': 1, 'first_run_at': cutoff, 'done': true, 'returned': said.length});
    return write.isNotEmpty;
  }

  /// Copies seen for the first time (in the view, on this device): the core checks them once, against each other and every other
  /// copy here (`same ... by: auto` for each match), then a new book that matches nothing and that the sorter was confident about
  /// (`filed`) is shelved in its suggested division with the next free number, in (title, copy) order; the rest stay in Unsorted. The copies checked are remembered in `.local/detected.json`. True when
  /// anything was written.
  Future<bool> _firstSeen(ShelvesCalls calls, Directory dir, String dev, List<_LibraryBooks> libs, Map<String, dynamic> view) async {
    final checked = _readChecked(dir);
    final locOf = <String, String>{};
    for (final b in (view['books'] as Map? ?? const {}).values) {
      for (final c in ((b as Map)['copies'] as List? ?? const [])) {
        final locs = (c as Map)['locs'] as List? ?? const [];
        if (c['available'] == true && locs.isNotEmpty) locOf[c['copy'] as String] = '${locs.first}';
      }
    }
    final fresh = [for (final c in locOf.keys) if (!checked.contains(c)) c]..sort();
    if (fresh.isEmpty) return false;
    var wrote = false;
    final same = [
      for (final m in await calls.detect({'libraries': _refs(libs), 'copies': fresh, 'known': [for (final c in locOf.keys) if (checked.contains(c)) c]}))
        if (locOf.containsKey(m['copy']) && locOf.containsKey(m['with']))
          {'ev': 'same', 'copy': m['copy'], 'with': m['with'], 'by': 'auto', 'how': m['how'], 'score': ?m['score'], 'loc': ?locOf[m['copy']]},
    ];
    if (same.isNotEmpty) {
      await calls.append({'dir': dir.path, 'dev': dev, 'events': [for (final e in same) {...e, 'at': _clock()}]});
      view = await calls.resolve({'dir': dir.path, 'libraries': _refs(libs)});
      wrote = true;
    }
    // new books: every copy here is new and nothing has shelved them
    final freshSet = fresh.toSet();
    final books = (view['books'] as Map? ?? const {}).cast<String, dynamic>();
    final toShelve = <_ViewBook>[
      for (final e in books.entries)
        if (_ViewBook(e.key, (e.value as Map).cast<String, dynamic>()) case final b
            when !b.shelved && !b.removed && b.suggested?['div'] is String && _confident(b, libs) &&
                b.copies.any((c) => locOf.containsKey(c['copy'])) &&
                b.copies.where((c) => c['available'] == true).every((c) => freshSet.contains(c['copy'])))
          b,
    ]..sort((a, b) {
        final t = a.title.compareTo(b.title);
        return t != 0 ? t : a.id.compareTo(b.id);
      });
    final next = <String, int>{for (final e in (view['next'] as Map? ?? const {}).entries) e.key as String: (e.value as num).toInt()};
    final place = <Map<String, dynamic>>[];
    for (final b in toShelve) {
      final div = b.suggested!['div'] as String;
      if (cdsDivision(div) == null) continue;
      final seq = next[div] ?? 1;
      next[div] = seq + 1;
      final at = _clock();
      place
        ..add({'ev': 'place', 'copy': b.id, 'div': div, 'by': 'auto', 'loc': ?locOf[b.id], 'at': at})
        ..add({'ev': 'assign', 'copy': b.id, 'div': div, 'seq': seq, 'at': at});
    }
    if (place.isNotEmpty) {
      await calls.append({'dir': dir.path, 'dev': dev, 'events': place});
      wrote = true;
    }
    try {
      final f = _checked(dir);
      f.parent.createSync(recursive: true);
      final tmp = File('${f.path}.tmp')..writeAsStringSync(jsonEncode({'format': 1, 'copies': ([...checked, ...fresh]..sort())}), flush: true);
      tmp.renameSync(f.path);
    } catch (_) {}
    return wrote;
  }

  /// The books from the view (null: from the catalogues, read-only, in Unsorted).
  void _apply(List<_LibraryBooks> libs, Map<String, dynamic>? view) {
    _libs = libs;
    _books.clear();
    _hidden.clear();
    _byCopy.clear();
    _view.clear();
    _readOnly = view == null;
    _gaps = const [];
    _next = {for (final e in (view?['next'] as Map? ?? const {}).entries) e.key as String: (e.value as num).toInt()};
    if (view == null) {
      for (final lb in libs) {
        for (final d in lb.docs.entries) {
          final id = '${lb.item.folderName}/${d.key}';
          _books[id] = _shelfBook(id: id, lb: lb, doc: d.key, title: d.value.title);
        }
      }
    } else {
      final byId = {for (final lb in libs) lb.id: lb};
      final folders = <String, String>{
        for (final f in (view['folders'] as List? ?? const []))
          if (f is Map) '${f['dev']}/${f['folder_id']}': '${f['label'] ?? f['folder_id']}',
      };
      (_LibraryBooks, String)? here(Map<String, dynamic> copy) {
        for (final loc in (copy['locs'] as List? ?? const [])) {
          final s = '$loc';
          final i = s.indexOf('/');
          if (i < 0) continue;
          final lb = byId[s.substring(0, i)];
          final doc = s.substring(i + 1);
          if (lb != null && lb.docs.containsKey(doc)) return (lb, doc);
        }
        return null;
      }

      for (final e in (view['books'] as Map? ?? const {}).entries) {
        final vb = _ViewBook(e.key as String, (e.value as Map).cast<String, dynamic>());
        _view[vb.id] = vb;
        final copies = vb.copies;
        final reading = copies.where((c) => c['copy'] == vb.reading).firstOrNull ?? copies.firstOrNull;
        final at = reading == null ? null : here(reading);
        final spares = <SpareCopy>[
          for (final c in copies)
            if (c['copy'] != reading?['copy'])
              () {
                final h = here(c);
                final loc = [for (final l in (c['locations'] as List? ?? const [])) if (l is Map) l].firstOrNull;
                return SpareCopy(
                  copy: c['copy'] as String,
                  title: c['title'] as String? ?? (h == null ? vb.title : h.$1.docs[h.$2]!.title),
                  bytes: h == null ? null : _bytesOf(h.$1, h.$2),
                  here: h != null,
                  where: h != null
                      ? (libraries?.titleOf(h.$1.item) ?? h.$1.item.folderName)
                      : (loc != null ? '${folders['${loc['dev']}/${loc['folder_id']}'] ?? loc['folder_id']} · ${loc['relpath']}' : 'Not on this device'),
                );
              }(),
        ];
        final shelf = vb.shelf != null && cdsDivision(vb.shelf!) != null ? vb.shelf : null;
        final b = _shelfBook(
          id: vb.id,
          lb: at?.$1,
          doc: at?.$2,
          title: vb.title,
          shelf: shelf,
          callNumber: shelf == null ? null : vb.call?['text'] as String?,
          shelvedBy: switch (vb.j['by']) {
            'user' => ShelvedBy.person,
            'auto' => ShelvedBy.cache,
            _ => null,
          },
          author: vb.j['author'] as String?,
          edition: [?vb.j['edition'] as String?, if (vb.j['year'] != null) '${vb.j['year']}'].join(', '),
          suggested: vb.suggestedDivs,
          spares: spares,
          aka: [for (final a in (vb.j['aka'] as List? ?? const [])) '$a'],
          reading: reading?['copy'] as String? ?? vb.id,
        );
        // a hidden book keeps its shelf and number in the view; it shows only in Hidden books
        if (vb.removed) {
          _hidden[vb.id] = b;
          continue;
        }
        _books[vb.id] = b;
        for (final c in copies) {
          _byCopy[c['copy'] as String] = vb.id;
        }
      }
    }
    if (view != null) {
      // books the view has no copy for: their library came without copies.jsonl and without packs
      final seen = <String>{
        for (final b in (view['books'] as Map? ?? const {}).values)
          for (final c in ((b as Map)['copies'] as List? ?? const []))
            for (final l in ((c as Map)['locs'] as List? ?? const [])) '$l',
      };
      _gaps = [
        for (final lb in libs)
          if (lb.docs.keys.where((doc) => !seen.contains('${lb.id}/$doc')).length case final n when n > 0)
            ShelfGap(libraries?.titleOf(lb.item) ?? lb.item.folderName, n),
      ];
    }
    _loading = false;
    notifyListeners();
  }

  static int? _bytesOf(_LibraryBooks lb, String doc) {
    final f = lb.facts[doc];
    return (f?.compression?['stored_size'] as num?)?.toInt() ?? f?.sourceBytes;
  }

  ShelfBook _shelfBook({
    required String id,
    required _LibraryBooks? lb,
    required String? doc,
    required String title,
    String? shelf,
    String? callNumber,
    ShelvedBy? shelvedBy,
    String? author,
    String? edition,
    List<String> suggested = const [],
    List<SpareCopy> spares = const [],
    List<String> aka = const [],
    String? reading,
  }) {
    final d = doc == null ? null : lb?.docs[doc];
    final facts = doc == null ? null : lb?.facts[doc];
    final stored = facts?.compression == null && facts?.sourceBytes == null
        ? null
        : compressionOutcomeWords(BuildBook(id: doc!, title: title, compression: facts?.compression, size: facts?.sourceBytes ?? 0));
    return ShelfBook(
      id: id,
      docId: doc,
      sourceKey: lb?.item.path,
      title: title,
      shelf: shelf,
      callNumber: callNumber,
      shelvedBy: shelvedBy,
      // the pack's three when it is on this device; else what the synced view stored (its top three when the pack had them, else the one)
      suggestions: facts?.suggested.isNotEmpty == true ? facts!.suggested : suggested,
      pages: facts?.pages ?? d?.pages,
      bytes: lb == null || doc == null ? null : _bytesOf(lb, doc),
      stored: stored,
      author: author ?? facts?.author,
      edition: (edition == null || edition.isEmpty) ? [?facts?.edition, ?facts?.year].join(', ').emptyToNull : edition,
      originalTitle: facts?.sourceTitle != null && facts!.sourceTitle != title ? facts.sourceTitle : null,
      // a browser has no file of the book: its PDF is on the server, which the page says
      pdfPath: _server != null || lb == null || doc == null ? null : localPdfOf(lb.item, doc, d?.hash),
      onServer: _server != null && lb != null && doc != null,
      libraryId: _server != null && lb != null && doc != null ? lb.id : null,
      spares: spares,
      aka: aka,
      reading: reading,
      libraryName: lb == null ? null : (libraries?.titleOf(lb.item) ?? lb.item.folderName),
    );
  }

  @override
  BookSearch searchOf(ShelfBook book) {
    final l = libraryOf(book);
    final libs = libraries;
    if (l == null || libs == null) return const BookSearch(BookSearchState.waiting);
    return switch (libs.phaseOf(l)) {
      LibraryPhase.ready => const BookSearch(BookSearchState.searchable),
      LibraryPhase.indexing => BookSearch(BookSearchState.making, libs.indexFraction(l)),
      LibraryPhase.opening => const BookSearch(BookSearchState.gettingReady),
      LibraryPhase.failed => const BookSearch(BookSearchState.failed),
      LibraryPhase.waiting => const BookSearch(BookSearchState.waiting),
    };
  }

  /// Where a book's PDF is kept on this device, when it is here: the library's Bookshelf copy, `bookshelf/<blake3>.pdf` (named by
  /// the stored file's hash, documents.tsv's `source_blake3`; it arrives with "PDF files" sync), else a device copy kept beside the
  /// libraries as Cache for Linux keeps it, `sources/<library_id>/<doc_id>.pdf`. Null when neither file is here.
  static String? localPdfOf(LibraryItem l, String doc, String? hash) {
    final sep = Platform.pathSeparator;
    final candidates = [
      if (hash != null) '${l.path}${sep}bookshelf$sep$hash.pdf',
      '${l.dir.parent.parent.path}${sep}sources$sep${l.folderName}$sep$doc.pdf',
    ];
    for (final c in candidates) {
      try {
        if (File(c).existsSync()) return c;
      } catch (_) {}
    }
    return null;
  }

  /// The library that holds [book].
  LibraryItem? libraryOf(ShelfBook book) => _libs.where((x) => x.item.path == book.sourceKey).firstOrNull?.item;

  // ---- writing

  @override
  Future<List<int>> Function()? pdfFetcher(ShelfBook book) {
    final server = _server, lib = book.libraryId, doc = book.docId;
    if (server == null || !book.onServer || lib == null || doc == null) return null;
    return () => server.bookPdf(lib, doc);
  }

  @override
  String? nextNumber(String shelfId) => cdsDivision(shelfId) == null ? null : cdsCallText(shelfId, _next[shelfId] ?? 1);

  /// The number [book] would get on [shelfId]: one call number across all of the person's Bookshelves.
  String? nextNumberFor(ShelfBook book, String shelfId) => nextNumber(shelfId);

  Future<String> _dev() async => await _devOrNull() ?? (throw StateError('no device id to write the Bookshelves log as'));

  /// Appends [events] to this device's file of the Bookshelves log and reads the books again.
  Future<void> _append(List<Map<String, dynamic>> events) async {
    if (events.isEmpty) return;
    final server = _server;
    if (server != null) {
      if (_readOnly) throw StateError('the Bookshelves cannot be written here');
      final at = _clock();
      await server.events([for (final e in events) {'at': at, ...e}]);
      _signature = '';
      await _read();
      return;
    }
    final calls = _calls;
    final dir = _dir ??= await _dirOf();
    if (calls == null || dir == null || _readOnly) throw StateError('the Bookshelves cannot be written here');
    final dev = await _dev();
    final at = _clock();
    await calls.append({'dir': dir.path, 'dev': dev, 'events': [for (final e in events) {'at': at, ...e}]});
    _signature = '';
    await _read();
  }

  _ViewBook _vb(ShelfBook b) => _view[b.id] ?? _view[_byCopy[b.id]] ?? (throw StateError('the book is not on the Bookshelves'));

  /// What "Delete from all your devices" removes of one document in an own library at [libraryDir] (paths relative to it, `/`):
  /// every version of the document's pack (`packs/<doc>@<version>.cdoc`, those on disk now) and its PDF (`bookshelf/<pdfHash>.pdf`,
  /// named by the file's BLAKE3: the `source_blake3` of its `documents.tsv` row, as [localPdfOf] finds it). The one definition:
  /// [deleteOwnBook] and the two-device harness (tools/books-proof) both remove exactly these.
  static List<String> deleteTargets(String libraryDir, String docId, String pdfHash) {
    final sep = Platform.pathSeparator;
    final packs = <String>[];
    try {
      for (final f in Directory('$libraryDir${sep}packs').listSync().whereType<File>()) {
        final name = f.uri.pathSegments.last;
        if (name.startsWith('$docId@') && name.endsWith('.cdoc')) packs.add('packs/$name');
      }
    } catch (_) {}
    packs.sort();
    return [...packs, 'bookshelf/$pdfHash.pdf'];
  }

  /// Own-library identities from the resolved view, with no filesystem access.
  /// Browser controls use these too; the host checks ownership again on delete.
  List<({LibraryItem library, String docId, String copy})> ownCopiesOf(ShelfBook book) {
    final _ViewBook vb;
    try {
      vb = _vb(book);
    } catch (_) {
      return const [];
    }
    final out = <({LibraryItem library, String docId, String copy})>[];
    for (final c in vb.copies) {
      final copy = c['copy'] as String?;
      if (copy == null) continue;
      for (final loc in (c['locs'] as List? ?? const [])) {
        final l = '$loc';
        final slash = l.indexOf('/');
        if (slash <= 0) continue;
        final (lid, doc) = (l.substring(0, slash), l.substring(slash + 1));
        final lb = _libs.where((x) => x.id == lid).firstOrNull;
        if (lb == null || lb.item.settings?['own'] != true || !isOwnLibraryFolderName(lb.item.folderName)) continue;
        out.add((library: lb.item, docId: doc, copy: copy));
      }
    }
    return out;
  }

  /// The local files removed by an own-book delete: every pack version and the
  /// content-addressed PDF. A browser never enumerates host paths through dart:io.
  List<({LibraryItem library, String docId, String copy, List<File> packs, File pdf})> ownFilesOf(ShelfBook book) {
    if (_server != null) return const [];
    final sep = Platform.pathSeparator;
    final out = <({LibraryItem library, String docId, String copy, List<File> packs, File pdf})>[];
    for (final c in ownCopiesOf(book)) {
      final lb = _libs.firstWhere((l) => identical(l.item, c.library));
      final targets = deleteTargets(c.library.path, c.docId, lb.docs[c.docId]?.hash ?? c.copy);
      File at(String rel) => File('${c.library.path}$sep${rel.replaceAll('/', sep)}');
      out.add((library: c.library, docId: c.docId, copy: c.copy, packs: [for (final t in targets) if (t.startsWith('packs/')) at(t)], pdf: at(targets.last)));
    }
    return out;
  }

  /// "Delete from all your devices" (owner decisions, 2026-11-14): removes the book's packs and PDFs from the person's own libraries
  /// here. Those two files are what syncs of an own library (kLibraryNotShared), so the deletes reach the person's other devices as
  /// the sync's own deletes, and each device rebuilds its shard and lists from the packs that are left (own_library_sync), which
  /// takes the book out of search and off the shelves there too. A
  /// copy another device added without having seen the delete stays (the sync never deletes what was changed meanwhile). The
  /// Bookshelves events are kept: the shelf place and the call number come back if the book is added again. The packs go first:
  /// a kill before the PDF leaves only a PDF nothing lists, and the rebuild runs at the next start if it did not here.
  /// Returns the number of copies deleted.
  Future<int> deleteOwnBook(ShelfBook book) async {
    final server = _server;
    if (server != null) {
      if (!canDeleteOwnBooks || ownCopiesOf(book).isEmpty) throw StateError('the book cannot be deleted from this host');
      final count = await server.deleteOwnBook(book.id);
      _signature = '';
      await _read();
      return count;
    }
    final files = ownFilesOf(book);
    if (files.isEmpty) throw StateError('the book has no copy in your own libraries on this device');
    for (final f in files) {
      for (final p in f.packs) {
        try {
          if (p.existsSync()) p.deleteSync();
        } catch (e) {
          _log('Delete: a pack could not be removed: $e');
          rethrow;
        }
      }
    }
    final pdfFailures = <String>[];
    for (final f in files) {
      try {
        if (f.pdf.existsSync()) f.pdf.deleteSync();
      } catch (e) {
        _log('Delete: a PDF could not be removed: $e');
        pdfFailures.add(f.pdf.path);
      }
    }
    // the shard and the lists follow the packs (LibrariesState.rescan runs own_library_sync, then reads the folder again)
    await libraries?.rescan();
    _signature = '';
    await _read();
    if (pdfFailures.isNotEmpty) throw PdfCopyNotRemoved(pdfFailures);
    return files.length;
  }

  /// The most encoded bytes of events one request to the server carries: a quarter of its 1 MiB body limit (the "at" of each event
  /// and the brackets are not counted, and the largest realistic book, a long title in a few events, is under 1 KiB).
  static const kEventBatchBytes = 256 * 1024;

  /// Writes the events of a set of moves (each book: to a division, or back to Unsorted with null) and reads the books again.
  /// Each move is against the book's numbered copy: `place`, `retire` (its old number), `assign`; Unsorted is `unsort`, `retire`.
  Future<List<PlacedBook>> _write(List<(ShelfBook, String?)> moves, {required String by}) async {
    final next = Map<String, int>.of(_next);
    var events = <Map<String, dynamic>>[];
    final placed = <PlacedBook>[];
    final done = <PlacedBook>[];
    var size = 0;
    // On the server a request body has a limit (1 MiB), so a big set goes in batches of at most [kEventBatchBytes] encoded bytes, a
    // book's events never split. The phone writes its own log, with no such limit, and sends everything in one go.
    final limit = _server == null ? null : kEventBatchBytes;
    Future<void> flush() async {
      if (events.isEmpty) return;
      try {
        await _append(events);
      } catch (e) {
        if (done.isEmpty) rethrow;
        throw PartialPlacementException(done.length, moves.length, e);
      }
      done.addAll(placed);
      placed.clear();
      events = [];
      size = 0;
    }

    for (final (b, to) in moves) {
      final before = events.length;
      final vb = _view[b.id] ?? _view[_byCopy[b.id]];
      if (vb == null) continue;
      final copy = vb.numbered;
      final call = vb.call;
      final retire = call == null ? null : {'ev': 'retire', 'copy': copy, 'div': call['div'], 'seq': call['seq']};
      if (to == null) {
        events.add({'ev': 'unsort', 'copy': copy, 'by': by});
        if (retire != null) events.add(retire);
        if (limit != null) {
          size += utf8.encode(jsonEncode(events.sublist(before))).length + 1;
          if (size >= limit) await flush();
        }
        continue;
      }
      final seq = next[to] ?? 1;
      next[to] = seq + 1;
      events
        ..add({'ev': 'place', 'copy': copy, 'div': to, 'by': by})
        ..addAll([?retire])
        ..add({'ev': 'assign', 'copy': copy, 'div': to, 'seq': seq});
      placed.add(PlacedBook(before: b, shelf: to, callNumber: cdsCallText(to, seq)));
      if (limit != null) {
        size += utf8.encode(jsonEncode(events.sublist(before))).length + 1;
        if (size >= limit) await flush();
      }
    }
    await flush();
    // The numbers as the logs now resolve them (a clash with another device's claim shows its suffix).
    return [
      for (final p in done) PlacedBook(before: p.before, shelf: p.shelf, callNumber: book(p.before.id)?.callNumber ?? p.callNumber),
    ];
  }

  @override
  Future<Placement> place(List<(ShelfBook, String)> moves) async => Placement(await _write([for (final m in moves) (m.$1, m.$2)], by: 'user'));

  @override
  Future<void> undo(Placement placement) async {
    await _write([
      for (final p in placement.books)
        if (book(p.before.id) case final now?) (now, p.before.shelf),
    ], by: 'user');
  }

  /// Back to Unsorted (`unsort`, and its number retired); the book stays in its library.
  @override
  Future<void> unsort(ShelfBook book) => _write([(book, null)], by: 'user');

  @override
  Future<void> readInstead(ShelfBook book, String copy) => _append([{'ev': 'prefer', 'copy': copy}]);

  @override
  Future<void> notSame(ShelfBook book, String copy) {
    // apart from every other file of the book, so it stands alone whatever linked them
    final others = [for (final c in _vb(book).copies) if (c['copy'] != copy) c['copy'] as String];
    return _append([for (final o in others) {'ev': 'notsame', 'copy': copy, 'with': o, 'by': 'user'}]);
  }

  @override
  Future<ShelfBook?> sameAs(ShelfBook book, ShelfBook other) async {
    final a = _vb(book).reading, b = _vb(other).reading;
    if (a == b) return this.book(book.id);
    await _append([{'ev': 'same', 'copy': a, 'with': b, 'by': 'user', 'how': 'user'}]);
    return this.book(a);
  }

  @override
  Future<void> unjoin(ShelfBook book, ShelfBook other) {
    final a = book.reading ?? book.id, b = other.reading ?? other.id;
    return _append([{'ev': 'notsame', 'copy': a, 'with': b, 'by': 'user'}]);
  }

  @override
  Future<void> retitle(ShelfBook book, String title) => _append([{'ev': 'title', 'copy': _vb(book).reading, 'title': title}]);

  @override
  Future<void> hide(ShelfBook book, {bool hidden = true}) => _append([{'ev': hidden ? 'remove' : 'restore', 'copy': _vb(book).reading}]);

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    libraries?.removeListener(_onLibraries);
    super.dispose();
  }
}

extension on String {
  String? get emptyToNull => isEmpty ? null : this;
}
