/// The "then" tail of an at-turn prompt (voice guidance, Build plan 1b): the next maneuver that needs action, said after the one
/// being made, so there is always some warning of what comes next. "Turn right onto East Front Street, then, in 1 mile, keep
/// left." Every number and rule here is the plan's: skip plain continues and name changes (their distance is added), "then
/// immediately" within about 150 m, "then continue for 40 miles" past 16 km, the lanes ("then use the two left lanes") when the
/// next maneuver is within the far stage or 45 s and its lanes matter, no street name.
library;

import 'package:cache_search/cache_search.dart';

import '../named_prompt.dart';
import '../street_names.dart';
import '../ui/lane_strip.dart' show laneAdvice, lanesMatter;
import '../units.dart';

/// One maneuver as the tail needs it: the route's own [Maneuver] (with its lanes and times), or the progress answer's `then`
/// when the engine was not given the route.
class AheadStep {
  const AheadStep({required this.index, required this.type, required this.kind, required this.instruction, this.streets = const [], this.beginStreets = const [], this.lanes = const [], required this.lengthM, this.durationS, this.followName, this.followPrompt});

  factory AheadStep.fromManeuver(Maneuver m) => AheadStep(
        index: m.index, type: m.type, kind: m.kind, instruction: m.instruction, streets: m.streets, beginStreets: m.beginStreets, lanes: m.lanes,
        lengthM: m.distanceM, durationS: m.durationS.toDouble(), followName: m.followName,
        followPrompt: m.followName == null ? null : followRoadPrompt(m.followName!, m.index, m.voicePoint).wrap('follow ', ''),
      );

  factory AheadStep.fromProgress(ProgressManeuver m, {required double lengthM}) => AheadStep(
        index: m.index, type: m.type, kind: m.kind, instruction: m.instruction, streets: m.streets, beginStreets: m.beginStreets, lanes: m.lanes,
        lengthM: lengthM, followName: m.followName,
        followPrompt: m.followName == null ? null : followRoadPrompt(m.followName!, m.index, m.voicePoint).wrap('follow ', ''),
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
  final NamedPrompt? followPrompt;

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

/// Where a maneuver's own road starts in Valhalla's words: from the word that leads into it to the end ("onto ...", "toward ...",
/// "to stay on ...", "to take ..."). "on the left" and "on the right" are sides, not roads, and stay.
final RegExp _roadClause = RegExp(r'\s+(?:onto|toward|towards|to stay|to take|via|for|to|on(?!\s+the\s+(?:left|right)\b)).*$');

/// "Turn right onto East Front Street." as "turn right": the maneuver's own words (Valhalla's spoken instruction, the same text
/// the prompts use), by what the maneuver is, and never the road, the "toward ..." text or the highway names (the tail is a
/// reminder, not a second announcement):
///  - an exit: "take exit 49" with its number, else "take the exit on the right";
///  - a ramp: "take the ramp on the left";
///  - a keep: "keep left" ("keep left to stay on I 84 East" and "keep left to take I 84 East toward Boise" lose their clause), but
///    "keep left to take exit 49" keeps the exit number;
///  - a merge, turn or continue: its first words up to the road ("merge", "turn right", "continue");
///  - a name change: "continue"; a roundabout: "at the roundabout, take the second exit".
String maneuverWords(AheadStep s) {
  if (s.kind == 'offroad_follow') return 'follow ${s.followName ?? 'the trail'}';
  if (s.kind == 'offroad') return 'leave the road';
  final t = s.type;
  var text = instructionWith(s.instruction, s.streets, s.beginStreets, (_) => _mark).trim();
  final stop = RegExp(r'(?<=[A-Za-z0-9)\u0001]{2})\.(?:\s|$)').firstMatch(text);
  if (stop != null) text = text.substring(0, stop.start);
  text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (t.startsWith('roundabout')) {
    final exit = RegExp(r'(\d+)(?:st|nd|rd|th)\s+exit').firstMatch(text);
    if (exit != null) {
      final n = int.parse(exit.group(1)!);
      const words = ['', 'first', 'second', 'third', 'fourth', 'fifth', 'sixth', 'seventh', 'eighth', 'ninth', 'tenth'];
      return 'at the roundabout, take the ${n < words.length ? words[n] : '${n}th'} exit';
    }
  }
  final side = t.endsWith('_left') ? ' on the left' : (t.endsWith('_right') ? ' on the right' : '');
  final exitNo = RegExp(r'\bexit\s+(\d+[A-Za-z]?)\b', caseSensitive: false).firstMatch(text)?.group(1);
  if (t.startsWith('exit')) return exitNo != null ? 'take exit $exitNo' : 'take the exit$side';
  if (t.startsWith('ramp')) return 'take the ramp$side';
  if (t == 'becomes') return 'continue';
  final keep = RegExp(r'^(keep|stay)\s+(left|right|straight)\b', caseSensitive: false).firstMatch(text);
  if (keep != null && exitNo != null) return '${keep.group(1)!.toLowerCase()} ${keep.group(2)!.toLowerCase()} to take exit $exitNo';
  text = text.replaceAll(_roadClause, '').replaceAll(_mark, '').replaceAll(RegExp(r'\s+'), ' ').trim();
  return text.isEmpty ? text : text[0].toLowerCase() + text.substring(1);
}

/// One wording of a tail and whether it names the lanes.
typedef TailForm = ({String text, bool lanes});

/// The tail as [tailClause] makes it: the full words, whether they speak the lanes, and the shorter wordings (longest first) the
/// at-turn line falls back to when it would not finish before the turn: without the distance, then without the lanes.
typedef TailText = ({String text, bool lanes, List<TailForm> shorter});

/// The tail for the maneuver that follows ([step], [distanceM] and [seconds] from [nextAction]), as a clause: "then, in 1 mile,
/// keep left". [nearM] is how close the lanes are said in the one breath ("then use the two left lanes", the far stage: 800 m by
/// car) and [immediateM] how close is "immediately" (about 150 m by car); [from] is the maneuver the tail follows, so a repeat is
/// "turn left, then immediately, turn left again". The second is whether the tail speaks the lanes, and the shorter wordings are
/// what the at-turn line falls back to (the distance goes first, then the lanes; the core "then MOVE" always stays).
TailText tailClause(({AheadStep step, double distanceM, double? seconds}) n, Fmt fmt, {required double nearM, required double immediateM, AheadStep? from}) {
  const farM = 16000.0, nearSeconds = 45.0;
  final s = n.step, d = n.distanceM;
  if (d > farM) return (text: 'then continue for ${fmt.spoken(d)}', lanes: false, shorter: [(text: 'then continue', lanes: false)]);
  final immediate = d <= immediateM;
  final dist = fmt.spoken(d);
  if (s.isArrival) {
    final side = s.type.endsWith('right') ? 'on the right' : (s.type.endsWith('left') ? 'on the left' : null);
    if (immediate) return (text: side == null ? 'then you reach your destination' : 'then your destination is $side', lanes: false, shorter: const []);
    return (
      text: side == null ? 'then, in $dist, you reach your destination' : 'then, in $dist, your destination, $side',
      lanes: false,
      shorter: [(text: side == null ? 'then you reach your destination' : 'then your destination is $side', lanes: false)],
    );
  }
  final move = maneuverWords(s);
  final again = immediate && from != null && !s.isOffroad && maneuverWords(from) == move ? ' again' : '';
  if (!s.isOffroad && lanesMatter(s.lanes)) {
    final advice = laneAdvice(s.lanes, spoken: true);
    final using = advice.substring('use '.length);
    final close = d <= nearM || (n.seconds != null && n.seconds! <= nearSeconds);
    if (close) {
      // Said as one breath with the maneuver just made: "Keep left, then immediately, keep left again, using the four left lanes."
      if (immediate) return (text: 'then immediately, $move$again, using $using', lanes: true, shorter: [(text: 'then immediately, $move$again', lanes: false)]);
      return (text: 'then $advice', lanes: true, shorter: [(text: 'then $move', lanes: false)]);
    }
    return (
      text: 'then, in $dist, $move, using $using',
      lanes: true,
      shorter: [(text: 'then $move, using $using', lanes: true), (text: 'then $move', lanes: false)],
    );
  }
  if (immediate) return (text: 'then immediately, $move$again', lanes: false, shorter: const []);
  return (text: 'then, in $dist, $move', lanes: false, shorter: [(text: 'then $move', lanes: false)]);
}

/// A tail ready to say: its words, the maneuver it names, and that maneuver's lanes when the tail speaks them (empty when it does
/// not), so the screens can show them as soon as it is said. [shorter] are the wordings to fall back to (see [tailClause]);
/// [immediate] says the maneuver it names follows within about 150 m, so the two are said as one line and the second has no
/// prompts of its own.
class Tail {
  const Tail({required this.text, required this.nextIndex, this.lanes = const [], this.shorter = const [], this.immediate = false, this.follow});

  /// "then, in 1 mile, keep left".
  final String text;
  final int nextIndex;
  final List<Lane> lanes;
  final List<TailForm> shorter;
  final bool immediate;
  final NamedPrompt? follow;

  NamedPrompt get prompt {
    final f = follow;
    if (f == null || f.ranges.isEmpty) return NamedPrompt.plain(text);
    // The only name in a shortened tail is the explicitly supplied follow leg.
    final at = text.indexOf(f.text);
    return at < 0 ? NamedPrompt.plain(text) : f.wrap(text.substring(0, at), text.substring(at + f.text.length));
  }

  /// The wordings, longest first, as tails of their own: the lanes are shown for a wording only when it speaks them.
  List<Tail> get forms => [
        this,
        for (final f in shorter) Tail(text: f.text, nextIndex: nextIndex, lanes: f.lanes ? lanes : const [], immediate: immediate, follow: follow),
      ];
}
