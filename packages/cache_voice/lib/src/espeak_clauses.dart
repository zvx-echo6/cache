// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
//
// What the phonemizer needs from espeak-ng, with no native code (so the web build can read it). The native side is
// espeak_native.dart.

/// One clause as espeak-ng returns it: `(phonemes_str, terminator_str, end_of_sentence)`, the tuple of espeakbridge.get_phonemes.
class EspeakClause {
  const EspeakClause(this.phonemes, this.terminator, this.endOfSentence);

  /// IPA phonemes of the clause (with espeak-ng's "(lang)" switch marks).
  final String phonemes;

  /// "." "?" "!" "," ":" ";" or "".
  final String terminator;
  final bool endOfSentence;

  @override
  String toString() => 'EspeakClause($phonemes, "$terminator", $endOfSentence)';
}

/// What the phonemizer needs from espeak-ng: set the voice, then text in, clauses out.
/// (espeakbridge.set_voice + get_phonemes.) Tests can supply their own.
abstract interface class EspeakClauseSource {
  /// Clauses of [text] with espeak-ng voice [voice] (for example "en-us").
  List<EspeakClause> getPhonemes(String voice, String text);
}

class EspeakException implements Exception {
  EspeakException(this.message);
  final String message;
  @override
  String toString() => 'EspeakException: $message';
}

