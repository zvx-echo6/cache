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

import '../units.dart';
import 'voice_callouts.dart';
import 'voice_level.dart';
import 'voice_note.dart';
import 'voice_tail.dart';
import 'voice_wording.dart';

/// How long a line takes to say. The real one will come from Joe's synthesised audio length (`PcmAudio.duration`; see the
/// phase 0 notes, 4); until that is wired, [estimateSpoken] is used.
typedef SpokenDuration = Duration Function(String text);

/// About 2.5 words a second, and a little for the breath before it.
Duration estimateSpoken(String text) => Duration(milliseconds: 300 + wordCount(text) * 400);

/// For directions, printed road names and mileages can stand for several spoken
/// words. Joe reads both sides of a slash and says the point in a decimal.
Duration _estimateDirection(String text) => estimateSpoken(
    text.replaceAll('/', ' ').replaceAll(RegExp(r'(?<=\d)\.(?=\d)'), ' point '));

const double atTurnMarginM = 10;

/// Valhalla's instruction as the first sentence only ("Turn left onto West Front Street. Continue on US 20/US 26" is "turn left
/// onto West Front Street"): the second sentence is noise once a tail follows.
String firstSentence(String clause) {
  final m = RegExp(r'(?<=[A-Za-z0-9)]{2})\.\s+(?=[A-Z])').firstMatch(clause);
  return m == null ? clause : clause.substring(0, m.start);
}

String _capital(String c) => c.isEmpty ? c : '${c[0].toUpperCase()}${c.substring(1)}.';

/// The at-turn line that was chosen: [line] as it is said, the [tail] wording in it (null: no tail), whether its [landmark] is in
/// it, whether it [fits] before the turn and whether it is the [shortest] form there is.
class AtFit {
  const AtFit({required this.line, required this.tail, required this.landmark, required this.fits, required this.shortest});
  final String line;
  final Tail? tail;
  final bool landmark;
  final bool fits;
  final bool shortest;
}

/// One form an at-turn line can take: the [tail] wording in it (null: none), whether its [landmark] is in it, and the [line] itself.
typedef AtForm = ({Tail? tail, bool landmark, String line});

/// Every form the at-turn line of a maneuver can take, longest first (tail forms with the landmark, the shortest tail without it).
/// [fitAtLine] picks one of these by speed, and the voice preparer builds the audio of all of them, so the same code produces the
/// line that is said and the lines that are prepared.
List<AtForm> atLineForms({required String clause, VoiceNote? landmark, Tail? tail, bool arrival = false}) {
  final c = tail == null ? clause : firstSentence(clause);
  final forms = tail == null ? <Tail?>[null] : <Tail?>[...tail.forms];
  // A landmark that would take the line with its full tail past maxAtWords is left out for good.
  final lmOk = landmark != null && (tail == null || wordCount(atLine(c, landmark, tail: tail.text)) <= maxAtWords);
  final cands = <(Tail?, bool)>[
    if (lmOk) ...[for (final f in forms) (f, true), (forms.last, false)] else for (final f in forms) (f, false),
  ];
  AtForm build((Tail?, bool) k) {
    final String line;
    if (k.$2) {
      line = arrival ? _capital('$c, ${landmarkTail(landmark!)}') : atLine(c, landmark!, tail: k.$1?.text);
    } else {
      line = _capital(k.$1 == null ? c : '$c, ${k.$1!.text}');
    }
    return (tail: k.$1, landmark: k.$2, line: line);
  }
  return [for (final k in cands) build(k)];
}

/// The one rule for what an at-turn line says (Build plan 1b): it must finish before the maneuver point at the speed, by the
/// spoken-duration estimate [duration]: [speedMps] times its length, and [marginM], within the room [latestM] (as far out as the
/// line can start). Built and shortened in this order until it fits:
///  a. a second sentence of Valhalla's instruction goes when a tail follows (always);
///  b. the tail never repeats the next maneuver's long text (always; see maneuverWords);
///  c. the tail's distance goes;
///  d. the tail's lane phrase goes (the core "then MOVE" stays);
///  e. the landmark goes (the near prompt carries it, as the rule has it).
/// A line that fits none is the shortest form, said as early as the stage logic allows. With no [speedMps] nothing is timed and
/// the line is the full form after a and b.
AtFit fitAtLine({
  required String clause,
  VoiceNote? landmark,
  Tail? tail,
  bool arrival = false,
  double? speedMps,
  double latestM = 250,
  double marginM = atTurnMarginM,
  required SpokenDuration duration,
}) {
  final cands = atLineForms(clause: clause, landmark: landmark, tail: tail, arrival: arrival);
  var pick = cands.length - 1;
  var fits = speedMps == null;
  for (var i = 0; i < cands.length; i++) {
    if (speedMps == null) {
      pick = 0;
      break;
    }
    final travel = speedMps * duration(cands[i].line).inMicroseconds / 1e6;
    if (travel < latestM && travel + marginM <= latestM) {
      pick = i;
      fits = true;
      break;
    }
  }
  final k = cands[pick];
  return AtFit(line: k.line, tail: k.tail, landmark: k.landmark, fits: fits, shortest: pick == cands.length - 1);
}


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

/// What the screens show for a callout that was said: a card for about ten seconds (scenery, towns, speed-limit drops). The text is
/// the line that was said.
class VoiceCard {
  const VoiceCard({required this.kind, required this.text, this.subtype, this.title, this.detail});

  /// `scenery`, `town`, `speed_drop` or `hazard`.
  final String kind;
  final String text;

  /// A hazard card in the road-event card's words: the road ("Road closure · US 20") and the source with its age ("Idaho 511, 40 minutes old").
  final String? title;
  final String? detail;

  /// For scenery: `pass`, `peak` or `water` (picks the icon).
  final String? subtype;
}

/// How long the card stays on the screens.
const Duration kCardShown = Duration(seconds: 10);

/// What a section chip shows while the car is in the section: "Hairpins · 4 mi".
class VoiceSectionChip {
  const VoiceSectionChip({required this.subtype, required this.text});
  final String subtype;
  final String text;
}

/// A note that is spoken as a line of its own (hazards, callouts and road notes).
class VoiceExtra {
  const VoiceExtra({
    required this.id,
    required this.rank,
    required this.text,
    required this.startM,
    required this.latestM,
    this.sub = 0,
    this.pointM,
    this.minClearS,
    this.cooldownKey,
    this.card,
    this.covers = const [],
    this.exempt = false,
    this.expiresAt,
    this.hazardId,
  });

  final String id;

  /// 2 hazards, 3 road notes, 4 speed drops, 5 towns, 6 scenery (design, 1.5). Lower is more important.
  final int rank;

  /// Orders within a rank (scenery: passes, then peaks, then water).
  final int sub;
  final String text;

  /// Earliest and latest distance along the route at which it may start. Past the latest it is dropped, never said late.
  final double startM;
  final double latestM;

  /// The point on the route the line is about, for the fit rule (the line ends before it).
  final double? pointM;

  /// Needs this many seconds clear of the next turn prompt (scenery: 30).
  final double? minClearS;

  /// Lines with the same key are spaced by the scheduler's cooldown for it (scenery: 5 minutes, 10 on foot).
  final String? cooldownKey;

  /// What the screens show when the line is said.
  final VoiceCard? card;

  /// Other notes this line says (a curve chained to the next); they are said with it.
  final List<String> covers;

  /// Not charged against the pace budget, nor held by it (Rally: hairpins, 1s and 2s are never dropped for budget).
  final bool exempt;

  /// A timed line must finish by this absolute deadline, even at a standstill.
  final DateTime? expiresAt;
  final String? hazardId;
}

class VoiceScheduler {
  VoiceScheduler({this.level = VoiceLevel.landmarks, SpokenDuration? spokenDuration, this.hazardClause})
      : _duration = spokenDuration ?? estimateSpoken,
        spokenLength = spokenDuration ?? _estimateDirection;

  /// How much the voice says. Landmarks fold into prompts from [VoiceLevel.landmarks] up.
  VoiceLevel level;

  /// The voice switch. Off is silence: nothing is composed, recorded or shown.
  bool voiceOn = true;

  /// Optional wording override, also queried when predicting the near prompt.
  /// The default uses the route's hazard notes and consumes one only on emission.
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
  VoiceExtra? _pendingExtra;
  ({String id, DateTime at, int count})? _lastExtraAttempt;

  /// The lanes a spoken "then" named: by the maneuver being made (its at-turn prompt carried the tail), and by the maneuver they
  /// belong to. The banner and the car show them from the moment the tail is said.
  final Map<int, Tail> _tails = {};

  /// The way of travel group of the drive (walking ignores curve and speed notes).
  VoiceTravelGroup group = VoiceTravelGroup.road;

  /// Where each maneuver is along the route, and where its turn prompts are due (set from the route).
  List<double> maneuverPoints = const [];
  List<double> turnPromptPoints = const [];

  /// Crests and dips the app made from its elevation profile (voice_crests.dart), kept with the core's notes.
  List<VoiceNote> _demNotes = const [];

  /// The reported hazards on the route, made from the stored road events (see [hazardNotesFrom]).
  List<VoiceNote> _hazardNotes = const [];

  /// Where each maneuver is along the route, by its index (a hazard on or just past a turn takes the turn prompt's one extra clause).
  Map<int, double> maneuverAlong = const {};
  final Map<String, DateTime> _lastByKey = {};
  VoiceCard? _card;
  DateTime? _cardUntil;
  final Map<int, List<Lane>> _tailLanes = {};

  /// Notes dropped for being late or over the budget: a count for the log, never words.
  int dropped = 0;
  final Set<String> _late = {};

  /// The landmarks spoken this drive, in order (the drive summary lists them, "landmark was wrong").
  final List<VoiceNote> spoken = [];
  final Set<String> _announcedHazards = {};

  bool hazardWasAnnounced(String id) => _announcedHazards.contains(id);

  List<VoiceNote> get notes => _notes;

  /// Every note the callouts work from: the core's and the app's own crests and dips.
  List<VoiceNote> get roadNotes => [for (final n in _notes) if (!n.isLandmark) n, ..._demNotes, ..._hazardNotes];

  void setDemNotes(List<VoiceNote> notes) => _demNotes = notes;

  void setHazardNotes(List<VoiceNote> notes) => _hazardNotes = notes;

  /// A hazard on or just past the turn takes the near prompt's one extra clause (design 1.5): "road closure reported just past the turn".
  /// The near stage of that hazard is then said, and not again as a line of its own.
  String? _hazardClauseFor(ProgressManeuver next, PromptStage stage, {required bool record}) {
    if (!voiceOn || stage != PromptStage.near) return null;
    final override = hazardClause;
    if (override != null) return override(next, stage);
    final m = maneuverAlong[next.index];
    if (m == null) return null;
    for (final n in _hazardNotes) {
      if (n.id.endsWith(':far') || _said.contains('extra:${n.id}') || !hazardLevelAllows(n, level)) continue;
      final at = n.atM!;
      if (at >= m - 50 && at <= m + 300) {
        if (record) {
          _said.add('extra:${n.id}');
          if (n.detail case final id?) _announcedHazards.add(id);
        }
        return '${hazardKindWords(n.subtype).toLowerCase()} reported just past the turn';
      }
    }
    return null;
  }

  /// The posted limit at [alongM], from the core's speed-limit drops (see [postedKphAt]).
  double postedKphAtM(double alongM) => postedKphAt([for (final n in _notes) if (n.kind == VoiceNote.speedDrop) n]..sort((a, b) => a.atM!.compareTo(b.atM!)), alongM);

  /// The keys said or dropped so far (`extra:...`), for the candidate builder.
  Set<String> get saidKeys => _said;

  /// The callout card to show now: for [kCardShown] after a scenery, town or speed-limit line was said; null otherwise or voice off.
  VoiceCard? cardAt(DateTime now) => voiceOn && _card != null && _cardUntil != null && now.isBefore(_cardUntil!) ? _card : null;

  /// The chip for the section [alongM] is in: shown from the first curve to the end of the last at Landmarks and callouts and up
  /// (also at Rally, which does not say the line), never on foot.
  VoiceSectionChip? sectionChip(double alongM, Fmt fmt) {
    if (!voiceOn || level.index < VoiceLevel.callouts.index || group == VoiceTravelGroup.foot) return null;
    for (final n in _notes) {
      if (n.kind != VoiceNote.section || n.atM == null || n.endM == null) continue;
      if (alongM >= n.atM! && alongM <= n.endM!) {
        final title = n.subtype == 'hairpins' ? 'Hairpins' : 'Winding road';
        return VoiceSectionChip(subtype: n.subtype!, text: '$title · ${fmt.distance(n.endM! - alongM)}');
      }
    }
    return null;
  }

  /// The lines that could be said now at [alongM] and [speedMps] (see [calloutCandidates]).
  List<VoiceExtra> calloutsFor({required Fmt fmt, required double alongM, required double? speedMps}) {
    if (!voiceOn || speedMps == null) return const [];
    return calloutCandidates(CalloutContext(
      notes: roadNotes,
      level: level,
      group: group,
      fmt: fmt,
      alongM: alongM,
      speedMps: speedMps,
      duration: _duration,
      maneuverPoints: maneuverPoints,
      turnPromptPoints: turnPromptPoints,
      said: _said,
    ));
  }

  /// A new route's notes (the first route, or a re-route). What was said stays said: a place already named is not named again,
  /// and the choices made for the old route's turns are forgotten (the turns are numbered afresh).
  void setNotes(List<VoiceNote> notes) {
    _notes = [for (final n in notes) if (!_said.contains(_key(n))) n];
    _chosen.clear();
    _display.clear();
    _tails.clear();
    _tailLanes.clear();
  }

  /// The old route's queued speech was stopped. Keep the drive-wide history and budget.
  void replaceRoute() {
    setNotes(const []);
    _card = null;
    _cardUntil = null;
    _busyUntil = null;
    cancelPendingExtra();
  }

  /// A new drive: everything forgotten.
  void reset() {
    _notes = const [];
    _said.clear();
    _announcedHazards.clear();
    _chosen.clear();
    _display.clear();
    _tails.clear();
    _tailLanes.clear();
    _demNotes = const [];
    _hazardNotes = const [];
    _lastByKey.clear();
    _card = null;
    _cardUntil = null;
    _spent.clear();
    _busyUntil = null;
    cancelPendingExtra();
    _lastExtraAttempt = null;
    spoken.clear();
    dropped = 0;
    _late.clear();
  }

  static String _key(VoiceNote n) => n.place?.id.isNotEmpty == true ? 'place:${n.place!.id}' : n.id;

  /// The landmark for the turn ahead, once its near or at-turn prompt has said it; null before that and after the turn.
  VoiceDisplay? displayFor(int maneuverIndex) => voiceOn ? _display[maneuverIndex] : null;

  /// The lanes the banner and the car show for the turn ahead when a spoken "then" has named lanes: the next maneuver'"'"'s own, once
  /// the at-turn prompt of [next] said them (while [next] is still ahead), and from then on for the maneuver they belong to, at any
  /// distance. Null: nothing was said, so the usual rule applies.
  List<Lane>? spokenLanesFor(ProgressManeuver next) {
    if (!voiceOn) return null;
    final said = _tails[next.index];
    if (said != null && said.lanes.isNotEmpty) return said.lanes;
    return _tailLanes[next.index];
  }

  bool get _landmarksOn => voiceOn && level.index >= VoiceLevel.landmarks.index;

  VoiceNote? _noteFor(ProgressManeuver m, double? alongM, {bool record = true}) {
    VoiceNote? best;
    for (final n in _notes) {
      final mine = m.isArrival ? n.isArrivalLandmark : (n.isTurnLandmark && n.maneuverIndex == m.index);
      if (!mine || !noteIsWordable(n)) continue;
      if (alongM != null && alongM > n.toM) {
        if (record && _late.add(n.id)) dropped++;
        continue;
      }
      if (alongM != null && !n.windowHas(alongM)) continue;
      if (best == null || n.priority < best.priority || (n.priority == best.priority && n.fromM < best.fromM)) best = n;
    }
    return best;
  }

  /// The duration used to time turn directions. Retain the independent callout
  /// and pace-budget estimator for extras.
  final SpokenDuration spokenLength;

  /// Time until already queued speech ends, excluding the quiet period for extras.
  Duration queuedSpeech(DateTime now) {
    final end = _busyUntil?.subtract(resumeAfter);
    return end != null && end.isAfter(now) ? end.difference(now) : Duration.zero;
  }

  VoiceNote? _landmarkFor(ProgressManeuver next, double? alongM, {required bool record}) {
    if (!_landmarksOn) return null;
    final chosen = _chosen[next.index];
    if (chosen != null) return chosen;
    final n = _noteFor(next, alongM, record: record);
    if (record && n != null) _chosen[next.index] = n;
    return n;
  }

  /// Compose the near prompt for both timing and playback. A preview leaves
  /// [spokenAt] unset so it cannot consume a hazard or commit a landmark.
  String nearPrompt({required ProgressManeuver next, double? alongM, required String clause, required String distance,
      required String plain, String? laneClause, DateTime? spokenAt}) {
    final extra = _hazardClauseFor(next, PromptStage.near, record: spokenAt != null) ?? laneClause;
    if (extra != null) return _capital('in $distance, $clause, $extra');
    final note = _landmarkFor(next, alongM, record: spokenAt != null);
    if (note == null) return plain;
    final line = next.isArrival ? _capital('in $distance, $clause, ${landmarkTail(note)}') : nearLine(distance, clause, note);
    if (line == null) return plain;
    if (spokenAt != null) _landmarkSaid(note, next, spokenAt);
    return line;
  }

  /// The landmark the turn [next] would carry, for preparing its lines ahead of the drive: the best wordable one whatever the
  /// distance (the window is not checked). Nothing is recorded.
  VoiceNote? landmarkToPrepare(ProgressManeuver next) => _landmarkFor(next, null, record: false);

  /// The at-turn line as it would be said now, for the engine to time it (nothing is recorded): [fitAtLine]'s choice at [speedMps].
  AtFit atFitPreview({required ProgressManeuver next, required double alongM, required String clause, Tail? tail,
      double? speedMps, double latestM = 250, double marginM = atTurnMarginM}) {
    return fitAtLine(clause: clause, landmark: _landmarkFor(next, alongM, record: false), tail: tail, arrival: next.isArrival,
        speedMps: speedMps, latestM: latestM, marginM: marginM, duration: spokenLength);
  }

  /// The at-turn line as it would be said now (see [atFitPreview]).
  String atLinePreview({required ProgressManeuver next, required double alongM, required String clause, Tail? tail, double? speedMps, double latestM = 250}) =>
      atFitPreview(next: next, alongM: alongM, clause: clause, tail: tail, speedMps: speedMps, latestM: latestM).line;

  /// The turn or arrival prompt for [stage], with its one extra clause: [plain] is the line without one, [clause] the turn's
  /// words ("turn left onto Fairview"), [distance] how the near prompt says the distance ("1000 feet"). Returns [plain] when
  /// there is nothing to add, so the caller always has the line to say. Call it once per prompt, as the prompt is said.
  ///
  /// [laneClause] is the lanes of this maneuver when they matter ("use the two left lanes"): the near prompt's one extra clause,
  /// ahead of a landmark (the landmark then waits for the at-turn prompt). [tail] is the "then" of the at-turn prompt, on every
  /// at-turn prompt. Neither is charged to the pace budget; a hazard still outranks both. With [speedMps] the at-turn line is shortened
  /// until it would finish within [latestM] (see [fitAtLine]).
  String promptLine({required ProgressManeuver next, required PromptStage stage, required double alongM, required String clause, required String distance, required String plain, required DateTime now, String? laneClause, Tail? tail, double? speedMps, double latestM = 250}) {
    if (!voiceOn || stage == PromptStage.far) return _wrap(plain, now);
    if (stage == PromptStage.near) {
      return _wrap(nearPrompt(next: next, alongM: alongM, clause: clause, distance: distance, plain: plain, laneClause: laneClause, spokenAt: now), now);
    }
    final n = _landmarkFor(next, alongM, record: true);
    final f = fitAtLine(clause: clause, landmark: n, tail: tail, arrival: next.isArrival,
        speedMps: speedMps, latestM: latestM, duration: spokenLength);
    final used = f.tail;
    if (used != null) {
      _tails[next.index] = used;
      if (used.lanes.isNotEmpty) _tailLanes[used.nextIndex] = used.lanes;
    }
    if (f.landmark && n != null) _landmarkSaid(n, next, now);
    return _wrap(used == null && !f.landmark ? plain : f.line, now);
  }

  void _landmarkSaid(VoiceNote n, ProgressManeuver next, DateTime now) {
    _said.add(_key(n));
    if (!spoken.contains(n)) spoken.add(n);
    _display[next.index] = VoiceDisplay(maneuverIndex: next.index, text: landmarkBannerText(n), note: n);
    _spend(now, _duration(landmarkTail(n)));
  }

  /// A turn prompt is going to be said: no extra line while it plays and for [resumeAfter] after.
  String _wrap(String line, DateTime now) {
    turnPromptSaid(line, now);
    return line;
  }

  void turnPromptSaid(String text, DateTime now) {
    _busyUntil = now.add(queuedSpeech(now)).add(spokenLength(text)).add(resumeAfter);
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
  String? nextExtra(List<VoiceExtra> candidates, {required DateTime now, required double alongM, double? secondsToTurnPrompt, VoiceExtra? awaitPlayback}) {
    if (!voiceOn || _pendingExtra != null) return null;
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
    live.sort((a, b) => a.rank != b.rank ? a.rank - b.rank : (a.sub != b.sub ? a.sub - b.sub : a.startM.compareTo(b.startM)));
    final left = budget - _spentIn(now);
    for (final c in live) {
      if (c.minClearS != null && secondsToTurnPrompt != null && secondsToTurnPrompt < c.minClearS!) continue;
      final key = c.cooldownKey;
      if (key != null) {
        final last = _lastByKey[key];
        if (last != null && now.difference(last) < _cooldown(key)) continue;
      }
      final d = _duration(c.text);
      if (c.expiresAt case final deadline?) {
        final length = spokenLength(c.text);
        if (now.add(length).isAfter(deadline) ||
            (secondsToTurnPrompt != null && secondsToTurnPrompt < length.inMilliseconds / 1000 + protectBefore.inSeconds)) {
          continue;
        }
      }
      if (c.rank > 2 && !c.exempt && d > left) continue;
      if (identical(c, awaitPlayback)) {
        final previous = _lastExtraAttempt;
        var count = 0;
        if (previous != null && previous.id == c.id) {
          if (previous.count >= 3 || now.difference(previous.at) < const Duration(seconds: 20)) continue;
          count = previous.count;
        }
        _lastExtraAttempt = (id: c.id, at: now, count: count + 1);
        // Keep the extra lane busy until the speaker reports what happened. Turns can still supersede a queued offer.
        _pendingExtra = c;
      } else {
        _recordExtra(c, now, d, now.add(d));
      }
      return c.text;
    }
    return null;
  }

  bool awaitingExtra(VoiceExtra extra) => identical(_pendingExtra, extra);

  void cancelPendingExtra() => _pendingExtra = null;

  void extraPlaybackFinished(VoiceExtra extra, DateTime now, {required bool delivered}) {
    if (!awaitingExtra(extra)) return;
    cancelPendingExtra();
    if (delivered) _recordExtra(extra, now, _duration(extra.text), now);
  }

  void _recordExtra(VoiceExtra c, DateTime now, Duration duration, DateTime finished) {
    _said.add('extra:${c.id}');
    if (c.hazardId case final id?) _announcedHazards.add(id);
    for (final o in c.covers) {
      _said.add('extra:$o');
    }
    if (c.cooldownKey case final key?) _lastByKey[key] = now;
    if (c.card != null) {
      _card = c.card;
      _cardUntil = now.add(kCardShown);
    }
    if (!c.exempt) _spend(now, duration);
    final until = finished.add(resumeAfter);
    if (_busyUntil?.isAfter(until) != true) _busyUntil = until;
  }

  /// The gap between lines with the same key: scenery 5 minutes (decision 4), 10 on foot.
  Duration _cooldown(String key) => group == VoiceTravelGroup.foot ? const Duration(minutes: 10) : const Duration(minutes: 5);
}
