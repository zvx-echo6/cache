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
    final events = [crossStreet, roadBelow, shallow];
    expect(hazardsOnRoute(route, events, now).map((h) => h.event.id), ['intersection', 'overpass', 'shallow crossing']);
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
}
