import 'dart:io';

import 'package:cache_voice/cache_voice.dart';
import 'package:flutter_test/flutter_test.dart';

import 'kokoro_nav_phrases.dart';

String? _env(String name) {
  final v = Platform.environment[name];
  return v == null || v.isEmpty ? null : v;
}

/// The lexicon check for the navigation voice. CACHE_KOKORO_DIR is the folder of the pinned Kokoro files (it needs
/// `lexicon-us-en.txt` and `tokens.txt`); without it the test is skipped. The app's own additions are
/// `packages/cache_voice/assets/kokoro/nav-lexicon.txt`.
///
/// With CACHE_KOKORO_MAKE_EXTRA=path and CACHE_VOICE_LIB (libcache_voice.so) the test also writes the additions file: every
/// navigation word the official lexicon lacks, with the phonemes espeak-ng gives it in Kokoro's symbols (the same path the voice
/// uses at run time for a word that is in no lexicon).
void main() {
  final dir = _env('CACHE_KOKORO_DIR');
  final skip = dir == null ? 'CACHE_KOKORO_DIR is not set' : null;
  const extraPath = '../packages/cache_voice/assets/kokoro/nav-lexicon.txt';

  late KokoroLexicon official;
  late KokoroTokens tokens;
  late List<String> words;

  setUpAll(() {
    if (skip != null) return;
    official = KokoroLexicon()..addFile(File('$dir/lexicon-us-en.txt').readAsStringSync());
    tokens = KokoroTokens.parse(File('$dir/tokens.txt').readAsStringSync());
    words = wordsOf(navigationPhrases());
  });

  test('the navigation phrases hold the words a drive says (a sanity floor for the check below)', () {
    expect(words.length, greaterThan(120));
    for (final w in ['turn', 'left', 'right', 'miles', 'feet', 'meters', 'roundabout', 'destination', 'arrived', 'northeast']) {
      expect(words, contains(w));
    }
  }, skip: skip);

  test('the official lexicon lacks "arrived", which is one of the navigation words', () {
    expect(official.contains('arrived'), isFalse);
    expect(official.contains('arrive'), isTrue);
  }, skip: skip);

  test('every word of every navigation phrase is in the official lexicon or the app\'s additions', () {
    final extra = KokoroLexicon();
    final file = File(extraPath);
    if (file.existsSync()) extra.addFile(file.readAsStringSync());
    final missing = [for (final w in words) if (!official.contains(w) && !extra.contains(w)) w];
    expect(missing, isEmpty, reason: 'navigation words in no lexicon: $missing');
  }, skip: skip);

  test('every symbol of the additions is a Kokoro symbol, and no addition repeats an official word', () {
    final file = File(extraPath);
    expect(file.existsSync(), isTrue);
    for (final line in file.readAsLinesSync()) {
      if (line.trim().isEmpty) continue;
      final parts = line.split(' ');
      expect(official.contains(parts.first), isFalse, reason: '${parts.first} is already official');
      expect(parts.length, greaterThan(1), reason: line);
      for (final p in parts.skip(1)) {
        expect(tokens.has(p), isTrue, reason: '$p of ${parts.first}');
      }
    }
  }, skip: skip);

  final make = _env('CACHE_KOKORO_MAKE_EXTRA');
  final lib = _env('CACHE_VOICE_LIB');
  test('writes the additions file (only when asked)', () async {
    final tmp = Directory.systemTemp.createTempSync('cache_kokoro_extra_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final data = await EspeakDataInstaller(assets: DirectoryEspeakAssets('../packages/cache_voice/assets/espeak-ng-data')).ensureInstalled(tmp.path);
    final phonemizer = KokoroPhonemizer(
      lexicon: KokoroLexicon(),
      tokens: tokens,
      espeak: NativeEspeak(data, bindings: CacheVoiceBindings.open(lib)),
    );
    final lines = <String>[];
    for (final w in words) {
      if (official.contains(w)) continue;
      final r = phonemizer.phonemize(w);
      expect(r.silent, 0, reason: 'espeak-ng gave nothing for $w');
      final phones = String.fromCharCodes(r.sentences.single).replaceAll(' ', '');
      lines.add('$w ${phones.split('').join(' ')}');
    }
    File(make!).writeAsStringSync('${lines.join('\n')}\n');
    // ignore: avoid_print
    print('wrote ${lines.length} words to $make');
  }, skip: skip ?? (make == null || lib == null ? 'CACHE_KOKORO_MAKE_EXTRA and CACHE_VOICE_LIB are not set' : null));
}
