import 'package:flutter_test/flutter_test.dart';

import 'weather_state_test.dart' show Harness, row;

void main() {
  test('a custom place rule can identify a non-weather feed from the closed-tab plan', () async {
    final h = await Harness.create(browser: true);
    addTearDown(h.dispose);
    await h.weather.setRowOn(row('Earthquakes'), true);
    await h.weather.publishPlan();
    final sources = (h.plans.last['sources'] as List).cast<Map>();
    expect(sources.firstWhere((s) => s['id'] == 'usgs-quakes-near')['category'], 'earthquakes');
  });
}
