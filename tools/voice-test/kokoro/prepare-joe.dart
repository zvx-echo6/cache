import 'dart:io';

import 'package:cache_voice/src/piper_phonemizer.dart';
import 'package:cache_voice/src/piper_voice_config.dart';
import 'package:cache_voice/src/sherpa_model.dart';

Future<void> main(List<String> args) async {
  final root = args.single;
  final source = '$root/en_US-joe-medium.onnx';
  final config = PiperVoiceConfig.fromJsonString(File('$source.json').readAsStringSync());
  await prepareSherpaModel(
    sourcePath: source,
    expectedSha256: 'abf4b998e34045cbd00eaf050de2de620f81ded6eb8b85a24b022a1c2b3f08d2',
    destPath: '$root/model.onnx',
    config: config,
  );
  File('$root/tokens.txt').writeAsStringSync(sherpaTokensTxt(config));
}
