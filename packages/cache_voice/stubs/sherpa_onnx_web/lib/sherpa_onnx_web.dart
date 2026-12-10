// sherpa_onnx 2.0.4 imports this file on web builds and only calls SherpaOnnxWeb.loadWasm().
// Cache has no web voice: the real package (a 16 MB WebAssembly build) is replaced by this stub.
class SherpaOnnxWeb {
  static Future<void> loadWasm() =>
      throw UnsupportedError("sherpa_onnx WebAssembly is not bundled in Cache");
}
