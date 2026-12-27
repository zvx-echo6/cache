import 'dart:io';
import 'dart:typed_data';

import 'package:cache_voice/cache_voice.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

String? _env(String name) {
  final v = Platform.environment[name];
  return v == null || v.isEmpty ? null : v;
}

void main() {
  test('speech before a voice is loaded throws, and unloading an empty engine is fine', () async {
    final e = KokoroEngine();
    expect(e.isLoaded, isFalse);
    await expectLater(e.synthesize('Turn left.'), throwsA(isA<SpeechException>()));
    await e.unload();
  });

  test('a Piper voice is refused with a SpeechException', () async {
    final e = KokoroEngine();
    await expectLater(
        e.load(const PreparedVoice(
            id: 'x', modelPath: '', tokensPath: '', configPath: '', espeakDataDir: '', noiseScale: 0, noiseScaleW: 0, lengthScale: 1, sampleRate: 22050)),
        throwsA(isA<SpeechException>()));
  });

  // The real voice: CACHE_KOKORO_DIR holds the four pinned files (model.onnx, voices.bin, tokens.txt, lexicon-us-en.txt),
  // CACHE_VOICE_SHERPA_DIR sherpa-onnx's Linux libraries.
  final dir = _env('CACHE_KOKORO_DIR');
  final sherpa = _env('CACHE_VOICE_SHERPA_DIR');
  final skip = dir == null || sherpa == null ? 'CACHE_KOKORO_DIR and CACHE_VOICE_SHERPA_DIR are not set' : null;

  group('the real Kokoro voice', () {
    late Directory tmp;
    late PreparedVoice voice;
    final logged = <String>[];
    late KokoroEngine engine;

    setUpAll(() async {
      if (skip != null) return;
      tmp = Directory.systemTemp.createTempSync('cache_kokoro_real_');
      final data = await EspeakDataInstaller(assets: DirectoryEspeakAssets(packageAssets)).ensureInstalled(tmp.path);
      voice = PreparedVoice(
        id: 'kokoro-test',
        modelPath: '$dir/model.onnx',
        tokensPath: '$dir/tokens.txt',
        configPath: '',
        espeakDataDir: data,
        noiseScale: 0,
        noiseScaleW: 0,
        lengthScale: 1,
        sampleRate: 24000,
        kokoro: KokoroFiles(voicesPath: '$dir/voices.bin', lexiconPaths: ['$dir/lexicon-us-en.txt'], speakerId: 3),
      );
      engine = KokoroEngine(threads: 2, sherpaLibraryDir: sherpa, espeakLibraryPath: linuxLibrary(), log: logged.add);
    });

    tearDownAll(() async {
      if (skip != null) return;
      await engine.unload();
      tmp.deleteSync(recursive: true);
    });

    test('speaks a made-up street name and "arrived" with no word skipped, and the log has no words', () async {
      await engine.load(voice);
      expect(engine.isLoaded, isTrue);
      final plain = await engine.synthesize('Turn left onto Main Street.');
      expect(plain.sampleRate, 24000);
      final made = await engine.synthesize('Turn left onto Zorblax Quimbleton Street. You have arrived.');
      expect(made.duration, greaterThan(plain.duration));
      final peak = made.samples.fold<int>(0, (m, v) => v.abs() > m ? v.abs() : m);
      expect(peak, inInclusiveRange(2000, 32767));
      final log = logged.join('\n');
      expect(log, contains('0 words with no phonemes'));
      expect(log, contains('3 words from espeak-ng')); // Zorblax, Quimbleton, arrived (not in the official lexicon)
      expect(log.toLowerCase(), isNot(contains('zorblax')));
      expect(log.toLowerCase(), isNot(contains('street')));
      final digits = await engine.synthesize('In 500 feet, turn right onto Highway 33.');
      expect(digits.duration.inMilliseconds, greaterThan(2000));
      expect(logged.last, contains('0 words with no phonemes'));
      await engine.unload();
      expect(engine.isLoaded, isFalse);
    }, timeout: const Timeout(Duration(minutes: 5)));
  }, skip: skip);
}
