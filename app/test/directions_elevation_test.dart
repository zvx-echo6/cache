import 'package:cache/maps/layers/layer_def.dart';
import 'package:cache/regions/directions_elevation.dart';
import 'package:cache/regions/region_catalogue.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/test_layer_engine.dart';

const _region = RegionRecord(id: 'valley', name: 'Valley', kind: 'region', bbox: [-114.1, 42.1, -114, 42.2]);
const _other = RegionRecord(id: 'town', name: 'Town', kind: 'region', bbox: [-114.06, 42.1, -114, 42.15]);

Map<String, dynamic> heights(String id, int maxZoom) => {
  'id': id, 'title': 'Height grid', 'kind': 'elevation',
  'source': {'maxzoom': maxZoom, 'encoding': 'terrarium'},
  'update': {'version': 'v1'},
};

void main() {
  test('the height part uses the profile source, zoom and region outline, and restores its owned area', () async {
    final engine = TestLayerEngine(published: [heights('local-heights', 9)])..autoFinish = false;
    await engine.start();
    final heightsPart = DirectionsElevation(engine);
    expect(heightsPart.version, 'local-heights/9/v1');
    const outline = [[[-114.1, 42.1], [-114.0, 42.1], [-114.0, 42.2], [-114.1, 42.1]]];
    final estimate = await heightsPart.plan(_region, outline: outline);
    expect(estimate?.maxZoom, 9);
    final owned = (await heightsPart.ensure(_region, previousId: null, refresh: false, anyway: false, outline: outline))!;
    expect(engine.outlineOf[owned.label]?['local-heights'], outline);
    expect(owned.minZoom, owned.maxZoom);
    expect(owned.minZoom, 9);
    expect(DirectionsElevation.owns(owned), isTrue);
    expect(await heightsPart.ensure(_other, previousId: null, refresh: false, anyway: false), isNull);
    engine.finishAll();
    // The app quit after the engine created its receipt and before the region saved its area ID.
    final restored = DirectionsElevation(engine);
    final reused = await restored.ensure(_region, previousId: null, refresh: false, anyway: false);
    expect(reused?.id, owned.id);
    expect(engine.updatedAreas, isEmpty);
    expect(engine.allAreas, hasLength(1));
  });

  test('map and off-road areas keep their own ownership, while only the directions area receives updates', () async {
    final engine = TestLayerEngine(published: [heights('elevation', 15)])..autoFinish = false;
    await engine.start();
    final part = DirectionsElevation(engine);
    final other = await engine.download('elevation', _region.bounds!, label: 'Off-road terrain', zoom: 12);
    expect(await part.ensure(_region, previousId: other.id, refresh: false, anyway: false), isNull);
    engine.finishAll();
    final owned = (await part.ensure(_region, previousId: other.id, refresh: false, anyway: false))!;
    expect(owned.id, isNot(other.id));
    expect(owned.maxZoom, 12);
    engine.finishAll();
    await part.ensure(_region, previousId: owned.id, refresh: true, anyway: false);
    expect(engine.updatedAreas, isEmpty, reason: 'the installed directions receipt already matches v1');
    engine.publishedVersions['elevation'] = 'v2';
    await part.ensure(_region, previousId: owned.id, refresh: true, anyway: false);
    expect(engine.updatedAreas, [owned.id]);
    expect(other.phase, AreaPhase.done);
    engine.finishAll();
    expect(engine.installedVersion(owned), 'v2');
    expect(engine.installedVersion(other), 'v1');
    // Older installations can have complete tiles without a version receipt.
    engine.installedVersions.remove(owned.id);
    await part.ensure(_region, previousId: owned.id, refresh: true, anyway: false);
    expect(engine.updatedAreas, [owned.id, owned.id]);
    engine.finishAll();
    await engine.delete(owned.id);
    expect(engine.areasOf('elevation').single.id, other.id);
  });
}
