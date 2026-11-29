import 'dart:convert';
import 'dart:collection';
import 'dart:io';
import '../app_fs.dart';
import '../platform.dart' as platform;
import 'tccc_model.dart';
import 'tccc_browser_base.dart';
import 'tccc_browser_stub.dart'
    if (dart.library.js_interop) 'tccc_browser_web.dart'
    as browser;

/// Dedicated application support files. Never registered with notebooks, search, model publication, or sync.
class TcccStore {
  TcccStore({AppFs? fs, Directory? supportOverride}) {
    _browser = fs == null ? browser.createBrowserRecords() : null;
    _fs =
        fs ??
        (_browser == null
            ? createAppFs(supportOverride: supportOverride)
            : null);
  }
  late final AppFs? _fs;
  late final TcccBrowserRecords? _browser;
  static const folder = 'firstaid-records';
  Future<void> _ready() async {
    if (_fs != null) await _fs.mkdir(AppRoot.support, folder);
  }

  String _path(String id) {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
      throw const FormatException('Invalid record identifier');
    }
    return '$folder/$id.json';
  }

  Future<TcccListing> list() async {
    await _ready();
    final out = <TcccRecord>[];
    final issues = <TcccReadIssue>[];
    final names = _browser != null
        ? (await _browser.ids()).map((id) => '$id.json')
        : (await _fs!.list(
            AppRoot.support,
            folder,
          )).where((e) => !e.isDir).map((e) => e.name);
    for (final name in names) {
      if (RegExp(r'^[a-f0-9]{32}\.json$').hasMatch(name)) {
        final id = name.substring(0, 32);
        try {
          final r = await read(id);
          if (r != null) out.add(r);
        } catch (_) {
          issues.add(TcccReadIssue(id));
        }
      }
    }
    out.sort((a, b) => b.updated.compareTo(a.updated));
    return TcccListing(out, issues);
  }

  Future<TcccRecord?> read(String id) async {
    final path = _path(id);
    final text = _browser != null
        ? await _browser.read(id)
        : await _fs!.readString(AppRoot.support, path);
    if (text == null) return null;
    final record = TcccRecord.fromJson(
      (jsonDecode(text) as Map).cast<String, dynamic>(),
    );
    if (record.id != id) {
      throw const FormatException('Record identifier does not match its file');
    }
    return record;
  }

  Future<void> save(TcccRecord record) async {
    await _ready();
    final copy = record.copy()
      ..updated = DateTime.now().toUtc().toIso8601String();
    final path = _path(copy.id);
    final text = jsonEncode(copy.toJson());
    if (_browser != null) {
      await _browser.write(copy.id, text);
    } else if (platform.isWindows) {
      // The shared Windows retry helper can delete an old target. Patient records fail closed instead.
      final target = File('${await _fs!.rootPath(AppRoot.support)}/$path');
      final temp = File('${target.parent.path}/.${copy.id}.${tcccId()}.tmp');
      try {
        await temp.writeAsString(text, flush: true);
        await temp.rename(target.path);
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    } else {
      await _fs!.writeStringAtomic(AppRoot.support, path, text);
    }
    record.updated = copy.updated;
  }

  Future<void> delete(String id) async {
    final path = _path(id);
    if (_browser != null) {
      await _browser.delete(id);
    } else {
      await _fs!.delete(AppRoot.support, path);
    }
  }
}

/// Readable records and visible per-record failures; unreadable originals are never rewritten or removed.
class TcccReadIssue {
  const TcccReadIssue(this.id);
  final String id;
}

class TcccListing extends ListBase<TcccRecord> {
  TcccListing(List<TcccRecord> records, List<TcccReadIssue> issues)
    : records = List.unmodifiable(records),
      issues = List.unmodifiable(issues);
  final List<TcccRecord> records;
  final List<TcccReadIssue> issues;
  @override
  int get length => records.length;
  @override
  set length(int value) => throw UnsupportedError('Read-only listing');
  @override
  TcccRecord operator [](int index) => records[index];
  @override
  void operator []=(int index, TcccRecord value) =>
      throw UnsupportedError('Read-only listing');
}
