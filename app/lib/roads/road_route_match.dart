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
List<RouteHazard> hazardsOnRoute(List<GeoPoint> route, List<RoadEvent> events, DateTime now) {
  if (route.length < 2 || events.isEmpty) return const [];
  final line = [for (final p in route) LL(p.lat, p.lon)];
  final along = List<double>.filled(line.length, 0);
  for (var i = 1; i < line.length; i++) {
    along[i] = along[i - 1] + distanceM(line[i - 1], line[i]);
  }
  // ~0.0005 degrees is 55 m: a segment farther than that from a sample cannot be within 30 m of it.
  const box = 0.0006;
  final out = <RouteHazard>[];
  for (final e in events) {
    if (e.stale) continue;
    final f = e.fetchedAt;
    if (f == null || now.difference(f) > kHazardMaxAge) continue;
    final end = e.endUnix;
    if (end != null && end * 1000 < now.millisecondsSinceEpoch) continue;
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
      final segM = along[at] - along[at - 1];
      final da = distanceM(a, s), db = distanceM(b, s);
      final t = segM <= 0 ? 0.0 : ((da * da - db * db + segM * segM) / (2 * segM * segM)).clamp(0.0, 1.0);
      final m = along[at - 1] + segM * t;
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
