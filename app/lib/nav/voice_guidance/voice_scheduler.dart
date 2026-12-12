/// What the voice says besides the turn prompts, and when (design, section 1: the shared voice layer). The core makes the list
/// of notes for a route (voice_note.dart); this decides, for each position update, which are used, in what words, and what is
/// dropped. Everything the screens show about a note comes from here ([VoiceDisplay]), so a screen never shows a note that was
/// not said.
///
/// Phase 1 has one kind of note, the turn and arrival landmark, which is folded into a turn prompt as its one extra clause.
/// The separate-line path ([nextExtra]: spacing, dropping, the pace budget) is built and tested with canned lines so the
/// hazards and callouts of the later phases only have to supply notes.
library;

import 'package:cache_search/cache_search.dart';

import 'voice_level.dart';
import 'voice_note.dart';
import 'voice_wording.dart';

/// How long a line takes to say. The real one will come from Joe's synthesised audio length (`PcmAudio.duration`; see the
/// phase 0 notes, 4); until that is wired, [estimateSpoken] is used.
typedef SpokenDuration = Duration Function(String text);

/// About 2.5 words a second, and a little for the breath before it.
Duration estimateSpoken(String text) => Duration(milliseconds: 300 + wordCount(text) * 400);

/// The three prompts of a turn (the distances come from the engine's stages).
enum PromptStage { far, near, at }

/// What the screens show for the landmark of a turn: the place's own words and its kind (for the map icon).
class VoiceDisplay {
  const VoiceDisplay({required this.maneuverIndex, required this.text, required this.note});

  final int maneuverIndex;

  /// "After the Shell".
  final String text;
  final VoiceNote note;

  /// The kind table's id of the place ("fuel"), for the icon; empty when unknown.
  String get kindId => note.place?.kindId ?? '';
}

/// A note that is spoken as a line of its own (hazards, callouts: later phases).
class VoiceExtra {
  const VoiceExtra({required this.id, required this.rank, required this.text, required this.startM, required this.latestM});

  final String id;

  /// 2 hazards, 3 road notes, 4 speed drops, 5 towns, 6 scenery (design, 1.5). Lower is more important.
  final int rank;
  final String text;

  /// Earliest and latest distance along the route at which it may start. Past the latest it is dropped, never said late.
  final double startM;
  final double latestM;
}

class VoiceScheduler {
  VoiceScheduler({this.level = VoiceLevel.landmarks, SpokenDuration? spokenDuration, this.hazardClause})
      : _duration = spokenDuration ?? estimateSpoken;

  /// How much the voice says. Landmarks fold into prompts from [VoiceLevel.landmarks] up.
  VoiceLevel level;

  /// The voice switch. Off is silence: nothing is composed, recorded or shown.
  bool voiceOn = true;

  /// The hook for phase 3: a hazard on or just past a turn takes the turn prompt's one extra clause, and the landmark then
  /// goes in the at-turn prompt. Null (or null returned): none.
  String? Function(ProgressManeuver next, PromptStage stage)? hazardClause;

  final SpokenDuration _duration;

  /// No extra line starts within this long before a turn prompt is due, or while one plays; extras may resume [resumeAfter]
  /// after it ends.
  static const Duration protectBefore = Duration(seconds: 8);
  static const Duration resumeAfter = Duration(seconds: 3);
  static const Duration budgetWindow = Duration(minutes: 5);

  /// The most extra speech in any [budgetWindow], turn prompts not counted (design, 1.6).
  Duration get budget => switch (level) {
        VoiceLevel.rally => const Duration(seconds: 150),
        VoiceLevel.copilot => const Duration(seconds: 75),
        _ => const Duration(seconds: 30),
      };

  List<VoiceNote> _notes = const [];
  final Set<String> _said = {};
  final Map<int, VoiceNote?> _chosen = {};
  final Map<int, VoiceDisplay> _display = {};
  final List<(DateTime, Duration)> _spent = [];
  DateTime? _busyUntil;

  /// Notes dropped for being late or over the budget: a count for the log, never words.
  int dropped = 0;
  final Set<String> _late = {};

  /// The landmarks spoken this drive, in order (the drive summary lists them, "landmark was wrong").
  final List<VoiceNote> spoken = [];

  List<VoiceNote> get notes => _notes;

  /// A new route's notes (the first route, or a re-route). What was said stays said: a place already named is not named again,
  /// and the choices made for the old route's turns are forgotten (the turns are numbered afresh).
  void setNotes(List<VoiceNote> notes) {
    _notes = [for (final n in notes) if (!_said.contains(_key(n))) n];
    _chosen.clear();
    _display.clear();
  }

  /// A new drive: everything forgotten.
  void reset() {
    _notes = const [];
    _said.clear();
    _chosen.clear();
    _display.clear();
    _spent.clear();
    _busyUntil = null;
    spoken.clear();
    dropped = 0;
    _late.clear();
  }

  static String _key(VoiceNote n) => n.place?.id.isNotEmpty == true ? 'place:${n.place!.id}' : n.id;

  /// The landmark for the turn ahead, once its near or at-turn prompt has said it; null before that and after the turn.
  VoiceDisplay? displayFor(int maneuverIndex) => voiceOn ? _display[maneuverIndex] : null;

  bool get _landmarksOn => voiceOn && level.index >= VoiceLevel.landmarks.index;

  VoiceNote? _noteFor(ProgressManeuver m, double alongM) {
    VoiceNote? best;
    for (final n in _notes) {
      final mine = m.isArrival ? n.isArrivalLandmark : (n.isTurnLandmark && n.maneuverIndex == m.index);
      if (!mine || !noteIsWordable(n)) continue;
      if (alongM > n.toM) {
        if (_late.add(n.id)) dropped++;
        continue;
      }
      if (!n.windowHas(alongM)) continue;
      if (best == null || n.priority < best.priority || (n.priority == best.priority && n.fromM < best.fromM)) best = n;
    }
    return best;
  }

  /// The turn or arrival prompt for [stage], with its one extra clause: [plain] is the line without one, [clause] the turn's
  /// words ("turn left onto Fairview"), [distance] how the near prompt says the distance ("1000 feet"). Returns [plain] when
  /// there is nothing to add, so the caller always has the line to say. Call it once per prompt, as the prompt is said.
  String promptLine({required ProgressManeuver next, required PromptStage stage, required double alongM, required String clause, required String distance, required String plain, required DateTime now}) {
    if (!voiceOn || stage == PromptStage.far) return _wrap(plain, now);
    final hazard = hazardClause?.call(next, stage);
    if (hazard != null && stage == PromptStage.near) {
      // One extra clause: the hazard has the near prompt, and the landmark waits for the at-turn prompt.
      return _wrap(_sentenceOf('in $distance, $clause, $hazard'), now);
    }
    if (!_landmarksOn) return _wrap(plain, now);
    VoiceNote? n;
    if (_chosen.containsKey(next.index)) {
      n = _chosen[next.index];
    } else {
      n = _noteFor(next, alongM);
      // The choice is fixed from the first prompt that could carry it; before the note's window opens nothing is fixed.
      if (n != null) _chosen[next.index] = n;
    }
    if (n == null) return _wrap(plain, now);
    final String? line;
    if (next.isArrival) {
      line = stage == PromptStage.near ? _sentenceOf('in $distance, $clause, ${landmarkTail(n)}') : _sentenceOf('$clause, ${landmarkTail(n)}');
    } else {
      line = stage == PromptStage.near ? nearLine(distance, clause, n) : atLine(clause, n);
    }
    // A near prompt that would be too long keeps the landmark for the at-turn prompt.
    if (line == null) return _wrap(plain, now);
    _said.add(_key(n));
    if (!spoken.contains(n)) spoken.add(n);
    _display[next.index] = VoiceDisplay(maneuverIndex: next.index, text: landmarkBannerText(n), note: n);
    _spend(now, _duration(landmarkTail(n)));
    return _wrap(line, now);
  }

  static String _sentenceOf(String c) => c.isEmpty ? c : '${c[0].toUpperCase()}${c.substring(1)}.';

  /// A turn prompt is going to be said: no extra line while it plays and for [resumeAfter] after.
  String _wrap(String line, DateTime now) {
    turnPromptSaid(line, now);
    return line;
  }

  void turnPromptSaid(String text, DateTime now) {
    final until = now.add(_duration(text)).add(resumeAfter);
    if (_busyUntil == null || until.isAfter(_busyUntil!)) _busyUntil = until;
  }

  Duration _spentIn(DateTime now) {
    _spent.removeWhere((e) => now.difference(e.$1) >= budgetWindow);
    return _spent.fold(Duration.zero, (a, e) => a + e.$2);
  }

  void _spend(DateTime now, Duration d) => _spent.add((now, d));

  /// Extra speech used in the last five minutes.
  Duration spentIn(DateTime now) => _spentIn(now);

  /// The one extra line to say now, or null. [secondsToTurnPrompt] is how long until the next turn prompt is due at this
  /// speed (null: not coming up). At most one line per call; a late note is dropped; a note over the pace budget waits (and is
  /// dropped when it gets late); hazards (rank 2 and above) are outside the budget.
  String? nextExtra(List<VoiceExtra> candidates, {required DateTime now, required double alongM, double? secondsToTurnPrompt}) {
    if (!voiceOn) return null;
    final live = <VoiceExtra>[];
    for (final c in candidates) {
      if (_said.contains('extra:${c.id}')) continue;
      if (alongM > c.latestM) {
        _said.add('extra:${c.id}');
        dropped++;
        continue;
      }
      if (alongM >= c.startM) live.add(c);
    }
    if (live.isEmpty) return null;
    if (_busyUntil != null && now.isBefore(_busyUntil!)) return null;
    if (secondsToTurnPrompt != null && secondsToTurnPrompt < protectBefore.inSeconds) return null;
    live.sort((a, b) => a.rank != b.rank ? a.rank - b.rank : a.startM.compareTo(b.startM));
    final left = budget - _spentIn(now);
    for (final c in live) {
      final d = _duration(c.text);
      if (c.rank > 2 && d > left) continue;
      _said.add('extra:${c.id}');
      _spend(now, d);
      _busyUntil = now.add(d).add(resumeAfter);
      return c.text;
    }
    return null;
  }
}
