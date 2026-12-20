import 'dart:async';

import '../../../app/lib/settings/recovery_retry.dart';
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
    this.purgeExpiredFiles,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Map<String, dynamic> Function(String, Map<String, dynamic>) notebook;
  final HistoryOps history;
  final Future<void> Function() applySharedChanges;
  final void Function(String) log;
  final void Function()? notebookPurged;
  final Future<bool> Function()? purgeExpiredFiles;
  final DateTime Function() _now;
  Timer? _timer;
  Duration? _interval;
  final _retry = RecoveryRetry();
  Future<Map<String, bool>>? _sweeping;

  ({bool expired, bool pending, DateTime? next}) _notebookStatus() {
    final status = notebook('recovery_list', const {});
    final now = _now().millisecondsSinceEpoch;
    final pending = (status['files_pending'] as int? ?? 0) > 0;
    var expired = false;
    int? next;
    for (final batch in (status['batches'] as List).cast<Map>()) {
      final end = batch['expires_at'] as int;
      if (end <= now) {
        expired = true;
      } else if (next == null || end < next) {
        next = end;
      }
    }
    return (expired: expired, pending: pending, next: next == null ? null : DateTime.fromMillisecondsSinceEpoch(next, isUtc: true));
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

  Future<void> _background({bool atDeadline = false}) async {
    if ((atDeadline || _retry.ready(_now())) && status()['has_due'] == true) await sweep();
    _schedule();
  }

  void _schedule() {
    _timer?.cancel();
    final interval = _interval;
    if (interval == null) return;
    final retry = _retry.retryAt?.difference(_now());
    var delay = retry != null && retry > Duration.zero ? retry : interval;
    var atDeadline = false;
    try {
      final now = _now();
      for (final end in [?_notebookStatus().next, ?history.nextExpiry]) {
        final left = end.difference(now);
        if (left > Duration.zero && left <= delay) {
          delay = left;
          atDeadline = true;
        }
      }
    } catch (_) {
      // Try again after the normal interval if either store is unavailable.
    }
    _timer = Timer(delay, () => unawaited(_background(atDeadline: atDeadline)));
  }

  Future<Map<String, bool>> sweep() => _sweeping ??= _sweep().whenComplete(() => _sweeping = null);

  Map<String, bool> status({bool failed = false}) {
    try {
      final notebook = _notebookStatus();
      return {
        'has_due': failed || notebook.expired || notebook.pending || history.hasExpiryWork,
        if (failed) 'recovery_warning': true,
      };
    } catch (_) {
      return {'has_due': true, 'recovery_warning': true};
    }
  }

  Future<Map<String, bool>> _sweep() async {
    var failed = false;
    try {
      final due = _notebookStatus();
      if (due.expired) await applySharedChanges();
      if (due.expired || due.pending) {
        final result = notebook('recovery_purge_expired', const {});
        if ((result['purged'] as int? ?? 0) > 0) notebookPurged?.call();
      }
    } catch (_) {
      failed = true;
    }
    // Chat expiry can still make progress when the notebook pass cannot.
    try {
      history.purgeExpired();
    } catch (_) {
      failed = true;
    }
    final result = status(failed: failed);
    if (result['has_due'] == true) {
      _retry.failed(_now(), _interval ?? const Duration(minutes: 1));
      log('recently deleted: some expired items still need cleanup');
      return {...result, 'recovery_warning': true};
    }
    _retry.reset();
    return result;
  }

  @override
  bool handles(String op) => op == 'recovery.expiryStatus' || op == 'recovery.sweep';

  @override
  Future<Object?> handle(String op, Map<String, dynamic> args) async {
    if (op != 'recovery.sweep') return status();
    final result = await sweep();
    _schedule();
    // The sync engine runs its own background sweep. Clean up asks it to run now.
    try {
      if (await purgeExpiredFiles?.call() != true) return result;
    } catch (_) {
      // Keep the cleanup warning when the file sweep could not finish.
    }
    return {...result, 'has_due': true, 'recovery_warning': true};
  }
}
