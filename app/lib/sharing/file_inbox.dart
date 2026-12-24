import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// A file another app opened in Cache ("Open in Cache"): its [name] as the sender gave it and the [path] of a copy in the app's own
/// cache folder. An empty [path] means the phone could not read the file.
@immutable
class IncomingFile {
  const IncomingFile({required this.name, required this.path});

  final String name;
  final String path;

  /// From what the native side sends (`{"name": ..., "path": ...}`); null when it is not that.
  static IncomingFile? fromNative(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['name'], path = raw['path'];
    if (name is! String) return null;
    return IncomingFile(name: name, path: path is String ? path : '');
  }

  @override
  bool operator ==(Object other) => other is IncomingFile && other.name == name && other.path == path;

  @override
  int get hashCode => Object.hash(name, path);
}

/// Where files other apps opened in Cache wait until the app is unlocked.
///
/// The phone hands the file to the app natively (Android `MainActivity`, iPhone `SceneDelegate`) on the channel `co.cache/file`,
/// already copied to the app's cache folder. Dart pulls with `start` once at launch (a file that opened the app arrives before Dart
/// listens) and receives `opened` while the app runs. Files wait in order until the shell takes them; while the app lock is on
/// nothing consumes them, so they wait.
class FileInbox extends ChangeNotifier {
  FileInbox({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('co.cache/file');

  final MethodChannel _channel;
  final List<IncomingFile> _pending = [];

  /// The files waiting.
  List<IncomingFile> get pending => List.unmodifiable(_pending);

  /// Starts listening and takes the files the app was opened with. A platform without the channel (the browser, a desktop) does
  /// nothing.
  Future<void> start() async {
    if (kIsWeb) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'opened') {
        final f = IncomingFile.fromNative(call.arguments);
        if (f != null) offer(f);
      }
      return null;
    });
    try {
      final held = await _channel.invokeMethod<List<Object?>>('take');
      for (final raw in held ?? const <Object?>[]) {
        final f = IncomingFile.fromNative(raw);
        if (f != null) offer(f);
      }
    } on MissingPluginException {
      // No native side here.
    } on PlatformException {
      // Nothing to take.
    }
  }

  /// A file arrived (also used by tests). The same file twice (both native paths firing) is kept once.
  void offer(IncomingFile file) {
    if (_pending.contains(file)) return;
    _pending.add(file);
    notifyListeners();
  }

  /// Hands over the oldest waiting file, once; null when none waits.
  IncomingFile? take() => _pending.isEmpty ? null : _pending.removeAt(0);
}

/// The app's inbox.
final FileInbox fileInbox = FileInbox();
