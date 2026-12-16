/// The words and the timing of the road notes and callouts (design, sections 1, 3, 3A and 4): winding-road and hairpin sections,
/// speed-limit drops, towns, scenery (Landmarks and callouts), single curve calls with crests and dips (Co-pilot) and numbered pace
/// notes (Rally). The core says WHAT is true of the road ([VoiceNote]); this decides what is said, in what words, and the window in
/// which a line still fits: every line must finish before its point at the current speed (shortened, or dropped, otherwise).
///
/// [calloutCandidates] is called with every position update and gives the lines that could be said now, each as [VoiceExtra]; the
/// scheduler ([VoiceScheduler.nextExtra]) then picks at most one by rank, spacing and the pace budget.
library;

import 'dart:math' as math;

import 'package:cache_search/cache_search.dart' show GeoPoint;

import '../named_prompt.dart';
import '../../roads/road_event.dart' show RoadEventKind;
import '../../roads/road_route_match.dart';
import '../units.dart';
import 'voice_level.dart';
import 'voice_note.dart';
import 'voice_scheduler.dart';
import 'voice_wording.dart' show wordCount;

/// What a line about a curve is ranked as (design 1.5: 3 is road notes).
const int rankHazard = 2, rankRoadNote = 3, rankSpeedDrop = 4, rankTown = 5, rankScenery = 6;

/// Used only when the curve has no `limit_kph` and no speed-limit drop tells the limit.
const double kAssumedPostedKph = 80;

/// A curve is called at Co-pilot when its comfortable speed is at least this far below the posted limit (5 mph).
const double kCallMarginKph = 5 * 1.609344;

/// The comfortable speed for a radius, kph (design 3.1: the square root of 3 m/s^2 times the radius). It only picks which curves are
/// worth a word; it is never spoken.
double comfortableKph(double radiusM) => math.sqrt(3 * radiusM) * 3.6;

/// The line is said so that it ends this long before its point, and a curve group is said when the curve is within [leadS] more.
const double _endBeforeS = 3, _leadS = 10;

/// The pass names the miles of a stretch: "Hairpins for the next 4 miles."
String sectionLine(VoiceNote n, Fmt fmt) {
  final len = fmt.spoken((n.endM ?? n.atM ?? 0) - (n.atM ?? 0));
  return n.subtype == 'hairpins' ? 'Hairpins for the next $len.' : 'Winding road for the next $len.';
}

/// "Speed limit 35." in the app's units, to the nearest 5.
String speedDropLine(VoiceNote n, Fmt fmt) {
  final kph = n.toKph ?? 0;
  final v = fmt.units == UnitSystem.imperial ? kph / 1.609344 : kph;
  final r = (v / 5).round() * 5;
  return 'Speed limit $r.';
}

String townLine(VoiceNote n) => townPrompt(n, null).text;

NamedPrompt calloutNamePrompt(VoiceNote n, GeoPoint? point) =>
    NamedPrompt.name(n.name, 'callout:${n.id}', n.kind == VoiceNote.road ? VoiceNameKind.road : VoiceNameKind.place, point);

NamedPrompt townPrompt(VoiceNote n, GeoPoint? point) => calloutNamePrompt(n, point).wrap('Entering ', '.');

String _thousands(String s) => s.replaceAllMapped(RegExp(r'(\d)(?=(\d{3})+(?!\d))'), (m) => '${m[1]},');

/// "6,120 feet" or "1,865 meters".
String heightWords(Fmt fmt, double m) => _thousands(fmt.spokenHeight(m));

/// The forms of a scenery line, longest first: "Mores Creek Summit ahead, 6,120 feet." then "Mores Creek Summit ahead."
List<String> sceneryForms(VoiceNote n, Fmt fmt) => [for (final p in sceneryPrompts(n, fmt, null)) p.text];

List<NamedPrompt> sceneryPrompts(VoiceNote n, Fmt fmt, GeoPoint? point) {
  final side = n.side == null ? '' : ' on your ${n.side}';
  final name = calloutNamePrompt(n, point);
  return [
    if (n.elevationM != null && n.subtype != 'water') name.wrap('', ' ahead$side, ${heightWords(fmt, n.elevationM!)}.'),
    name.wrap('', ' ahead$side.'),
    if (side.isNotEmpty) name.wrap('', ' ahead.'),
  ];
}

/// The Co-pilot word for a curve (design 3.2).
String copilotWord(VoiceNote n) {
  final dir = n.direction ?? '';
  if (n.hairpin) return 'hairpin $dir';
  final r = n.minRadiusM ?? n.radiusM ?? 999;
  if (r < 50) return 'very sharp $dir';
  if (r < 100) return 'sharp $dir';
  return 'curve $dir';
}

String _cap(String s) => s.isEmpty ? s : '${s[0].toUpperCase()}${s.substring(1)}';

/// The curve's turn in degrees: the core's `angle_deg`, else the arc length over the radius.
double? curveAngleDeg(VoiceNote n) {
  if (n.angleDeg != null) return n.angleDeg;
  final r = n.minRadiusM ?? n.radiusM, l = n.lengthM;
  if (r == null || r <= 0 || l == null) return null;
  return l / r * 180 / math.pi;
}

/// The limit at [m] along the route, kph: the curve's own when the core gives it, else from the speed-limit drops (the limit before
/// the first drop is its from-side), else [kAssumedPostedKph].
double postedKphAt(List<VoiceNote> drops, double m, {double? own}) {
  if (own != null) return own;
  double? limit;
  for (final d in drops) {
    final at = d.atM ?? d.fromM;
    if (at <= m) {
      limit = d.toKph;
    } else {
      limit ??= d.fromKph;
      break;
    }
  }
  return limit ?? kAssumedPostedKph;
}

/// Whether the curve is called at Co-pilot (design 3.1): hairpins always, else when it is tighter than the limit suggests.
bool copilotCalls(VoiceNote n, double postedKph) {
  if (n.hairpin) return true;
  final r = n.minRadiusM ?? n.radiusM;
  if (r == null) return false;
  return comfortableKph(r) <= postedKph - kCallMarginKph;
}

/// Whether the curve gets a Rally note (design 3A.2): every hairpin, every 1 to 5 that turns at least 20 degrees, 6s only where the
/// limit is 55 mph or more.
bool rallyCalls(VoiceNote n, double postedKph) {
  if (n.hairpin) return true;
  final num = n.rally;
  if (num == null || num < 1 || num > 6) return false;
  final a = curveAngleDeg(n);
  if (a != null && a < 20) return false;
  return num <= 5 || postedKph >= 55 * 1.609344;
}

/// The distance-call steps (design 3A.4), in the app's units: bare numbers, the straight between two notes rounded to the nearest.
List<int> distanceSteps(Fmt fmt) => fmt.units == UnitSystem.imperial ? const [100, 200, 300, 500, 1000] : const [50, 100, 150, 200, 300];

/// The distance call for a straight of [gapM] metres ("100"), or null when there is none (under 30 m it is "into"; over 300 m no link).
String? distanceCall(double gapM, Fmt fmt) {
  if (gapM > 300) return null;
  final v = fmt.units == UnitSystem.imperial ? gapM * 3.28084 : gapM;
  var best = distanceSteps(fmt).first;
  for (final s in distanceSteps(fmt)) {
    if ((v - s).abs() < (v - best).abs()) best = s;
  }
  return '$best';
}

/// One Rally note: "left 3 long tightens over crest", "hairpin left tightens". [modifiers] false gives the bare note.
String rallyNote(VoiceNote n, {bool modifiers = true, bool overCrest = false}) {
  final dir = n.direction ?? '';
  final buf = StringBuffer(n.hairpin ? 'hairpin $dir' : '$dir ${n.rally}');
  if (modifiers) {
    final a = curveAngleDeg(n);
    final long = !n.hairpin && ((n.lengthM ?? 0) >= 200 || (a != null && a >= 100));
    if (long) buf.write(' long');
    if (n.tightens) buf.write(' tightens');
    if (n.opens && !n.tightens) buf.write(' opens');
    if (overCrest || n.overCrest) buf.write(' over crest');
  }
  return buf.toString();
}

/// The straight between two curves along the route (metres from the end of [a] to the start of [b]).
double gapBetween(VoiceNote a, VoiceNote b) => (b.atM ?? 0) - ((a.atM ?? 0) + (a.lengthM ?? 0));

/// The link said after [a] before [b]: "into" under 30 m, a bare distance up to 300 m, else none.
String? linkBetween(VoiceNote a, VoiceNote b, Fmt fmt) {
  final gap = a.lengthM == null ? (a.gapToNextM ?? gapBetween(a, b)) : gapBetween(a, b);
  if (gap < 30) return 'into';
  return distanceCall(gap, fmt);
}

/// What the scheduler needs to know about the drive to decide: the ways of travel, the position and the speed.
class CalloutContext {
  const CalloutContext({
    this.namePoints = const {},
    required this.notes,
    required this.level,
    required this.group,
    required this.fmt,
    required this.alongM,
    required this.speedMps,
    required this.duration,
    this.maneuverPoints = const [],
    this.turnPromptPoints = const [],
    this.said = const {},
  });

  final Map<VoiceNote, GeoPoint> namePoints;

  /// All notes of the route: from the core, and the crests and dips the app made from its elevation profile.
  final List<VoiceNote> notes;
  final VoiceLevel level;
  final VoiceTravelGroup group;
  final Fmt fmt;
  final double alongM;
  final double speedMps;
  final SpokenDuration duration;

  /// Where the maneuvers are along the route (curves within 100 m of one are part of the turn and are not called).
  final List<double> maneuverPoints;

  /// Where each turn prompt is due along the route (the maneuver point less its stage distance): a speed-limit drop that falls in
  /// their protected time is not said.
  final List<double> turnPromptPoints;

  /// The keys already said or dropped on this drive.
  final Set<String> said;
}

bool _nearManeuver(double atM, List<double> points) {
  for (final p in points) {
    if ((atM - p).abs() < 100) return true;
  }
  return false;
}

/// The key a note is said once by, for the whole drive, across a re-route: a named place by its name, other notes by what they are.
String noteKey(VoiceNote n, {int ordinal = 0}) {
  switch (n.kind) {
    case VoiceNote.town:
    case VoiceNote.scenery:
      return '${n.kind}:${n.place?.id.isNotEmpty == true ? n.place!.id : n.name}';
    case VoiceNote.section:
      return 'section:${n.subtype}:${n.count}:${(((n.endM ?? 0) - (n.atM ?? 0)) / 100).round()}';
    case VoiceNote.speedDrop:
      return 'drop:${n.fromKph?.round()}:${n.toKph?.round()}:$ordinal';
    default:
      return n.id;
  }
}

/// Where a line that takes [text] to say may start so that it ends [endBeforeS] seconds before [pointM] at the speed.
double _latest(double pointM, String text, CalloutContext c, {double endBeforeS = _endBeforeS}) =>
    pointM - c.speedMps * (c.duration(text).inMilliseconds / 1000 + endBeforeS);

/// The longest of [forms] that still fits from here (it would end before [pointM]); else the shortest, which is then late and is
/// dropped by the scheduler.
({String text, double latestM, int index}) _fit(List<String> forms, double pointM, CalloutContext c) {
  for (var i = 0; i < forms.length; i++) {
    final l = _latest(pointM, forms[i], c);
    if (c.alongM <= l) return (text: forms[i], latestM: l, index: i);
  }
  return (text: forms.last, latestM: _latest(pointM, forms.last, c), index: forms.length - 1);
}

/// The lines that could be said now. Nothing at the steps below Landmarks and callouts, nothing without a speed (nothing is said
/// standing still), and on foot no curve or speed notes at any step.
List<VoiceExtra> calloutCandidates(CalloutContext c) {
  if (c.speedMps < 0.5) return const [];
  final callouts = c.level.index >= VoiceLevel.callouts.index;
  final foot = c.group == VoiceTravelGroup.foot;
  final out = <VoiceExtra>[];
  final drops = [for (final n in c.notes) if (n.kind == VoiceNote.speedDrop) n]..sort((a, b) => a.atM!.compareTo(b.atM!));
  final horizon = c.alongM + math.max(2600, c.speedMps * 180);
  // Where a line may start: the core's window, and within [leadS] seconds more than its own length of its point (a section is said
  // just before its first curve, a speed-limit drop just before it; scenery may come earlier, when the road is calm).
  double start(VoiceNote n, String text, double leadS) => math.max(n.fromM, n.atM! - c.speedMps * (c.duration(text).inMilliseconds / 1000 + leadS));
  // A curve tighter than 60 m, or a hairpin, in the next 10 seconds: scenery waits (design 1.6).
  bool tightSoon() {
    if (foot) return false;
    final ahead = c.alongM + c.speedMps * 10;
    for (final n in c.notes) {
      if (!n.isCurve || n.inTown || n.atM! < c.alongM || n.atM! > ahead) continue;
      if (n.hairpin || (n.minRadiusM ?? n.radiusM ?? 999) < 60) return true;
    }
    return false;
  }

  var dropOrdinal = 0;
  for (final n in c.notes) {
    final at = n.atM;
    if (at == null) continue;
    if (n.kind == VoiceNote.speedDrop) dropOrdinal++;
    final hazardKind = n.kind == VoiceNote.hazard || n.kind == VoiceNote.road;
    if (!hazardKind && !callouts) continue;
    if (n.kind == VoiceNote.hazard && !hazardLevelAllows(n, c.level)) continue;
    if (n.kind == VoiceNote.road && (!pavementEnds(n) || c.level.index < VoiceLevel.landmarks.index)) continue;
    if (at > horizon || at < c.alongM) continue;
    final key = noteKey(n, ordinal: n.kind == VoiceNote.speedDrop ? dropOrdinal : 0);
    if (c.said.contains('extra:$key')) continue;
    switch (n.kind) {
      case VoiceNote.hazard:
        final forms = hazardForms(n, c.fmt, c.alongM);
        final f = _fit(forms, at, c);
        out.add(VoiceExtra(
          id: key,
          rank: rankHazard,
          text: f.text,
          startM: n.fromM,
          latestM: math.min(f.latestM, n.toM),
          pointM: at,
          card: VoiceCard(kind: 'hazard', text: f.text, subtype: n.subtype, title: '${hazardKindWords(n.subtype)} · ${n.name}', detail: n.source),
        ));
      case VoiceNote.road:
        final f = _fit(const ['Pavement ends ahead.'], at, c);
        out.add(VoiceExtra(id: key, rank: rankHazard, text: f.text, startM: math.max(n.fromM, at - 1500), latestM: math.min(f.latestM, n.toM), pointM: at));
      case VoiceNote.section:
        if (foot || c.level == VoiceLevel.rally) break;
        final f = _fit([sectionLine(n, c.fmt), if (n.subtype == 'hairpins') 'Hairpins ahead.' else 'Winding road ahead.'], at, c);
        out.add(VoiceExtra(id: key, rank: rankRoadNote, text: f.text, startM: start(n, f.text, 12), latestM: math.min(f.latestM, n.toM), pointM: at));
      case VoiceNote.speedDrop:
        if (foot || _inTurnPromptTime(at, c)) break;
        final f = _fit([speedDropLine(n, c.fmt)], at, c);
        out.add(VoiceExtra(id: key, rank: rankSpeedDrop, text: f.text, startM: start(n, f.text, 10), latestM: math.min(f.latestM, n.toM), pointM: at, card: VoiceCard(kind: 'speed_drop', text: f.text)));
      case VoiceNote.town:
        final prompt = townPrompt(n, c.namePoints[n]);
        final f = _fit([prompt.text], at, c);
        out.add(VoiceExtra(id: key, rank: rankTown, text: f.text, prompt: prompt, startM: start(n, f.text, 8), latestM: math.min(f.latestM, n.toM), pointM: at, card: VoiceCard(kind: 'town', text: f.text)));
      case VoiceNote.scenery:
        if (tightSoon()) break;
        final forms = sceneryPrompts(n, c.fmt, c.namePoints[n]);
        final f = _fit([for (final p in forms) p.text], at, c);
        final sub = switch (n.subtype) { 'pass' => 0, 'peak' => 1, _ => 2 };
        out.add(VoiceExtra(
          id: key,
          rank: rankScenery,
          sub: sub,
          text: f.text,
          prompt: forms[f.index],
          startM: math.max(n.fromM, at - 1500),
          latestM: math.min(f.latestM, n.toM),
          pointM: at,
          minClearS: 30,
          cooldownKey: 'scenery',
          card: VoiceCard(kind: 'scenery', text: f.text, subtype: n.subtype),
        ));
    }
  }
  if (c.level.index >= VoiceLevel.copilot.index && !foot) out.addAll(_curveLines(c, drops));
  return out;
}

bool _inTurnPromptTime(double pointM, CalloutContext c) {
  // A prompt is spoken for about 5 s; nothing starts 8 s before it and extras wait 3 s after it.
  final before = c.speedMps * VoiceScheduler.protectBefore.inSeconds;
  final after = c.speedMps * (5 + VoiceScheduler.resumeAfter.inSeconds);
  for (final p in c.turnPromptPoints) {
    if (pointM >= p - before && pointM <= p + after) return true;
  }
  return false;
}

List<VoiceExtra> _curveLines(CalloutContext c, List<VoiceNote> drops) {
  final rally = c.level == VoiceLevel.rally;
  final ahead = c.alongM + c.speedMps * 120;
  final curves = <VoiceNote>[];
  for (final n in c.notes) {
    if (!n.isCurve || n.inTown || _nearManeuver(n.atM!, c.maneuverPoints)) continue;
    final posted = postedKphAt(drops, n.atM!, own: n.postedKph);
    if (rally ? rallyCalls(n, posted) : copilotCalls(n, posted)) curves.add(n);
  }
  curves.sort((a, b) => a.atM!.compareTo(b.atM!));
  final crests = [for (final n in c.notes) if (n.kind == VoiceNote.crest && n.blind) n]..sort((a, b) => a.atM!.compareTo(b.atM!));
  final dips = [for (final n in c.notes) if (n.kind == VoiceNote.dip) n];
  final out = <VoiceExtra>[];
  bool saidKey(String id) => c.said.contains('extra:$id');

  // Crests and dips: "Blind crest." / "Dip." (Rally: "Crest." / "Dip."). A crest inside or just before a Rally curve is "over crest" there.
  bool claimed(VoiceNote crest) {
    if (!rally) return false;
    for (final n in curves) {
      if (crest.atM! >= n.atM! - 50 && crest.atM! <= n.atM! + (n.lengthM ?? 0)) return true;
    }
    return false;
  }

  for (final n in [...crests, ...dips]) {
    if (n.atM! < c.alongM || n.atM! > ahead || saidKey(n.id) || (n.kind == VoiceNote.crest && claimed(n))) continue;
    final text = n.kind == VoiceNote.crest ? (rally ? 'Crest.' : 'Blind crest.') : 'Dip.';
    final f = _fit([text], n.atM!, c);
    out.add(VoiceExtra(id: n.id, rank: rankRoadNote, text: f.text, startM: n.atM! - c.speedMps * (c.duration(text).inMilliseconds / 1000 + _leadS), latestM: f.latestM, pointM: n.atM!));
  }

  final todo = [for (var i = 0; i < curves.length; i++) if (!saidKey(curves[i].id) && curves[i].atM! >= c.alongM && curves[i].atM! <= ahead) i];
  if (todo.isEmpty) return out;
  // Only the first group still to come is offered: the next follows once this one is said (design 3A.5), and each is regenerated from what has not been said.
  final i0 = todo.first;
  final line = rally ? _rallyGroup(curves, i0, crests, c) : _copilotLine(curves, i0, c);
  if (line == null) return out;
  final forms = line.forms;
  final first = curves[i0];
  final f = _fit([for (final x in forms) x.text], first.atM!, c);
  final used = forms[f.index];
  final exempt = rally && used.exempt;
  final lead = c.speedMps * (c.duration(used.text).inMilliseconds / 1000 + _leadS);
  out.add(VoiceExtra(
    id: first.id,
    rank: rankRoadNote,
    text: used.text,
    startM: first.atM! - lead,
    latestM: f.latestM,
    pointM: first.atM!,
    covers: used.covers,
    exempt: exempt,
  ));
  return out;
}

class _Form {
  const _Form(this.text, this.covers, {this.exempt = false});
  final String text;
  final List<String> covers;
  final bool exempt;
}

class _Line {
  const _Line(this.forms);
  final List<_Form> forms;
}

/// "Sharp right, then very sharp left." / "Hairpin right, tightens.": at most two curves a line, joined by "then" when the second
/// starts within 100 m of the first.
_Line? _copilotLine(List<VoiceNote> curves, int i, CalloutContext c) {
  final a = curves[i];
  final b = i + 1 < curves.length && a.intoNext && (curves[i + 1].atM! - a.atM!) <= 100 + (a.lengthM ?? 0) && !c.said.contains('extra:${curves[i + 1].id}') ? curves[i + 1] : null;
  final last = b ?? a;
  String chain(bool tighten) => '${_cap('${copilotWord(a)}, then ${copilotWord(b!)}')}${tighten && last.tightens ? ', tightens' : ''}.';
  String single(bool tighten) => '${_cap(copilotWord(a))}${tighten && a.tightens ? ', tightens' : ''}.';
  final forms = <_Form>[
    if (b != null) ...[_Form(chain(true), [a.id, b.id]), _Form(chain(false), [a.id, b.id])],
    _Form(single(true), [a.id]),
    _Form(single(false), [a.id]),
  ];
  return _Line(_dedupe(forms));
}

List<_Form> _dedupe(List<_Form> forms) {
  final seen = <String>{};
  return [for (final f in forms) if (seen.add(f.text)) f];
}

/// A group of up to three pace notes read as one line ("Left 5 long, into right 3 long, into left 2 long."), led by the link from the
/// note before it when that was said in an earlier line.
_Line? _rallyGroup(List<VoiceNote> curves, int i, List<VoiceNote> crests, CalloutContext c) {
  bool over(VoiceNote n) {
    for (final cr in crests) {
      if (cr.atM! >= n.atM! - 50 && cr.atM! <= n.atM! + (n.lengthM ?? 0)) return true;
    }
    return false;
  }

  final members = <VoiceNote>[curves[i]];
  while (members.length < 3) {
    final k = i + members.length;
    if (k >= curves.length) break;
    final prev = members.last, nxt = curves[k];
    if (c.said.contains('extra:${nxt.id}') || linkBetween(prev, nxt, c.fmt) == null) break;
    members.add(nxt);
  }
  String? lead;
  if (i > 0 && c.said.contains('extra:${curves[i - 1].id}')) lead = linkBetween(curves[i - 1], curves[i], c.fmt);
  String build(int count, bool modifiers) {
    final b = StringBuffer(lead ?? '');
    for (var k = 0; k < count; k++) {
      final n = members[k];
      if (k > 0) {
        final l = linkBetween(members[k - 1], n, c.fmt);
        b.write(l == 'into' ? ', into ' : ', $l, ');
      } else if (lead != null) {
        b.write(lead == 'into' ? ' ' : ', ');
      }
      b.write(rallyNote(n, modifiers: modifiers, overCrest: over(n)));
    }
    final s = b.toString();
    return '${_cap(s)}.';
  }

  bool strong(int count) => members.take(count).any((n) => n.hairpin || (n.rally ?? 9) <= 2);
  final forms = <_Form>[
    for (var k = members.length; k >= 1; k--) _Form(build(k, true), [for (final n in members.take(k)) n.id], exempt: strong(k)),
    _Form(build(1, false), [members.first.id], exempt: strong(1)),
  ];
  return _Line(_dedupe(forms));
}

/// Words in a line, for tests and logs.
int lineWords(String s) => wordCount(s);

/// "Road closure", "Crash or incident", "Road work": the road-event card's words (roads/road_event_card.dart).
String hazardKindWords(String? subtype) => switch (subtype) {
      'closure' => 'Road closure',
      'crash' => 'Crash or incident',
      _ => 'Road work',
    };

/// A closure or crash is said at every step, Directions only included; a work zone from Landmarks up (design 3.4).
bool hazardLevelAllows(VoiceNote n, VoiceLevel level) => n.subtype != 'work' || level.index >= VoiceLevel.landmarks.index;

/// A `road` note about the pavement ending (the core's subtype is `pavement_ends`, or `gravel` for the stretch that follows).
bool pavementEnds(VoiceNote n) => n.subtype == 'pavement_ends' || n.subtype == 'gravel';

/// The lines of a hazard, longest first. A closure said far out: "Road closure reported ahead on your route."; close in it and a
/// crash say the distance: "Crash reported ahead, in 1 mile."; work: "Road work reported ahead, in 2 miles, for half a mile."
List<String> hazardForms(VoiceNote n, Fmt fmt, double alongM) {
  final ahead = math.max(50.0, (n.atM ?? 0) - alongM);
  final dist = fmt.spoken(ahead);
  final far = n.id.endsWith(':far');
  switch (n.subtype) {
    case 'closure':
      return [far ? 'Road closure reported ahead on your route.' : 'Road closure reported ahead, in $dist.'];
    case 'crash':
      return ['Crash reported ahead, in $dist.'];
    default:
      final len = (n.endM ?? 0) - (n.atM ?? 0);
      return [if (len >= 150) 'Road work reported ahead, in $dist, for ${fmt.spoken(len)}.', 'Road work reported ahead, in $dist.'];
  }
}

/// The hazard notes for the events found on the route: a closure and a crash at about 2 km and again at 300 m, a work zone once at
/// about 2 miles. Ids are the event's, so a re-route does not say one again.
List<VoiceNote> hazardNotesFrom(List<RouteHazard> found, {required DateTime now}) {
  final out = <VoiceNote>[];
  for (final h in found) {
    final e = h.event;
    final sub = switch (e.kind) { RoadEventKind.closure => 'closure', RoadEventKind.crash => 'crash', RoadEventKind.work => 'work' };
    final age = e.age == null ? '' : ', ${e.age}';
    final credit = e.credit.replaceFirst(RegExp(r'^[^:]*:\s*'), '');
    VoiceNote note(String stage, double from, double to) => VoiceNote(
          id: 'hz:${e.id}:$stage',
          kind: VoiceNote.hazard,
          priority: 2,
          fromM: from,
          toM: to,
          atM: h.atM,
          endM: h.endM,
          subtype: sub,
          name: e.road,
          detail: e.id,
          source: '$credit$age',
        );
    if (sub == 'work') {
      out.add(note('far', h.atM - 3600, h.atM - 1000));
    } else {
      out.add(note('far', h.atM - 2400, h.atM - 1200));
      out.add(note('near', h.atM - 450, h.atM - 300));
    }
  }
  return out;
}
