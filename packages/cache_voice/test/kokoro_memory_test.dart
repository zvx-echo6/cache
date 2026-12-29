import 'dart:io';

import 'package:cache_voice/cache_voice.dart';
import 'package:cache_voice/src/espeak_native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

String? _env(String name) {
  final v = Platform.environment[name];
  return v == null || v.isEmpty ? null : v;
}

void main() {
  // The real voice, as kokoro_engine_test: CACHE_KOKORO_DIR (the pinned files), CACHE_VOICE_SHERPA_DIR, CACHE_VOICE_LIB.
  final dir = _env('CACHE_KOKORO_DIR');
  final sherpa = _env('CACHE_VOICE_SHERPA_DIR');
  final skip = dir == null || sherpa == null ? 'CACHE_KOKORO_DIR and CACHE_VOICE_SHERPA_DIR are not set' : null;

  test('one engine: the C heap and the process after many pieces, and after unload (numbers are printed, the bounds are loose)', () async {
    final tmp = Directory.systemTemp.createTempSync('cache_kokoro_mem_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final data = await EspeakDataInstaller(assets: DirectoryEspeakAssets(packageAssets)).ensureInstalled(tmp.path);
    final voice = PreparedVoice(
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
    final lines = <String>[];
    final engine = KokoroEngine(threads: 2, sherpaLibraryDir: sherpa, espeakLibraryPath: linuxLibrary(), log: lines.add);
    final b = CacheVoiceBindings.open(linuxLibrary());
    String mb(int v) => (v / 1048576).toStringAsFixed(0);
    void report(String when) => print('MEMORY $when: heap in use ${mb(b.heapAllocated())} MB, process ${mb(ProcessInfo.currentRss)} MB');

    report('before load');
    final before = b.heapAllocated();
    await engine.load(voice);
    report('after load');
    final pieces = <String>[
      'In half a mile,', 'turn left onto Main Street.', 'In 1000 feet,', 'turn right onto Zorblax Quimbleton Avenue.', 'In 800 feet,',
      'Continue straight for 3 miles.', 'In a quarter mile,', 'keep left at the fork.', 'In 500 feet,', 'merge onto Interstate 84 East.',
      'Starting navigation to Twin Falls Regional Hospital.', '1 hour, 2 minutes, 28 miles.', 'Head south on Fair Avenue.',
      'In 900 feet,', 'take the exit toward Kimberly.', 'You have arrived.', 'In 300 feet,', 'turn left.', 'Turn right onto 3900 North.',
      'In 700 feet,', 'turn slightly right onto Yakima Street.', 'Continue.', 'In 600 feet,', 'enter the roundabout and take the second exit.',
    ];
    var n = 0;
    for (final p in pieces) {
      await engine.synthesize(p);
      if (++n % 8 == 0) report('after $n pieces');
    }
    final loadedHeap = b.heapAllocated();
    await engine.unload();
    report('after unload');
    final after = b.heapAllocated();
    print('MEMORY engine log: ${lines.where((l) => l.contains('heap')).join(' | ')}');
    expect(engine.isLoaded, isFalse);
    expect(loadedHeap - before, greaterThan(100 << 20), reason: 'the model is in the C heap while loaded');
    expect(after - before, lessThan(100 << 20), reason: 'unload gives the engine\'s memory back');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 10)));
}
