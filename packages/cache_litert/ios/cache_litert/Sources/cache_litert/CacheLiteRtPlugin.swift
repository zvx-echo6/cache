import Flutter

/// Registered by GeneratedPluginRegistrant, which lists it only in a build that has the cache_litert dependency.
public class CacheLiteRtPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    LiteRtBridge.shared.register(messenger: registrar.messenger())
  }
}
