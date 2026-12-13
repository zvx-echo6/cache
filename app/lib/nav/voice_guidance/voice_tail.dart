/// The "then" tail of an at-turn prompt (voice guidance, Build plan 1b): the next maneuver that needs action, said after the one
/// being made, so there is always some warning of what comes next. "Turn right onto East Front Street, then, in 1 mile, keep
/// left." Every number and rule here is the plan's: skip plain continues and name changes (their distance is added), "then
/// immediately" within about 150 m, "then continue for 40 miles" past 16 km, the lanes ("then use the two left lanes") when the
/// next maneuver is within the far stage or 45 s and its lanes matter, no street name.
library;

import 'package:cache_search/cache_search.dart';

import '../street_names.dart';
import '../ui/lane_strip.dart' show laneAdvice, lanesMatter;
import '../units.dart';

/// One maneuver as the tail needs it: the route's own [Maneuver] (with its lanes and times), or the progress answer's `then`
/// when the engine was not given the route.
class AheadStep {
  const AheadStep({required this.index, required this.type, required this.kind, required this.instruction, this.streets = const [], this.beginStreets = const [], this.lanes = const [], required this.lengthM, this.durationS, this.followName});

  factory AheadStep.fromManeuver(Maneuver m) => AheadStep(
        index: m.index, type: m.type, kind: m.kind, instruction: m.instruction, streets: m.streets, beginStreets: m.beginStreets, lanes: m.lanes,
        lengthM: m.distanceM, durationS: m.durationS.toDouble(),
      );

  factory AheadStep.fromProgress(ProgressManeuver m, {required double lengthM}) => AheadStep(
        index: m.index, type: m.type, kind: m.kind, instruction: m.instruction, streets: m.streets, beginStreets: m.beginStreets, lanes: m.lanes,
        lengthM: lengthM, followName: m.followName,
      );

  final int index;
  final String type;
  final String kind;
  final String instruction;
  final List<StreetName> streets;
  final List<StreetName> beginStreets;
  final List<Lane> lanes;

  /// How long the stretch that starts at this maneuver is, and how long it takes (null: not known).
  final double lengthM;
  final double? durationS;
  final String? followName;

  bool get isOffroad => kind != 'road';
  bool get isArrival => type.startsWith('destination');
}

/// Whether the maneuver asks the driver to do something: a turn, fork, ramp, exit, merge, roundabout, a stop, an off-road leg or
/// the arrival. A plain continue, a name change, the start and the exit of a roundabout or ferry do not.
bool needsAction(AheadStep s) {
  if (s.isOffroad) return true;
  final t = s.type;
  if (t.isEmpty || t == 'none' || t == 'continue' || t == 'becomes' || t == 'roundabout_exit' || t == 'ferry_exit' || t.startsWith('start')) return false;
  return true;
}

/// The next maneuver after the one at [from] that needs action, with the distance (metres) and time (seconds, null when any
/// stretch has none) from [from] to it, the skipped stretches' added. Null when none follows.
({AheadStep step, double distanceM, double? seconds})? nextAction(AheadStep from, Iterable<AheadStep> following) {
  var dist = 0.0;
  double? secs = 0;
  var cur = from;
  for (final s in following) {
    dist += cur.lengthM;
    secs = secs == null || cur.durationS == null ? null : secs + cur.durationS!;
    cur = s;
    if (needsAction(s)) return (step: s, distanceM: dist, seconds: secs);
  }
  return null;
}

const String _mark = '\u0001';

final RegExp _streetAndWord = RegExp('(?:\\s+(?:onto|toward|towards|on|to take|to|for|via))?\\s*$_mark');

/// "Turn right onto East Front Street." as "turn right": the maneuver's own words (Valhalla's spoken instruction, the same text
/// the prompts use) with its first sentence kept and the street, with the word that leads into it, taken out. A roundabout is
/// "at the roundabout, take the second exit".
String maneuverWords(AheadStep s) {
  if (s.kind == 'offroad_follow') return 'follow ${s.followName ?? 'the trail'}';
  if (s.kind == 'offroad') return 'leave the road';
  var text = instructionWith(s.instruction, s.streets, s.beginStreets, (_) => _mark).trim();
  final stop = text.indexOf('.');
  if (stop >= 0) text = text.substring(0, stop);
  text = text.replaceAll(_streetAndWord, '').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (s.type.startsWith('roundabout')) {
    final exit = RegExp(r'(\d+)(?:st|nd|rd|th)\s+exit').firstMatch(text);
    if (exit != null) {
      final n = int.parse(exit.group(1)!);
      const words = ['', 'first', 'second', 'third', 'fourth', 'fifth', 'sixth', 'seventh', 'eighth', 'ninth', 'tenth'];
      return 'at the roundabout, take the ${n < words.length ? words[n] : '${n}th'} exit';
    }
  }
  return text.isEmpty ? text : text[0].toLowerCase() + text.substring(1);
}

/// The tail for the maneuver that follows ([step], [distanceM] and [seconds] from [nextAction]), as a clause: "then, in 1 mile,
/// keep left". [nearM] is how close the lanes are said in the one breath ("then use the two left lanes", the far stage: 800 m by
/// car) and [immediateM] how close is "immediately" (about 150 m by car). The second is whether the tail speaks the lanes.
(String, bool) tailClause(({AheadStep step, double distanceM, double? seconds}) n, Fmt fmt, {required double nearM, required double immediateM}) {
  const farM = 16000.0, nearSeconds = 45.0;
  final s = n.step, d = n.distanceM;
  if (d > farM) return ('then continue for ${fmt.spoken(d)}', false);
  final immediate = d <= immediateM;
  final dist = fmt.spoken(d);
  if (s.isArrival) {
    final side = s.type.endsWith('right') ? 'on the right' : (s.type.endsWith('left') ? 'on the left' : null);
    if (immediate) return (side == null ? 'then you reach your destination' : 'then your destination is $side', false);
    return (side == null ? 'then, in $dist, you reach your destination' : 'then, in $dist, your destination, $side', false);
  }
  if (!s.isOffroad && lanesMatter(s.lanes)) {
    final advice = laneAdvice(s.lanes, spoken: true);
    final close = d <= nearM || (n.seconds != null && n.seconds! <= nearSeconds);
    if (close) return (immediate ? 'then immediately, $advice' : 'then $advice', true);
    return ('then, in $dist, ${maneuverWords(s)}, using ${advice.substring('use '.length)}', true);
  }
  return (immediate ? 'then immediately, ${maneuverWords(s)}' : 'then, in $dist, ${maneuverWords(s)}', false);
}

/// A tail ready to say: its words, the maneuver it names, and that maneuver's lanes when the tail speaks them (empty when it does
/// not), so the screens can show them as soon as it is said.
class Tail {
  const Tail({required this.text, required this.nextIndex, this.lanes = const []});

  /// "then, in 1 mile, keep left".
  final String text;
  final int nextIndex;
  final List<Lane> lanes;
}
