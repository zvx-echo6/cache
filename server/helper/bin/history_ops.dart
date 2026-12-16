import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../../../app/lib/settings/retention.dart';
import '../../../packages/cache_search/lib/src/errors.dart';
import '../../../packages/cache_search/lib/temporary_file.dart';
import 'line_protocol.dart';

/// Cache for Linux keeps one JSON file per chat. The helper owns the retention
/// clock and serializes history operations with expiry. Tabs receive live rows,
/// held summaries, and purged IDs, each tracked by the same revision counter.
class HistoryOps implements OpHandler {
  HistoryOps(
    this.dir, {
    DateTime Function()? now,
    void Function(String message)? log,
    void Function(File file)? deleteFile,
  }) : _now = now ?? DateTime.now,
       _delete = deleteFile ?? ((f) => f.deleteSync()),
       _log = log ?? ((m) => stderr.writeln('cache_core_helper: $m')) {
    _load();
    _sweepSafely();
  }

  final Directory dir;
  final void Function(String message) _log;
  final void Function(File file) _delete;
  final DateTime Function() _now;

  final Map<int, Map<String, dynamic>> _convs = {};
  List<({int id, int rev})> _tombs = [];
  Set<int> _purgedIds = {};
  Set<int> _pendingUnlinks = {};
  final Map<String, int> _bulkResults = {};
  int _rev = 0;
  int _floor = 0;
  int _forgottenThrough = -1;
  int _highestPurged = -1;
  int _savedWatermark = -1;
  bool _readable = true;
  Timer? _expiry;

  static const int _maxTombs = 2000;
  static const int _maxRetired = 8000;
  static const int _maxBulkResults = 256;
  static const Set<String> _fields = {'title', 'titleSource', 'pinned', 'model', 'updated', 'numbering'};
  static const _stale = CacheSearchException('history_stale', 'The conversation changed or is no longer available');

  File _file(int id) => File('${dir.path}/c$id.json');
  File get _journal => File('${dir.path}/tombstones.json');
  // IDs only. This independently protects content awaiting unlink if the
  // revision journal becomes unreadable.
  File get _unlinkJournal => File('${dir.path}/pending-purges.json');
  // A malformed revision journal loses every ID it held. Remember their
  // upper bound independently before unlinking the corresponding files.
  File get _watermarkFile => File('${dir.path}/purge-watermark.json');

  /// Sweeps even when no browser has opened Ask.
  void startExpiry({Duration interval = const Duration(minutes: 1)}) {
    _expiry ??= Timer.periodic(interval, (_) => _sweepSafely());
  }

  void stopExpiry() {
    _expiry?.cancel();
    _expiry = null;
  }

  void _sweepSafely() {
    if (!_readable) return;
    try {
      purgeExpired();
    } catch (e) {
      _log('history: expiry sweep failed: $e');
    }
  }

  void _load() {
    try {
      var rebuilding = false;
      if (_watermarkFile.existsSync()) {
        _savedWatermark = jsonDecode(_watermarkFile.readAsStringSync()) as int;
      }
      if (_journal.existsSync()) {
        try {
          _loadTombstones();
        } catch (e) {
          if (e is! FormatException && e is! TypeError && e is! ArgumentError && e is! CacheSearchException) rethrow;
          _quarantineTombstones(e);
          rebuilding = true;
        }
        if (!rebuilding) {
          _saveWatermark();
          // The intent file is written first on purge. A valid revision
          // journal is authoritative if power was lost between the writes.
          if (_unlinkJournal.existsSync() || _pendingUnlinks.isNotEmpty) {
            _write(_unlinkJournal, _pendingUnlinks.toList());
          }
        }
      }
      if (!dir.existsSync()) return;
      for (final f in dir.listSync().whereType<File>()) {
        final name = f.uri.pathSegments.last;
        if (!name.startsWith('c') || !name.endsWith('.json')) continue;
        final fileId = int.tryParse(name.substring(1, name.length - 5));
        if (fileId == null) continue;
        if (_purgedIds.contains(fileId) || _pendingUnlinks.contains(fileId)) {
          _pendingUnlinks.add(fileId);
          continue;
        }
        try {
          final row = (jsonDecode(f.readAsStringSync()) as Map).cast<String, dynamic>();
          final id = (row['id'] as num).toInt();
          final rev = (row['rev'] as num).toInt();
          if (id != fileId || row['messages'] is! List) throw const FormatException('invalid chat file');
          if (rebuilding && row['deletedAt'] is int) {
            final deletedAt = row['deletedAt'] as int;
            row['deleted'] = true;
            if (row['expiresAt'] is! int) {
              row['expiresAt'] = _retention().deadline(DateTime.fromMillisecondsSinceEpoch(deletedAt, isUtc: true)).millisecondsSinceEpoch;
            }
            if (row['deletionId'] is! String) row['deletionId'] = 'recovered-$id-$deletedAt';
            if (row['heldBytes'] is! int) row['heldBytes'] = utf8.encode(jsonEncode(row)).length;
          } else if (row['deleted'] == true && (row['expiresAt'] is! int || row['deletionId'] is! String ||
              row['deletedAt'] is! int || row['heldBytes'] is! int)) {
            // Legacy hidden files ordinarily follow the old startup purge.
            row.remove('expiresAt');
          }
          _convs[id] = row;
          if (rev > _rev) _rev = rev;
        } catch (e) {
          _log('history: skipped $name: $e');
        }
      }
      if (rebuilding) {
        final now = _now().millisecondsSinceEpoch;
        _floor = _rev = now > _rev ? now : _rev + 1;
        _saveTombstones(recent: _tombs, purged: _purgedIds, pending: _pendingUnlinks, floor: _floor, bulkResults: _bulkResults);
      }
    } catch (e) {
      // The tombstones must be readable before any leftover chat files can be served.
      _readable = false;
      _log('history: cannot open ${dir.path}: $e');
    }
  }

  void _quarantineTombstones(Object error) {
    _pendingUnlinks = {};
    if (_unlinkJournal.existsSync()) {
      _pendingUnlinks.addAll((jsonDecode(_unlinkJournal.readAsStringSync()) as List).cast<int>());
    }
    final stamp = _now().toUtc().microsecondsSinceEpoch;
    var path = '${_journal.path}.bad-$stamp';
    for (var suffix = 1; File(path).existsSync(); suffix++) {
      path = '${_journal.path}.bad-$stamp-$suffix';
    }
    _journal.renameSync(path);
    _tombs = [];
    _purgedIds = {..._pendingUnlinks};
    _bulkResults.clear();
    _rev = _floor = 0;
    _highestPurged = _largestId(_pendingUnlinks, _savedWatermark);
    _forgottenThrough = _highestPurged;
    _log('history: moved malformed tombstones to $path: $error');
  }

  static List<T> _newest<T>(Iterable<T> source, int limit) {
    final list = source.toList();
    return list.length <= limit ? list : list.sublist(list.length - limit);
  }

  static int _largestId(Iterable<int> ids, int previous) => ids.fold(previous, math.max);

  void _saveWatermark() {
    if (_highestPurged <= _savedWatermark) return;
    _write(_watermarkFile, _highestPurged);
    _savedWatermark = _highestPurged;
  }

  void _loadTombstones() {
    final json = jsonDecode(_journal.readAsStringSync());
    final legacy = json is List;
    final recent = legacy ? json : (json as Map)['recent'] as List;
    if (!legacy) _pendingUnlinks.addAll((json['pendingUnlinks'] as List).cast<int>());
    for (final raw in recent) {
      try {
        final id = _id((raw as Map)['id'], 'id');
        _purgedIds.add(id);
        final rev = (raw['rev'] as num).toInt();
        _tombs.add((id: id, rev: rev));
        if (rev > _rev) _rev = rev;
      } catch (e) {
        if (!legacy) rethrow;
        _log('history: skipped a legacy tombstone revision: $e');
      }
    }
    if (legacy && _tombs.length >= _maxTombs) {
      // Older helpers kept only the most recent 2,000 records.
      _floor = _tombs.first.rev - 1;
    }
    if (!legacy) {
      _floor = json['floor'] as int;
      final allRetired = (json['retired'] as List).cast<int>();
      final retired = _newest(allRetired, _maxRetired);
      _forgottenThrough = _largestId(allRetired.take(allRetired.length - retired.length), json['forgottenThrough'] as int? ?? -1);
      _purgedIds = {...retired, ..._purgedIds};
      _bulkResults.addEntries(_newest((json['bulkResults'] as Map? ?? const {}).cast<String, int>().entries, _maxBulkResults));
    }
    _highestPurged = _largestId({..._purgedIds, ..._pendingUnlinks}, math.max(_forgottenThrough, _savedWatermark));
    if (_floor > _rev) _rev = _floor;
  }

  void _write(File f, Object json) {
    TemporaryFile? writer;
    try {
      dir.createSync(recursive: true);
      writer = TemporaryFile.acquireSync(f);
      writer.recoverLegacy('${f.uri.pathSegments.last}.', '.tmp', pidToken: true);
      final tmp = writer.file;
      tmp.writeAsStringSync(jsonEncode(json), flush: true);
      tmp.renameSync(f.path);
    } catch (e) {
      throw CacheSearchException('io_error', 'History could not be saved: $e');
    } finally {
      writer?.close();
    }
  }

  void _save(Map<String, dynamic> row) {
    final id = row['id'] as int;
    row['rev'] = _rev + 1;
    _write(_file(id), row);
    _rev++;
    _convs[id] = row;
  }

  void _saveTombstones({
    required List<({int id, int rev})> recent,
    required Set<int> purged,
    required Set<int> pending,
    required int floor,
    required Map<String, int> bulkResults,
    int? forgottenThrough,
  }) {
    final recentIds = {for (final t in recent) t.id};
    _write(_journal, {
      'recent': [for (final t in recent) {'id': t.id, 'rev': t.rev}],
      'retired': _newest(purged.where((id) => !recentIds.contains(id)), _maxRetired),
      'pendingUnlinks': pending.toList(),
      'floor': floor,
      'forgottenThrough': forgottenThrough ?? _forgottenThrough,
      'bulkResults': bulkResults,
    });
  }

  void _retryUnlinks() {
    _saveWatermark();
    if (_pendingUnlinks.isEmpty) return;
    _write(_unlinkJournal, _pendingUnlinks.toList());
    final remaining = <int>{};
    for (final id in _pendingUnlinks) {
      try {
        final f = _file(id);
        // The lease also clears an abandoned temporary copy of this chat.
        final writer = TemporaryFile.acquireSync(f);
        try {
          if (f.existsSync()) _delete(f);
        } finally {
          writer.close();
        }
      } catch (e) {
        remaining.add(id);
        _log('history: cannot delete c$id.json (purged, will retry): $e');
      }
    }
    if (remaining.length != _pendingUnlinks.length) {
      // A stale pending entry is safe if this write fails. It will be retried.
      _saveTombstones(recent: _tombs, purged: _purgedIds, pending: remaining, floor: _floor, bulkResults: _bulkResults);
      _pendingUnlinks = remaining;
      _write(_unlinkJournal, remaining.toList());
    }
  }

  int _drop(List<int> ids, {String? request}) {
    if (request != null && _bulkResults.containsKey(request)) return _bulkResults[request]!;
    if (ids.isEmpty && request == null) return 0;
    var nextRev = _rev;
    final added = [for (final id in ids) (id: id, rev: ++nextRev)];
    var recent = [..._tombs, ...added];
    var floor = _floor;
    var forgotten = _forgottenThrough;
    if (recent.length > _maxTombs) {
      final trim = recent.length - _maxTombs;
      floor = recent[trim - 1].rev;
      forgotten = _largestId(recent.take(trim).map((t) => t.id), forgotten);
      recent = recent.sublist(trim);
    }
    final recentIds = {for (final t in recent) t.id};
    final previouslyPurged = {..._purgedIds, ...ids};
    final retired = previouslyPurged.where((id) => !recentIds.contains(id)).toList();
    final kept = _newest(retired, _maxRetired);
    forgotten = _largestId(retired.take(retired.length - kept.length), forgotten);
    final purged = {...kept, ...recentIds};
    final pending = {..._pendingUnlinks, ...ids};
    final bulkResults = Map.fromEntries(_newest(
      {..._bulkResults, ?request: ids.length}.entries,
      _maxBulkResults,
    ));
    // Commit the permanent IDs before removing any content, including on a wipe.
    if (ids.isNotEmpty) _write(_unlinkJournal, pending.toList());
    try {
      _saveTombstones(recent: recent, purged: purged, pending: pending, floor: floor, bulkResults: bulkResults, forgottenThrough: forgotten);
    } catch (_) {
      if (ids.isNotEmpty) {
        try {
          _write(_unlinkJournal, _pendingUnlinks.toList());
        } catch (e) {
          _log('history: could not reset the pending purge journal: $e');
        }
      }
      rethrow;
    }
    _rev = nextRev;
    _floor = floor;
    _forgottenThrough = forgotten;
    _highestPurged = _largestId(ids, _highestPurged);
    _tombs = recent;
    _purgedIds = purged;
    _pendingUnlinks = pending;
    _bulkResults
      ..clear()
      ..addAll(bulkResults);
    for (final id in ids) {
      _convs.remove(id);
    }
    return ids.length;
  }

  int purgeExpired() {
    if (!_readable) throw const CacheSearchException('io_error', 'History storage could not be opened');
    final now = _now().millisecondsSinceEpoch;
    return _purgeBatch([
      for (final row in _convs.values)
        if (row['deleted'] == true && _expired(row, now))
          row['id'] as int,
    ], null);
  }

  bool get hasExpiryWork {
    final now = _now().millisecondsSinceEpoch;
    return _pendingUnlinks.isNotEmpty ||
        _convs.values.any((row) => row['deleted'] == true && _expired(row, now));
  }

  DateTime? get nextExpiry {
    int? earliest;
    final current = _now().millisecondsSinceEpoch;
    for (final row in _convs.values) {
      final end = row['expiresAt'] as int?;
      if (row['deleted'] == true && end != null && end > current && (earliest == null || end < earliest)) {
        earliest = end;
      }
    }
    return earliest == null ? null : DateTime.fromMillisecondsSinceEpoch(earliest, isUtc: true);
  }

  static int _id(Object? v, String what) {
    if (v is int) return v;
    throw CacheSearchException('bad_args', '"$what" must be an integer');
  }

  static String _operationId(Object? v) {
    if (v is String && v.isNotEmpty && v.length <= 128) return v;
    throw const CacheSearchException('bad_args', 'An operation ID is required');
  }

  static void _checkField(String key, Object? v) {
    final ok = switch (key) {
      'title' || 'titleSource' || 'model' => v is String,
      'updated' => v is num,
      'pinned' => v is bool,
      'numbering' => v == null || v is String,
      _ => true,
    };
    if (!ok) throw CacheSearchException('bad_args', '"$key" has the wrong type');
  }

  static void _checkMessage(Map m) {
    bool str(String k) => m[k] is String;
    bool num_(String k) => m[k] == null || m[k] is num;
    if (!str('role') || !str('content') || m['message'] is! Map || !(m['citations'] == null || m['citations'] is List) ||
        !(m['error'] == null || m['error'] is String) || !(m['inTranscript'] == null || m['inTranscript'] is bool) ||
        !(m['navigationActions'] == null || m['navigationActions'] is List) ||
        !num_('created') || !num_('promptTokens') || !num_('generatedTokens') || !num_('durationMs')) {
      throw const CacheSearchException('bad_args', 'The message has a field of the wrong type');
    }
  }

  Map<String, dynamic> _live(Map<String, dynamic> args) {
    final row = _convs[_id(args['id'], 'id')];
    if (row == null || row['deleted'] == true || row['generation'] != args['generation']) throw _stale;
    return row;
  }

  bool _held(Map<String, dynamic>? row, String operationId) =>
      row != null && row['deleted'] == true && row['deletionId'] == operationId;

  bool _expired(Map<String, dynamic> row, int now) {
    final deadline = row['expiresAt'] as int?;
    return deadline == null || deadline <= now;
  }

  Map<String, dynamic> _summary(Map<String, dynamic> row) => {
    'id': row['id'],
    'title': row['title'],
    'operationId': row['deletionId'],
    'deletedAt': row['deletedAt'],
    'expiresAt': row['expiresAt'],
    'bytes': row['heldBytes'],
  };

  DeletedItemRetention _retention() {
    final prefs = File('${dir.parent.path}/preferences.json');
    try {
      if (!prefs.existsSync()) return DeletedItemRetention.defaultValue;
      final raw = jsonDecode(prefs.readAsStringSync()) as Map;
      return DeletedItemRetention.read(raw[DeletedItemRetention.preferenceKey]);
    } catch (e) {
      _log('history: cannot read the retention preference: $e');
      return DeletedItemRetention.defaultValue;
    }
  }

  Map<String, dynamic> _sync(Map<String, dynamic> args) {
    final since = args['since'] as int? ?? 0;
    final full = since <= 0 || since < _floor || since > _rev;
    final live = <Map<String, dynamic>>[];
    final held = <Map<String, dynamic>>[];
    final gone = {for (final t in _tombs) if (full || t.rev > since) t.id};
    final now = _now().millisecondsSinceEpoch;
    for (final row in _convs.values) {
      final id = row['id'] as int;
      final changed = full || (row['rev'] as int) > since;
      if (row['deleted'] != true) {
        if (changed) live.add(row);
      } else if (_expired(row, now)) {
        // Hide at the deadline even if expiry has yet to write its tombstone.
        gone.add(id);
      } else if (changed) {
        if (args['retention'] == true) {
          held.add(_summary(row));
        } else {
          gone.add(id);
        }
      }
    }
    return {'rev': _rev, 'full': full, 'conversations': live, 'held': held, 'gone': gone.toList()};
  }

  int _purgeBatch(List<int> ids, String? request) {
    final count = _drop(ids, request: request);
    try {
      _retryUnlinks();
    } catch (e) {
      _log('history: could not update the unlink queue: $e');
    }
    return count;
  }

  @override
  bool handles(String op) => op.startsWith('history.');

  @override
  Object? handle(String op, Map<String, dynamic> a) {
    if (!_readable) throw const CacheSearchException('io_error', 'History storage could not be opened');
    switch (op) {
      case 'history.ping':
        return null;
      case 'history.sync':
        return _sync(a);
      case 'history.create':
        final c = a['conversation'];
        if (c is! Map) throw const CacheSearchException('bad_args', 'history.create needs a "conversation"');
        final id = _id(c['id'], 'conversation.id');
        final existing = _convs[id];
        if (id <= _forgottenThrough || _purgedIds.contains(id) || _pendingUnlinks.contains(id) ||
            existing?['deleted'] == true || existing?['generation'] != null) {
          throw _stale;
        }
        if (existing != null) return null;
        final now = _now().millisecondsSinceEpoch;
        _save({
          'id': id,
          'title': c['title'] is String ? c['title'] : '',
          'titleSource': c['titleSource'] is String ? c['titleSource'] : 'question',
          'created': c['created'] is num ? c['created'] : now,
          'updated': c['updated'] is num ? c['updated'] : now,
          'pinned': c['pinned'] == true,
          'model': c['model'] is String ? c['model'] : '',
          'voice': c['voice'] == true,
          'deleted': false,
          'numbering': null,
          'messages': <Map<String, dynamic>>[],
        });
        return null;
      case 'history.update':
        final c = _live(a);
        final f = a['fields'];
        if (f is! Map) return false;
        if (f.containsKey('deleted')) {
          throw const CacheSearchException('bad_args', 'Use a history deletion or restore operation');
        }
        final changes = <String, dynamic>{};
        for (final e in f.entries) {
          if (!_fields.contains(e.key)) continue;
          final key = e.key as String;
          _checkField(key, e.value);
          changes[key] = e.value;
        }
        if (changes.isNotEmpty) _save({...c, ...changes});
        return true;
      case 'history.addMessage':
        final c = _live(a);
        final m = a['message'];
        if (m is! Map) return false;
        final mid = _id(m['id'], 'message.id');
        _checkMessage(m);
        final list = c['messages'] as List;
        if (list.any((x) => (x as Map)['id'] == mid)) return false;
        _save({
          ...c,
          'messages': [...list, m],
          if (a['updated'] is num) 'updated': a['updated'],
          if (a['model'] is String) 'model': a['model'],
        });
        return true;
      case 'history.setNavigationActions':
        final c = _live(a);
        final list = [...c['messages'] as List];
        final index = list.indexWhere((x) => (x as Map)['id'] == a['messageId']);
        if (index == -1) return false;
        list[index] = {...list[index] as Map, 'navigationActions': a['actions'] is List ? a['actions'] : const []};
        _save({...c, 'messages': list});
        return true;
      case 'history.removeMessage':
        final c = _live(a);
        final list = [...c['messages'] as List];
        final before = list.length;
        list.removeWhere((x) => (x as Map)['id'] == a['messageId'] && x['inTranscript'] == false);
        if (list.length == before) return false;
        _save({...c, 'messages': list});
        return true;
      case 'history.delete':
        final operationId = _operationId(a['operationId']);
        final existing = _convs[_id(a['id'], 'id')];
        if (_held(existing, operationId)) return _summary(existing!);
        final c = _live(a);
        final deletedAt = _now().toUtc();
        final row = {
          ...c,
          'deleted': true,
          'deletionId': operationId,
          'deletedAt': deletedAt.millisecondsSinceEpoch,
          'expiresAt': _retention().deadline(deletedAt).millisecondsSinceEpoch,
        };
        row['heldBytes'] = utf8.encode(jsonEncode(row)).length;
        _save(row);
        return _summary(row);
      case 'history.restore':
        final operationId = _operationId(a['operationId']);
        final row = _convs[_id(a['id'], 'id')];
        if (!_held(row, operationId)) {
          return row?['deleted'] == false && row?['generation'] == operationId ? row : null;
        }
        if (_expired(row!, _now().millisecondsSinceEpoch)) return null;
        final live = {...row, 'deleted': false, 'generation': operationId}
          ..remove('deletionId')
          ..remove('deletedAt')
          ..remove('expiresAt')
          ..remove('heldBytes');
        _save(live);
        return live;
      case 'history.purge':
        final id = _id(a['id'], 'id');
        if (a['operationId'] == null) return false; // An older tab may dismiss its Undo.
        final operationId = _operationId(a['operationId']);
        if (_purgedIds.contains(id) || _pendingUnlinks.contains(id)) return true;
        if (!_held(_convs[id], operationId)) return false;
        return _purgeBatch([id], null) != 0;
      case 'history.purgeAll':
      case 'history.deleteAll':
        final request = a['requestId'] == null ? null : '$op:${_operationId(a['requestId'])}';
        return _purgeBatch([
          for (final row in _convs.values)
            if (op == 'history.deleteAll' || row['deleted'] == true) row['id'] as int,
        ], request);
      case 'history.purgeExpired':
      case 'history.purgeDeleted': // An older tab can only ask for the same expiry sweep.
        return purgeExpired();
      default:
        throw CacheSearchException('bad_op', 'No such op: $op');
    }
  }
}
