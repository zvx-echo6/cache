import 'dart:math' as math;

import 'package:cache/roads/road_event.dart';
import 'package:cache/roads/road_geo.dart';
import 'package:cache/roads/road_route_match.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 16);
  const route = [GeoPoint(0, 0), GeoPoint(0, 0.01)];

  RoadEvent closure(String id, List<LL> line, {Heading? heading}) => RoadEvent(
    id: id,
    source: RoadEventSource.event511,
    sourceId: 'test',
    kind: RoadEventKind.closure,
    road: 'Test road',
    fullClosure: true,
    line: line,
    point: line.first,
    heading: heading,
    fetchedAt: now,
  );

  test('intersections and grade-separated crossings can still warn without matching a detour', () {
    final crossStreet = closure('intersection', const [LL(-0.001, 0.004), LL(0.001, 0.004)]);
    final roadBelow = closure('overpass', const [LL(-0.0006, 0.0054), LL(0.0006, 0.0066)]);
    final shallow = closure('shallow crossing', const [LL(-0.0005, 0.0068), LL(0.0005, 0.0092)]);
    final withinBuffer = closure('shallow crossing within buffer', const [LL(-0.00019, 0.002), LL(0.00019, 0.003)]);
    final events = [crossStreet, roadBelow, shallow, withinBuffer];
    expect(hazardsOnRoute(route, events, now).map((h) => h.event.id),
      ['shallow crossing within buffer', 'intersection', 'overpass', 'shallow crossing']);
    expect(hazardsOnRoute(route, events, now, requireClosureOverlap: true), isEmpty);
  });

  test('a continuous stretch within 30 m matches even with reversed geometry', () {
    const line = [LL(0.00015, 0.006), LL(0.00015, 0.005)];
    final withTraffic = closure('east', line, heading: Heading.east);
    final againstTraffic = closure('west', line, heading: Heading.west);
    final matches = hazardsOnRoute(route, [withTraffic, againstTraffic], now, requireClosureOverlap: true);
    expect(matches.single.event, same(withTraffic));
    expect(matches.single.endM - matches.single.atM, closeTo(111, 1));
  });

  test('two brief contacts separated by a gap cannot add up to an overlap', () {
    final event = closure('gap', const [
      LL(0, 0.002), LL(0, 0.00228), LL(0.001, 0.00228),
      LL(0.001, 0.006), LL(0, 0.006), LL(0, 0.00628),
    ]);
    expect(hazardsOnRoute(route, [event], now, requireClosureOverlap: true), isEmpty);
  });

  test('a point closure matches within 15 m with the direction of travel', () {
    final onRoute = closure('road point', const [LL(0.0001, 0.004)], heading: Heading.east);
    final crossing = closure('crossing street', const [LL(0.0002, 0.004)]);
    final across = closure('crossing direction', const [LL(0.00002, 0.004)], heading: Heading.north);
    final matches = hazardsOnRoute(route, [onRoute, crossing, across], now, requireClosureOverlap: true);
    expect(matches.single.event, same(onRoute));
    expect(matches.single.atM, closeTo(445, 1));
    expect(matches.single.endM, matches.single.atM);
  });

  test('a Northbound closure at 50 degrees matches the route span', () {
    final angle = 50 * math.pi / 180;
    final end = LL(math.cos(angle) * 0.001, math.sin(angle) * 0.001);
    final diagonal = [const GeoPoint(0, 0), GeoPoint(end.lat, end.lon)];
    final north = closure('northbound', [const LL(0, 0), end], heading: Heading.north);
    final south = closure('southbound', [const LL(0, 0), end], heading: Heading.south);
    expect(hazardsOnRoute(diagonal, [north, south], now, requireClosureOverlap: true).single.event, same(north));
  });

  test('a sparse two-point closure follows a curve whose endpoint chord is shorter than 50 m', () {
    const bend = [GeoPoint(0, 0), GeoPoint(0.0005, 0.0001), GeoPoint(0, 0.0003)];
    final event = closure('curve', const [LL(0, 0), LL(0, 0.0003)], heading: Heading.east);
    final match = hazardsOnRoute(bend, [event], now, requireClosureOverlap: true).single;
    expect(match.endM - match.atM, closeTo(116.6, 1));
  });

  test('an S-curve uses the bearing and distance of the matched span', () {
    const bend = [
      GeoPoint(0, 0), GeoPoint(0.0007, 0.0001), GeoPoint(0.0007, 0.0006),
      GeoPoint(-0.0007, 0.0007), GeoPoint(-0.0007, 0.0012), GeoPoint(0, 0.0013),
    ];
    final event = closure('S-curve', const [LL(0, 0), LL(0.0007, 0.0006), LL(0, 0.0013)], heading: Heading.east);
    final match = hazardsOnRoute(bend, [event], now, requireClosureOverlap: true).single;
    expect(match.endM - match.atM, closeTo(424.8, 1));
  });

  test('a 30 m bridge matches along its full span and an oblique short closure does not', () {
    final bridge = closure('bridge', const [LL(0.00003, 0.004), LL(0.00003, 0.00427)]);
    final oblique = closure('short crossing', const [LL(-0.0001, 0.0049), LL(0.0001, 0.0051)]);
    final match = hazardsOnRoute(route, [bridge, oblique], now, requireClosureOverlap: true).single;
    expect(match.event, same(bridge));
    expect(match.endM - match.atM, closeTo(30, 0.1));
  });

  test('passing the same closure multiple times keeps each occurrence in route order', () {
    const repeated = [GeoPoint(0, 0), GeoPoint(0, 0.01), GeoPoint(0, 0), GeoPoint(0, 0.01)];
    final event = closure('repeated', const [LL(0, 0.004), LL(0, 0.005)], heading: Heading.east);
    final matches = hazardsOnRoute(repeated, [event], now, requireClosureOverlap: true);
    expect(matches, hasLength(2));
    expect(matches.first.atM, closeTo(445, 1));
    expect(matches.last.atM, closeTo(2669, 1));
  });
}
