import 'dart:convert';
import 'dart:collection';
import 'dart:io';
import 'dart:async';
import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:cache_search/temporary_file.dart';
import '../app_fs.dart';
import '../platform.dart' as platform;
import 'tccc_model.dart';
import 'tccc_browser_base.dart';
import 'tccc_browser_stub.dart'
    if (dart.library.js_interop) 'tccc_browser_web.dart'
    as browser;

/// Dedicated application support files. Never registered with notebooks, search, model publication, or sync.
class TcccStore {
  TcccStore({AppFs? fs, Directory? supportOverride, this.diagnostics}) {
    _browser = fs == null ? browser.createBrowserRecords() : null;
    _fs =
        fs ??
        (_browser == null
            ? createAppFs(supportOverride: supportOverride)
            : null);
  }
  final DiagnosticRecorderGetter? diagnostics;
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
    final recorder = diagnosticRecorder(diagnostics);
    final span = diagnosticBegin(() => recorder, DiagnosticOperation.tcccRead,
        suboperation: DiagnosticSuboperation.tcccList);
    try {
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
            final r = await runWithDiagnosticContext(span,
                () => read(id, diagnostics: () => recorder));
            if (r != null) out.add(r);
          } catch (e) {
            span?.event(DiagnosticPhase.ignored, reason: _tcccReason(e));
            issues.add(TcccReadIssue(id));
          }
        }
      }
      out.sort((a, b) => b.updated.compareTo(a.updated));
      final result = TcccListing(out, issues);
      span?.end(issues.isEmpty ? DiagnosticOutcome.succeeded : DiagnosticOutcome.completedUnknown,
          reason: issues.isEmpty ? DiagnosticReason.none : DiagnosticReason.unknown);
      return result;
    } catch (e) {
      _tcccFailure(span, e);
      rethrow;
    }
  }

  Future<TcccRecord?> read(String id, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = diagnosticBegin(() => recorder, DiagnosticOperation.tcccRead,
        suboperation: DiagnosticSuboperation.tcccRead);
    try {
      final path = _path(id);
      final text = _browser != null
          ? await _browser.read(id)
          : await _fs!.readString(AppRoot.support, path);
      if (text == null) {
        span?.end(DiagnosticOutcome.skipped, reason: DiagnosticReason.unavailable);
        return null;
      }
      final record = TcccRecord.fromJson(
        (jsonDecode(text) as Map).cast<String, dynamic>(),
      );
      if (record.id != id) {
        throw const FormatException('Record identifier does not match its file');
      }
      span?.end(DiagnosticOutcome.succeeded);
      return record;
    } catch (e) {
      _tcccFailure(span, e);
      rethrow;
    }
  }

  Future<void> save(TcccRecord record) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = diagnosticBegin(() => recorder, DiagnosticOperation.tcccWrite,
        suboperation: DiagnosticSuboperation.tcccSave);
    try {
      await _ready();
      final copy = record.copy()
        ..updated = DateTime.now().toUtc().toIso8601String();
      final path = _path(copy.id);
      final text = jsonEncode(copy.toJson());
      final publication = diagnosticBegin(() => recorder, DiagnosticOperation.publish,
          suboperation: DiagnosticSuboperation.tcccPublish, parent: span?.context);
      try {
        if (_browser != null) {
          await _browser.write(copy.id, text);
        } else if (platform.isWindows) {
          // The shared Windows retry helper can delete an old target. Patient records fail closed instead.
          final target = File('${await _fs!.rootPath(AppRoot.support)}/$path');
          final writer = await TemporaryFile.acquire(target);
          final temp = writer.file;
          try {
            writer.recoverLegacy('.${copy.id}.', '.tmp');
            await temp.writeAsString(text, flush: true);
            await temp.rename(target.path);
            publication?.end(DiagnosticOutcome.succeeded);
          } catch (e) {
            // Observe the primary write/rename failure before original cleanup can override it.
            _tcccFailure(publication, e);
            rethrow;
          } finally {
            writer.close();
          }
        } else {
          await _fs!.writeStringAtomic(AppRoot.support, path, text);
        }
        publication?.end(DiagnosticOutcome.succeeded);
      } catch (e) {
        _tcccFailure(publication, e);
        rethrow;
      }
      record.updated = copy.updated;
      span?.end(DiagnosticOutcome.succeeded);
    } catch (e) {
      _tcccFailure(span, e);
      rethrow;
    }
  }

  Future<void> delete(String id) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = diagnosticBegin(() => recorder, DiagnosticOperation.tcccWrite,
        suboperation: DiagnosticSuboperation.tcccDelete);
    try {
      final path = _path(id);
      if (_browser != null) {
        await _browser.delete(id);
      } else {
        await _fs!.delete(AppRoot.support, path);
      }
      span?.end(DiagnosticOutcome.succeeded);
    } catch (e) {
      _tcccFailure(span, e);
      rethrow;
    }
  }
}

DiagnosticReason _tcccReason(Object error) => error is CacheSearchException ? diagnosticCoreFailureReason(error.code)
    : error is FormatException ? DiagnosticReason.decode
    : error is FileSystemException ? DiagnosticReason.io
    : error is TimeoutException ? DiagnosticReason.timeout : DiagnosticReason.exception;

void _tcccFailure(DiagnosticSpan? span, Object error) => span?.end(
    error is CacheSearchException && diagnosticCoreFailureIsCancellation(error.code) ? DiagnosticOutcome.cancelled
        : error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed,
    reason: _tcccReason(error));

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
