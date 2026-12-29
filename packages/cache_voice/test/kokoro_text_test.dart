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

  test('road numbers are expanded to the words they are said in; the word "us" and other text are left alone', () {
    expect(expandRoadRefs('Turn left onto US 30.'), 'Turn left onto U.S. 30.');
    expect(expandRoadRefs('Merge onto US-93 Bus.'), 'Merge onto U.S. 93 Bus.');
    expect(expandRoadRefs('Keep left onto I-84 East.'), 'Keep left onto Interstate 84 East.');
    expect(expandRoadRefs('Take I 5.'), 'Take Interstate 5.');
    expect(expandRoadRefs('Turn right onto SH-55.'), 'Turn right onto State Highway 55.');
    expect(expandRoadRefs('Turn right onto SR 55.'), 'Turn right onto State Highway 55.');
    expect(expandRoadRefs('Turn onto ID-55.'), 'Turn onto Idaho 55.');
    expect(expandRoadRefs('Turn onto ID 55.'), 'Turn onto Idaho 55.');
    expect(expandRoadRefs('Turn onto Hwy 20.'), 'Turn onto Highway 20.');
    expect(expandRoadRefs('Turn onto HWY 20.'), 'Turn onto Highway 20.');
    expect(expandRoadRefs('Turn onto CR 12.'), 'Turn onto County Road 12.');
    expect(expandRoadRefs('Bring your id 55 times and the ID card.'), 'Bring your id 55 times and the ID card.', reason: 'without a word list nothing is spelled');
    expect(expandRoadRefs('Give it to us. Come with us 5 minutes later. I was there.'), 'Give it to us. Come with us 5 minutes later. I was there.');
    expect(expandRoadRefs('Turn onto U.S. 30.'), 'Turn onto U.S. 30.', reason: 'already expanded: nothing changes');
    expect(expandRoadRefs(expandRoadRefs('US 30 and I-84')), 'U.S. 30 and Interstate 84');
  });

  test('short all-capital names that are not words are spelled letter by letter; words, and everything without a word list, stay', () {
    // The word list stands in for the big Kokoro lexicon: "home", "work", "gym", "mom" are words, "isr" and "boise" are not, "id" is not.
    const words = {'home', 'work', 'gym', 'mom', 'turn', 'left', 'to', 'on', 'at', 'then'};
    bool isWord(String w) => words.contains(w);
    String x(String t) => expandRoadRefs(t, isWord: isWord);
    expect(x('Turn left to ISR.'), 'Turn left to I.S.R..');
    expect(x('Turn left to ISR on US 95'), 'Turn left to I.S.R. on U.S. 95');
    expect(x('Take I-84 to ISR'), 'Take Interstate 84 to I.S.R.');
    expect(x('Turn left to HOME'), 'Turn left to HOME', reason: 'a word typed in capitals stays a word');
    expect(x('Go to WORK, GYM or MOM'), 'Go to WORK, GYM or MOM');
    expect(x('Turn onto ID 55'), 'Turn onto Idaho 55', reason: 'road references keep their wording');
    // A state code after a comma ends an address-style name and is letters, even where the word list has the word ("id", "or").
    bool lexicon(String w) => const {'id', 'or', 'in', 'me', 'boise', 'portland', 'ontario', 'to', 'turn', 'left', 'then'}.contains(w);
    String s(String t) => expandRoadRefs(t, isWord: lexicon);
    expect(s('Turn left to Boise, ID'), 'Turn left to Boise, I.D.');
    expect(s('Turn left to Portland, OR.'), 'Turn left to Portland, O.R..');
    expect(s('Turn left to Ontario, OR then Boise, ID'), 'Turn left to Ontario, O.R. then Boise, I.D.');
    expect(s('Turn left to Boise ID'), 'Turn left to Boise ID', reason: 'no comma: this rule does not apply, and "id" is a word');
    expect(s('Turn onto ID 55'), 'Turn onto Idaho 55');
    expect(s('Turn onto Main St, ID 55'), 'Turn onto Main St, Idaho 55', reason: 'a number after it makes it a road reference');
    expect(s('Turn left onto 4th St, NE'), 'Turn left onto 4th St, Northeast', reason: 'after a comma NE is the compass word, not Nebraska');
    expect(s('Turn left onto 4th St NE'), 'Turn left onto 4th St Northeast');
    expect(s('Turn left onto 4th St, NW and 5th St SE and 6th St, SW.'), 'Turn left onto 4th St, Northwest and 5th St Southeast and 6th St, Southwest.');
    expect(s('Turn left onto 4th St, NE then Boise, ID and Portland, OR'), 'Turn left onto 4th St, Northeast then Boise, I.D. and Portland, O.R.');
    expect(s('Turn left onto 4th St, ne then se and sw'), 'Turn left onto 4th St, ne then se and sw', reason: 'lowercase is untouched');
    expect(s('Turn left onto 4th St, Ne'), 'Turn left onto 4th St, Ne', reason: 'mixed case is untouched');
    expect(expandRoadRefs('Turn left onto 4th St NE'), 'Turn left onto 4th St Northeast', reason: 'no word list needed');
    expect(s(s('Turn left onto 4th St, NE')), 'Turn left onto 4th St, Northeast');
    expect(s('Turn left to Boise, Idaho'), 'Turn left to Boise, Idaho');
    expect(s('Go to Fargo, ND and Washington, DC'), 'Go to Fargo, N.D. and Washington, D.C.');
    expect(expandRoadRefs('Turn left to Boise, ID'), 'Turn left to Boise, I.D.', reason: 'a format rule: no word list needed');
    expect(expandRoadRefs(expandRoadRefs('Boise, ID')), 'Boise, I.D.');
    expect(x('Head to Boise'), 'Head to Boise', reason: 'mixed case is a word');
    expect(x('Head to boise isr'), 'Head to boise isr', reason: 'lowercase is a word');
    expect(x('Head to BOISE'), 'Head to B.O.I.S.E.', reason: 'five letters that are not a word are spelled');
    expect(x('Head to ABCDEF'), 'Head to ABCDEF', reason: 'six capitals stay a word');
    expect(x('Go NNE then SW at 8 AM'), 'Go NNE then Southwest at 8 AM', reason: 'a compass pair is the word, other compass points and AM/PM are left');
    expect(x('Turn onto U.S. 30 and I.S.R.'), 'Turn onto U.S. 30 and I.S.R.', reason: 'already spelled');
    expect(x(x('Go to ISR')), 'Go to I.S.R.');
    expect(x('Go to MyISR and ISRx'), 'Go to MyISR and ISRx');
    // No word list (the big lexicon is not on the phone yet): nothing is spelled, the token goes on to the voice as it is.
    expect(expandRoadRefs('Turn left to ISR.'), 'Turn left to ISR.');
    expect(expandRoadRefs('Turn left to ISR on US 95'), 'Turn left to ISR on U.S. 95');
  });

  test('a spelled name is its letters to Kokoro and ends the sentence when a period follows; a word typed in capitals is read as the word', () {
    final l = lexicon()..addFile('i ˈI\ns ˈɛs\nr ˈɑɹ\nhome hˈOm\nto tˈu\n');
    final home = KokoroPhonemizer(lexicon: l, tokens: tokens, espeak: _FakeEspeak({})).phonemize('Turn left to HOME.');
    expect(_decode(home.sentences.single), contains('hˈOm'), reason: 'a word in the lexicon is said as the word');
    final p = KokoroPhonemizer(lexicon: l, tokens: tokens, espeak: _FakeEspeak({}));
    final r = p.phonemize('Turn left to ISR. Turn left.');
    expect(r.sentences, hasLength(2));
    final s = _decode(r.sentences.first);
    expect(s, contains('ˈI ˈɛs ˈɑɹ'), reason: 'the letters I, S and R');
    expect(s, isNot(contains('ˈɪsɚ')), reason: 'not the word');
    expect(r.silent, 0);
    expect(r.words, greaterThanOrEqualTo(5));
  });

  test('"U.S." is the letters U and S, and its dots do not end the sentence', () {
    final l = lexicon()
      ..addFile('u j ˈu\ns ˈɛ s\nus ˌʌ s\nonto ˈɑntu\nturn tˈɜɹn\nleft lˈɛft\n');
    final p = KokoroPhonemizer(lexicon: l, tokens: tokens, espeak: _FakeEspeak({'30': 'θˈɜːɾi'}));
    final r = p.phonemize('Turn left onto US 30.');
    expect(r.sentences, hasLength(1), reason: 'one sentence: the dots of U.S. are not its end');
    final s = _decode(r.sentences.single);
    expect(s, contains('jˈu ˈɛs'), reason: 'the letters U and S');
    expect(s, isNot(contains('ˌʌs')), reason: 'not the word "us"');
    expect(r.silent, 0);
    final us = _decode(p.phonemize('Give it to us.').sentences.single);
    expect(us, contains('ˌʌs'), reason: 'the word us is still the word');
  });

  test('hyphenated words are read part by part', () {
    final e = _FakeEspeak({'u': 'jˈuː'});
    final r = KokoroPhonemizer(lexicon: lexicon(), tokens: tokens, espeak: e).phonemize('U-turn');
    expect(e.asked, ['U']);
    expect(r.words, 2);
  });
}
