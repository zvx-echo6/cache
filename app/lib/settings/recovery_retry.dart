/// Automatic recovery work retries after one interval, then doubles the
/// interval on each failure up to two hours. Manual actions can still run.
class RecoveryRetry {
  static const _maximum = Duration(hours: 2);
  Duration? _delay;
  DateTime? _retryAt;

  DateTime? get retryAt => _retryAt;

  bool ready(DateTime now) => _retryAt?.isAfter(now) != true;

  void failed(DateTime now, Duration interval) {
    final next = _delay == null ? interval : _delay! * 2;
    _delay = next < _maximum ? next : _maximum;
    _retryAt = now.add(_delay!);
  }

  void reset() {
    _delay = null;
    _retryAt = null;
  }
}
