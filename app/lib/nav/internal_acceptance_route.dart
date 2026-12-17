import 'dart:math' as math;

import 'package:cache_search/cache_search.dart';

import '../roads/road_event.dart';
import '../roads/road_geo.dart';
import 'nav_state.dart';

/// The internal acceptance trigger. Production constructs it only inside the
/// compile-time-gated route preview; tests can set [enabled] explicitly.
class InternalAcceptanceRouteTrigger {
  const InternalAcceptanceRouteTrigger({required this.enabled, this.clock});

  final bool enabled;
  final DateTime Function()? clock;

  Future<void> start(NavState nav) async {
    if (!enabled || !nav.supportsLiveNavigation || nav.route == null || nav.phase != NavPhase.previewing) {
      return;
    }
    final route = nav.route!;
    await nav.start();
    if (!nav.guiding) return;
    final startedAt = (clock ?? DateTime.now)();
    final event = internalAcceptanceClosure(route, startedAt: startedAt);
    if (event == null) return;
    nav.installInternalAcceptanceEvent(event, expiresAt: startedAt.add(const Duration(minutes: 15)));
    nav.requestInternalAcceptanceChoice();
  }
}

/// Builds the synthetic closure centered 2 km along the route, or halfway
/// along a shorter route. The line follows that route for approximately 200 m.
RoadEvent? internalAcceptanceClosure(MapRoute route, {required DateTime startedAt}) {
  final line = route.points;
  if (line.length < 2) return null;
  final cumulative = <double>[0];
  for (var i = 1; i < line.length; i++) {
    cumulative.add(cumulative.last + _distance(line[i - 1], line[i]));
  }
  final length = cumulative.last;
  if (!length.isFinite || length <= 0) return null;
  final center = math.min(2000.0, length / 2);
  final before = math.max(0.0, center - 100);
  final after = math.min(length, center + 100);
  final point = _pointAt(line, cumulative, center);
  final start = _pointAt(line, cumulative, before);
  final end = _pointAt(line, cumulative, after);
  final geometry = <GeoPoint>[
    start,
    for (var i = 0; i < line.length; i++)
      if (cumulative[i] > before && cumulative[i] < after) line[i],
    end,
  ];
  final expiresAt = startedAt.add(const Duration(minutes: 15));
  final epoch = startedAt.millisecondsSinceEpoch ~/ 1000;
  return RoadEvent(
    id: 'test-closure-$epoch',
    source: RoadEventSource.event511,
    sourceId: 'internal-acceptance',
    kind: RoadEventKind.closure,
    road: 'Test closure',
    line: [for (final p in geometry) LL(p.lat, p.lon)],
    point: LL(point.lat, point.lon),
    fullClosure: true,
    startUnix: epoch,
    endUnix: expiresAt.millisecondsSinceEpoch ~/ 1000,
    fields: const {'Title': 'Test closure'},
    fetchedAt: startedAt,
    credit: 'Internal acceptance test',
  );
}

GeoPoint _pointAt(List<GeoPoint> points, List<double> cumulative, double along) {
  for (var i = 1; i < points.length; i++) {
    if (along <= cumulative[i]) {
      final segment = cumulative[i] - cumulative[i - 1];
      final fraction = segment <= 0 ? 0.0 : (along - cumulative[i - 1]) / segment;
      return GeoPoint(
        points[i - 1].lat + (points[i].lat - points[i - 1].lat) * fraction,
        points[i - 1].lon + (points[i].lon - points[i - 1].lon) * fraction,
      );
    }
  }
  return points.last;
}

double _distance(GeoPoint a, GeoPoint b) {
  const radius = 6371008.8;
  final lat1 = a.lat * math.pi / 180;
  final lat2 = b.lat * math.pi / 180;
  final dLat = lat2 - lat1;
  final dLon = (b.lon - a.lon) * math.pi / 180;
  final h = math.pow(math.sin(dLat / 2), 2) + math.cos(lat1) * math.cos(lat2) * math.pow(math.sin(dLon / 2), 2);
  return radius * 2 * math.asin(math.sqrt(h));
}
