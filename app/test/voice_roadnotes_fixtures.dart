import 'package:cache/nav/units.dart';
import 'package:cache/nav/voice_guidance/voice_level.dart';
import 'package:cache/nav/voice_guidance/voice_note.dart';
import 'package:cache/nav/voice_guidance/voice_scheduler.dart';

/// The canned notes of the real 10 minutes of ID-21 in the design (Voice guidance design, 3A.6 and 4.1): km 13.4 to 23.54 over
/// Mores Creek Summit, posted 45 mph (72 kph) until km 16.76 and 35 mph (56 kph) after. The route here starts at km 13.4. Each curve
/// is (km, direction, Rally number, hairpin, minimum radius m, length m, tightens, opens); the radii (the 50 m window's, as the design's
/// Co-pilot table has them; the Rally number is the core's, from the finer radius where an arc is short) and lengths follow the design. The bends under 20 degrees are in, as the design has them: not called.
typedef Curve = (double, String, int, bool, double, double, bool, bool);

const double kStartKm = 13.1;

const List<Curve> id21Curves = [
  (13.44, 'left', 5, false, 133, 210, false, false),
  (13.67, 'right', 3, false, 65, 124, false, false),
  (13.805, 'left', 2, false, 44, 97, false, false),
  (13.912, 'right', 4, false, 80, 81, false, true),
  (14.37, 'right', 5, false, 150, 29, false, false),
  (15.45, 'left', 5, false, 150, 47, false, false),
  (15.67, 'right', 5, false, 142, 99, true, false),
  (15.92, 'left', 5, false, 130, 210, false, true),
  (16.14, 'right', 5, false, 150, 120, false, false),
  (16.37, 'left', 3, false, 99, 70, true, false),
  (16.48, 'right', 4, false, 98, 60, false, false),
  (16.64, 'left', 5, false, 145, 100, false, true),
  (17.02, 'left', 0, true, 41, 135, true, false),
  (17.24, 'right', 0, true, 37, 144, true, false),
  (17.49, 'left', 5, false, 166, 100, true, false),
  (17.72, 'right', 5, false, 160, 50, false, false),
  (17.88, 'left', 4, false, 93, 70, true, false),
  (18.00, 'left', 5, false, 166, 48, false, false),
  (18.24, 'left', 0, true, 41, 135, false, true),
  (18.49, 'right', 3, false, 60, 62, false, true),
  (18.73, 'left', 5, false, 150, 31, false, false),
  (18.79, 'right', 0, true, 36, 128, true, false),
  (19.00, 'left', 3, false, 52, 260, true, false),
  (19.48, 'right', 5, false, 150, 28, false, false),
  (19.56, 'right', 3, false, 69, 52, false, true),
  (19.68, 'left', 4, false, 85, 70, false, true),
  (19.87, 'left', 3, false, 81, 55, false, true),
  (20.09, 'left', 3, false, 85, 60, true, false),
  (20.38, 'right', 0, true, 31, 90, true, false),
  (20.58, 'left', 5, false, 150, 29, false, false),
  (20.72, 'left', 3, false, 67, 92, true, false),
  (21.24, 'right', 5, false, 150, 47, false, false),
  (21.36, 'right', 3, false, 79, 80, true, false),
  (21.54, 'left', 4, false, 94, 70, true, false),
  (21.76, 'right', 5, false, 150, 39, false, false),
  (21.87, 'left', 5, false, 139, 90, true, false),
  (22.02, 'left', 3, false, 85, 50, false, false),
  (22.09, 'right', 2, false, 39, 63, false, false),
  (22.22, 'left', 3, false, 73, 70, false, true),
  (22.62, 'left', 4, false, 116, 80, false, false),
  (22.82, 'right', 0, true, 44, 163, false, false),
  (23.22, 'right', 4, false, 101, 80, false, false),
  (23.31, 'left', 0, true, 37, 116, false, false),
  (23.50, 'right', 4, false, 88, 70, false, false),
];

double routeM(double km) => (km - kStartKm) * 1000;

/// The curve notes as the core writes them (INTERFACE-2): `into_next` when the next curve starts within 100 m.
List<Map<String, dynamic>> id21CurveJson() {
  final out = <Map<String, dynamic>>[];
  for (var i = 0; i < id21Curves.length; i++) {
    final c = id21Curves[i];
    final at = routeM(c.$1);
    final next = i + 1 < id21Curves.length ? routeM(id21Curves[i + 1].$1) : null;
    final gap = next == null ? null : next - (at + c.$6);
    out.add({
      'id': 'cv:$i',
      'kind': 'curve',
      'priority': 3,
      'from_m': at - 1500,
      'to_m': at,
      'at_m': at,
      'direction': c.$2,
      'radius_m': c.$5,
      'min_radius_m': c.$5,
      'length_m': c.$6,
      'hairpin': c.$4,
      'tightens': c.$7,
      'opens': c.$8,
      'rally': c.$3,
      'into_next': gap != null && gap < 100,
      'gap_to_next_m': gap,
      'over_crest': false,
      'angle_deg': c.$6 / c.$5 * 180 / 3.141592653589793,
      'limit_kph': at < routeM(16.76) ? 72 : 56,
      'limit_posted': true,
    });
  }
  return out;
}

/// The whole stretch's notes: the curves, the speed-limit drop at km 16.76, the hairpin section and the pass.
List<VoiceNote> id21Notes({bool curves = true}) {
  final firstHairpin = routeM(17.02), lastEnd = routeM(23.50) + 70;
  final json = <Map<String, dynamic>>[
    if (curves) ...id21CurveJson(),
    {'id': 'sd:1', 'kind': 'speed_drop', 'priority': 4, 'from_m': routeM(16.76) - 1500, 'to_m': routeM(16.76), 'at_m': routeM(16.76), 'from_kph': 72, 'to_kph': 56},
    {'id': 'sec:1', 'kind': 'section', 'priority': 3, 'from_m': firstHairpin - 3000, 'to_m': firstHairpin, 'subtype': 'hairpins', 'at_m': firstHairpin, 'end_m': lastEnd, 'count': 7},
    {'id': 'sc:1', 'kind': 'scenery', 'priority': 6, 'from_m': routeM(21.65) - 1500, 'to_m': routeM(21.65), 'subtype': 'pass', 'at_m': routeM(21.65), 'name': 'Mores Creek Summit', 'elevation_m': 1864, 'side': null, 'place_id': 'pl:mcs'},
  ];
  return [for (final j in json) VoiceNote.tryParse(j)!];
}

/// The speed at [alongM] on the stretch: 45 mph then 35 mph.
double id21Speed(double alongM) => alongM < routeM(16.76) ? 20.1 : 15.6;

/// Drives the route second by second from [fromM] to [toM] and gives each extra line with the second it was said at.
List<(int, String)> driveExtras(
  VoiceScheduler v, {
  required Fmt fmt,
  double fromM = 0,
  double toM = 10440,
  double Function(double)? speedAt,
  int startSecond = 0,
  double? Function(double alongM, double speed)? secondsToTurn,
}) {
  final out = <(int, String)>[];
  var along = fromM;
  var t = startSecond;
  final t0 = DateTime(2026, 12, 12, 12);
  while (along <= toM) {
    final speed = (speedAt ?? id21Speed)(along);
    final now = t0.add(Duration(seconds: t));
    final cands = v.calloutsFor(fmt: fmt, alongM: along, speedMps: speed);
    final line = v.nextExtra(cands, now: now, alongM: along, secondsToTurnPrompt: secondsToTurn?.call(along, speed));
    if (line != null) out.add((t, line));
    along += speed;
    t++;
  }
  return out;
}

VoiceScheduler schedulerFor(VoiceLevel level, List<VoiceNote> notes, {VoiceTravelGroup group = VoiceTravelGroup.road}) {
  final v = VoiceScheduler(level: level)
    ..group = group
    ..setNotes(notes);
  return v;
}

/// Seconds a line takes (the scheduler's own estimate).
double spokenS(String text) => estimateSpoken(text).inMilliseconds / 1000;
