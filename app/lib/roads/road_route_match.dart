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
const double _closureSampleStepM = 10;
const double _minimumClosureOverlapM = 50;
const double _alongBearingDeg = 50;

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
  return _bearingDifference(bearing, cardinal.toDouble()) <= 50.01;
}

double _bearingDifference(double a, double b) => ((a - b + 180) % 360 - 180).abs();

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

  final visits = [
    for (final (point, alongM) in _sampleClosure(points))
      (point: point, alongM: alongM,
        projections: _closureProjections(point, buffer, line, along).toList()),
  ];
  // The feed can list the points in either direction.
  yield* _matchClosurePasses(event, visits, length, line, along);
  yield* _matchClosurePasses(event, visits.reversed, length, line, along);
}

/// Include the feed's vertices so sampling carries the closure's direction around bends.
Iterable<(LL, double)> _sampleClosure(List<LL> points) sync* {
  var alongM = 0.0;
  yield (points.first, alongM);
  for (var i = 1; i < points.length; i++) {
    final a = points[i - 1], b = points[i];
    final length = distanceM(a, b);
    final steps = (length / _closureSampleStepM).ceil();
    for (var step = 1; step <= steps; step++) {
      final t = step / steps;
      final point = step == steps ? b : LL(a.lat + (b.lat - a.lat) * t, a.lon + (b.lon - a.lon) * t);
      yield (point, alongM + length * t);
    }
    alongM += length;
  }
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

typedef _ClosureSample = ({LL point, double alongM, List<_Projection> projections});

class _ClosureRun {
  _ClosureRun(this.start, this.startM) : last = start, furthest = start, lastM = startM {
    extend(start, startM);
  }

  final _Projection start;
  final double startM;
  _Projection last;
  _Projection furthest;
  double lastM;
  bool left = false, right = false;

  void extend(_Projection hit, double sampleM) {
    last = hit;
    if (hit.atM > furthest.atM) furthest = hit;
    lastM = sampleM;
    left |= hit.lateralM > kHazardBufferM / 2;
    right |= hit.lateralM < -kHazardBufferM / 2;
  }
}

Iterable<RouteHazard> _matchClosurePasses(RoadEvent event, Iterable<_ClosureSample> visits,
    double length, List<LL> line, List<double> along) sync* {
  RouteHazard? match(_ClosureRun run) {
    // A shallow crossing can fit in the corridor while running from one side to the other.
    if (run.left && run.right) return null;
    final requiredM = math.min(length, _minimumClosureOverlapM);
    if ((run.lastM - run.startM).abs() < requiredM) return null;
    final routeM = run.furthest.atM - run.start.atM;
    final shortfallM = length < _minimumClosureOverlapM ? math.min(0.5, length * 0.05) : 0;
    if (routeM < requiredM - shortfallM) return null;
    if (event.heading != null && !_directionMatches(event.heading, _spanBearing(run.start, run.furthest, line, along))) return null;
    return RouteHazard(event: event, atM: run.start.atM, endM: run.furthest.atM);
  }

  var active = <_ClosureRun>[];
  _ClosureSample? previous;
  for (final sample in visits) {
    final prior = previous;
    final next = <_ClosureRun>[];
    for (final hit in sample.projections) {
      _ClosureRun? best;
      if (prior != null) {
        final spacing = (sample.alongM - prior.alongM).abs();
        var bestError = double.infinity;
        for (final run in active) {
          final error = (hit.atM - run.last.atM - spacing).abs();
          if (error < bestError && _followsClosure(run, hit, prior.point, sample.point, spacing, line, along)) {
            best = run;
            bestError = error;
          }
        }
      }
      if (best == null) {
        next.add(_ClosureRun(hit, sample.alongM));
      } else {
        active.remove(best);
        best.extend(hit, sample.alongM);
        next.add(best);
      }
    }
    // Evaluate the maximal run when it can no longer extend. A later visit to the road starts a fresh run.
    for (final run in active) {
      final hazard = match(run);
      if (hazard != null) yield hazard;
    }
    active = next;
    previous = sample;
  }
  for (final run in active) {
    final hazard = match(run);
    if (hazard != null) yield hazard;
  }
}

bool _followsClosure(_ClosureRun run, _Projection hit, LL from, LL to, double spacing,
    List<LL> line, List<double> along) {
  final jitter = 2 + spacing * 0.3;
  final advance = hit.atM - run.last.atM;
  if (hit.atM < run.furthest.atM - jitter || advance > spacing + 2 * kHazardBufferM) return false;
  final bearing = _bearing(from, to);
  if (advance <= jitter) {
    final a = run.last.segment, b = hit.segment;
    return _bearingDifference(bearing, _bearing(line[a - 1], line[a])) <= _alongBearingDeg ||
        _bearingDifference(bearing, _bearing(line[b - 1], line[b])) <= _alongBearingDeg;
  }
  // Two samples can be near a bend even when the route between their projections leaves the closure.
  for (var i = run.last.segment; i < hit.segment; i++) {
    if (pointToSegmentM(line[i], from, to) > kHazardBufferM) return false;
  }
  return _bearingDifference(bearing, _spanBearing(run.last, hit, line, along)) <= _alongBearingDeg;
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
