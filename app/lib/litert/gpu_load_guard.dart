import 'dart:convert';

import '../app_fs.dart';

/// Guards against a GPU load that takes the app down with it: a marker is written before the load and cleared when it returns. A
/// marker still there at the next start means that load never returned, and that model stays on the CPU until the backend is chosen
/// by hand again. A load that was still going when Cache left the front ([away]) may only have been closed by the person or the
/// phone: that one is forgiven, once, and a second unfinished load in a row holds the model on the CPU.
class GpuLoadGuard {
  GpuLoadGuard(this._fs);

  static const String fileName = 'litert_gpu.json';

  final AppFs _fs;
  String? _pending;
  bool _away = false;

  /// The model whose last load was interrupted and forgiven (no load of it has returned since).
  String? _forgiven;
  final Set<String> _cpuOnly = {};

  /// Whether the model file [model] (a name, not a path: an iPhone's folders move) is held on the CPU.
  bool cpuOnly(String? model) => _cpuOnly.contains(model);

  static String _name(String path) => path.split(RegExp(r'[\\/]')).last;

  /// Reads the file at start. True when the last GPU load did not finish and its model is now held on the CPU.
  Future<bool> recover() async {
    try {
      final text = await _fs.readString(AppRoot.support, fileName);
      if (text == null) return false;
      final j = jsonDecode(text) as Map<String, dynamic>;
      _cpuOnly.addAll([for (final m in (j['cpuOnly'] as List? ?? const [])) '$m']);
      _forgiven = j['forgiven'] as String?;
      final pending = j['gpu_load_pending'];
      if (pending is! String) return false;
      final model = _name(pending);
      final held = j['interrupted'] != true || _forgiven == model;
      if (held) {
        _cpuOnly.add(model);
        _forgiven = null;
      } else {
        _forgiven = model;
      }
      _write();
      return held;
    } catch (_) {
      return false; // an unreadable marker holds nothing back
    }
  }

  /// Whether the last load was interrupted and may be tried on the GPU again.
  bool get retrying => _forgiven != null;

  void begin(String modelPath) {
    _pending = modelPath;
    _write();
  }

  void end() {
    final model = _pending;
    _pending = null;
    if (model != null && _forgiven == _name(model)) _forgiven = null;
    _write();
  }

  /// Cache left the front.
  void away() {
    _away = true;
    if (_pending != null) _write();
  }

  /// Cache is at the front again: a load that dies from here on counts.
  void front() {
    _away = false;
    if (_pending != null) _write();
  }

  /// The backend was chosen by hand: every model may try the GPU again.
  void allow() {
    if (_cpuOnly.isEmpty && _forgiven == null) return;
    _cpuOnly.clear();
    _forgiven = null;
    _write();
  }

  void _write() {
    try {
      _fs.writeStringAtomicSync(AppRoot.support, fileName, jsonEncode({
        'gpu_load_pending': ?_pending,
        if (_pending != null && _away) 'interrupted': true,
        'forgiven': ?_forgiven,
        'cpuOnly': _cpuOnly.toList(),
      }));
    } catch (_) {
      // A full disk must not stop the model from loading.
    }
  }
}
