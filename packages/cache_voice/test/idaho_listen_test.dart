import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache_voice/cache_voice.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

const _joeSha =
    'abf4b998e34045cbd00eaf050de2de620f81ded6eb8b85a24b022a1c2b3f08d2';

String _required(String name) {
  final value = Platform.environment[name];
  if (value == null || value.isEmpty) throw StateError('$name is required');
  return value;
}

PhoneOverride _override(Map<String, Object?> row) {
  final hit = PhoneOverride(
    row['start16'] as int,
    row['end16'] as int,
    row['ipa'] as String,
  );
  final prompt = row['prompt'] as String;
  expect(prompt.substring(hit.start16, hit.end16), row['span']);
  return hit;
}

String _phones(List<PiperSentence> sentences) =>
    sentences.map((sentence) => sentence.phonemes.join()).join('\n');

Future<void> _probe() async {
  final rows =
      (jsonDecode(
                File(_required('CACHE_VOICE_LISTEN_INPUT')).readAsStringSync(),
              )
              as List)
          .cast<Map<String, Object?>>();
  final phonemizer = PiperPhonemizer(
    joeConfig(),
    NativeEspeak(
      packageAssets,
      bindings: CacheVoiceBindings.open(linuxLibrary()),
    ),
  );
  final output = File(_required('CACHE_VOICE_LISTEN_OUTPUT')).openWrite();
  try {
    for (final row in rows) {
      final prompt = row['prompt'] as String;
      final missing = <String>{};
      final plain = phonemizer.sentences(prompt, onMissing: missing.add);
      final named = phonemizer.sentences(
        prompt,
        onMissing: missing.add,
        overrides: [_override(row)],
      );
      output.writeln(
        jsonEncode({
          'probe_id': row['probe_id'],
          'plain': _phones(plain),
          'named': _phones(named),
          'missing': missing.toList(),
        }),
      );
    }
  } finally {
    await output.close();
  }
}

Future<void> _record() async {
  final key =
      jsonDecode(File(_required('CACHE_VOICE_LISTEN_INPUT')).readAsStringSync())
          as Map<String, Object?>;
  final pairs = (key['pairs'] as List).cast<Map<String, Object?>>();
  expect(pairs, hasLength(40));
  final output = Directory(_required('CACHE_VOICE_LISTEN_OUTPUT'))
    ..createSync(recursive: true);
  final temp = Directory.systemTemp.createTempSync('cache_voice_idaho_');
  final engine = PiperEngine(
    sherpaLibraryDir: _required('CACHE_VOICE_SHERPA_DIR'),
    espeakLibraryPath: linuxLibrary(),
  );
  try {
    final config = joeConfig();
    final model = '${temp.path}/model.onnx';
    final tokens = '${temp.path}/tokens.txt';
    final configPath = '${temp.path}/config.json';
    await prepareSherpaModel(
      sourcePath: _required('CACHE_VOICE_JOE_ONNX'),
      expectedSha256: _joeSha,
      destPath: model,
      config: config,
    );
    File(tokens).writeAsStringSync(sherpaTokensTxt(config));
    File('test/fixtures/en_US-joe-medium.onnx.json').copySync(configPath);
    final data = await EspeakDataInstaller(
      assets: DirectoryEspeakAssets(packageAssets),
    ).ensureInstalled(temp.path);
    final voice = PreparedVoice(
      id: 'joe',
      modelPath: model,
      tokensPath: tokens,
      configPath: configPath,
      espeakDataDir: data,
      noiseScale: 0.5,
      noiseScaleW: 0.333,
      lengthScale: 1,
      sampleRate: 22050,
    );
    await engine.load(voice);
    for (final row in pairs) {
      final prompt = row['prompt'] as String;
      final override = _override(row);
      final number = (row['number'] as int).toString().padLeft(2, '0');
      for (final side in ['A', 'B']) {
        final applyOverride = (side == 'A') == (row['a_is_named'] as bool);
        final pcm = await engine.synthesizeNamed(
          prompt,
          applyOverride ? [override] : const [],
        );
        expect(pcm.isEmpty, isFalse);
        expect(pcm.sampleRate, 22050);
        await _writeWav(File('${output.path}/$number-$side.wav'), pcm);
      }
    }
  } finally {
    await engine.unload();
    temp.deleteSync(recursive: true);
  }
}

Future<void> _writeWav(File file, PcmAudio audio) async {
  final bytes = Uint8List(44 + 2 * audio.samples.length);
  final data = ByteData.sublistView(bytes);
  void ascii(int offset, String text) =>
      bytes.setRange(offset, offset + text.length, text.codeUnits);
  ascii(0, 'RIFF');
  data.setUint32(4, bytes.length - 8, Endian.little);
  ascii(8, 'WAVEfmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, audio.sampleRate, Endian.little);
  data.setUint32(28, audio.sampleRate * 2, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, bytes.length - 44, Endian.little);
  for (final (index, sample) in audio.samples.indexed) {
    data.setInt16(44 + 2 * index, sample, Endian.little);
  }
  await file.writeAsBytes(bytes);
}

void main() {
  final mode = Platform.environment['CACHE_VOICE_LISTEN_MODE'];
  test(
    'pinned Joe Idaho listen set',
    () async {
      switch (mode) {
        case 'probe':
          await _probe();
        case 'record':
          await _record();
        default:
          fail('Expected CACHE_VOICE_LISTEN_MODE=probe or record');
      }
    },
    skip: mode == null ? 'offline listen-set driver was not requested' : false,
    timeout: const Timeout(Duration(minutes: 12)),
  );
}
