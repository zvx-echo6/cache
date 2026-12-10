// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
//
// Dart port of the English (espeak-ng) text-to-phoneme-ids path of Piper 1.5, from piper1-gpl v1.9.0
// (https://github.com/OHF-Voice/piper1-gpl, GPL-3.0):
//   src/piper_tts/phonemize_espeak.py  EspeakPhonemizer.phonemize, _merge_known_vowel_clusters
//   src/piper_tts/voice.py             PiperVoice.phonemize, PiperVoice.phonemes_to_ids
//   src/piper_tts/phoneme_ids.py       phonemes_to_ids
//   src/piper_tts/const.py             PAD, BOS, EOS
// plus what sherpa-onnx 2.x needs (tokens, which it takes one per phoneme: it no longer contains espeak-ng).
//
// Differences from the original, on purpose:
//  * No Unicode NFD step (unicodedata.normalize("NFD", ...)): Dart has none without a new dependency. espeak-ng's English
//    IPA is already NFD-stable (checked on the golden set in test/fixtures; a precomposed letter such as "ç" would differ).
//  * The `[[ raw phoneme ]]` blocks of voice.py are not interpreted (route text must not be able to inject phonemes); the
//    text goes to espeak-ng as is. Neither is the default phoneme_id_map used: a voice must carry its own.
import 'espeak_clauses.dart';
import 'piper_voice_config.dart';

/// piper_tts/const.py
const String piperPad = '_'; // padding (0)
const String piperBos = '^'; // beginning of sentence
const String piperEos = r'$'; // end of sentence

/// Splits a string into its code points ("list(str)" in Python).
List<String> _codePoints(String s) => [for (final r in s.runes) String.fromCharCode(r)];

final RegExp _langSwitch = RegExp(r'\([^)]+\)');

/// phonemize_espeak.py: EspeakPhonemizer.phonemize. Text to phonemes grouped by sentence.
List<List<String>> espeakPhonemize(EspeakClauseSource espeak, String voice, String text, {VowelClusters? vowelClusters}) {
  final allPhonemes = <List<String>>[];
  var sentencePhonemes = <String>[];

  for (final clause in espeak.getPhonemes(voice, text)) {
    // Filter out (lang) switch (flags).
    // These surround words from languages other than the current voice.
    var phonemesStr = clause.phonemes.replaceAll(_langSwitch, '');

    // Keep punctuation even though it's not technically a phoneme
    phonemesStr += clause.terminator;
    if (clause.terminator == ',' || clause.terminator == ':' || clause.terminator == ';') {
      // Not a sentence boundary
      phonemesStr += ' ';
    }

    // Decompose phonemes into UTF-8 codepoints.
    // This separates accent characters into separate "phonemes". (Python also applies NFD first; see the file header.)
    sentencePhonemes.addAll(_codePoints(phonemesStr));

    if (clause.endOfSentence) {
      if (vowelClusters != null && !vowelClusters.isEmpty) {
        sentencePhonemes = mergeKnownVowelClusters(sentencePhonemes, vowelClusters);
      }
      allPhonemes.add(sentencePhonemes);
      sentencePhonemes = [];
    }
  }

  if (sentencePhonemes.isNotEmpty) {
    // Text without a final sentence terminator
    if (vowelClusters != null && !vowelClusters.isEmpty) {
      sentencePhonemes = mergeKnownVowelClusters(sentencePhonemes, vowelClusters);
    }
    allPhonemes.add(sentencePhonemes);
  }

  return allPhonemes;
}

/// phonemize_espeak.py: _merge_known_vowel_clusters. Merge adjacent recognized vowel clusters.
List<String> mergeKnownVowelClusters(List<String> phones, VowelClusters clusters) {
  final maxLen = clusters.maxLength;
  final out = <String>[];
  var i = 0;

  while (i < phones.length) {
    List<String>? match;

    // range(min(max_len, len(phones) - i), 1, -1)
    for (var n = phones.length - i < maxLen ? phones.length - i : maxLen; n > 1; n--) {
      final candidate = phones.sublist(i, i + n);
      if (clusters.contains(candidate)) {
        match = candidate;
        break;
      }
    }

    if (match != null) {
      out.add(match.join());
      i += match.length;
    } else {
      out.add(phones[i]);
      i += 1;
    }
  }

  return out;
}

/// phoneme_ids.py: phonemes_to_ids. [onMissing] is called for a phoneme the map does not have (Python logs a warning);
/// that phoneme and its padding are skipped.
List<int> phonemesToIds(List<String> phonemes, Map<String, List<int>> idMap, {void Function(String phoneme)? onMissing}) {
  if (idMap.isEmpty) throw ArgumentError('the voice has no phoneme_id_map');
  final ids = <int>[];
  ids.addAll(idMap[piperBos]!);
  ids.addAll(idMap[piperPad]!);

  for (final phoneme in phonemes) {
    final mapped = idMap[phoneme];
    if (mapped == null) {
      onMissing?.call(phoneme);
      continue;
    }
    ids.addAll(mapped);
    ids.addAll(idMap[piperPad]!);
  }

  ids.addAll(idMap[piperEos]!);
  return ids;
}

/// The result for one sentence.
class PiperSentence {
  PiperSentence(this.phonemes, this.ids, this.tokens);

  /// The phonemes (code points, vowel clusters merged), as voice.py's PiperVoice.phonemize returns them.
  final List<String> phonemes;

  /// phonemes_to_ids: with the start, padding and end ids, as libpiper feeds the model.
  final List<int> ids;

  /// The sherpa-onnx tokens: one per phoneme the voice knows, without start, padding or end (sherpa adds them).
  final List<String> tokens;
}

/// Text to Piper phoneme ids and sherpa-onnx tokens for one voice.
class PiperPhonemizer {
  PiperPhonemizer(this.config, this.espeak);

  final PiperVoiceConfig config;
  final EspeakClauseSource espeak;

  /// voice.py: PiperVoice.phonemize (the espeak branch). Text to phonemes grouped by sentence.
  List<List<String>> phonemize(String text) {
    final phonemes = espeakPhonemize(espeak, config.espeakVoice, text, vowelClusters: config.vowelClusters);

    if (phonemes.isNotEmpty && phonemes.last.isEmpty) {
      // Remove empty phonemes
      phonemes.removeLast();
    }

    return phonemes;
  }

  /// voice.py: PiperVoice.phonemes_to_ids.
  List<int> phonemesToIdsOf(List<String> phonemes, {void Function(String phoneme)? onMissing}) =>
      phonemesToIds(phonemes, config.phonemeIdMap, onMissing: onMissing);

  /// Everything for [text], per sentence.
  List<PiperSentence> sentences(String text, {void Function(String phoneme)? onMissing}) {
    final out = <PiperSentence>[];
    for (final phonemes in phonemize(text)) {
      out.add(PiperSentence(
        phonemes,
        phonemesToIdsOf(phonemes, onMissing: onMissing),
        [for (final p in phonemes) if (config.phonemeIdMap.containsKey(p)) sherpaToken(p, config.phonemeIdMap)],
      ));
    }
    return out;
  }

  /// The phoneme ids per sentence of [text] (what the model gets).
  List<List<int>> ids(String text) => [for (final s in sentences(text)) s.ids];
}

/// The sherpa-onnx token for a phoneme. sherpa-onnx 2.0.4 reads one code point per token (ReadPiperTokens stops on a longer one),
/// so each multi-code-point phoneme (the diphthongs aɪ aʊ ɔɪ eɪ oʊ) becomes the private-use code point U+E000 + its first id
/// (U+E0A1..U+E0A5 for ids 161..165 of the Piper voices). [idMap] is the voice's phoneme_id_map.
String sherpaToken(String phoneme, Map<String, List<int>> idMap) =>
    phoneme.runes.length == 1 ? phoneme : String.fromCharCode(0xE000 + idMap[phoneme]!.first);

/// The text of the `tokens.txt` sherpa-onnx reads for [config]: one `<token> <id>` line per phoneme, in id order (the first id
/// of each entry), each line ending in "\n". The padding, start and end symbols are lines like any other.
String sherpaTokensTxt(PiperVoiceConfig config) {
  final entries = config.phonemeIdMap.entries.toList()..sort((a, b) => a.value.first.compareTo(b.value.first));
  final sb = StringBuffer();
  for (final e in entries) {
    sb.write('${sherpaToken(e.key, config.phonemeIdMap)} ${e.value.first}\n');
  }
  return sb.toString();
}
