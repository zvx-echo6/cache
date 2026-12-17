import 'dart:convert';

import 'package:cache/nav/nav_geojson.dart';
import 'package:cache/nav/overview/route_overview.dart';
import 'package:cache/nav/overview/route_snapshotter.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';

void main() {
  test('off the web the whole-route picture is the native snapshotter\'s, as before', () {
    expect(platformRouteSnapshotter(), isA<ChannelRouteSnapshotter>());
  });

  test('the whole-route style and bounds include the comparison, then revert to the active line', () {
    final active = choiceRoute(), candidate = choiceRoute(detour: true);
    const style = '{"sources":{},"layers":[]}';
    List features(List<MapRoute> candidates) {
      final json = jsonDecode(overviewStyleJson(style, active, candidates: candidates));
      return json['sources']['cache-route']['data']['features'] as List;
    }
    expect(features([candidate]).map((f) => f['properties']['alt']), unorderedEquals([false, true]));
    expect(features([]).map((f) => f['properties']['alt']), [false]);
    expect(routeComparisonBounds(active, [candidate]), candidate.bounds);
    expect(routeComparisonBounds(active, []), active.bounds);
  });
}
