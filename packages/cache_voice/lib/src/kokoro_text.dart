// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
//
// Text to Kokoro phonemes, with no native code (espeak-ng comes in as an [EspeakClauseSource]).
//
// Kokoro's own front end looks each word up in its lexicon and silently skips a word that is not there ("arrived", a street
// name, a number). A navigation voice must never skip a word, so the words are looked up here: a word the lexicon has is read
// from it, every other word (a name, a number, anything) goes through espeak-ng, and its IPA is mapped to Kokoro's own phoneme
// set (tokens.txt). Kokoro then gets the phonemes, never the text.
import 'espeak_clauses.dart';
import 'road_refs.dart';

/// The symbols Kokoro knows (`tokens.txt`: one symbol and its id per line; the space is the line that holds only its id).
class KokoroTokens {
  KokoroTokens(this.symbols);

  factory KokoroTokens.parse(String tokensTxt) {
    final out = <String>{};
    for (final line in tokensTxt.split('\n')) {
      if (line.trim().isEmpty && !line.startsWith(' ')) continue;
      final at = line.lastIndexOf(' ');
      if (at < 0) continue;
      final id = int.tryParse(line.substring(at + 1).trim());
      if (id == null) continue;
      final symbol = line.substring(0, at);
      out.add(symbol.isEmpty ? ' ' : symbol);
    }
    return KokoroTokens(out);
  }

  final Set<String> symbols;

  bool has(String symbol) => symbols.contains(symbol);
}

/// A sherpa-onnx Kokoro lexicon: lines of `word phoneme phoneme ...`. The first entry of a word wins, so the files given first win.
class KokoroLexicon {
  final Map<String, String> _words = {};

  int get length => _words.length;

  /// Adds the lines of one lexicon file.
  void addFile(String text) {
    for (final line in text.split('\n')) {
      final l = line.trim();
      if (l.isEmpty) continue;
      final at = l.indexOf(' ');
      if (at <= 0) continue;
      final word = l.substring(0, at);
      if (_words.containsKey(word)) continue;
      _words[word] = l.substring(at + 1).split(' ').where((p) => p.isNotEmpty).join();
    }
  }

  bool contains(String word) => _words.containsKey(word.toLowerCase());

  /// The word's phonemes as one string, or null.
  String? lookup(String word) => _words[word.toLowerCase()];
}

const String _vowels = 'AIOWYaeiouæɐɑɒɔəɚɛɜɝɪʊʌʏøœɨɯᵻ';

/// A stress mark stands just before its vowel in Kokoro's lexicon: espeak-ng puts it before the syllable's first consonant.
final RegExp _onset = RegExp('([ˈˌ])([^\\sˈˌ$_vowels]+)(?=[$_vowels])', unicode: true);

/// espeak-ng's English IPA written in Kokoro's symbols (the diphthongs and affricates are single symbols there). The same table
/// the 2026-12-19 harness used for names, except that the flap stays ɾ, as the official lexicon writes it (the harness made it T), and ɚɹ is əɹ (not əɹɹ).
const List<(String, String)> _espeakToKokoro = [
  ('aɪ', 'I'),
  ('aʊ', 'W'),
  ('eɪ', 'A'),
  ('oʊ', 'O'),
  ('ɔɪ', 'Y'),
  ('dʒ', 'ʤ'),
  ('tʃ', 'ʧ'),
  ('ɜːɹ', 'ɜɹ'),
  ('ɜː', 'ɜɹ'),
  ('ɝ', 'ɜɹ'),
  ('ɚɹ', 'əɹ'),
  ('ɚ', 'əɹ'),
  ('r', 'ɹ'),
  ('ɐ', 'ə'),
  ('ɪə', 'iə'),
  ('ː', ''),
];

final RegExp _langSwitch = RegExp(r'\([^)]+\)');
final RegExp _initialism = RegExp(r'^((?:[A-Za-z]\.){2,})([,;:!?."”)]*)$');

/// What a text became.
class KokoroPhonemes {
  KokoroPhonemes(this.sentences, {required this.words, required this.fromLexicon, required this.fromEspeak, required this.silent, required this.droppedSymbols});

  /// The phoneme code points of each sentence, none empty.
  final List<List<int>> sentences;

  /// Words in the text, and how many came from the lexicon and from espeak-ng.
  final int words;
  final int fromLexicon;
  final int fromEspeak;

  /// Words that ended with no phonemes at all (a word skipped). Must be 0 for any text of a navigation prompt.
  final int silent;

  /// Symbols espeak-ng gave that Kokoro does not have (dropped).
  final int droppedSymbols;
}

class KokoroPhonemizer {
  KokoroPhonemizer({required this.lexicon, required this.tokens, required this.espeak, this.espeakVoice = 'en-us'});

  final KokoroLexicon lexicon;
  final KokoroTokens tokens;
  final EspeakClauseSource espeak;
  final String espeakVoice;

  static const String _punctuation = ',.!?;:"()—…“”';
  static const String _sentenceEnd = '.!?';

  final Map<String, String> _espeakCache = {};

  KokoroPhonemes phonemize(String text) {
    final sentences = <List<int>>[];
    var current = StringBuffer();
    var words = 0, fromLexicon = 0, fromEspeak = 0, silent = 0, dropped = 0;

    void closeSentence() {
      final s = current.toString().trim();
      if (s.isNotEmpty && s.runes.any((r) => !' ,;:.!?"()—…“”'.contains(String.fromCharCode(r)))) sentences.add(s.runes.toList());
      current = StringBuffer();
    }

    for (final chunk in expandRoadRefs(text, isWord: lexicon.contains).split(RegExp(r'\s+'))) {
      if (chunk.isEmpty) continue;
      // An initialism ("U.S.") is its letters, said one by one; its dots are not the end of a sentence.
      final initialism = _initialism.firstMatch(chunk);
      if (initialism != null) {
        for (final letter in initialism[1]!.replaceAll('.', '').split('')) {
          words++;
          final phones = lexicon.lookup(letter);
          if (phones != null) {
            fromLexicon++;
          } else {
            fromEspeak++;
          }
          final p = (phones ?? _viaEspeak(letter).$1).trim();
          if (p.isEmpty) {
            silent++;
            continue;
          }
          if (current.isNotEmpty && !current.toString().endsWith(' ')) current.write(' ');
          current.write(p);
        }
        var ended = false;
        for (final r in (initialism[2] ?? '').split('')) {
          current.write(_known(r));
          if ('!?.'.contains(r)) ended = true;
        }
        if (ended) {
          closeSentence();
        } else {
          current.write(' ');
        }
        continue;
      }
      var start = 0, end = chunk.length;
      final lead = StringBuffer(), trail = <String>[];
      while (start < end && _punctuation.contains(chunk[start])) {
        lead.write(chunk[start]);
        start++;
      }
      while (end > start && _punctuation.contains(chunk[end - 1])) {
        trail.insert(0, chunk[end - 1]);
        end--;
      }
      current.write(_known(lead.toString()));
      final core = chunk.substring(start, end);
      for (final part in core.split(RegExp(r'[-/]'))) {
        if (part.isEmpty) continue;
        words++;
        final fromDictionary = lexicon.lookup(part);
        String phones;
        if (fromDictionary != null) {
          phones = fromDictionary;
          fromLexicon++;
        } else {
          final r = _viaEspeak(part);
          phones = r.$1;
          dropped += r.$2;
          fromEspeak++;
        }
        if (phones.trim().isEmpty) {
          silent++;
        } else {
          if (current.isNotEmpty && !current.toString().endsWith(' ')) current.write(' ');
          current.write(phones.trim());
        }
      }
      var ended = false;
      for (final p in trail) {
        current.write(_known(p));
        if (_sentenceEnd.contains(p)) ended = true;
      }
      if (ended) {
        closeSentence();
      } else {
        current.write(' ');
      }
    }
    closeSentence();
    return KokoroPhonemes(sentences, words: words, fromLexicon: fromLexicon, fromEspeak: fromEspeak, silent: silent, droppedSymbols: dropped);
  }

  String _known(String s) => [for (final r in s.runes) if (tokens.has(String.fromCharCode(r))) String.fromCharCode(r)].join();

  /// The phonemes of [word] from espeak-ng, in Kokoro's symbols, and how many symbols were dropped.
  (String, int) _viaEspeak(String word) {
    final key = word.toLowerCase();
    final cached = _espeakCache[key];
    if (cached != null) return (cached, 0);
    var ipa = espeak.getPhonemes(espeakVoice, word).map((c) => c.phonemes.replaceAll(_langSwitch, '')).join(' ');
    ipa = ipa.replaceAll('\u0361', '').replaceAll('\u200d', '');
    for (final (from, to) in _espeakToKokoro) {
      ipa = ipa.replaceAll(from, to);
    }
    ipa = ipa.replaceAllMapped(_onset, (m) => '${m[2]}${m[1]}');
    final out = StringBuffer();
    var dropped = 0;
    for (final r in ipa.runes) {
      final c = String.fromCharCode(r);
      if (tokens.has(c) && !_punctuation.contains(c)) {
        out.write(c);
      } else if (c.trim().isNotEmpty) {
        dropped++;
      } else {
        out.write(' ');
      }
    }
    final result = out.toString().replaceAll(RegExp(r' +'), ' ').trim();
    _espeakCache[key] = result;
    return (result, dropped);
  }
}
