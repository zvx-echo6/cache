import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener, AppLifecycleState, WidgetsBinding;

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

  /// Hands over the oldest waiting file, once; null when none waits, and while no phone screen is there. On Android the app
  /// outlives its screen (platform/phone_screen.dart): after the screen closed, the old interface is still built, and the new
  /// activity pushes its file before the lifecycle says "resumed" and that interface is replaced. An interface that took the
  /// file then would lose it with itself, so the file waits for the screen.
  IncomingFile? take() {
    if (_pending.isEmpty || _noScreen()) return null;
    return _pending.removeAt(0);
  }

  static bool _noScreen() => WidgetsBinding.instance.lifecycleState == AppLifecycleState.detached;

  AppLifecycleListener? _screen;

  /// Tells the listeners again, once the first frame is drawn, when a phone screen comes to the front with files waiting: a shell
  /// built before the screen resumed looked while it could not take, and nothing else would make it look again. (A screen that
  /// replaces the interface builds a new shell, which looks by itself; telling it too is harmless.)
  void listenForScreen() {
    _screen ??= AppLifecycleListener(onResume: () {
      if (_pending.isEmpty) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_pending.isNotEmpty) notifyListeners();
      });
      WidgetsBinding.instance.scheduleFrame();
    });
  }

  @override
  void dispose() {
    _screen?.dispose();
    super.dispose();
  }
}

/// The app's inbox.
final FileInbox fileInbox = FileInbox();
