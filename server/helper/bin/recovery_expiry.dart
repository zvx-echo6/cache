import 'dart:async';

import '../../../packages/cache_search/lib/src/errors.dart';
import 'history_ops.dart';
import 'line_protocol.dart';

/// The host keeps recovery deadlines even with no browser connected.
class RecoveryExpiry implements OpHandler {
  RecoveryExpiry({
    required this.notebook,
    required this.history,
    required this.applySharedChanges,
    required this.log,
    this.notebookPurged,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Map<String, dynamic> Function(String, Map<String, dynamic>) notebook;
  final HistoryOps history;
  final Future<void> Function() applySharedChanges;
  final void Function(String) log;
  final void Function()? notebookPurged;
  final DateTime Function() _now;
  Timer? _timer;
  Duration? _interval;
  Future<void>? _sweeping;

  ({bool due, DateTime? next}) _notebookStatus() {
    final status = notebook('recovery_list', const {});
    final now = _now().millisecondsSinceEpoch;
    var due = (status['files_pending'] as int? ?? 0) > 0;
    int? next;
    for (final batch in (status['batches'] as List).cast<Map>()) {
      final end = batch['expires_at'] as int;
      if (end <= now) {
        due = true;
      } else if (next == null || end < next) {
        next = end;
      }
    }
    return (due: due, next: next == null ? null : DateTime.fromMillisecondsSinceEpoch(next, isUtc: true));
  }

  void start({Duration interval = const Duration(minutes: 1)}) {
    if (_interval != null) return;
    _interval = interval;
    unawaited(_background());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _interval = null;
  }

  Future<void> _background() async {
    try {
      if (history.hasExpiryWork || _notebookStatus().due) await sweep();
    } catch (e) {
      log('recently deleted: expiry will retry: $e');
    }
    final interval = _interval;
    if (interval == null) return;
    var delay = interval;
    try {
      final now = _now();
      for (final end in [?_notebookStatus().next, ?history.nextExpiry]) {
        final left = end.difference(now);
        if (left > Duration.zero && left < delay) delay = left;
      }
    } catch (_) {
      // Try again after the normal interval if either store is unavailable.
    }
    _timer = Timer(delay, () => unawaited(_background()));
  }

  Future<void> sweep() => _sweeping ??= _sweep().whenComplete(() => _sweeping = null);

  Future<void> _sweep() async {
    // Run chat expiry even if a notebook pass or its store cannot finish.
    try {
      if (_notebookStatus().due) {
        await applySharedChanges();
        final result = notebook('recovery_purge_expired', const {});
        if ((result['purged'] as int? ?? 0) > 0) notebookPurged?.call();
        if ((result['files_pending'] as int? ?? 0) > 0) {
          throw const CacheSearchException('io_error', 'Some retained files could not be removed. Clean up will retry.');
        }
      }
    } finally {
      history.purgeExpired();
    }
    if (history.hasExpiryWork) {
      throw const CacheSearchException('io_error', 'Some retained chats could not be removed. Clean up will retry.');
    }
  }

  @override
  bool handles(String op) => op == 'recovery.expiryStatus' || op == 'recovery.sweep';

  @override
  Future<Object?> handle(String op, Map<String, dynamic> args) async {
    if (op == 'recovery.sweep') await sweep();
    return {'has_due': _notebookStatus().due || history.hasExpiryWork};
  }
}
