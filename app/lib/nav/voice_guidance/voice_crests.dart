/// Crests and dips for the Co-pilot and Rally steps (design 3.3), made from the route elevation profile the app already reads from
/// the offline Terrarium tiles ([ElevationProfile], nav/elevation/): there is no second elevation reader. Every threshold is the
/// design's, and a "start" value to be checked on a drive:
///  - a crest is a high point where the grade changes from +4% or more to -4% or less within 100 m; a dip is the reverse;
///  - a crest is called only when the sight line from a 1.1 m eye to a 0.6 m object over it is shorter than the distance needed to
///    stop from the posted speed (it is "blind");
///  - a dip is called only when it is more than 1.5 m below the line between its edges.
/// The profile is sampled every 40 m and smoothed over 60 m, so small crests are missed and some called crests will be cuttings.
library;

import 'dart:math' as math;

import '../elevation/elevation_profile.dart';
import 'voice_callouts.dart' show kAssumedPostedKph;
import 'voice_note.dart';

const double kCrestGrade = 0.04;
const double kCrestWindowM = 50;
const double kDipDepthM = 1.5;
const double kEyeM = 1.1, kObjectM = 0.6;

/// Distance to stop from [kph]: 2.5 s of reaction and 3.4 m/s^2 of braking.
double stoppingDistanceM(double kph) {
  final v = kph / 3.6;
  return v * 2.5 + v * v / (2 * 3.4);
}

/// The sight distance over a crest where the grade changes by [aPct] percent over a vertical curve [lengthM] long (the standard
/// crest curve formula for the eye and object heights above).
double crestSightM(double aPct, double lengthM) {
  if (aPct <= 0) return double.infinity;
  final k = math.pow(math.sqrt(2 * kEyeM) + math.sqrt(2 * kObjectM), 2).toDouble();
  final s = math.sqrt(100 * k * lengthM / aPct);
  if (s <= lengthM) return s;
  final c = math.pow(math.sqrt(kEyeM) + math.sqrt(kObjectM), 2).toDouble();
  return (lengthM + 200 * c / aPct) / 2;
}

/// The crests and dips of [p] as notes, with their places along the route of [routeM] metres (the profile measures the same line a
/// little differently, so the places are scaled). [postedKphAt] gives the limit at a place along the route.
List<VoiceNote> crestsAndDips(ElevationProfile p, {required double routeM, double Function(double alongM)? postedKphAt}) {
  if (!p.hasData || p.distM.length < 4 || routeM <= 0 || p.totalM <= 0) return const [];
  final scale = routeM / p.totalM;
  final out = <VoiceNote>[];
  // The profile's own samples (before its 60 m smoothing, which would flatten a crest), joined by straight lines: the same tiles, read once.
  double? h(double s) => _rawAt(p, s);
  final end = p.totalM - kCrestWindowM;
  var s = kCrestWindowM;
  // The run of samples that qualify, as the best one of it (the highest for a crest, the deepest for a dip).
  double? runBest;
  double runBestMeasure = 0;
  double runGradeA = 0;
  var runKind = '';
  double lastQualified = -1e9;
  void flush() {
    final at = runBest;
    if (at == null) return;
    final alongM = at * scale;
    final posted = postedKphAt?.call(alongM) ?? kAssumedPostedKph;
    if (runKind == 'crest') {
      final sight = crestSightM(runGradeA, 2 * kCrestWindowM);
      if (sight < stoppingDistanceM(posted)) out.add(_note(VoiceNote.crest, alongM, blind: true));
    } else if (runKind == 'dip' && runBestMeasure > kDipDepthM) {
      out.add(_note(VoiceNote.dip, alongM));
    }
    runBest = null;
    runKind = '';
  }

  while (s <= end) {
    final a = h(s - kCrestWindowM), b = h(s), c = h(s + kCrestWindowM);
    if (a != null && b != null && c != null) {
      final g1 = (b - a) / kCrestWindowM, g2 = (c - b) / kCrestWindowM;
      String? kind;
      double measure = 0;
      if (g1 >= kCrestGrade && g2 <= -kCrestGrade) {
        kind = 'crest';
        measure = b;
      } else if (g1 <= -kCrestGrade && g2 >= kCrestGrade) {
        kind = 'dip';
        measure = (a + c) / 2 - b;
      }
      if (kind != null) {
        if (kind != runKind || s - lastQualified > 30) flush();
        final better = runBest == null || (kind == 'crest' ? measure > runBestMeasure : measure > runBestMeasure);
        if (better) {
          runBest = s;
          runBestMeasure = measure;
          runGradeA = (g1 - g2).abs() * 100;
        }
        runKind = kind;
        lastQualified = s;
      }
    }
    s += 10;
  }
  flush();
  return out;
}

VoiceNote _note(String kind, double alongM, {bool blind = false}) =>
    VoiceNote(id: 'dem:$kind:${alongM.round()}', kind: kind, priority: 3, fromM: alongM - 600, toM: alongM, atM: alongM, blind: blind);

/// The height read from the tiles at [atM] along the profile, linear between samples; null outside it or where a sample has no data.
double? _rawAt(ElevationProfile p, double atM) {
  final d = p.distM, r = p.rawM;
  if (d.isEmpty || atM < d.first || atM > d.last) return null;
  var lo = 0, hi = d.length - 1;
  while (hi - lo > 1) {
    final mid = (lo + hi) >> 1;
    if (d[mid] <= atM) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  final a = r[lo], b = r[hi];
  if (a.isNaN || b.isNaN) return null;
  final t = d[hi] == d[lo] ? 0.0 : (atM - d[lo]) / (d[hi] - d[lo]);
  return a + (b - a) * t;
}
