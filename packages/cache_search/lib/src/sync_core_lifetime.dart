import 'dart:async';

/// Lifetime admission for one native handle. Calls remain concurrent; closing
/// fences new admission and waits for actual settlement, not caller timeouts.
/// Internal to the SyncCore binding; this does not own a native handle itself.
class SyncCoreLifetime {
  int _admitted = 0;
  bool _closing = false;
  Completer<void>? _idle;
  Future<void>? _closeFuture;

  bool tryAcquire() {
    if (_closing) {
      return false;
    }
    _admitted++;
    return true;
  }

  void release() {
    if (_admitted <= 0) {
      throw StateError('No admitted sync call');
    }
    _admitted--;
    if (_admitted == 0) {
      _idle?.complete();
    }
  }

  Future<void> close(Future<void> Function() nativeClose) {
    final existing = _closeFuture;
    if (existing != null) {
      return existing;
    }
    _closing = true;
    final done = Completer<void>();
    _closeFuture = done.future;
    if (_admitted > 0) {
      _idle = Completer<void>();
    }
    unawaited(_finishClose(nativeClose, done));
    return done.future;
  }

  Future<void> _finishClose(
    Future<void> Function() nativeClose,
    Completer<void> done,
  ) async {
    try {
      final idle = _idle;
      if (idle != null) {
        await idle.future;
      }
      await nativeClose();
      done.complete();
    } catch (error, stack) {
      done.completeError(error, stack);
    }
  }
}
