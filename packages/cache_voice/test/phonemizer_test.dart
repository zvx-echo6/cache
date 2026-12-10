// The Dart logic ported from Piper, without espeak-ng: a stand-in clause source.
import 'dart:io';

import 'package:cache_voice/cache_voice.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

class _Fake implements EspeakClauseSource {
  _Fake(this.clauses);
  final List<EspeakClause> clauses;
  String? voice;
  @override
  List<EspeakClause> getPhonemes(String voice, String text) {
    this.voice = voice;
    return clauses;
  }
}

void main() {
  final clusters = VowelClusters([
    ['a', 'ɪ'],
    ['o', 'ʊ'],
  ]);

  test('mergeKnownVowelClusters merges known pairs only', () {
    expect(mergeKnownVowelClusters(['t', 'a', 'ɪ', 'a', 'ʊ', 'o', 'ʊ'], clusters), ['t', 'aɪ', 'a', 'ʊ', 'oʊ']);
    expect(mergeKnownVowelClusters(['a'], clusters), ['a']);
    expect(mergeKnownVowelClusters([], clusters), isEmpty);
  });

  test('longest cluster wins', () {
    final c = VowelClusters([
      ['a', 'ɪ'],
      ['a', 'ɪ', 'ə'],
    ]);
    expect(mergeKnownVowelClusters(['a', 'ɪ', 'ə', 'x'], c), ['aɪə', 'x']);
  });

  test('clauses join into sentences, terminators kept, ", : ;" get a space, (lang) marks dropped', () {
    final fake = _Fake(const [
      EspeakClause('ab(en)c', ',', false),
      EspeakClause('d', '.', true),
      EspeakClause('e', '?', true),
      EspeakClause('f', '', false),
    ]);
    expect(espeakPhonemize(fake, 'en-us', 'x'), [
      ['a', 'b', 'c', ',', ' ', 'd', '.'],
      ['e', '?'],
      ['f'],
    ]);
    expect(fake.voice, 'en-us');
  });

  test('PiperVoice.phonemize drops a trailing empty sentence', () {
    final p = PiperPhonemizer(joeConfig(), _Fake(const [EspeakClause('a', '.', true), EspeakClause('', '', false)]));
    expect(p.phonemize('x'), [
      ['a', '.']
    ]);
    final q = PiperPhonemizer(joeConfig(), _Fake(const [EspeakClause('', '.', true)]));
    expect(q.phonemize('x'), [
      ['.']
    ]);
    final r = PiperPhonemizer(joeConfig(), _Fake(const [EspeakClause('', '', true)]));
    expect(r.phonemize('x'), isEmpty);
  });

  test('phonemesToIds: start, pad, each phoneme and pad, end; unknown phonemes are reported and skipped', () {
    final map = {
      '^': [1],
      '_': [0],
      r'$': [2],
      'a': [14],
      'aɪ': [161],
    };
    final missing = <String>[];
    expect(phonemesToIds(['a', 'zz', 'aɪ'], map, onMissing: missing.add), [1, 0, 14, 0, 161, 0, 2]);
    expect(missing, ['zz']);
  });

  test('sherpa tokens.txt is exactly the one the spike produced for the retrained Joe', () {
    expect(sherpaTokensTxt(joeConfig()), File('test/fixtures/joe-tokens.txt').readAsStringSync());
  });

  test('the five diphthongs map to U+E0A1..U+E0A5', () {
    final c = joeConfig();
    expect([for (final p in ['aɪ', 'aʊ', 'ɔɪ', 'eɪ', 'oʊ']) sherpaToken(p, c.phonemeIdMap).runes.single.toRadixString(16)], ['e0a1', 'e0a2', 'e0a3', 'e0a4', 'e0a5']);
  });

  test('the voice config: espeak voice, rate, speakers, clusters', () {
    final c = joeConfig();
    expect(c.espeakVoice, 'en-us');
    expect(c.sampleRate, 22050);
    expect(c.numSpeakers, 1);
    expect(c.vowelClusters!.maxLength, 2);
  });
}
