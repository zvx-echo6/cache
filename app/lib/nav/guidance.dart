import 'dart:math' as math;

import 'package:cache_search/cache_search.dart';

import 'street_names.dart';
import 'ui/lane_strip.dart' show spokenLaneClause;
import 'units.dart';
import 'voice_guidance/voice_level.dart' show VoiceTravelGroup;
import 'voice_guidance/voice_scheduler.dart';
import 'voice_guidance/voice_tail.dart';
import 'voice/prompt_ahead.dart';

/// The picture for a maneuver: Valhalla's maneuver type names (and "via" for a stop) choose it.
enum TurnIcon { start, straight, slightLeft, left, sharpLeft, slightRight, right, sharpRight, uTurn, roundabout, merge, ramp, exit, ferry, via, arrive, offroad }

TurnIcon turnIconFor(String type, {bool offroad = false}) {
  if (offroad) return TurnIcon.offroad;
  if (type.startsWith('destination')) return TurnIcon.arrive;
  if (type.startsWith('start')) return TurnIcon.start;
  if (type.startsWith('uturn')) return TurnIcon.uTurn;
  if (type.startsWith('roundabout')) return TurnIcon.roundabout;
  if (type.startsWith('ferry')) return TurnIcon.ferry;
  if (type.startsWith('merge')) return TurnIcon.merge;
  if (type.startsWith('ramp')) return TurnIcon.ramp;
  if (type.startsWith('exit')) return TurnIcon.exit;
  return switch (type) {
    'slight_left' || 'stay_left' => TurnIcon.slightLeft,
    'left' => TurnIcon.left,
    'sharp_left' => TurnIcon.sharpLeft,
    'slight_right' || 'stay_right' => TurnIcon.slightRight,
    'right' => TurnIcon.right,
    'sharp_right' => TurnIcon.sharpRight,
    'via' => TurnIcon.via,
    _ => TurnIcon.straight,
  };
}

/// "Turn left onto Main Street." as the end of a sentence: first letter lower case, no full stop.
String _asClause(String instruction) {
  var t = instruction.trim();
  if (t.endsWith('.')) t = t.substring(0, t.length - 1);
  return t.isEmpty ? t : t[0].toLowerCase() + t.substring(1);
}

String _sentence(String clause) => clause.isEmpty ? clause : '${clause[0].toUpperCase()}${clause.substring(1)}.';

/// What to say, and when. Fed every progress update, it returns the prompts that are due: each maneuver is announced as the
/// distance to it falls through three stages (far, near, at it), a stage is never said twice, and a stage that was already
/// passed when the first fix came is skipped. Off-road legs are announced when they begin, with the way to head.
class GuidanceEngine {
  GuidanceEngine({required this.fmt, required this.mode, required this.destination, this.voice, this.maneuvers = const [], this.dry = false}) : _steps = [for (final m in maneuvers) AheadStep.fromManeuver(m)] {
    final v = voice;
    if (v == null || dry) return;
    // The road notes need to know the way of travel and where the maneuvers and their turn prompts fall along the route.
    v.group = VoiceTravelGroup.of(mode);
    final points = <double>[];
    final byIndex = <int, double>{};
    var at = 0.0;
    for (final m in maneuvers) {
      points.add(at);
      byIndex[m.index] = at;
      at += m.distanceM;
    }
    v.maneuverAlong = byIndex;
    v.maneuverPoints = points.skip(1).toList();
    v.turnPromptPoints = [for (final p in v.maneuverPoints) for (final s in stages) p - s];
  }

  final Fmt fmt;
  final String mode;
  final String destination;

  /// The voice layer (landmarks and, later, the other notes). Null: the prompts are exactly the plain ones. It outlives a
  /// re-route (a new engine is made, the same scheduler is kept), so what was said stays said.
  final VoiceScheduler? voice;

  /// A read-only engine, made only to work out the lines the voice may say ([promptsFor]): it never sets up the shared [voice]
  /// (the maneuver points and way of travel the live engine owns) and nothing it asks of it is recorded.
  final bool dry;

  /// The route's maneuvers, for the "then" tail of an at-turn prompt (the next one that needs action, with its lanes and the distance
  /// and time to it). Empty: the tail looks one maneuver ahead, at the progress answer's `then`.
  final List<Maneuver> maneuvers;
  final List<AheadStep> _steps;

  final Map<int, int> _stage = {};
  final Map<int, int> _completedStage = {};
  double? _lastAlongM;
  double _fixTravelM = 0;
  int? _lastCurrent;
  bool _arrivedSaid = false;

  /// The distances (metres) at which the far, near and at-it prompts are due, for the way of travel.
  List<double> get stages => switch (mode) {
        'walk' || 'offroad_foot' => const [150, 60, 20],
        'bike' || 'offroad_moto' => const [300, 120, 40],
        _ => const [800, 300, 90],
      };

  /// How to say what a maneuver asks, as a clause ("turn left onto Main Street"). [arriveAt] says it for an arrival.
  String clauseFor(ProgressManeuver m) {
    if (m.isArrival) return 'you reach your destination';
    if (m.type == 'via') return _asClause(m.spokenInstruction);
    if (m.kind == 'offroad_follow') {
      final what = m.followName ?? 'the ${m.trailKind == 'road' ? 'road' : m.trailKind == 'track' ? 'track' : 'trail'}';
      return 'follow $what ${cardinalWord(m.cardinal)} for ${fmt.spoken(m.lengthM)}'.replaceAll('  ', ' ');
    }
    if (m.kind == 'offroad') return 'leave the road and head ${cardinalWord(m.cardinal)} for ${fmt.spoken(m.lengthM)}${_climb(m)}'.replaceAll('  ', ' ');
    return _asClause(m.spokenInstruction);
  }

  String _climb(ProgressManeuver m) {
    final g = m.elevGainM ?? 0, l = m.elevLossM ?? 0;
    if (g >= 15 && g >= l) return ', climbing ${fmt.spokenHeight(g)}';
    if (l >= 15) return ', descending ${fmt.spokenHeight(l)}';
    return '';
  }

  /// The route's time and distance as the opening says them ("21 minutes, 15 miles."). Siri says it for a route it started.
  String summary(MapRoute route) => '${fmt.spokenDuration(route.durationS)}, ${fmt.spoken(route.distanceM)}.';

  /// The first thing said when guidance starts.
  String opening(MapRoute route, ProgressManeuver first) {
    final lead = 'Starting navigation to ${destination.isEmpty ? 'your destination' : destination}.';
    final where = summary(route);
    final firstStep = first.isOffroad ? _sentence(clauseFor(first)) : _sentence(_asClause(first.spokenInstruction));
    return '$lead $where $firstStep';
  }

  /// Every prompt a drive along [route] can say, for the voice to have ready: the opening, and for each maneuver after the start
  /// the far and near prompts at each distance they can be said at ([_spokenDistances]: "in half a mile", "in a quarter mile",
  /// ...), then the at-turn prompt (and, for the arrival, the arrival line). These are the plain wordings ([update] with no voice
  /// layer); a line the voice layer adds to ("... past the Shell station") shares its first piece with them.
  RoutePrompts promptsFor(MapRoute route) {
    ProgressManeuver at(Maneuver m) => ProgressManeuver(
          index: m.index, kind: m.kind, type: m.type, instruction: m.instruction, streetNames: m.streetNames, streets: m.streets,
          beginStreets: m.beginStreets, travel: m.travel, lat: m.lat, lon: m.lon, distanceM: 0, lengthM: m.distanceM, cardinal: m.cardinal,
          bearingDeg: m.bearingDeg, elevGainM: m.elevGainM, elevLossM: m.elevLossM, gradeClass: m.gradeClass, lanes: m.lanes,
        );
    final ms = route.maneuvers;
    if (ms.isEmpty) return const RoutePrompts();
    final groups = <PromptGroup>[];
    final distances = _spokenDistances();
    // The first maneuver comes up at once when the drive starts close to it: the distance it will be said at is the first one
    // built (then the nearest to it), so the second prompt of the drive is ready as the opening is.
    final startToFirstM = ms.first.distanceM;
    final nearFirst = startToFirstM < stages.first ? _spokenDistancesFromStart(startToFirstM) : distances;
    for (final m in ms.skip(1)) {
      final p = at(m);
      final clause = clauseFor(p);
      final prompts = [for (final d in identical(m, ms[1]) ? nearFirst : distances) _sentence('in $d, $clause')];
      if (m.type.startsWith('destination')) {
        prompts.add(_sentence(_asClause(p.spokenInstruction)));
        prompts.add('You have arrived${destination.isEmpty ? '' : ' at $destination'}.');
      } else {
        prompts.add(_sentence(clause));
      }
      prompts.addAll(_voicedLines(p, clause, identical(m, ms[1]) ? nearFirst : distances));
      groups.add(PromptGroup(m.index, prompts));
    }
    return RoutePrompts(opening: [opening(route, at(ms.first))], groups: groups);
  }

  /// The lines the voice layer says for [p] beyond the plain ones (a lane clause or landmark on the near prompt, a "then ..." tail
  /// and landmark on the at-turn prompt), made by the same code that makes them when they are said ([VoiceScheduler.nearPrompt],
  /// [atLineForms]) and asked in a way that records nothing. The far prompt is always the plain line. Empty without a voice layer.
  List<String> _voicedLines(ProgressManeuver p, String clause, List<String> distances) {
    final v = voice;
    if (v == null || !v.voiceOn) return const [];
    final out = <String>[];
    final lane = p.isArrival ? null : spokenLaneClause(p.lanes);
    final nearWords = p.isArrival ? _arrivalClause(p, false) : clause;
    for (final d in distances) {
      out.add(v.nearPrompt(next: p, clause: nearWords, distance: d, plain: _sentence('in $d, $clause'), laneClause: lane));
    }
    final forms = atLineForms(
      clause: p.isArrival ? _arrivalClause(p, true) : clause,
      landmark: v.landmarkToPrepare(p),
      tail: tailFor(p, null),
      arrival: p.isArrival,
    );
    for (final f in forms) {
      out.add(f.line);
    }
    return out;
  }

  /// Each way the distance to a maneuver is said, from the far stage down to a little under the near stage (a late fix says the near prompt a few tens of metres after its stage).
  /// With [nearestTo], the wordings of the distances nearest to it come first (the order they are built in), not far to near.
  List<String> _spokenDistances({double? nearestTo}) {
    final st = stages;
    final at = <double>[];
    for (var d = st.first; d >= st[1] - 60; d -= 5) {
      at.add(d);
    }
    if (nearestTo != null) {
      final target = nearestTo.clamp(st[1] - 60, st.first).toDouble();
      at.sort((a, b) => (a - target).abs().compareTo((b - target).abs()));
    }
    final out = <String>[];
    for (final d in at) {
      final s = fmt.spoken(d);
      if (!out.contains(s)) out.add(s);
    }
    return out;
  }

  /// How far into the first leg the first fix may already be when the second prompt of a drive is worked out, in metres.
  static const double _firstFixSlackM = 60;

  /// The wordings the second prompt of a drive can be said at when the start is [startToFirstM] from the maneuver it is for
  /// (closer than the far stage, so it is due at the first fix). The prompt says the distance as it is when that fix is made:
  /// the leg's length less what the first fix is along it, worded by the same [Fmt.spoken] the prompt is made with. Every metre
  /// of that span is worded here, nearest the start first, so the text prepared is the text spoken even when the start is closer
  /// than the nearest distance the later prompts are built for; then the usual wordings follow.
  List<String> _spokenDistancesFromStart(double startToFirstM) {
    final out = <String>[];
    for (var d = startToFirstM; d >= math.max(0, startToFirstM - _firstFixSlackM); d -= 1) {
      final s = fmt.spoken(d);
      if (!out.contains(s)) out.add(s);
    }
    for (final s in _spokenDistances(nearestTo: startToFirstM)) {
      if (!out.contains(s)) out.add(s);
    }
    return out;
  }

  /// Seconds until the next turn prompt is due at [speedMps] (null: none ahead or not moving), for the voice layer's spacing.
  double? secondsToNextPrompt(MapProgress p, double? speedMps) {
    final next = p.next;
    if (next == null || speedMps == null || speedMps < 0.5) return null;
    final said = _stage[next.index] ?? -1;
    if (said + 1 >= stages.length) return null;
    final st = said < 0 ? stages : _timedStages(next, p, speedMps, tailFor(next, p));
    final gap = next.distanceM - st[said + 1];
    return gap <= 0 ? 0 : gap / speedMps;
  }

  bool turnPromptDue(MapProgress p, double? speedMps) {
    final next = p.next;
    if (next == null || !p.onRoute || p.arrived) return false;
    final st = stages;
    final pending = (_stage[next.index] ?? -1) + 1;
    if (pending >= st.length) return false;
    final tail = next.distanceM <= st.first ? tailFor(next, p) : null;
    return next.distanceM <= _timedStages(next, p, speedMps, tail)[pending];
  }

  /// The one extra line of its own to say now (hazards and callouts: later phases), or null.
  String? extraLine(List<VoiceExtra> candidates, MapProgress p, {DateTime? now, double? speedMps}) {
    final v = voice;
    if (v == null || !p.onRoute || p.arrived) return null;
    return v.nextExtra(candidates, now: now ?? DateTime.now(), alongM: p.distanceAlongM, secondsToTurnPrompt: secondsToNextPrompt(p, speedMps));
  }

  /// The road note or callout to say now (a section, a speed-limit drop, a town, scenery; at Co-pilot and Rally the curve calls and
  /// pace notes), or null. At most one line, spaced by the scheduler ([VoiceScheduler.nextExtra]); every line is fitted to finish
  /// before its point at [speedMps]. Nothing without a speed.
  String? calloutLine(MapProgress p, {DateTime? now, double? speedMps, VoiceExtra? routeChoice}) {
    final v = voice;
    if (v == null || !p.onRoute || p.arrived || speedMps == null || speedMps < 0.5) return null;
    final alongM = p.distanceAlongM;
    final candidates = [
      ...v.calloutsFor(fmt: fmt, alongM: alongM, speedMps: speedMps),
      ?routeChoice,
    ];
    if (candidates.isEmpty) return null;
    return v.nextExtra(candidates, now: now ?? DateTime.now(), alongM: alongM,
        secondsToTurnPrompt: secondsToNextPrompt(p, speedMps), awaitPlayback: routeChoice);
  }

  /// The controller has verified that these two maneuver indexes refer to the same turn.
  void carryCompletedStage(GuidanceEngine old, {required int from, required int to}) {
    final stage = old._completedStage[from];
    if (stage == null) return;
    _stage[to] = _completedStage[to] = stage;
  }

  /// The arrival's words as a clause a landmark can end. Valhalla's "Your destination is on the right." says the side, and is used
  /// at every stage; an arrival with no side keeps the near prompt's "you reach your destination".
  String _arrivalClause(ProgressManeuver m, bool atIt) {
    final said = _asClause(m.spokenInstruction);
    return atIt || said.startsWith('your destination') ? said : clauseFor(m);
  }

  /// The "then" that ends the at-turn prompt of [next]: the next maneuver that needs action (see [nextAction]), worded by
  /// [tailClause]. Null for an arrival, an off-road leg, or when nothing needing action follows.
  Tail? tailFor(ProgressManeuver next, MapProgress? p) {
    if (next.isArrival || next.isOffroad) return null;
    final at = _steps.indexWhere((s) => s.index == next.index);
    final AheadStep from;
    final Iterable<AheadStep> following;
    if (at >= 0) {
      from = _steps[at];
      following = _steps.skip(at + 1);
    } else {
      final then = p?.then;
      if (then == null) return null;
      from = AheadStep.fromProgress(next, lengthM: then.distanceM);
      following = [AheadStep.fromProgress(then, lengthM: 0)];
    }
    final n = nextAction(from, following);
    if (n == null) return null;
    final st = stages;
    final immediateM = st[1] / 2;
    final t = tailClause(n, fmt, nearM: st[0], immediateM: immediateM, from: from);
    return Tail(text: t.text, nextIndex: n.step.index, lanes: t.lanes ? n.step.lanes : const [], shorter: t.shorter, immediate: !n.step.isArrival && n.distanceM <= immediateM);
  }

  /// The farthest out an at-turn prompt may start: just short of the near prompt.
  double get _atLatestM {
    final st = stages;
    return math.max(st.last, st[1] - 50);
  }

  /// The nominal stages are enough at low speeds. On a faster approach, leave
  /// room for the actual utterances and crossing a threshold between fixes.
  /// A long near prompt can start before its usual stage so its playback does
  /// not hold up the at-turn prompt in the speaker's queue.
  List<double> _timedStages(ProgressManeuver next, MapProgress p, double? speedMps, Tail? tail) {
    final st = stages;
    final v = voice;
    if (v == null || !v.voiceOn || next.isOffroad || speedMps == null || speedMps < 0.5 || next.distanceM > st.first) return st;
    final latest = _atLatestM;
    final clause = clauseFor(next);
    final line = v.atLinePreview(next: next, alongM: p.distanceAlongM, clause: next.isArrival ? _arrivalClause(next, true) : clause,
        tail: tail, speedMps: speedMps, latestM: latest);
    // At least one second of travel (the Android fix interval). A coarser
    // observed progress stream needs its own sampling distance.
    final lead = math.max(speedMps, _fixTravelM);
    final need = speedMps * v.spokenLength(line).inMicroseconds / 1e6 + atTurnMarginM + lead;
    final atM = need.clamp(st.last, latest).toDouble();
    if ((_stage[next.index] ?? -1) >= 1) return [st.first, st[1], atM];
    final distance = fmt.spoken(next.distanceM);
    final near = v.nearPrompt(next: next, alongM: p.distanceAlongM, clause: next.isArrival ? _arrivalClause(next, false) : clause,
        distance: distance, plain: _sentence('in $distance, $clause'), laneClause: next.isArrival ? null : spokenLaneClause(next.lanes));
    final nearM = (atM + speedMps * v.spokenLength(near).inMicroseconds / 1e6).clamp(st[1], st.first - 50).toDouble();
    return [st.first, nearM, atM];
  }

  /// The prompts due for this update, in the order to say them. [now] and [speedMps] are for the voice layer (spacing, budget).
  List<String> update(MapProgress p, {DateTime? now, double? speedMps, void Function(String, void Function())? onTurnPrompt}) {
    final out = <String>[];
    if (p.arrived) {
      if (!_arrivedSaid) {
        _arrivedSaid = true;
        out.add('You have arrived${destination.isEmpty ? '' : ' at $destination'}.');
      }
      return out;
    }
    if (!p.onRoute) return out;
    final along = p.distanceAlongM;
    _fixTravelM = math.max(0, along - (_lastAlongM ?? along));
    _lastAlongM = along;
    final cur = p.current;
    if (_lastCurrent != cur.index) {
      final first = _lastCurrent == null;
      _lastCurrent = cur.index;
      // A leg off the roads begins: say where to head (the very first leg is part of the opening).
      if (cur.isOffroad && !first) out.add(_sentence(clauseFor(cur)));
    }
    final next = p.next;
    if (next == null) return out;
    final st = stages;
    final said = _stage[next.index] ?? -1;
    if (said == st.length - 1) return out;
    final d = next.distanceM;
    final tail = d <= st.first ? tailFor(next, p) : null;
    final thresholds = _timedStages(next, p, speedMps, tail);
    var due = -1;
    for (var i = 0; i < thresholds.length; i++) {
      if (d <= thresholds[i]) due = i;
    }
    if (due < 0) return out;
    if (due <= said) return out;
    _stage[next.index] = due;
    final v = voice;
    if (v?.voiceOn == false) {
      _confirmStage(next.index, due);
      return out;
    }
    final clock = now ?? DateTime.now();
    final atIt = due == st.length - 1;
    // Right after a merged pair line nothing but an at-turn prompt is said (the 8 s spacing): a far or near prompt in that gap is dropped.
    if (!atIt && _quietUntil != null && clock.isBefore(_quietUntil!)) return out;
    final clause = clauseFor(next);
    final String plain;
    if (atIt && !next.isArrival) {
      plain = _sentence(clause);
    } else if (next.isArrival && atIt) {
      plain = _sentence(_asClause(next.spokenInstruction));
    } else {
      plain = _sentence('in ${fmt.spoken(d)}, $clause');
    }
    if (v == null || next.isOffroad) {
      if (!_isRepeat(next.index, plain, atIt)) {
        out.add(plain);
        void markSpoken() => _confirmStage(next.index, due);
        if (onTurnPrompt == null) {
          markSpoken();
        } else {
          onTurnPrompt(plain, markSpoken);
        }
      }
      return out;
    }
    final stage = due == 0 ? PromptStage.far : (atIt ? PromptStage.at : PromptStage.near);
    final words = next.isArrival ? _arrivalClause(next, atIt) : clause;
    final distance = fmt.spoken(d);
    final lane = next.isArrival ? null : spokenLaneClause(next.lanes);
    final speed = speedMps != null && speedMps >= 0.5 ? speedMps : null;
    final roomM = d - (speed ?? 0) * v.queuedSpeech(clock).inMicroseconds / 1e6;
    if (stage == PromptStage.near) {
      final near = v.nearPrompt(next: next, alongM: along, clause: words, distance: distance, plain: plain, laneClause: lane);
      if (near == _lastLine[next.index]) return out;
      // A late fix may miss the planned near trigger. Queue it only if an
      // at-turn form can still finish afterwards, even without the usual reserve.
      if (speed != null) {
        final afterNearM = roomM - speed * v.spokenLength(near).inMicroseconds / 1e6;
        final afterNear = v.atFitPreview(next: next, alongM: along, clause: next.isArrival ? _arrivalClause(next, true) : clause,
            tail: tail, speedMps: speed, latestM: afterNearM, marginM: 0);
        if (!afterNear.fits) return out;
      }
    }
    final line = v.promptLine(
      next: next,
      stage: stage,
      alongM: p.distanceAlongM,
      clause: words,
      distance: distance,
      plain: plain,
      now: clock,
      laneClause: lane,
      tail: tail,
      speedMps: speed,
      latestM: roomM,
    );
    if (_isRepeat(next.index, line, atIt)) return out;
    out.add(line);
    final chained = atIt && tail != null && tail.immediate && !next.isArrival ? tail.nextIndex : null;
    if (chained != null) {
      // The next maneuver is within about 150 m: this line said both ("Keep left, then immediately, keep left again, using the four
      // left lanes"), so it has no prompts of its own, and nothing else is said inside the spacing after the line.
      _stage[chained] = st.length - 1;
      _quietUntil = clock.add(v.spokenLength(line)).add(VoiceScheduler.protectBefore);
    }
    void markSpoken() {
      _confirmStage(next.index, due);
      if (chained != null) _confirmStage(chained, st.length - 1);
    }
    if (onTurnPrompt == null) {
      markSpoken();
    } else {
      onTurnPrompt(line, markSpoken);
    }
    return out;
  }

  void _confirmStage(int index, int stage) => _completedStage.update(index, (old) => math.max(old, stage), ifAbsent: () => stage);

  final Map<int, String> _lastLine = {};
  DateTime? _quietUntil;

  /// A far or near prompt that says exactly what the last prompt for this maneuver said is not said again (a short leg can put
  /// both stages within a few metres, and the distance reads the same for both). The at-turn prompt is always said.
  bool _isRepeat(int maneuverIndex, String line, bool atIt) {
    final same = _lastLine[maneuverIndex] == line;
    _lastLine[maneuverIndex] = line;
    return same && !atIt;
  }
}
