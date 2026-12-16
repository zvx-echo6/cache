/// Which stored road events lie on a route (voice guidance, design 3.4, row "Reported closure, crash, work zone"). The events are the
/// ones the app already stores (road_events_state.dart); this only matches them to the route's line, so there is no second reader:
///  - the event's line or point comes within [kHazardBufferM] (30 m) of the route line;
///  - the direction of travel matches the route's there (an event with none given matches);
///  - it is not stale, and the stored copy it came from was fetched at most [kHazardMaxAge] (6 hours) ago;
///  - it has not ended.
library;

import 'dart:math' as math;

import 'package:cache_search/cache_search.dart' show GeoPoint;

import 'road_event.dart';
import 'road_geo.dart';

const double kHazardBufferM = 30;
const Duration kHazardMaxAge = Duration(hours: 6);

/// A road event found on the route: where it starts and ends along it (metres from the route's start, in the direction of travel).
class RouteHazard {
  const RouteHazard({required this.event, required this.atM, required this.endM});
  final RoadEvent event;
  final double atM;
  final double endM;
}

/// The nearest of the four directions to a bearing in degrees (0 is north).
Heading headingOfBearing(double deg) {
  final d = ((deg % 360) + 360) % 360;
  if (d >= 315 || d < 45) return Heading.north;
  if (d < 135) return Heading.east;
  if (d < 225) return Heading.south;
  return Heading.west;
}

double _bearing(LL a, LL b) {
  final y = math.sin((b.lon - a.lon) * math.pi / 180) * math.cos(b.lat * math.pi / 180);
  final x = math.cos(a.lat * math.pi / 180) * math.sin(b.lat * math.pi / 180) - math.sin(a.lat * math.pi / 180) * math.cos(b.lat * math.pi / 180) * math.cos((b.lon - a.lon) * math.pi / 180);
  return math.atan2(y, x) * 180 / math.pi;
}

/// The events of [events] that are on [route], in the order they come along it. [now] is the clock.
List<RouteHazard> hazardsOnRoute(List<GeoPoint> route, List<RoadEvent> events, DateTime now, {bool requireClosureOverlap = false}) {
  if (route.length < 2 || events.isEmpty) return const [];
  final line = [for (final p in route) LL(p.lat, p.lon)];
  final along = List<double>.filled(line.length, 0);
  for (var i = 1; i < line.length; i++) {
    along[i] = along[i - 1] + distanceM(line[i - 1], line[i]);
  }
  final bearings = requireClosureOverlap
      ? [for (var i = 1; i < line.length; i++) _bearing(line[i - 1], line[i])]
      : const <double>[];
  // ~0.0005 degrees is 55 m: a segment farther than that from a sample cannot be within 30 m of it.
  const box = 0.0006;
  final out = <RouteHazard>[];
  for (final e in events) {
    if (e.stale) continue;
    final f = e.fetchedAt;
    if (f == null || now.difference(f) > kHazardMaxAge) continue;
    final end = e.endUnix;
    if (end != null && end * 1000 < now.millisecondsSinceEpoch) continue;
    if (requireClosureOverlap && (e.kind == RoadEventKind.closure || e.fullClosure)) {
      out.addAll(_closureOverlaps(e, line, along, bearings));
      continue;
    }
    double? first, last;
    Heading? heading;
    for (final s in sampleLine(e.geometry, 10)) {
      double best = double.infinity;
      int at = -1;
      for (var i = 1; i < line.length; i++) {
        final a = line[i - 1], b = line[i];
        if (s.lat < math.min(a.lat, b.lat) - box || s.lat > math.max(a.lat, b.lat) + box || s.lon < math.min(a.lon, b.lon) - box * 1.5 || s.lon > math.max(a.lon, b.lon) + box * 1.5) continue;
        final d = pointToSegmentM(s, a, b);
        if (d < best) {
          best = d;
          at = i;
        }
      }
      if (at < 0 || best > kHazardBufferM) continue;
      // The metres along: the segment's start plus how far the sample projects onto it.
      final a = line[at - 1], b = line[at];
      final m = _projectAlong(s, a, b, along[at - 1], along[at]);
      if (first == null || m < first) {
        first = m;
        heading = headingOfBearing(_bearing(a, b));
      }
      if (last == null || m > last) last = m;
    }
    if (first == null || last == null) continue;
    if (e.heading != null && e.heading != heading) continue;
    out.add(RouteHazard(event: e, atM: first, endM: last));
  }
  out.sort((a, b) => a.atM.compareTo(b.atM));
  return out;
}

double _projectAlong(LL sample, LL a, LL b, double start, double end) {
  final segM = end - start;
  if (segM <= 0) return start;
  final da = distanceM(a, sample), db = distanceM(b, sample);
  final t = ((da * da - db * db + segM * segM) / (2 * segM * segM)).clamp(0.0, 1.0);
  return start + segM * t;
}

/// Route choices need continuous overlap. The feed may list the closure's points in either order.
Iterable<RouteHazard> _closureOverlaps(RoadEvent event, List<LL> line, List<double> along, List<double> bearings) sync* {
  const stepM = 10.0;
  const minimumM = 50.0;
  double? first, last;
  var leftM = 0.0, rightM = 0.0;
  (double, double)? match(LL sample, double bearing) {
    var best = kHazardBufferM;
    (double, double)? hit;
    final latPad = kHazardBufferM / 110000;
    final lonPad = latPad / math.max(0.00001, math.cos(sample.lat * math.pi / 180));
    for (var i = 1; i < line.length; i++) {
      final a = line[i - 1], b = line[i];
      if (along[i] <= along[i - 1] ||
          sample.lat < math.min(a.lat, b.lat) - latPad || sample.lat > math.max(a.lat, b.lat) + latPad ||
          sample.lon < math.min(a.lon, b.lon) - lonPad || sample.lon > math.max(a.lon, b.lon) + lonPad) {
        continue;
      }
      final axisDifference = ((bearings[i - 1] - bearing + 90) % 180 - 90).abs();
      if (axisDifference > 30 || (event.heading != null && event.heading != headingOfBearing(bearings[i - 1]))) continue;
      final offset = pointToSegmentM(sample, a, b);
      if (offset > best) continue;
      best = offset;
      final side = (b.lon - a.lon) * (sample.lat - a.lat) - (b.lat - a.lat) * (sample.lon - a.lon);
      hit = (_projectAlong(sample, a, b, along[i - 1], along[i]), side.sign * offset);
    }
    return hit;
  }

  RouteHazard? overlap() {
    final a = first, b = last;
    if (a == null || b == null || (a - b).abs() < minimumM) return null;
    // A shallow crossing can stay inside the buffer for over 50 m while going from one side to the other.
    if (leftM > kHazardBufferM / 2 && rightM > kHazardBufferM / 2) return null;
    return RouteHazard(event: event, atM: math.min(a, b), endM: math.max(a, b));
  }

  for (var i = 1; i < event.geometry.length; i++) {
    final a = event.geometry[i - 1], b = event.geometry[i];
    final n = (distanceM(a, b) / stepM).ceil();
    if (n == 0) continue;
    final bearing = _bearing(a, b);
    for (var j = 0; j <= n; j++) {
      final t = j / n;
      final hit = match(LL(a.lat + (b.lat - a.lat) * t, a.lon + (b.lon - a.lon) * t), bearing);
      final at = hit?.$1;
      // Don't combine samples that jumped onto another pass of the route.
      if (at == null || (last != null && (at - last).abs() > 3 * stepM)) {
        if (overlap() case final run?) yield run;
        first = null;
        leftM = rightM = 0;
      }
      if (hit != null) {
        leftM = math.max(leftM, hit.$2);
        rightM = math.max(rightM, -hit.$2);
      }
      first ??= at;
      last = at;
    }
  }
  if (overlap() case final run?) yield run;
}
