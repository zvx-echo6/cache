import 'dart:async';

/// Gives the first usable Shell frame a brief interval to handle input before maintenance starts.
class StartupMaintenance {
  StartupMaintenance({this.interactionWindow = const Duration(milliseconds: 750)});

  final Duration interactionWindow;
  final _ready = Completer<bool>();
  Timer? _timer;
  bool released = false;

  Future<bool> get ready => _ready.future;

  void shellDrawn() {
    if (_ready.isCompleted) return;
    _timer ??= Timer(interactionWindow, () {
      released = true;
      _ready.complete(true);
    });
  }

  void dispose() {
    _timer?.cancel();
    if (!_ready.isCompleted) _ready.complete(false);
  }
}
