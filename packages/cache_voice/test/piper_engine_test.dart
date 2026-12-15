import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache_voice/cache_voice.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

/// The real voice: needs Joe's original `.onnx` (CACHE_VOICE_JOE_ONNX, the file with SHA-256 abf4b998...) and sherpa-onnx's Linux
/// libraries (CACHE_VOICE_SHERPA_DIR); without them the real-voice tests are skipped.
String? _env(String name) {
  final v = Platform.environment[name];
  return v == null || v.isEmpty ? null : v;
}

const String _joeSha = 'abf4b998e34045cbd00eaf050de2de620f81ded6eb8b85a24b022a1c2b3f08d2';

void main() {
  test('speech before a voice is loaded throws, and unloading an empty engine is fine', () async {
    final e = PiperEngine();
    expect(e.isLoaded, isFalse);
    await expectLater(e.synthesize('Turn left.'), throwsA(isA<SpeechException>()));
    await e.unload();
  });

  test('a voice that cannot load throws a SpeechException and leaves the engine unloaded', () async {
    final tmp = Directory.systemTemp.createTempSync('cache_voice_engine_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final e = PiperEngine(sherpaLibraryDir: _env('CACHE_VOICE_SHERPA_DIR'), espeakLibraryPath: linuxLibrary());
    final voice = PreparedVoice(
      id: 'none',
      modelPath: '${tmp.path}/missing.onnx',
      tokensPath: '${tmp.path}/missing.txt',
      configPath: '${tmp.path}/missing.json',
      espeakDataDir: tmp.path,
      noiseScale: 0.5,
      noiseScaleW: 0.333,
      lengthScale: 1,
      sampleRate: 22050,
    );
    await expectLater(e.load(voice), throwsA(isA<SpeechException>()));
    expect(e.isLoaded, isFalse);
  });

  test('PcmAudio knows its length', () {
    expect(PcmAudio(Int16List(22050), 22050).duration, const Duration(seconds: 1));
  });

  final joe = _env('CACHE_VOICE_JOE_ONNX');
  final sherpa = _env('CACHE_VOICE_SHERPA_DIR');
  final skip = joe == null || sherpa == null ? 'CACHE_VOICE_JOE_ONNX and CACHE_VOICE_SHERPA_DIR are not set' : null;

  group('the real voice', () {
    late Directory tmp;
    late PreparedVoice voice;
    final logged = <String>[];
    late PiperEngine engine;

    setUpAll(() async {
      if (skip != null) return;
      tmp = Directory.systemTemp.createTempSync('cache_voice_real_');
      final config = joeConfig();
      await prepareSherpaModel(sourcePath: joe!, expectedSha256: _joeSha, destPath: '${tmp.path}/model.onnx', config: config);
      File('${tmp.path}/tokens.txt').writeAsStringSync(sherpaTokensTxt(config));
      File('test/fixtures/en_US-joe-medium.onnx.json').copySync('${tmp.path}/config.json');
      final data = await EspeakDataInstaller(assets: DirectoryEspeakAssets(packageAssets)).ensureInstalled(tmp.path);
      voice = PreparedVoice(
        id: 'joe',
        modelPath: '${tmp.path}/model.onnx',
        tokensPath: '${tmp.path}/tokens.txt',
        configPath: '${tmp.path}/config.json',
        espeakDataDir: data,
        noiseScale: 0.5,
        noiseScaleW: 0.333,
        lengthScale: 1,
        sampleRate: 22050,
      );
      engine = PiperEngine(sherpaLibraryDir: sherpa, espeakLibraryPath: linuxLibrary(), log: logged.add);
    });

    tearDownAll(() async {
      if (skip != null) return;
      await engine.unload();
      tmp.deleteSync(recursive: true);
    });

    test('loads, speaks a prompt of two sentences as 16-bit PCM at 22050 Hz, and unloads', () async {
      await engine.load(voice);
      expect(engine.isLoaded, isTrue);
      final one = await engine.synthesize('Turn left onto Main Street.');
      expect(one.sampleRate, 22050);
      expect(one.duration.inMilliseconds, inInclusiveRange(1200, 5000));
      final two = await engine.synthesize('In 500 feet, turn right. Then keep left.');
      expect(two.duration, greaterThan(one.duration));
      // Louder than silence, and not clipped flat.
      final peak = two.samples.fold<int>(0, (m, v) => v.abs() > m ? v.abs() : m);
      expect(peak, inInclusiveRange(2000, 32767));
      // The log has counts and timings, and none of the words.
      expect(logged.join('\n'), contains('sentences'));
      expect(logged.join('\n').toLowerCase(), isNot(contains('main street')));
      expect(logged.join('\n').toLowerCase(), isNot(contains('turn')));
      await engine.unload();
      expect(engine.isLoaded, isFalse);
      await expectLater(engine.synthesize('Turn left.'), throwsA(isA<SpeechException>()));
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('text with nothing to say gives no audio, and loading again after an unload works', () async {
      await engine.load(voice);
      final none = await engine.synthesize('   ');
      expect(none.isEmpty, isTrue);
      await engine.unload();
      await engine.load(voice);
      expect((await engine.synthesize('Arrive at your destination.')).isEmpty, isFalse);
      await engine.unload();
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('named synthesis snapshots ranges, uses them in the worker, and keeps the prompt out of logs', () async {
      final NamedSpeechEngine named = engine;
      await named.load(voice);
      const prompt = 'Drive toward Boise.';
      final plain = await named.synthesizeNamed(prompt, const []);
      final overrides = [const PhoneOverride(13, 18, 'bˈɔɪsi bˈɔɪsi bˈɔɪsi bˈɔɪsi')];
      final pending = named.synthesizeNamed(prompt, overrides);
      overrides.clear();
      final spoken = await pending;
      expect(spoken.sampleRate, 22050);
      expect(spoken.duration, greaterThan(plain.duration + const Duration(milliseconds: 500)));
      expect(logged.join('\n').toLowerCase(), isNot(contains('boise')));
      expect(logged.join('\n'), isNot(contains('ɔɪ')));
      await named.unload();
      await expectLater(named.synthesizeNamed(prompt, const [PhoneOverride(13, 18, 'bˈɔɪsi')]), throwsA(isA<SpeechException>()));
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('making speech does not block this isolate: a 10 ms timer keeps ticking while a long prompt is made', () async {
      await engine.load(voice);
      final gaps = <int>[];
      var last = DateTime.now().microsecondsSinceEpoch;
      final timer = Timer.periodic(const Duration(milliseconds: 10), (_) {
        final now = DateTime.now().microsecondsSinceEpoch;
        gaps.add(now - last);
        last = now;
      });
      final sw = Stopwatch()..start();
      final audio = await engine.synthesize(
          'In 2 miles, take the exit on the right toward Boise. Then turn left onto State Street. Continue for 5 miles. '
          'Your destination will be on the right.');
      sw.stop();
      timer.cancel();
      await engine.unload();
      expect(audio.isEmpty, isFalse);
      gaps.sort();
      // The synthesis took a while; the timer never stood still for more than a tenth of it (and never over 100 ms).
      expect(sw.elapsedMilliseconds, greaterThan(100));
      expect(gaps.length, greaterThan(sw.elapsedMilliseconds ~/ 50));
      expect(gaps.last / 1000, lessThan(100));
    }, timeout: const Timeout(Duration(minutes: 2)));
  }, skip: skip);
}

