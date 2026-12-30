import 'dart:convert';

import '../app_fs.dart';

/// Guards against a GPU load that takes the app down with it: a marker is written before the load and cleared when it returns. A
/// marker still there at the next start means that load never returned, and that model stays on the CPU until the backend is chosen
/// by hand again.
class GpuLoadGuard {
  GpuLoadGuard(this._fs);

  static const String fileName = 'litert_gpu.json';

  final AppFs _fs;
  String? _pending;
  final Set<String> _cpuOnly = {};

  /// Whether the model file [model] (a name, not a path: an iPhone's folders move) is held on the CPU.
  bool cpuOnly(String? model) => _cpuOnly.contains(model);

  /// Reads the file at start. True when the last GPU load did not finish: its model is now held on the CPU.
  Future<bool> recover() async {
    try {
      final text = await _fs.readString(AppRoot.support, fileName);
      if (text == null) return false;
      final j = jsonDecode(text) as Map<String, dynamic>;
      _cpuOnly.addAll([for (final m in (j['cpuOnly'] as List? ?? const [])) '$m']);
      final pending = j['gpu_load_pending'];
      if (pending is! String) return false;
      _cpuOnly.add(pending.split(RegExp(r'[\\/]')).last);
      _write();
      return true;
    } catch (_) {
      return false; // an unreadable marker holds nothing back
    }
  }

  void begin(String modelPath) {
    _pending = modelPath;
    _write();
  }

  void end() {
    _pending = null;
    _write();
  }

  /// The backend was chosen by hand: every model may try the GPU again.
  void allow() {
    if (_cpuOnly.isEmpty) return;
    _cpuOnly.clear();
    _write();
  }

  void _write() {
    try {
      _fs.writeStringAtomicSync(AppRoot.support, fileName, jsonEncode({'gpu_load_pending': ?_pending, 'cpuOnly': _cpuOnly.toList()}));
    } catch (_) {
      // A full disk must not stop the model from loading.
    }
  }
}
