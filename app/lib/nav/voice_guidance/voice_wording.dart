/// The words of a landmark: one place, so the voice, the phone's banner and the car all say the same thing (design, 1.7 and
/// Report 4). Decision 1 keeps the street at the turn, so the lines are
///   near     "In 1000 feet, turn left onto Fairview, after the Shell."
///   at turn  "After the Shell, turn left onto Fairview."
///   side     "At the church on your left, turn right onto Fairview."
///   no name  "After the McDonald's, turn left."
///   arrival  "Your destination is on the right, just past the Shell."
library;

import 'voice_note.dart';

/// The landmark phrase is at most this many words ("the church", "the McDonald's").
const int maxLandmarkWords = 4;

/// The near prompt is at most this many words in all; if the landmark would make it longer, the landmark goes to the at-turn
/// prompt only.
const int maxNearWords = 16;

/// The at-turn prompt, tail included, is at most this many words; past it the landmark goes to the near prompt (when that has no
/// lane clause) or is dropped, and the tail stays.
const int maxAtWords = 20;

int wordCount(String s) => s.trim().isEmpty ? 0 : s.trim().split(RegExp(r'\s+')).length;

/// True when the note can be spoken: a phrase of at most [maxLandmarkWords] words.
bool noteIsWordable(VoiceNote n) {
  final w = wordCount(n.phrase);
  return w >= 1 && w <= maxLandmarkWords;
}

/// "the church on your left": the phrase and, when the place is across the road, its side.
String _placeWords(VoiceNote n) => n.side == null ? n.phrase : '${n.phrase} on your ${n.side}';

String _relationWord(VoiceNote n) {
  if (n.isArrivalLandmark) {
    return switch (n.relation) {
      VoiceRelation.before => 'just before',
      VoiceRelation.at => 'next to',
      _ => 'just past',
    };
  }
  return switch (n.relation) {
    VoiceRelation.at => 'at',
    VoiceRelation.before => 'before',
    _ => 'after',
  };
}

/// The landmark as it ends a near prompt: "after the Shell", "just past the Shell".
String landmarkTail(VoiceNote n) => '${_relationWord(n)} ${_placeWords(n)}';

/// The landmark as it starts an at-turn prompt: "After the Shell".
String landmarkLead(VoiceNote n) {
  final t = landmarkTail(n);
  return '${t[0].toUpperCase()}${t.substring(1)}';
}

/// What the banner shows: the same words as the lead, led by the relation ("After the Shell", "At the church on your left").
String landmarkBannerText(VoiceNote n) => landmarkLead(n);

String _sentence(String clause) => clause.isEmpty ? clause : '${clause[0].toUpperCase()}${clause.substring(1)}.';

/// The near prompt: "In 1000 feet, CLAUSE, TAIL." Null when the line would pass [maxNearWords].
String? nearLine(String distance, String clause, VoiceNote n) {
  final line = _sentence('in $distance, $clause, ${landmarkTail(n)}');
  return wordCount(line) > maxNearWords ? null : line;
}

/// The at-turn (or at-arrival) prompt: "LEAD, CLAUSE." The street stays (decision 1), and there is no cap beyond the
/// phrase's four words.
String atLine(String clause, VoiceNote n, {String? tail}) => tail == null ? '${landmarkLead(n)}, $clause.' : '${landmarkLead(n)}, $clause, $tail.';
