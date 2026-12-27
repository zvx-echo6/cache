import 'dart:io';

import 'package:cache_voice/prepare.dart';
import 'package:flutter_test/flutter_test.dart';

/// espeak-ng stand-in: answers from a table of words, and records what it was asked.
class _FakeEspeak implements EspeakClauseSource {
  _FakeEspeak(this.table);
  final Map<String, String> table;
  final List<String> asked = [];

  @override
  List<EspeakClause> getPhonemes(String voice, String text) {
    asked.add(text);
    final ipa = table[text.toLowerCase()];
    return ipa == null ? [] : [EspeakClause(ipa, '', true)];
  }
}

String _decode(List<int> sentence) => String.fromCharCodes(sentence);

void main() {
  final tokens = KokoroTokens.parse(File('test/fixtures/kokoro-tokens.txt').readAsStringSync());
  KokoroLexicon lexicon() => KokoroLexicon()
    ..addFile('turn tˈɜɹn\nleft lˈɛft\nonto ˈɑntu\nthe ðə\nstreet stɹˈit\nyou j ˈu\nhave h ˈæ v\nat ˈæ t\nthen ðˈɛn\n')
    ..addFile('turn SECOND\n');

  test('tokens.txt: the symbols, with the space as its own symbol', () {
    expect(tokens.has('ˈ'), isTrue);
    expect(tokens.has(' '), isTrue);
    expect(tokens.has('A'), isTrue);
    expect(tokens.has('ʣ'), isTrue);
    expect(tokens.has('Z'), isFalse);
  });

  test('a lexicon takes the first entry of a word, whatever its case', () {
    final l = lexicon();
    expect(l.lookup('Turn'), 'tˈɜɹn');
    expect(l.contains('STREET'), isTrue);
    expect(l.contains('arrived'), isFalse);
  });

  test('words in the lexicon are read from it and never sent to espeak-ng', () {
    final e = _FakeEspeak({});
    final r = KokoroPhonemizer(lexicon: lexicon(), tokens: tokens, espeak: e).phonemize('Turn left onto the street.');
    expect(e.asked, isEmpty);
    expect(r.fromLexicon, 5);
    expect(r.fromEspeak, 0);
    expect(r.silent, 0);
    expect(r.sentences.map(_decode), ['tˈɜɹn lˈɛft ˈɑntu ðə stɹˈit.']);
  });

  test('a made-up street name is not skipped: espeak-ng reads it and its phonemes reach Kokoro in Kokoro symbols', () {
    // espeak-ng's tied IPA and its stress mark before the onset: "ˈzɔːblæks" "ɛmˈeɪdʒ" "fɹˈɪzbi".
    final e = _FakeEspeak({'zorblax': 'zˈɔːblæks', 'quimbleton': 'kwˈɪmbəltən'});
    final r = KokoroPhonemizer(lexicon: lexicon(), tokens: tokens, espeak: e).phonemize('Turn left onto Zorblax Street, then Quimbleton.');
    expect(e.asked, ['Zorblax', 'Quimbleton']);
    expect(r.words, 7);
    expect(r.fromEspeak, 2);
    expect(r.silent, 0, reason: 'no word may be skipped');
    expect(r.droppedSymbols, 0);
    final text = _decode(r.sentences.single);
    expect(text, contains('zˈɔblæks'));
    expect(text, contains('kwˈɪmbəltən'));
    // Every symbol is one Kokoro has.
    for (final c in text.split('')) {
      expect(tokens.has(c), isTrue, reason: 'symbol $c');
    }
  });

  test('a word absent from the lexicon, such as "arrived", is read through espeak-ng', () {
    final e = _FakeEspeak({'arrived': 'ɚɹˈaɪvd', 'water': 'wˈɔːɾɚ'});
    final r = KokoroPhonemizer(lexicon: lexicon(), tokens: tokens, espeak: e).phonemize('You have arrived at the street.');
    expect(r.silent, 0);
    expect(_decode(r.sentences.single), contains('əɹˈIvd'));
    // The flap stays ɾ, as the official lexicon writes it, and a stressed vowel keeps its mark.
    expect(_decode(KokoroPhonemizer(lexicon: lexicon(), tokens: tokens, espeak: e).phonemize('water').sentences.single), 'wˈɔɾəɹ');
    expect(_decode(r.sentences.single), contains('əɹˈIvd'));
  });

  test('numbers go to espeak-ng too, and symbols Kokoro lacks are dropped and counted, not fatal', () {
    final e = _FakeEspeak({'500': 'fˈaɪv hˈʌndɹəd', 'zq': 'zˈɵq', 'in': 'ɪn'});
    final r = KokoroPhonemizer(lexicon: lexicon(), tokens: tokens, espeak: e).phonemize('In 500 zq');
    expect(r.silent, 0);
    expect(r.droppedSymbols, greaterThan(0));
    expect(_decode(r.sentences.single), contains('fˈI'));
  });

  test('a word espeak-ng gives nothing for is counted as silent, so a test can fail on it', () {
    final r = KokoroPhonemizer(lexicon: lexicon(), tokens: tokens, espeak: _FakeEspeak({})).phonemize('Turn mystery.');
    expect(r.silent, 1);
    expect(r.sentences, isNotEmpty);
  });

  test('sentences end at . ! ? and punctuation stays; empty text has no sentences', () {
    final e = _FakeEspeak({});
    final p = KokoroPhonemizer(lexicon: lexicon(), tokens: tokens, espeak: e);
    final r = p.phonemize('Turn left. Turn left, at the street!');
    expect(r.sentences.map(_decode), ['tˈɜɹn lˈɛft.', 'tˈɜɹn lˈɛft, ˈæt ðə stɹˈit!']);
    expect(p.phonemize('   ').sentences, isEmpty);
    expect(p.phonemize('...').sentences, isEmpty);
  });

  test('hyphenated words are read part by part', () {
    final e = _FakeEspeak({'u': 'jˈuː'});
    final r = KokoroPhonemizer(lexicon: lexicon(), tokens: tokens, espeak: e).phonemize('U-turn');
    expect(e.asked, ['U']);
    expect(r.words, 2);
  });
}
