/// Process-cold milestones measured against the same monotonic clock.
class LaunchClock {
  LaunchClock(this._write, {Stopwatch? watch}) : _watch = watch ?? Stopwatch();

  final void Function(String line) _write;
  final Stopwatch _watch;
  final Set<String> _recorded = {};
  int? _run;
  int? _releasedAt;
  bool _requiresPin = false;

  /// The app has started (call as early as possible: this is the clock's zero).
  void begin() {
    _watch..reset()..start();
    _run = DateTime.now().microsecondsSinceEpoch;
    _mark('Dart entry');
  }

  /// The app's own state is ready (the first of these counts).
  void appReady() => _mark('app ready');

  /// The search core has finished starting, opened or failed (the first of these counts).
  void coreReady() => _mark('search core finished');

  void firstRasterizedFrame() => _mark('first rasterized frame');

  void overlayReleased({required bool requiresPin}) {
    if (_releasedAt != null) return;
    _releasedAt = _watch.elapsedMilliseconds;
    _requiresPin = requiresPin;
    _mark('overlay released', detail: ' (PIN required: $requiresPin)');
  }

  void firstShellFrame() {
    final releasedAt = _releasedAt;
    if (releasedAt == null) return;
    _mark('first Shell frame after release',
        detail: _requiresPin ? ' (after PIN, ${_watch.elapsedMilliseconds - releasedAt} ms after release)' : '');
  }

  void _mark(String name, {String detail = ''}) {
    final run = _run;
    if (run == null || !_recorded.add(name)) return;
    _write('Launch $run: $name ${_watch.elapsedMilliseconds} ms$detail');
  }
}
