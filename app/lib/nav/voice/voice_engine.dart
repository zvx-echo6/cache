// The engine and player of the navigation voice, behind a conditional export: they use dart:ffi, which the web build cannot import.
export 'voice_engine_io.dart' if (dart.library.js_interop) 'voice_engine_web.dart';
