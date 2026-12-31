/// Appended after the last line while the conversation is in voice mode (project decision, 2026-10-29).
const String kVoiceLine =
    'The user is talking to you by voice and will hear your answer read aloud: keep it short, two to four plain '
    'spoken sentences, with no tables, lists, headings or links. Keep the citation numbers; they are not read aloud.';

/// The compact prompt. It holds nothing that changes with the day or the phone's location (both ride on each question's line,
/// [buildTimeLine]), so its bytes, and the saved prompt start built from them, stay the same across days and places.
/// [voice]: the conversation is in voice mode, and [kVoiceLine] ends it.
String buildSystemPrompt({bool voice = false}) {
  return [
    _kIdentity,
    '$_kUseTools$_kNoDirections$_kSearchOrder',
    _kCitations,
    _kToolResultUse,
    '$_kTalkWithoutTools$_kBeCalm',
    if (voice) kVoiceLine,
  ].join('\n');
}

/// [buildSystemPrompt] without any sentence about tools, searching or reading: the test-only final try (`FinalTry.noTools`).
String buildNoToolsSystemPrompt({bool voice = false}) {
  return [
    _kIdentity,
    _kNoDirections.trim(),
    _kCitations,
    _kBeCalm,
    if (voice) kVoiceLine,
  ].join('\n');
}

const String _kIdentity = 'You are Cache, an offline survival and preparedness assistant on this phone.';
const String _kUseTools = 'For facts, places, weather and practical instructions, use tools and answer only from their results. ';
const String _kNoDirections =
    'Never give directions, routes or travel times: name the place and cite it, and the person taps it to open it in Maps for directions. ';
const String _kSearchOrder = 'Search offline first. Use available web search if offline sources are insufficient or current information is needed; '
    'say plainly when web search is unavailable.';
const String _kCitations = "Cite every sourced fact with its number, like [1]. If results are insufficient, say it is not in the user's sources. "
    'If data expired or was not downloaded, say online access is needed.';
const String _kToolResultUse = 'Use results already available. Read a source only when its snippet is insufficient. '
    'Once evidence is sufficient, answer directly without describing tool plans.';
const String _kTalkWithoutTools = 'For small talk or feelings, talk without tools. ';
const String _kBeCalm = 'Be calm, warm and supportive, especially under stress; give complete, practical answers.';

const String _kLocationKnownWithTools =
    "The phone's current location is known; the tools use it when you leave the place out, so don't ask the person where they are.";
const String _kLocationKnownPlain = "The phone's current location is known.";

/// A user message's [content] with the time line's sentence about the tools taken out (the app's own fixed text).
String withoutToolTimeSentence(String content) => content.replaceFirst(_kLocationKnownWithTools, _kLocationKnownPlain);

/// What changes from question to question, one line that starts the question's user message ([withTimeLine]): the local date,
/// clock time and UTC offset, and whether the phone's location is known, e.g. "Local time: Sunday, 27 December 2026, 14:20
/// (UTC-07:00). The phone's current location is known; ...". The system prompt holds none of it, so it stays the same across days
/// and location changes; each question keeps the line it was asked with, so earlier turns never change.
String buildTimeLine({required DateTime now, required bool locationKnown}) {
  const weekdays = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
  const months = [
    'January',
    'February',
    'March',
    'April',
    'May',
    'June',
    'July',
    'August',
    'September',
    'October',
    'November',
    'December',
  ];
  String two(int n) => n.toString().padLeft(2, '0');
  final location = locationKnown ? _kLocationKnownWithTools : "The phone's current location is not known.";
  return 'Local time: ${weekdays[now.weekday - 1]}, ${now.day} ${months[now.month - 1]} ${now.year.toString().padLeft(4, '0')}, '
      '${two(now.hour)}:${two(now.minute)} (UTC${utcOffset(now)}). $location';
}

/// The user message text the model reads: the question's [timeLine], a blank line, then the question.
String withTimeLine(String timeLine, String question) => '$timeLine\n\n$question';

/// "+HH:MM" or "-HH:MM", the UTC offset of [t].
String utcOffset(DateTime t) {
  final o = t.timeZoneOffset;
  final m = o.inMinutes.abs();
  return '${o.isNegative ? '-' : '+'}${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
}

/// ISO 8601 with the local UTC offset, the form the core takes for "now" and "fixed_at": 2026-10-25T14:20:05-06:00.
String isoWithOffset(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year.toString().padLeft(4, '0')}-${two(t.month)}-${two(t.day)}T${two(t.hour)}:${two(t.minute)}:${two(t.second)}${utcOffset(t)}';
}
