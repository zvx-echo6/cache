/// Owns a camera that may finish opening after its view has closed or a newer
/// attempt has started. In particular, dismissing a browser permission prompt is
/// not guaranteed to settle getUserMedia, so late streams must still be stopped.
class LinkCameraSession<T extends Object> {
  LinkCameraSession({required this.acquire, required this.release});

  final Future<T> Function() acquire;
  final void Function(T) release;
  T? _current;
  int _generation = 0;
  bool _disposed = false;

  bool owns(T camera) => !_disposed && identical(_current, camera);

  Future<T?> open() async {
    if (_disposed) return null;
    stop();
    final generation = _generation;
    final T camera;
    try {
      camera = await acquire();
    } on Object {
      // A denial from a retired request must not replace the new view's state.
      if (_disposed || generation != _generation) return null;
      rethrow;
    }
    if (_disposed || generation != _generation) {
      release(camera);
      return null;
    }
    _current = camera;
    return camera;
  }

  void stop() {
    _generation++;
    final camera = _current;
    _current = null;
    if (camera != null) release(camera);
  }

  void dispose() {
    _disposed = true;
    stop();
  }
}
