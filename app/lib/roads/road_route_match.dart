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
      out.addAll(_closureOverlaps(e, line, along));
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

typedef _Projection = ({double atM, double lateralM, double offsetM, int segment});

bool _directionMatches(Heading? heading, double bearing) {
  if (heading == null) return true;
  final cardinal = switch (heading) {
    Heading.north => 0,
    Heading.east => 90,
    Heading.south => 180,
    Heading.west => 270,
  };
  // Feed directions are cardinal. Allow five degrees at either edge for roads near the diagonal.
  return ((bearing - cardinal + 180) % 360 - 180).abs() <= 50.01;
}

/// Find each pass through the closure's area, including those that span stops.
Iterable<RouteHazard> _closureOverlaps(RoadEvent event, List<LL> line, List<double> along) sync* {
  final points = event.geometry;
  final length = lengthM(points);
  final buffer = length == 0 ? 15.0 : kHazardBufferM;
  if (length == 0) {
    for (final hit in _closureProjections(points.first, buffer, line, along)) {
      if (_directionMatches(event.heading, _bearing(line[hit.segment - 1], line[hit.segment]))) {
        yield RouteHazard(event: event, atM: hit.atM, endM: hit.atM);
      }
    }
    return;
  }

  final visits = <List<_Projection>>[];
  for (final point in points) {
    final hits = _closureProjections(point, buffer, line, along).toList();
    if (hits.isEmpty) return;
    visits.add(hits);
  }
  const minimumM = 50.0;
  final requiredM = length < minimumM ? length - math.min(0.5, length * 0.05) : minimumM;
  // The feed can list the points in either direction.
  yield* _matchClosurePasses(event, visits, requiredM, line, along);
  yield* _matchClosurePasses(event, visits.reversed, requiredM, line, along);
}

Iterable<_Projection> _closureProjections(LL point, double buffer, List<LL> line, List<double> along) sync* {
  final latPad = buffer / 110000;
  final lonPad = latPad / math.max(0.00001, math.cos(point.lat * math.pi / 180));
  _Projection? closest;
  for (var i = 1; i < line.length; i++) {
    final a = line[i - 1], b = line[i];
    // A later return to the same point is a separate pass.
    if (closest != null && distanceM(point, a) > buffer) {
      yield closest;
      closest = null;
    }
    if (along[i] <= along[i - 1] ||
        point.lat < math.min(a.lat, b.lat) - latPad || point.lat > math.max(a.lat, b.lat) + latPad ||
        point.lon < math.min(a.lon, b.lon) - lonPad || point.lon > math.max(a.lon, b.lon) + lonPad) {
      continue;
    }
    final offset = pointToSegmentM(point, a, b);
    if (offset > buffer || (closest != null && offset >= closest.offsetM)) continue;
    final side = (b.lon - a.lon) * (point.lat - a.lat) - (b.lat - a.lat) * (point.lon - a.lon);
    closest = (atM: _projectAlong(point, a, b, along[i - 1], along[i]),
      lateralM: side.sign * offset, offsetM: offset, segment: i);
  }
  if (closest != null) yield closest;
}

Iterable<RouteHazard> _matchClosurePasses(RoadEvent event, Iterable<List<_Projection>> visits,
    double requiredM, List<LL> line, List<double> along) sync* {
  final starts = visits.first;
  for (var i = 0; i < starts.length; i++) {
    final start = starts[i];
    final nextPass = i + 1 < starts.length ? starts[i + 1].atM : double.infinity;
    var last = start;
    var furthest = start.atM;
    var left = start.lateralM > kHazardBufferM / 2;
    var right = start.lateralM < -kHazardBufferM / 2;
    var complete = true;
    for (final hits in visits.skip(1)) {
      final hit = hits.where((hit) => hit.atM >= furthest - 2 && hit.atM < nextPass).firstOrNull;
      if (hit == null) {
        complete = false;
        break;
      }
      last = hit;
      furthest = math.max(furthest, hit.atM);
      left |= hit.lateralM > kHazardBufferM / 2;
      right |= hit.lateralM < -kHazardBufferM / 2;
    }
    // A shallow crossing can fit in the corridor while running from one side to the other.
    if (!complete || (left && right) || last.atM - start.atM < requiredM) continue;
    if (event.heading != null && !_directionMatches(event.heading, _spanBearing(start, last, line, along))) continue;
    yield RouteHazard(event: event, atM: start.atM, endM: last.atM);
  }
}

double _spanBearing(_Projection start, _Projection end, List<LL> line, List<double> along) {
  var east = 0.0, north = 0.0;
  for (var i = start.segment; i <= end.segment; i++) {
    final length = math.min(end.atM, along[i]) - math.max(start.atM, along[i - 1]);
    if (length <= 0) continue;
    final rad = _bearing(line[i - 1], line[i]) * math.pi / 180;
    east += length * math.sin(rad);
    north += length * math.cos(rad);
  }
  return math.atan2(east, north) * 180 / math.pi;
}
