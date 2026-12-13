import 'dart:math' as math;

import 'package:cache_search/cache_search.dart';

import 'street_names.dart';
import 'ui/lane_strip.dart' show spokenLaneClause;
import 'units.dart';
import 'voice_guidance/voice_scheduler.dart';
import 'voice_guidance/voice_tail.dart';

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
  GuidanceEngine({required this.fmt, required this.mode, required this.destination, this.voice, this.maneuvers = const []}) : _steps = [for (final m in maneuvers) AheadStep.fromManeuver(m)];

  final Fmt fmt;
  final String mode;
  final String destination;

  /// The voice layer (landmarks and, later, the other notes). Null: the prompts are exactly the plain ones. It outlives a
  /// re-route (a new engine is made, the same scheduler is kept), so what was said stays said.
  final VoiceScheduler? voice;

  /// The route's maneuvers, for the "then" tail of an at-turn prompt (the next one that needs action, with its lanes and the distance
  /// and time to it). Empty: the tail looks one maneuver ahead, at the progress answer's `then`.
  final List<Maneuver> maneuvers;
  final List<AheadStep> _steps;

  final Map<int, int> _stage = {};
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

  /// Seconds until the next turn prompt is due at [speedMps] (null: none ahead or not moving), for the voice layer's spacing.
  double? secondsToNextPrompt(MapProgress p, double? speedMps) {
    final next = p.next;
    if (next == null || speedMps == null || speedMps < 0.5) return null;
    final said = _stage[next.index] ?? -1;
    final st = stages;
    if (said + 1 >= st.length) return null;
    final gap = next.distanceM - st[said + 1];
    return gap <= 0 ? 0 : gap / speedMps;
  }

  /// The one extra line of its own to say now (hazards and callouts: later phases), or null.
  String? extraLine(List<VoiceExtra> candidates, MapProgress p, {DateTime? now, double? speedMps}) {
    final v = voice;
    if (v == null || !p.onRoute || p.arrived) return null;
    return v.nextExtra(candidates, now: now ?? DateTime.now(), alongM: p.distanceAlongM, secondsToTurnPrompt: secondsToNextPrompt(p, speedMps));
  }

  /// The arrival's words as a clause a landmark can end. Valhalla's "Your destination is on the right." says the side, and is used
  /// at every stage; an arrival with no side keeps the near prompt's "you reach your destination".
  String _arrivalClause(ProgressManeuver m, bool atIt) {
    final said = _asClause(m.spokenInstruction);
    return atIt || said.startsWith('your destination') ? said : clauseFor(m);
  }

  /// The "then" that ends the at-turn prompt of [next]: the next maneuver that needs action (see [nextAction]), worded by
  /// [tailClause]. Null for an arrival, an off-road leg, or when nothing needing action follows.
  Tail? tailFor(ProgressManeuver next, MapProgress p) {
    if (next.isArrival || next.isOffroad) return null;
    final at = _steps.indexWhere((s) => s.index == next.index);
    final AheadStep from;
    final Iterable<AheadStep> following;
    if (at >= 0) {
      from = _steps[at];
      following = _steps.skip(at + 1);
    } else {
      final then = p.then;
      if (then == null) return null;
      from = AheadStep.fromProgress(next, lengthM: then.distanceM);
      following = [AheadStep.fromProgress(then, lengthM: 0)];
    }
    final n = nextAction(from, following);
    if (n == null) return null;
    final st = stages;
    final (text, lanesSpoken) = tailClause(n, fmt, nearM: st[0], immediateM: st[1] / 2);
    return Tail(text: text, nextIndex: n.step.index, lanes: lanesSpoken ? n.step.lanes : const []);
  }

  /// The distance from the maneuver at which its at-turn prompt is due at [speedMps]: the stage\x27s own (90 m by car), or farther
  /// out when the line (landmark and tail with it) would not be finished by the turn at that speed, as far as just short of the
  /// near prompt. A line that still cannot finish by then is said as early as that.
  double _atTurnM(ProgressManeuver next, MapProgress p, double? speedMps, Tail? tail) {
    final st = stages;
    final v = voice;
    if (v == null || !v.voiceOn || next.isArrival || next.isOffroad || speedMps == null || speedMps < 0.5) return st.last;
    final line = v.atLinePreview(next: next, alongM: p.distanceAlongM, clause: clauseFor(next), tail: tail);
    final need = speedMps * v.spokenLength(line).inMilliseconds / 1000 + 10;
    final latest = math.max(st.last, st[1] - 50);
    return math.min(math.max(st.last, need), latest);
  }

  /// The prompts due for this update, in the order to say them. [now] and [speedMps] are for the voice layer (spacing, budget).
  List<String> update(MapProgress p, {DateTime? now, double? speedMps}) {
    final out = <String>[];
    if (p.arrived) {
      if (!_arrivedSaid) {
        _arrivedSaid = true;
        out.add('You have arrived${destination.isEmpty ? '' : ' at $destination'}.');
      }
      return out;
    }
    if (!p.onRoute) return out;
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
    final d = p.next!.distanceM;
    final tail = d <= st[1] ? tailFor(next, p) : null;
    final thresholds = [...st.take(st.length - 1), d <= st[1] ? _atTurnM(next, p, speedMps, tail) : st.last];
    var due = -1;
    for (var i = 0; i < thresholds.length; i++) {
      if (d <= thresholds[i]) due = i;
    }
    if (due < 0) return out;
    final said = _stage[next.index] ?? -1;
    if (due <= said) return out;
    _stage[next.index] = due;
    final clause = clauseFor(next);
    final atIt = due == st.length - 1;
    final String plain;
    if (atIt && !next.isArrival) {
      plain = _sentence(clause);
    } else if (next.isArrival && atIt) {
      plain = _sentence(_asClause(next.spokenInstruction));
    } else {
      plain = _sentence('in ${fmt.spoken(d)}, $clause');
    }
    final v = voice;
    if (v == null || next.isOffroad) {
      out.add(plain);
      return out;
    }
    // Voice off is silence: the stage is still counted as passed, nothing is said, shown or recorded.
    if (!v.voiceOn) return out;
    final stage = due == 0 ? PromptStage.far : (atIt ? PromptStage.at : PromptStage.near);
    out.add(v.promptLine(
      next: next,
      stage: stage,
      alongM: p.distanceAlongM,
      clause: next.isArrival ? _arrivalClause(next, atIt) : clause,
      distance: fmt.spoken(d),
      plain: plain,
      now: now ?? DateTime.now(),
      laneClause: next.isOffroad || next.isArrival ? null : spokenLaneClause(next.lanes),
      tail: tail,
    ));
    return out;
  }
}
