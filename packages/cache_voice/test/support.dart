import 'dart:io';

import 'package:cache_voice/cache_voice.dart';

/// The Linux build of the plugin: $CACHE_VOICE_LIB if set, else built once into .dart_tool/ with scripts/build-linux.sh.
String linuxLibrary() {
  final env = Platform.environment['CACHE_VOICE_LIB'];
  if (env != null && env.isNotEmpty) return env;
  final dir = '${Directory.current.path}/.dart_tool/cache_voice_linux';
  final lib = '$dir/libcache_voice.so';
  if (!File(lib).existsSync()) {
    final r = Process.runSync('bash', ['scripts/build-linux.sh', dir]);
    if (r.exitCode != 0) throw StateError('scripts/build-linux.sh failed:\n${r.stdout}\n${r.stderr}');
  }
  return lib;
}

final String packageAssets = '${Directory.current.path}/assets/espeak-ng-data';

PiperVoiceConfig joeConfig() => PiperVoiceConfig.fromJsonString(File('test/fixtures/en_US-joe-medium.onnx.json').readAsStringSync());
