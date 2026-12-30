/// The repetition stop of a running answer: a model that loops writes the same span again and again. A mechanical check on the text
/// alone (the engines stream text, not token ids); no words or phrases.
library;

/// The span lengths (characters) that are looked for, and how many times in a row one must be written to count.
const int kRunawayMinSpan = 20;
const int kRunawayMaxSpan = 400;
const int kRunawayRepeats = 3;

/// A span must hold at least this many letters or digits, so that rules and table borders do not count.
const int _kMinSpanLetters = 4;

final RegExp _letterOrDigit = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// When [text] ends in a span of [kRunawayMinSpan] to [kRunawayMaxSpan] characters written [kRunawayRepeats] times in a row: [text]
/// up to the end of the first copy. Otherwise null.
String? cutRunaway(String text) {
  final n = text.length;
  for (var span = kRunawayMinSpan; span <= kRunawayMaxSpan && span * kRunawayRepeats <= n; span++) {
    var i = n - 1;
    final first = n - span * (kRunawayRepeats - 1);
    while (i >= first && text.codeUnitAt(i) == text.codeUnitAt(i - span)) {
      i--;
    }
    if (i >= first) continue;
    if (_letterOrDigit.allMatches(text.substring(n - span)).length < _kMinSpanLetters) continue;
    // Back to where the repeating started.
    var start = n - span * kRunawayRepeats;
    while (start > 0 && text.codeUnitAt(start - 1) == text.codeUnitAt(start - 1 + span)) {
      start--;
    }
    // The copy ends at a space where it can: where exactly the repeating started is not known to the character.
    var end = start + span;
    while (end < n && end < start + 2 * span && text.codeUnitAt(end - 1) != 0x20 && text.codeUnitAt(end - 1) != 0x0A) {
      end++;
    }
    // Never between the two halves of a character.
    if ((text.codeUnitAt(end - 1) & 0xFC00) == 0xD800) end--;
    return text.substring(0, end).trimRight();
  }
  return null;
}
