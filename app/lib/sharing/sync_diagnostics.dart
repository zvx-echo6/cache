import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import '../browse/free_space.dart';
import '../platform/app_log.dart';

abstract interface class SyncSpaceProbe {
  Future<List<int?>> read(List<String> paths);
  void dispose();
}

/// Observes an already obtained status. No engine call, log drain, or policy change.
/// Only allowlisted enums, booleans and numbers can reach the Detailed log.
class SyncDiagnostics {
  SyncDiagnostics({
    bool Function()? enabled,
    void Function(String)? write,
    SyncSpaceProbe? space,
    DateTime Function()? clock,
  }) : _enabled = enabled ?? (() => appLog.writes(LogLevel.detailed)),
       _write = write ?? logDetail,
       _space = space ?? IsolateSyncSpaceProbe(),
       _clock = clock ?? DateTime.now;

  final bool Function() _enabled;
  final void Function(String) _write;
  final SyncSpaceProbe _space;
  final DateTime Function() _clock;
  DateTime? _last;
  DateTime? _lastStatus;
  bool _capacityDisabled = false;
  String? _previous;
  bool _busy = false;
  bool _disposed = false;

  void observe(Map<String, dynamic> status, {required String storePath}) {
    if (_disposed || _busy || !_enabled()) return;
    final now = _clock();
    if (_last != null && now.difference(_last!) < const Duration(seconds: 30)) {
      return;
    }
    _last = now;
    _busy = true;
    final summary = _summary(status);
    final notebooks = _maps(
      status['shares'],
    ).where((s) => s['id'] == 'notebooks').firstOrNull;
    final destination = notebooks?['path'];
    // Paths only cross into the private worker; neither path nor raw status is logged.
    final paths = [storePath, if (destination is String) destination];
    unawaited(_sample(summary, paths));
  }

  Future<void> _sample(Map<String, Object?> summary, List<String> paths) async {
    try {
      if (_capacityDisabled) throw TimeoutException('Capacity probe disabled');
      final space = await _space.read(paths);
      int? at(int i) => i < space.length ? space[i] : null;
      summary.addAll({
        'store_free_bytes': at(0),
        'store_allowed_bytes': at(1),
        'destination_free_bytes': at(2),
        'destination_allowed_bytes': at(3),
      });
    } catch (e) {
      if (e is TimeoutException) {
        _capacityDisabled = true;
        _space.dispose();
      }
      summary['probe_error_type'] = e.runtimeType.toString();
    } finally {
      _busy = false;
    }
    summary['capacity_disabled'] = _capacityDisabled;
    if (_disposed || !_enabled()) return;
    final text = jsonEncode(summary);
    if (text == _previous) return;
    _previous = text;
    try {
      _write('Sync diagnostic: $text');
    } catch (_) {
      /* Diagnostics never affect sync. */
    }
  }

  // Breadcrumbs surround the existing await; they never await, retry or cancel it.
  SyncStatusTrace? beginStatus() {
    if (_disposed || !_enabled()) return null;
    final now = _clock();
    if (_lastStatus != null &&
        now.difference(_lastStatus!) < const Duration(seconds: 30)) {
      return null;
    }
    _lastStatus = now;
    _emit({'stage': 'status_begin'});
    return SyncStatusTrace();
  }

  void endStatus(SyncStatusTrace? trace, {Object? error}) {
    if (trace == null || trace.finished) return;
    trace.finished = true;
    trace.watch.stop();
    _emit({
      'stage': 'status_end',
      'elapsed_ms': trace.watch.elapsedMilliseconds,
      if (error != null) 'error_type': error.runtimeType.toString(),
    });
  }

  void _emit(Map<String, Object?> fields) {
    if (_disposed || !_enabled()) return;
    try {
      _write('Sync diagnostic: ${jsonEncode(fields)}');
    } catch (_) {
      /* Log only. */
    }
  }

  void dispose() {
    _disposed = true;
    _space.dispose();
  }
}

class SyncStatusTrace {
  final watch = Stopwatch()..start();
  bool finished = false;
}

Iterable<Map> _maps(Object? value) =>
    value is List ? value.whereType<Map>() : const [];
num? _number(Object? v) => v is num && v.isFinite ? v : null;
String _enum(Object? v, Set<String> allowed) =>
    v is String && allowed.contains(v) ? v : 'unknown';

Map<String, Object?> _summary(Map<String, dynamic> s) {
  final peers = _maps(s['peers']).toList();
  final waiting = _maps(s['waiting']).toList();
  final notebook = _maps(
    s['shares'],
  ).where((v) => v['id'] == 'notebooks').firstOrNull;
  final transfer = s['transfer'];
  final move = s['store_move'];
  return {
    'rounds': _number(s['rounds']), 'last_round': _number(s['last_round']),
    'reserve_bytes': _number(s['reserve_bytes']), 'paused': s['paused'] != null,
    'network': s['network'] == true, 'ip_network': s['ip_network'] == true,
    'transfer': transfer is Map,
    'transfer_done': transfer is Map ? _number(transfer['done']) : null,
    'transfer_size': transfer is Map ? _number(transfer['size']) : null,
    'store_move': move is Map,
    'store_move_done': move is Map ? _number(move['done']) : null,
    'store_move_total': move is Map ? _number(move['total']) : null,
    'peer_count': peers.length,
    'peer_error_count': peers.where((p) => p['error'] != null).length,
    // Slots are local to this snapshot, never peer identities.
    'peers': [
      for (final p in peers)
        {
          'live': p['live'] == true,
          'last_seen': _number(p['last_seen']),
          'unconfirmed': p['unconfirmed'] == true,
          'fetching': p['fetching'] is Map,
          'fetching_done': p['fetching'] is Map
              ? _number((p['fetching'] as Map)['done'])
              : null,
          'fetching_size': p['fetching'] is Map
              ? _number((p['fetching'] as Map)['size'])
              : null,
          'error': p['error'] != null,
          'speed': _enum(p['speed'], {'fast', 'medium', 'slow'}),
          'via': _enum(p['via'], {
            'wifi',
            'bluetooth',
            'reticulum',
            'direct',
            'relay',
          }),
        },
    ],
    'waiting_count': waiting.length,
    'waiting_bytes': waiting.fold<num>(
      0,
      (a, v) => a + (_number(v['size']) ?? 0),
    ),
    'waiting_wifi_count': waiting
        .where((v) => v['reason'] == 'Bigger files wait for Wi-Fi')
        .length,
    'waiting_faster_count': waiting
        .where((v) => v['reason'] == 'Waiting for a faster connection')
        .length,
    'notebooks_registered': notebook != null,
    'notebooks_files': _number(notebook?['files']),
    'notebooks_bytes': _number(notebook?['bytes']),
    'notebooks_pending_files': _number(notebook?['pending_files']),
    'notebooks_pending_bytes': _number(notebook?['pending_bytes']),
  };
}

/// Capacity calls run off the app isolate. One worker, a five-second wait
/// deadline, no native callbacks and no retained app/engine references. A timeout
/// permanently disables this probe: kill cannot interrupt a blocked native call.
class IsolateSyncSpaceProbe implements SyncSpaceProbe {
  IsolateSyncSpaceProbe({this.timeout = const Duration(seconds: 5)});
  final Duration timeout;
  _SpaceJob? _job;
  bool _timedOut = false;
  bool _disposed = false;
  @override
  Future<List<int?>> read(List<String> paths) {
    if (_timedOut) {
      return Future.error(TimeoutException('Capacity probe disabled'));
    }
    if (_disposed) return Future.error(StateError('Disposed'));
    if (_job != null) return Future.error(StateError('Busy'));
    final job = _SpaceJob(timeout);
    _job = job;
    return job
        .start(paths)
        .catchError((Object e) {
          if (e is TimeoutException) _timedOut = true;
          throw e;
        })
        .whenComplete(() {
          if (identical(_job, job)) _job = null;
        });
  }

  @override
  void dispose() {
    _disposed = true;
    _job?.finish(error: StateError('Disposed'));
    _job = null;
  }
}

class _SpaceJob {
  _SpaceJob(this.timeout);
  final Duration timeout;
  final _done = Completer<List<int?>>();
  final _result = ReceivePort();
  final _error = ReceivePort();
  Isolate? _isolate;
  Timer? _deadline;
  Future<List<int?>> start(List<String> paths) {
    _result.listen((value) {
      if (value is List && value.every((v) => v == null || v is int)) {
        finish(value: value.cast<int?>());
      } else {
        finish(error: StateError('Invalid capacity result'));
      }
    });
    _error.listen((_) => finish(error: StateError('Capacity worker failed')));
    _deadline = Timer(
      timeout,
      () => finish(error: TimeoutException('Capacity probe')),
    );
    Isolate.spawn(_readCapacity, (
      paths,
      _result.sendPort,
    ), onError: _error.sendPort).then((isolate) {
      if (_done.isCompleted) {
        isolate.kill(priority: Isolate.immediate);
      } else {
        _isolate = isolate;
      }
    }, onError: (Object e) => finish(error: e));
    return _done.future;
  }

  void finish({List<int?>? value, Object? error}) {
    if (_done.isCompleted) return;
    _deadline?.cancel();
    _isolate?.kill(priority: Isolate.immediate);
    _result.close();
    _error.close();
    if (error != null) {
      _done.completeError(error);
    } else {
      _done.complete(value!);
    }
  }
}

void _readCapacity((List<String>, SendPort) args) {
  args.$2.send([
    for (final path in args.$1) ...[
      freeBytesOnDisk(path),
      allowedBytesOnDisk(path),
    ],
  ]);
}
