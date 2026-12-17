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

  test('crossing Main at 1st and 5th does not match the closure between them', () {
    const oakRoute = [
      GeoPoint(-0.001, 0.002), GeoPoint(0.001, 0.002),
      GeoPoint(0.001, 0.006), GeoPoint(-0.001, 0.006),
    ];
    final main = closure('Main Street', const [LL(0, 0.002), LL(0, 0.006)]);
    expect(hazardsOnRoute(oakRoute, [main], now), hasLength(1));
    expect(hazardsOnRoute(oakRoute, [main], now, requireClosureOverlap: true), isEmpty);
  });

  final main = closure('long Main Street closure', const [LL(0, 0.002), LL(0, 0.008)]);
  test('a route joining the closure matches the continuous stretch after the turn', () {
    const joining = [
      GeoPoint(-0.001, 0.005), GeoPoint(0, 0.005), GeoPoint(0, 0.01),
    ];
    final match = hazardsOnRoute(joining, [main], now, requireClosureOverlap: true).single;
    expect(match.atM, closeTo(111, 10));
    expect(match.endM, closeTo(445, 1));
  });

  test('a route leaving the closure matches the continuous stretch before the turn', () {
    const leaving = [
      GeoPoint(0, 0), GeoPoint(0, 0.005), GeoPoint(0.001, 0.005),
    ];
    final match = hazardsOnRoute(leaving, [main], now, requireClosureOverlap: true).single;
    expect(match.atM, closeTo(222, 1));
    expect(match.endM, closeTo(556, 10));
  });

  test('a densely recorded curve offset from the road matches along its arc', () {
    LL point(double radius, double angle) =>
      LL(radius * math.cos(angle) / 111195, radius * math.sin(angle) / 111195);
    final bend = [for (var i = 0; i <= 24; i++) point(120, i * math.pi / 72)];
    final event = closure('offset curve', [
      for (var i = 0; i <= 60; i++) point(108 + math.sin(i * 0.8) * 2, i * math.pi / 180),
    ]);
    final matches = hazardsOnRoute(
      [for (final p in bend) GeoPoint(p.lat, p.lon)], [event], now, requireClosureOverlap: true,
    );
    expect(matches.single.endM - matches.single.atM, closeTo(125, 2));
  });

  test('a small backwards projection at a bend keeps the two arms in one run', () {
    LL point(double east, double north) => LL(north / 111195, east / 111195);
    final bend = [point(-45, 0), point(0, 0), point(0, 45)];
    final event = closure('offset bend', [
      point(-40, 1.41),
      point(-1.4, 1.41), // Projects 1.41 m past the bend.
      point(-0.78, 0.76), // Projects 0.78 m before it.
      point(-0.75, 1),
      point(-0.75, 40),
    ]);
    final match = hazardsOnRoute(
      [for (final p in bend) GeoPoint(p.lat, p.lon)], [event], now, requireClosureOverlap: true,
    ).single;
    expect(match.endM - match.atM, closeTo(80, 1));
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
    const bend = [GeoPoint(0, 0), GeoPoint(0.0001, 0.00015), GeoPoint(0, 0.0003)];
    final event = closure('curve', const [LL(0, 0), LL(0, 0.0003)], heading: Heading.east);
    final match = hazardsOnRoute(bend, [event], now, requireClosureOverlap: true).single;
    expect(match.endM - match.atM, closeTo(40.1, 1));
  });

  test('a short closure does not match endpoints joined by a route excursion', () {
    const excursion = [GeoPoint(0, 0), GeoPoint(0.0005, 0.0001), GeoPoint(0, 0.0003)];
    final event = closure('short chord', const [LL(0, 0), LL(0, 0.0003)], heading: Heading.east);
    expect(hazardsOnRoute(excursion, [event], now, requireClosureOverlap: true), isEmpty);
  });

  test('an S-curve uses the bearing and distance of the matched span', () {
    const bend = [
      GeoPoint(0, 0), GeoPoint(0.0007, 0.0001), GeoPoint(0.0007, 0.0006),
      GeoPoint(-0.0007, 0.0007), GeoPoint(-0.0007, 0.0012), GeoPoint(0, 0.0013),
    ];
    final event = closure('S-curve', [for (final p in bend) LL(p.lat, p.lon)], heading: Heading.east);
    final match = hazardsOnRoute(bend, [event], now, requireClosureOverlap: true).single;
    expect(match.endM - match.atM, closeTo(424.8, 1));
  });

  test('a sparse closure over 30 m off a bend is nearby but not on-route for choices', () {
    const bend = [GeoPoint(0, 0), GeoPoint(0.0007, 0.0001), GeoPoint(0.0007, 0.0006),
      GeoPoint(-0.0007, 0.0007), GeoPoint(-0.0007, 0.0012), GeoPoint(0, 0.0013)];
    // Sparse closures with a middle vertex more than 30 m off a bendy road are deliberately not matched for route choices.
    final event = closure('sparse S-curve', const [LL(0, 0), LL(0, 0.0013)]);
    expect(hazardsOnRoute(bend, [event], now), hasLength(1));
    expect(hazardsOnRoute(bend, [event], now, requireClosureOverlap: true), isEmpty);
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
