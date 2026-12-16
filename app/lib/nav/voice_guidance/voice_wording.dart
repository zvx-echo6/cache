/// The words of a landmark: one place, so the voice, the phone's banner and the car all say the same thing (design, 1.7 and
/// Report 4). Decision 1 keeps the street at the turn, so the lines are
///   near     "In 1000 feet, turn left onto Fairview, after the Shell."
///   at turn  "After the Shell, turn left onto Fairview."
///   side     "At the church on your left, turn right onto Fairview."
///   no name  "After the McDonald's, turn left."
///   arrival  "Your destination is on the right, just past the Shell."
library;

import 'package:cache_search/cache_search.dart' show GeoPoint;

import '../named_prompt.dart';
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

/// Use the core's selected place or brand range inside the landmark phrase.
NamedPrompt landmarkNamePrompt(VoiceNote n, GeoPoint? point) {
  final span = n.spokenName;
  if (span == null || point == null) return NamedPrompt.plain(n.phrase);
  return NamedPrompt.name(n.phrase.substring(span.start, span.end), 'landmark:${n.id}', VoiceNameKind.place, point)
      .wrap(n.phrase.substring(0, span.start), n.phrase.substring(span.end));
}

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
String landmarkTail(VoiceNote n) => landmarkTailPrompt(n, null).text;

NamedPrompt landmarkTailPrompt(VoiceNote n, GeoPoint? point) =>
    landmarkNamePrompt(n, point).wrap('${_relationWord(n)} ', n.side == null ? '' : ' on your ${n.side}');

/// The landmark as it starts an at-turn prompt: "After the Shell".
String landmarkLead(VoiceNote n) => landmarkTailPrompt(n, null).capitalized().text;

/// What the banner shows: the same words as the lead, led by the relation ("After the Shell", "At the church on your left").
String landmarkBannerText(VoiceNote n) => landmarkLead(n);

/// The near prompt: "In 1000 feet, CLAUSE, TAIL." Null when the line would pass [maxNearWords].
String? nearLine(String distance, String clause, VoiceNote n) =>
    nearLinePrompt(distance, NamedPrompt.plain(clause), n, null)?.text;

NamedPrompt? nearLinePrompt(String distance, NamedPrompt clause, VoiceNote n, GeoPoint? point) {
  final line = (clause.wrap('in $distance, ', ', ') + landmarkTailPrompt(n, point)).sentence();
  return wordCount(line.text) > maxNearWords ? null : line;
}

/// The at-turn (or at-arrival) prompt: "LEAD, CLAUSE." The street stays (decision 1), and there is no cap beyond the
/// phrase's four words.
String atLine(String clause, VoiceNote n, {String? tail}) =>
    atLinePrompt(NamedPrompt.plain(clause), n, null, tail: tail == null ? null : NamedPrompt.plain(tail)).text;

NamedPrompt atLinePrompt(NamedPrompt clause, VoiceNote n, GeoPoint? point, {NamedPrompt? tail}) {
  final lead = landmarkTailPrompt(n, point).capitalized();
  return tail == null ? lead + clause.wrap(', ', '.') : lead + clause.wrap(', ', ', ') + tail.wrap('', '.');
}
