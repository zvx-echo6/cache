// The Linux build of the plugin (espeak-ng in C) plus the Dart port must give exactly the phoneme ids official libpiper gives.
import 'dart:convert';
import 'dart:io';

import 'package:cache_voice/cache_voice.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

void main() {
  final goldens = jsonDecode(File('test/fixtures/piper-joe-goldens.json').readAsStringSync()) as Map<String, dynamic>;
  final cases = (goldens['cases'] as List).cast<Map<String, dynamic>>();
  late PiperPhonemizer phonemizer;

  setUpAll(() {
    phonemizer = PiperPhonemizer(joeConfig(), NativeEspeak(packageAssets, bindings: CacheVoiceBindings.open(linuxLibrary())));
  });

  test('the golden set has the 15 navigation sentences', () => expect(cases, hasLength(15)));

  for (final c in cases) {
    final text = c['text'] as String;
    test('matches libpiper: $text', () {
      final want = [
        for (final s in c['sentences'] as List) [for (final i in s as List) i as int],
      ];
      final missing = <String>[];
      final got = [for (final s in phonemizer.sentences(text, onMissing: missing.add)) s.ids];
      expect(missing, isEmpty, reason: 'phonemes the voice does not know');
      expect(got, want);
      final emptyOverrides = phonemizer.sentences(text, overrides: const [], onMissing: missing.add);
      expect(missing, isEmpty);
      expect([for (final s in emptyOverrides) s.ids], want);
    });
  }

  test('sherpa tokens: one per phoneme, diphthongs in the private-use block', () {
    final s = phonemizer.sentences('Make a U-turn when possible.').single;
    expect(s.tokens, hasLength(s.ids.length ~/ 2 - 1)); // ids: ^ _ then (id _) per phoneme, then $
    expect(s.tokens.every((t) => t.runes.length == 1), isTrue);
    final diph = phonemizer.sentences('Turn right.').single;
    expect(diph.phonemes, contains('aɪ'));
    expect(diph.tokens, contains('\u{E0A1}'));
  });

  test('empty text gives no sentences', () => expect(phonemizer.sentences(''), isEmpty));
}
