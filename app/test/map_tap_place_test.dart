// Link fixes, batch 3: a tap on a place, a town, a point of interest or a named feature on the phone's map opens its card. The
// choice is a pure function (map_tap.dart); the Maps screen asks the map what is under the tap and opens what it chooses. Every name
// and place here is made up.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:cache/groups/groups_map_state.dart';
import 'package:cache/location/location_service.dart';
import 'package:cache/maps/map_tap.dart';
import 'package:cache/regions/area_lookup.dart';
import 'package:cache/regions/region_catalogue.dart';
import 'package:cache/maps/maps_state.dart';
import 'package:cache/maps/style/style_generator.dart';
import 'package:cache/maps/user_layers.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/notebook/notebook_model.dart';
import 'package:cache/notebook/notebook_state.dart';
import 'package:cache/screens/maps_screen.dart';
import 'package:cache/theme.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

import 'location_service_test.dart' show FakeSource;
import 'navigation_camera_test.dart' show CameraController, NoSurface;
import 'support/drive_rig.dart';
import 'support/groups_rig.dart';
import 'support/notebook_fake.dart';
import 'support/test_layer_engine.dart';

// ---- the pure choice ------------------------------------------------------------------------------------------------------

TapFeature _f(TapSource source, TapTier tier, {String? name, String kind = '', double lat = 42.5, double lon = -113.5, String? notebookId}) =>
    TapFeature(source: source, tier: tier, name: name, kind: kind, lat: lat, lon: lon, notebookId: notebookId);

extension on TapFeature {
  TapFeature poiCopy({String rawKind = ''}) => TapFeature(source: source, tier: tier, name: name, kind: kind, lat: lat, lon: lon, poi: true, rawKind: rawKind);
}

MapPlace _place(String id, String name, double lat, double lon, {String type = 'place', String kind = 'Village'}) =>
    MapPlace(id: id, type: type, name: name, kind: kind, lat: lat, lon: lon, matched: 'name');

/// One GeoJSON feature as the map's query gives it.
Map<String, dynamic> _raw(String type, Object coords, Map<String, dynamic> props) => {
      'type': 'Feature',
      'geometry': {'type': type, 'coordinates': coords},
      'properties': props,
    };

const Map<String, dynamic> _trailDef = {
  'id': 'test-trails',
  'title': 'Test trails',
  'kind': 'vector',
  'default_on': true,
  'source': {'type': 'pmtiles', 'url': '', 'minzoom': 0, 'maxzoom': 14, 'tile_format': 'mvt'},
  'offline': {'allowed': true},
  'style_hints': {
    'role': 'trails',
    'layers': [
      {'name': 'trails', 'attributes': ['TRAIL_NAME', 'TRAIL_TYPE']},
    ],
  },
};

void _pureTests() {
  group('what a tap chooses', () {
    test('a label first, then a line, then an area; an imported file\'s line before an overlay\'s', () {
      final area = _f(TapSource.overlay, TapTier.area, name: 'Brackwillow Unit', kind: 'Test lands');
      final overlayLine = _f(TapSource.overlay, TapTier.line, name: 'Hollow Fern Trail', kind: 'Test trails');
      final importedLine = _f(TapSource.imported, TapTier.line, name: 'Ridge loop', kind: 'Test book', notebookId: 'nb-1');
      final label = _f(TapSource.basemap, TapTier.label, name: 'Quillmoor');
      expect(pickTapFeature([area, overlayLine, importedLine, label]), same(label));
      expect(pickTapFeature([area, overlayLine, importedLine]), same(importedLine));
      expect(pickTapFeature([area, overlayLine]), same(overlayLine));
      expect(pickTapFeature([area]), same(area));
      expect(pickTapFeature(const []), isNull);
    });

    test('an area under a label: the label opens', () {
      final area = _f(TapSource.imported, TapTier.area, name: 'Camp area', kind: 'Test book', notebookId: 'nb-1');
      final label = _f(TapSource.basemap, TapTier.label, name: 'Larkspur Flats', lat: 42.51, lon: -113.51);
      final c = chooseMapTap([area, label])!;
      expect(c.place.name, 'Larkspur Flats');
      expect(c.notebookId, isNull);
    });

    test('within a kind, a named feature comes before one without a name', () {
      final unnamed = _f(TapSource.imported, TapTier.line, kind: 'Test book');
      final named = _f(TapSource.overlay, TapTier.line, name: 'Hollow Fern Trail', kind: 'Test trails');
      expect(pickTapFeature([unnamed, named]), same(named));
    });

    test('a label is matched to the places data by its name and its point: the nearest of that name within reach', () {
      final label = _f(TapSource.basemap, TapTier.label, name: 'Quillmoor', lat: 42.5, lon: -113.5);
      final near = _place('town:test:q1', 'Quillmoor', 42.5005, -113.5005);
      final farther = _place('place:test:q2', 'quillmoor', 42.502, -113.5);
      final faraway = _place('town:test:q3', 'Quillmoor', 43.5, -112.0);
      final other = _place('town:test:q4', 'Quillmoor Junction', 42.5, -113.5);
      final category = _place('category:test:q5', 'Quillmoor', 42.5, -113.5, type: 'category');
      expect(matchLabelPlace(label, [faraway, other, category, farther, near], reachM: 500)?.id, 'town:test:q1');
      // Letter case and spacing aside, the same name.
      expect(matchLabelPlace(label, [farther], reachM: 500)?.id, 'place:test:q2');
      expect(matchLabelPlace(label, [faraway, other, category], reachM: 500), isNull);
      expect(matchLabelPlace(label, [farther], reachM: 50), isNull, reason: 'out of reach');
    });

    test('a matched label opens that place, as a search result does', () {
      final label = _f(TapSource.basemap, TapTier.label, name: 'Quillmoor', lat: 42.5, lon: -113.5);
      final town = _place('town:test:q1', 'Quillmoor', 42.5001, -113.5001);
      final c = chooseMapTap([label], candidates: [town], reachM: 500)!;
      expect(c.place, same(town));
    });

    test('a chip opens the place it is linked to and is never matched by name and distance; no link is the no-details card', () {
      final chip = _f(TapSource.basemap, TapTier.label, name: 'Shoshone Falls', kind: 'Landmark', lat: 42.596, lon: -114.402).poiCopy(rawKind: 'attraction');
      final attraction = _place('place:osm:n1671534021', 'Shoshone Falls', 42.596, -114.402, kind: 'Attraction');
      final park = _place('place:osm:w121853382', 'Shoshone Falls', 42.5933, -114.4003, kind: 'Park');
      // The park is a same-named place 300 m away: the old name-and-distance match could pick it. A chip uses only its link.
      expect(chooseMapTap([chip], candidates: [park], reachM: 500)!.place.matched, kPoiMatched, reason: 'candidates are not looked at for a chip');
      expect(chooseMapTap([chip], candidates: [park], linked: attraction, reachM: 500)!.place, same(attraction));
      expect(chooseMapTap([chip])!.place.id, startsWith('loc:'));
    });

    test('places data from before the links (old build): a chip is matched by name and distance, as a label is (transition fallback)', () {
      final chip = _f(TapSource.basemap, TapTier.label, name: 'Shoshone Falls', kind: 'Park', lat: 42.5933, lon: -114.4003).poiCopy(rawKind: 'park');
      final park = _place('place:osm:w121853382', 'Shoshone Falls', 42.5933, -114.4003, kind: 'Park');
      expect(chooseMapTap([chip], candidates: [park], linksPresent: false, reachM: 500)!.place, same(park));
      expect(chooseMapTap([chip], candidates: [park], linksPresent: true, reachM: 500)!.place.matched, kPoiMatched, reason: 'new data: links only');
    });

    test('no match: the label\'s name at its point, so Directions go there', () {
      final label = _f(TapSource.basemap, TapTier.label, name: 'Larkspur Flats', lat: 42.51, lon: -113.52);
      final c = chooseMapTap([label], candidates: [_place('town:test:x', 'Elsewhere', 42.51, -113.52)])!;
      expect(c.place.name, 'Larkspur Flats');
      expect(c.place.kind, '');
      expect(c.place.id, 'loc:42.510000,-113.520000');
      expect(c.place.lat, 42.51);
      expect(c.place.lon, -113.52);
      expect(c.place.isCoordinates, isFalse);
      expect(c.place.isNotebookPlace, isFalse);
      expect(c.notebookId, isNull);
    });

    test('an overlay\'s feature: its name and its layer, at the tapped spot; one without a name is called by its layer', () {
      final c = chooseMapTap([_f(TapSource.overlay, TapTier.line, name: 'Hollow Fern Trail', kind: 'Test trails', lat: 42.6, lon: -113.4)])!;
      expect((c.place.name, c.place.kind, c.place.lat, c.place.lon), ('Hollow Fern Trail', 'Test trails', 42.6, -113.4));
      expect(c.place.id, startsWith('loc:'));
      final u = chooseMapTap([_f(TapSource.overlay, TapTier.area, kind: 'Test lands')])!;
      expect((u.place.name, u.place.kind), ('Test lands', ''));
    });

    test('an imported file\'s feature: named by its notebook, with Open to it and no Save', () {
      final c = chooseMapTap([_f(TapSource.imported, TapTier.area, name: 'Camp area', kind: 'Test book', notebookId: 'nb-1')])!;
      expect((c.place.name, c.place.kind), ('Camp area', 'Test book'));
      expect(c.notebookId, 'nb-1');
      expect(c.place.isNotebookPlace, isTrue);
      expect(notebookEntryFor(c.place, const []), isNull);
    });
  });

  group('reading the map\'s features', () {
    test('a base-map label is a label at its own point whatever its geometry, and only with a name', () {
      final town = tapFeatureFrom(_raw('Point', [-113.49, 42.49], {'name': 'Quillmoor', 'kind': 'locality'}), source: TapSource.basemap, kind: '', tapLat: 42.5, tapLon: -113.5)!;
      expect((town.tier, town.name, town.lat, town.lon), (TapTier.label, 'Quillmoor', 42.49, -113.49));
      final road = tapFeatureFrom(_raw('LineString', [[-113.6, 42.5], [-113.4, 42.5]], {'name': 'Tamwhistle Road'}), source: TapSource.basemap, kind: '', tapLat: 42.5, tapLon: -113.5)!;
      expect((road.tier, road.lat, road.lon), (TapTier.label, 42.5, -113.5));
      expect(tapFeatureFrom(_raw('Point', [-113.49, 42.49], {'kind': 'locality'}), source: TapSource.basemap, kind: '', tapLat: 42.5, tapLon: -113.5), isNull);
    });

    test('an overlay\'s or a file\'s feature is a line or an area by its geometry; a point is none', () {
      TapFeature? r(String type) => tapFeatureFrom(_raw(type, const [], {'TRAIL_NAME': 'Hollow Fern Trail'}), source: TapSource.overlay, kind: 'Test trails', tapLat: 1, tapLon: 2);
      expect(r('LineString')?.tier, TapTier.line);
      expect(r('MultiLineString')?.tier, TapTier.line);
      expect(r('Polygon')?.tier, TapTier.area);
      expect(r('MultiPolygon')?.tier, TapTier.area);
      expect(r('Point'), isNull);
      expect((r('LineString')!.name, r('LineString')!.lat, r('LineString')!.lon), ('Hollow Fern Trail', 1.0, 2.0));
      expect(tapFeatureFrom('nonsense', source: TapSource.overlay, kind: '', tapLat: 0, tapLon: 0), isNull);
    });

    test('a public place\'s chip beats a town or road name beside it, which beats a line', () {
      final town = _f(TapSource.basemap, TapTier.label, name: 'Quillmoor');
      final chip = _f(TapSource.basemap, TapTier.label, name: 'Sorrel Park', kind: 'Park').poiCopy();
      final line = _f(TapSource.overlay, TapTier.line, name: 'Hollow Fern Trail');
      expect(pickTapFeature([town, chip, line])?.name, 'Sorrel Park');
      expect(pickTapFeature([line, town, chip])?.name, 'Sorrel Park');
      expect(pickTapFeature([line, town])?.name, 'Quillmoor');
      expect(pickTapFeature([line])?.name, 'Hollow Fern Trail');
    });

    test('a chip is read with its icon\'s name as its kind, named or not', () {
      Map<String, dynamic> raw(Map<String, dynamic> props) => _raw('Point', [-113.5, 42.5], props);
      TapFeature? chip(Map<String, dynamic> props) => tapFeatureFrom(raw(props), source: TapSource.basemap, kind: '', tapLat: 0, tapLon: 0, poi: true);
      expect(chip({'name': 'Cascade Park', 'kind': 'park'})?.kind, 'Park');
      expect(chip({'name': 'Quik Stop', 'kind': 'fuel'})?.kind, 'Fuel');
      expect(chip({'name': 'Chem Mart', 'kind': 'chemist'})?.kind, 'Pharmacy');
      expect(chip({'name': 'X', 'kind': 'church'})?.kind, '');
      expect(chip({'name': 'Cascade Park', 'kind': 'park'})?.poi, isTrue);
      expect(chip({'name': 'Cascade Park', 'kind': 'park'})?.rawKind, 'park', reason: 'the tile\'s own kind is what its link is looked up by');
      expect(chip({'name': 'Chem Mart', 'kind': 'chemist'})?.rawKind, 'chemist');
      expect(chip({'kind': 'park'}), isNotNull, reason: 'a chip with no name still opens a card, named by its kind');
      expect(chip({'kind': 'drinking_water'})?.kind, 'Drinking water');
      expect(tapFeatureFrom(raw({'kind': 'park'}), source: TapSource.basemap, kind: '', tapLat: 0, tapLon: 0), isNull, reason: 'a name label with no name is nothing');
    });

    test('a chip the places data does not have opens a card with its name and kind, marked so the card says it has no details', () {
      final f = _f(TapSource.basemap, TapTier.label, name: 'Cascade Park', kind: 'Park').poiCopy();
      final c = tapChoiceFor(f);
      expect((c.place.name, c.place.kind, c.place.matched), ('Cascade Park', 'Park', kPoiMatched));
      expect(c.place.id, startsWith('loc:'));
      final matched = tapChoiceFor(f, match: _place('place:test:c1', 'Cascade Park', 42.5, -113.5, kind: 'Park'));
      expect(matched.place.id, 'place:test:c1');
      expect(matched.place.matched, isNot(kPoiMatched));
    });

    test('the name comes from the tiles\' name fields', () {
      expect(featureName({'name': 'A'}), 'A');
      expect(featureName({'NAME': 'B'}), 'B');
      expect(featureName({'ROUTE_PRMRY_NM': 'C', 'subset': 'x'}), 'C');
      expect(featureName({'Mang_Name': 'D', 'Unit_Nm': 'E'}), 'E');
      expect(featureName({'name': '  ', 'name:latin': 'F'}), 'F');
      expect(featureName({'class': 'x'}), isNull);
      expect(featureName(null), isNull);
    });

    test('the base map\'s labels are its symbol layers, not the app\'s or an overlay\'s', () {
      const style = '{"layers":[{"id":"water","type":"fill","source":"src-basemap"},{"id":"places_town","type":"symbol","source":"src-basemap"},'
          '{"id":"contours-label","type":"symbol","source":"src-contours"},{"id":"pin-results","type":"symbol","source":"cache-pin"},'
          '{"id":"roads_labels","type":"symbol","source":"src-basemap"}]}';
      expect(basemapLabelLayers(style, basemapSource: 'src-basemap'), ['places_town', 'roads_labels']);
      expect(basemapLabelLayers('not json', basemapSource: 'src-basemap'), isEmpty);
    });

    test('the base map\'s line layers are its line layers, not its symbols or an overlay\'s', () {
      const style = '{"layers":[{"id":"water","type":"fill","source":"src-basemap"},{"id":"path","type":"line","source":"src-basemap"},'
          '{"id":"road_label","type":"symbol","source":"src-basemap"},{"id":"t-line","type":"line","source":"src-t"}]}';
      expect(basemapLineLayers(style, basemapSource: 'src-basemap'), ['path']);
    });

    test('an overlay\'s hit layers are its line and fill layers of the style, from its source', () {
      const style = '{"layers":[{"id":"t-fill","type":"fill","source":"src-t"},{"id":"t-casing","type":"line","source":"src-t"},'
          '{"id":"t-line","type":"line","source":"src-t"},{"id":"o-line","type":"line","source":"src-o"},{"id":"t-sym","type":"symbol","source":"src-t"}]}';
      expect(overlayHitLayers(style, source: 'src-t'), ['t-fill', 't-casing', 't-line']);
      expect(overlayHitLayers('not json', source: 'src-t'), isEmpty);
    });
  });
}

// ---- the Maps screen ------------------------------------------------------------------------------------------------------

/// The fake map: a tap's query (by box or by point) answers from [labels] for the base map's label layers, [trails] for the trail
/// overlay's layers and [user] for the imported files' lines and areas; it records the layers each query asked for.
class _TapCamera extends CameraController {
  final List<Map<String, dynamic>> labels = [];

  /// What a query at the tapped POINT itself (not the box around it) finds in the town-label layer: the labels whose text is under the
  /// finger. Null: the same as [labels].
  List<Map<String, dynamic>>? labelsAtPoint;

  /// What the public places' chip layer answers.
  final List<Map<String, dynamic>> pois = [];
  final List<Map<String, dynamic>> trails = [];
  final List<Map<String, dynamic>> user = [];

  /// What the base map's line layers (paths, tracks, roads) answer.
  final List<Map<String, dynamic>> baseLines = [];
  final List<List<String>> asked = [];

  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #queryRenderedFeaturesInRect || i.memberName == #queryRenderedFeatures) {
      final layers = (i.positionalArguments[1] as List).cast<String>();
      asked.add(layers);
      final List<Map<String, dynamic>> out;
      if (layers.contains(kUserLines) || layers.contains(kUserAreas)) {
        out = user;
      } else if (layers.any((l) => l.startsWith('test-trails-'))) {
        out = trails;
      } else if (layers.contains('places_locality')) {
        out = i.memberName == #queryRenderedFeatures ? (labelsAtPoint ?? labels) : labels;
      } else if (layers.contains('pois')) {
        out = pois;
      } else {
        out = baseLines;
      }
      return Future<List<dynamic>>.value(List<dynamic>.of(out));
    }
    return super.noSuchMethod(i);
  }
}

class _Maps {
  late Directory dir;
  late LocationService location;
  late MapsState maps;
  late DriveRig rig;
  late UserLayersState userLayers;
  final layerFeatures = <Map<String, dynamic>>[];
  final layerWrites = <String>[];
  final _TapCamera camera = _TapCamera();
  final List<String> openedBooks = [];
  void Function(NbEntry)? onOpenEntry;
  AreaSource? areas;
  GroupsMapState? groups;
  NotebookState? notebooks;
  late MapLibreMap map;
  late MapLibrePlatform Function() _platform;

  DriveNav get nav => rig.nav;

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844) * 3;
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    rootBundle.clear();
    dir = Directory.systemTemp.createTempSync('map-tap-');
    _platform = MapLibrePlatform.createInstance;
    MapLibrePlatform.createInstance = () => NoSurface();
    location = LocationService(source: FakeSource(), settingsDirOverride: dir);
    final engine = TestLayerEngine(published: const [_trailDef]);
    maps = MapsState(engine: engine, settingsDirOverride: dir);
    rig = DriveRig();
    userLayers = UserLayersState((call, [arg]) async {
      if (call != 'list' && call != 'get') layerWrites.add(call);
      return switch (call) {
          'list' => {
              'layers': [
                {'id': 'L1', 'kind': 'layer', 'name': 'Test book', 'visible': true, 'notebook_id': 'nb-1'},
                {'id': 'y2', 'kind': 'layer', 'name': 'Camp route', 'visible': false},
              ],
              'repeater_lists': [{'id': 'l3', 'kind': 'repeaters', 'name': 'Camp radio', 'visible': false}],
            },
          'get' when arg == 'y2' => {'features': layerFeatures},
          'get' when arg == 'l3' => {'repeaters': [
            {'item': 1, 'name': 'KM7ABC', 'lat': 42.5, 'lon': -113.5, 'frequency': '146.940 MHz'},
          ]},
          _ => <String, dynamic>{'features': <Object>[]},
        };
    });
    await tester.runAsync(() async {
      await rig.setUp();
      await location.init();
      await engine.start();
      await userLayers.reload();
    });
    // The base map (its labels) and the trail overlay are on.
    maps.setOn('basemap', true);
    maps.setOn('test-trails', true);
    expect(maps.uses.map((u) => u.def.id), containsAll(['basemap', 'test-trails']));
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.dark),
      home: MapsScreen(
        location: location,
        maps: maps,
        nav: nav,
        themeId: CacheThemeId.dark,
        glyphsLoader: () async => 'file:///test/fonts/{fontstack}/{range}.pbf',
        elevation: rig.elevation,
        userLayers: userLayers,
        groupsMap: groups,
        notebooks: notebooks,
        onOpenNotebook: openedBooks.add,
        onOpenEntry: onOpenEntry,
        areas: areas,
      ),
    ));
    for (var i = 0; i < 100 && find.byType(MapLibreMap).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    map = tester.widget<MapLibreMap>(find.byType(MapLibreMap));
    map.onMapCreated!(camera);
    map.onStyleLoadedCallback!();
    await tester.pump();
  }

  Future<void> tap(WidgetTester tester, double lat, double lon) async {
    map.onMapClick!(const math.Point<double>(100, 100), LatLng(lat, lon));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    MapLibrePlatform.createInstance = _platform;
    camera.dispose();
    maps.dispose();
    userLayers.dispose();
    await tester.runAsync(() async {
      rig.tearDown();
      location.dispose();
      await dir.delete(recursive: true);
    });
  }
}

// ---- areas: a town's label or empty ground opens the town or the county ----------------------------------------------------

RegionRecord _region(String id, String name, String kind, {String? cls, int? pop, double? area, List<double>? bbox, String code = 'US-ID'}) => RegionRecord.fromJson({
      'id': id,
      'name': name,
      'kind': kind,
      'class': cls,
      'region_code': code,
      'population': pop,
      'area_km2': area,
      'bbox': bbox ?? [-113.6, 42.4, -113.4, 42.6],
      'polygon': 'polygons/$id.geojson',
    });

final RegionRecord _town = _region('us-id-quillmoor', 'Quillmoor', 'locality', cls: 'city', pop: 49764, area: 50.4);
final RegionRecord _county = _region('us-id-quill-county', 'Quill County', 'county', pop: 82375, area: 4988, bbox: [-114.0, 42.0, -113.0, 43.0]);
final RegionRecord _state = _region('us-id', 'Idaho', 'region', pop: 2001619, area: 215996);

Map<String, dynamic> _square(double w, double s, double e, double n) => {
      'type': 'Polygon',
      'coordinates': [
        [[w, s], [e, s], [e, n], [w, n], [w, s]],
      ],
    };

class _FakeAreas implements AreaSource {
  AreaHit? hit;
  final Set<String> noOutline = {};
  final List<String> asked = [];

  @override
  Future<AreaHit?> areaAtPoint(double lat, double lon) async {
    asked.add('${lat.toStringAsFixed(4)},${lon.toStringAsFixed(4)}');
    return hit;
  }

  @override
  Future<Map<String, dynamic>?> storedGeometry(RegionRecord r) async => noOutline.contains(r.id) ? null : _square(r.bbox![0], r.bbox![1], r.bbox![2], r.bbox![3]);

  @override
  List<RegionRecord> townsIn(RegionRecord county, {int limit = 3}) => [_town, _region('us-id-kim', 'Kimberly', 'locality', pop: 4626), _region('us-id-buhl', 'Buhl', 'locality', pop: 4558)];
}

int _outlineFeatures(_Maps m) => ((m.camera.sources[kAreaSource]?['features'] as List?) ?? const []).length;

void _areaScreenTests() {
  group('a tap on a town\'s label; empty ground drops a pin', () {
    testWidgets('a town\'s label opens the town: its card, an outline, About N people, Directions', (tester) async {
      final m = _Maps();
      final a = m.areas = _FakeAreas()..hit = AreaHit(town: _town, county: _county, state: _state);
      await m.pump(tester);
      m.camera.labels.add(_raw('Point', [-113.5, 42.5], {'name': 'Quillmoor'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.id, 'area:us-id-quillmoor');
      expect(a.asked, isNotEmpty);
      expect(find.byKey(const ValueKey('place-card-name')), findsOneWidget);
      expect(find.text('Quillmoor'), findsWidgets);
      expect(find.text('City'), findsOneWidget);
      expect(find.text('Quill County, ID'), findsOneWidget);
      expect(find.text('About 49,800 people'), findsOneWidget);
      expect(find.byKey(const ValueKey('place-directions')), findsOneWidget);
      expect(find.byKey(const ValueKey('place-save')), findsOneWidget);
      expect(find.byKey(const ValueKey('place-add-home')), findsOneWidget);
      expect(_outlineFeatures(m), 1, reason: 'the town\'s outline is on the map');
      await m.finish(tester);
    });

    testWidgets('the town card is up at once and its summary from the places data joins it when found', (tester) async {
      final m = _Maps();
      m.areas = _FakeAreas()..hit = AreaHit(town: _town, county: _county, state: _state);
      await m.pump(tester);
      final gate = Completer<MapSearchResponse>();
      m.rig.backend.onSearch = (q, {near, meaning}) => gate.future;
      m.camera.labels.add(_raw('Point', [-113.5, 42.5], {'name': 'Quillmoor'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.id, 'area:us-id-quillmoor');
      expect(find.byKey(const ValueKey('place-card-summary')), findsNothing, reason: 'the card did not wait for the search');
      expect(_outlineFeatures(m), 1);
      gate.complete(MapSearchResponse(query: 'Quillmoor', kind: 'text', meaning: 'off', results: [
        MapPlace(id: 'town:test:q1', type: 'place', name: 'Quillmoor', kind: 'City', lat: 42.5002, lon: -113.5002, summary: 'Quillmoor is a city in Idaho.', matched: 'name'),
      ]));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await tester.pump();
      expect(m.nav.selected?.id, 'area:us-id-quillmoor');
      expect(find.text('Quillmoor is a city in Idaho.'), findsOneWidget);
      expect(find.text('About 49,800 people'), findsOneWidget, reason: 'the people line is still from the catalogue');
      expect(_outlineFeatures(m), 1);
      await m.finish(tester);
    });

    testWidgets('empty ground inside a town drops a pin and opens no area (a town opens from its label; a county from the pin card\'s county line)', (tester) async {
      final m = _Maps();
      final a = m.areas = _FakeAreas()..hit = AreaHit(town: _town, county: _county, state: _state);
      await m.pump(tester);
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.matched, 'pin');
      expect(_outlineFeatures(m), 0);
      m.nav.clearSelection();
      await tester.pump();
      a.hit = AreaHit(county: _county, state: _state);
      await m.tap(tester, 42.9, -113.1);
      expect(m.nav.selected?.matched, 'pin', reason: 'in the county only: still a pin, not the county');
      expect(_outlineFeatures(m), 0);
      await m.finish(tester);
    });

    testWidgets('with a town card open an empty tap drops a pin in its place and clears the outline; the next one moves the pin', (tester) async {
      final m = _Maps();
      m.areas = _FakeAreas()..hit = AreaHit(town: _town, county: _county, state: _state);
      await m.pump(tester);
      m.camera.labels.add(_raw('Point', [-113.5, 42.5], {'name': 'Quillmoor'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.id, 'area:us-id-quillmoor');
      expect(_outlineFeatures(m), 1);
      m.camera.labels.clear();
      await m.tap(tester, 42.45, -113.45);
      expect(m.nav.selected?.matched, 'pin', reason: 'a pin, not the card closed');
      expect(_outlineFeatures(m), 0);
      await m.tap(tester, 42.4, -113.4);
      expect(m.nav.selected?.id, 'loc:42.400000,-113.400000', reason: 'moved');
      await m.finish(tester);
    });

    testWidgets('the card\'s X clears the card and the outline together', (tester) async {
      final m = _Maps();
      m.areas = _FakeAreas()..hit = AreaHit(town: _town, county: _county, state: _state);
      await m.pump(tester);
      m.camera.labels.add(_raw('Point', [-113.5, 42.5], {'name': 'Quillmoor'}));
      await m.tap(tester, 42.5, -113.5);
      expect(_outlineFeatures(m), 1);
      await tester.tap(find.byTooltip('Close'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(m.nav.selected, isNull);
      expect(_outlineFeatures(m), 0);
      await m.finish(tester);
    });

    testWidgets('another selection replaces the card and drops the outline: a chip beside the town', (tester) async {
      final m = _Maps();
      m.areas = _FakeAreas()..hit = AreaHit(town: _town, county: _county, state: _state);
      await m.pump(tester);
      m.camera.labels.add(_raw('Point', [-113.5, 42.5], {'name': 'Quillmoor'}));
      await m.tap(tester, 42.5, -113.5);
      expect(_outlineFeatures(m), 1);
      m.nav.clearSelection();
      m.camera.labels.clear();
      m.camera.pois.add(_raw('Point', [-113.5, 42.5], {'name': 'Cascade Park', 'kind': 'park'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.name, 'Cascade Park', reason: 'a chip ranks above an area');
      expect(_outlineFeatures(m), 0);
      await m.finish(tester);
    });

    testWidgets('a chip beside a town\'s label (the tap on the chip, not on the text) wins over the town', (tester) async {
      final m = _Maps();
      m.areas = _FakeAreas()..hit = AreaHit(town: _town, county: _county, state: _state);
      await m.pump(tester);
      m.camera.labelsAtPoint = [];
      m.camera.labels.add(_raw('Point', [-113.5, 42.5], {'name': 'Quillmoor'}));
      m.camera.pois.add(_raw('Point', [-113.5, 42.5], {'name': 'Cascade Park', 'kind': 'park'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.name, 'Cascade Park');
      expect(_outlineFeatures(m), 0);
      await m.finish(tester);
    });

    testWidgets('a chip on top of a town\'s label text (the tap on the text) loses to the town', (tester) async {
      final m = _Maps();
      m.areas = _FakeAreas()..hit = AreaHit(town: _town, county: _county, state: _state);
      await m.pump(tester);
      // The label's text is under the finger (a query at the point finds it) and a chip overlaps it.
      m.camera.labels.add(_raw('Point', [-113.5, 42.5], {'name': 'Quillmoor'}));
      m.camera.pois.add(_raw('Point', [-113.5, 42.5], {'name': 'Cascade Park', 'kind': 'park'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.id, 'area:us-id-quillmoor', reason: 'the town opened, not the chip');
      expect(_outlineFeatures(m), 1);
      await m.finish(tester);
    });

    testWidgets('a line of an overlay under the tap keeps its card; no area opens', (tester) async {
      final m = _Maps();
      final a = m.areas = _FakeAreas()..hit = AreaHit(town: _town, county: _county, state: _state);
      await m.pump(tester);
      m.camera.trails.add(_raw('LineString', [[-113.6, 42.5], [-113.4, 42.5]], {'TRAIL_NAME': 'Hollow Fern Trail'}));
      await m.tap(tester, 42.5001, -113.5);
      expect(m.nav.selected?.name, 'Hollow Fern Trail');
      expect(a.asked, isEmpty);
      expect(_outlineFeatures(m), 0);
      await m.finish(tester);
    });

    testWidgets('after the base is presented Maps hides the POI layer, adds every chip, then shows it', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.map.onMapIdle!();
      // The chips are drawn with real image encoding, which takes real time.
      for (var i = 0; i < 40 && !m.camera.styleEvents.contains('visible:pois:true'); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      }
      final e = m.camera.styleEvents;
      final first = e.indexOf('visible:pois:false'), last = e.lastIndexOf('visible:pois:true');
      expect(first, greaterThanOrEqualTo(0));
      expect(last, greaterThan(first));
      final images = [for (var i = 0; i < e.length; i++) if (e[i].startsWith('image:poi-')) i];
      expect(images.length, 22);
      expect(images.first, greaterThan(first), reason: 'hidden before the first chip');
      expect(images.last, lessThan(last), reason: 'shown only after the last chip');
      expect(e.sublist(images.last).contains('filter:pois'), isTrue, reason: 'laid out again with the chips before it is shown');
      await m.finish(tester);
    });

    testWidgets('Back with an area card open closes the card, the outline and the selection and stays on Maps; the next Back is not taken', (tester) async {
      final m = _Maps();
      m.areas = _FakeAreas()..hit = AreaHit(town: _town, county: _county, state: _state);
      await m.pump(tester);
      m.camera.labels.add(_raw('Point', [-113.5, 42.5], {'name': 'Quillmoor'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.id, 'area:us-id-quillmoor');
      expect(_outlineFeatures(m), 1);
      expect(await tester.binding.handlePopRoute(), isTrue, reason: 'the screen took Back');
      await tester.pump();
      expect(m.nav.selected, isNull);
      expect(_outlineFeatures(m), 0, reason: 'the outline stays cleared');
      expect(find.byKey(const ValueKey('place-card-name')), findsNothing);
      expect(await tester.binding.handlePopRoute(), isFalse, reason: 'with no card open Back is the system\'s: it leaves');
      await m.finish(tester);
    });

    testWidgets('Back with a place card (a chip\'s) open closes it; with a route shown it is not taken for the card', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.camera.pois.add(_raw('Point', [-113.5, 42.5], {'name': 'Cascade Park', 'kind': 'park'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.name, 'Cascade Park');
      expect(await tester.binding.handlePopRoute(), isTrue);
      await tester.pump();
      expect(m.nav.selected, isNull);
      expect(await tester.binding.handlePopRoute(), isFalse);
      m.rig.backend.onRoute = (to, mode, from) async => MapRoute.fromJson(driveRouteJson(withStop: false));
      await tester.runAsync(() => m.nav.openDirections(driveDestination));
      await tester.pump();
      expect(m.nav.phase, NavPhase.previewing);
      expect(await tester.binding.handlePopRoute(), isTrue, reason: 'choosing directions: Back returns to the place card (it does not leave Maps)');
      await tester.pump();
      expect(m.nav.phase, NavPhase.browsing);
      expect(m.nav.selected?.id, driveDestination.id);
      await m.finish(tester);
    });

    testWidgets('a polygon that is not stored: the card opens, no outline is drawn', (tester) async {
      final m = _Maps();
      m.areas = _FakeAreas()
        ..hit = AreaHit(town: _town, county: _county, state: _state)
        ..noOutline.add('us-id-quillmoor');
      await m.pump(tester);
      m.camera.labels.add(_raw('Point', [-113.5, 42.5], {'name': 'Quillmoor'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.id, 'area:us-id-quillmoor');
      expect(_outlineFeatures(m), 0);
      await m.finish(tester);
    });

    testWidgets('empty ground outside every outline drops a pin all the same; a town label with no stored town keeps the old card', (tester) async {
      final m = _Maps();
      final a = m.areas = _FakeAreas();
      await m.pump(tester);
      await m.tap(tester, 44.0, -118.0);
      expect(m.nav.selected?.matched, 'pin');
      m.nav.clearSelection();
      m.camera.labels.add(_raw('Point', [-113.51, 42.51], {'name': 'Larkspur Flats'}));
      a.hit = AreaHit(county: _county, state: _state);
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.name, 'Larkspur Flats');
      expect(m.nav.selected?.id, startsWith('loc:'), reason: 'the county is not the label\'s town');
      await m.finish(tester);
    });
  });
}

void _screenTests() {
  group('the Maps screen', () {
    testWidgets('a town\'s label opens the place of the places data it is, with Directions', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      final town = _place('town:test:q1', 'Quillmoor', 42.5002, -113.5002);
      final searched = <String>[];
      m.rig.backend.onSearch = (q, {near, meaning}) async {
        searched.add(q);
        return MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [_place('town:test:q9', 'Quillmoor', 44.0, -111.0), town]);
      };
      m.camera.labels.add(_raw('Point', [-113.5, 42.5], {'name': 'Quillmoor'}));
      // A trail under the label: the label opens.
      m.camera.trails.add(_raw('LineString', [[-113.6, 42.5], [-113.4, 42.5]], {'TRAIL_NAME': 'Hollow Fern Trail'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.camera.asked.first, allOf(isNotEmpty, isNot(contains(kUserLines))), reason: 'the base map\'s label layers are asked first');
      expect(m.camera.asked.first, contains('places_locality'));
      expect(searched, ['Quillmoor']);
      expect(m.nav.selected?.id, 'town:test:q1');
      expect(find.byKey(const ValueKey('place-card-name')), findsOneWidget);
      expect(find.byKey(const ValueKey('place-directions')), findsOneWidget);
      expect(m.camera.asked.any((l) => l.any((x) => x.startsWith('test-trails-'))), isFalse, reason: 'with a label, the overlays are not asked');
      await m.finish(tester);
    });

    testWidgets('a chip beside a town\'s label opens the chip\'s place, by its link', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.camera.labelsAtPoint = [];
      final shop = _place('place:test:s1', 'Sorrel Bakery', 42.5001, -113.5001, kind: 'Bakery');
      m.rig.backend.links[('bakery', 'Sorrel Bakery')] = shop;
      m.camera.labels.add(_raw('Point', [-113.5, 42.5], {'name': 'Quillmoor'}));
      m.camera.pois.add(_raw('Point', [-113.5001, 42.5001], {'name': 'Sorrel Bakery', 'kind': 'bakery'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.camera.asked.any((l) => l.contains('pois')), isTrue, reason: 'the chip layer is asked');
      expect(m.camera.asked.where((l) => l.contains('places_locality')).every((l) => !l.contains('pois')), isTrue, reason: 'on its own, so it can rank first');
      expect(m.rig.backend.linkCalls, ['bakery:Sorrel Bakery'], reason: 'the chip\'s kind and name are its key');
      expect(m.rig.backend.calls.where((c) => c.startsWith('search:')), isEmpty, reason: 'a chip is never searched for by name');
      expect(m.nav.selected?.id, 'place:test:s1');
      await m.finish(tester);
    });

    testWidgets('a chip with no place of the places data: its kind and one muted line, with the same three buttons; no Open', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.camera.pois.add(_raw('Point', [-113.5, 42.5], {'name': 'Cascade Park', 'kind': 'park'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.name, 'Cascade Park');
      expect(find.byKey(const ValueKey('place-card-name')), findsOneWidget);
      expect(find.byWidgetPredicate((w) => w is Text && (w.data ?? '').startsWith('Park')), findsOneWidget, reason: 'the kind line, the icon\'s name');
      expect(find.byKey(const ValueKey('place-card-no-details')), findsOneWidget);
      expect(find.text('No other details for this place.'), findsOneWidget);
      expect(find.byKey(const ValueKey('place-directions')), findsOneWidget);
      expect(find.byKey(const ValueKey('place-save')), findsOneWidget);
      expect(find.byKey(const ValueKey('place-add-home')), findsOneWidget);
      expect(find.byKey(const ValueKey('place-open-entry')), findsNothing);
      await m.finish(tester);
    });

    testWidgets('Shoshone Falls: the attraction chip opens the attraction and the park chip opens the park, each by its link and kind', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      final attraction = _place('place:osm:n1671534021', 'Shoshone Falls', 42.596005, -114.402164, kind: 'Attraction');
      final park = _place('place:osm:w121853382', 'Shoshone Falls', 42.5933, -114.4003, kind: 'Park');
      m.rig.backend.links[('attraction', 'Shoshone Falls')] = attraction;
      m.rig.backend.links[('park', 'Shoshone Falls')] = park;
      // A search for the name finds the park first: a chip must not be answered by it.
      m.rig.backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [park, attraction]);
      m.camera.pois.add(_raw('Point', [-114.402164, 42.596005], {'name': 'Shoshone Falls', 'kind': 'attraction'}));
      await m.tap(tester, 42.596005, -114.402164);
      expect(m.nav.selected?.id, 'place:osm:n1671534021');
      expect(m.nav.selected?.kind, 'Attraction');
      m.camera.pois
        ..clear()
        ..add(_raw('Point', [-114.40056, 42.593015], {'name': 'Shoshone Falls', 'kind': 'park'}));
      await m.tap(tester, 42.593015, -114.40056);
      expect(m.nav.selected?.id, 'place:osm:w121853382');
      expect(m.nav.selected?.kind, 'Park');
      expect(m.rig.backend.linkCalls, ['attraction:Shoshone Falls', 'park:Shoshone Falls']);
      expect(m.rig.backend.calls.where((c) => c.startsWith('search:')), isEmpty, reason: 'a chip is never searched for');
      await m.finish(tester);
    });

    testWidgets('old places data (no links in it): the chip is matched by name and distance, the old way', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      final park = _place('place:osm:w121853382', 'Shoshone Falls', 42.5933, -114.4003, kind: 'Park');
      m.rig.backend.linksPresent = false;
      m.rig.backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [park]);
      m.camera.pois.add(_raw('Point', [-114.4003, 42.5933], {'name': 'Shoshone Falls', 'kind': 'park'}));
      await m.tap(tester, 42.5933, -114.4003);
      expect(m.nav.selected?.id, 'place:osm:w121853382');
      expect(m.rig.backend.calls.where((c) => c.startsWith('search:')), ['search:Shoshone Falls:k']);
      await m.finish(tester);
    });

    testWidgets('a chip with no link opens the no-details card even when a place of that name is near; the link is asked once', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      final park = _place('place:osm:w121853382', 'Shoshone Falls', 42.5933, -114.4003, kind: 'Park');
      m.rig.backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [park]);
      m.camera.pois.add(_raw('Point', [-114.402164, 42.596005], {'name': 'Shoshone Falls', 'kind': 'attraction'}));
      await m.tap(tester, 42.596005, -114.402164);
      expect(m.nav.selected?.id, startsWith('loc:'));
      expect(m.nav.selected?.matched, 'poi');
      expect(find.text('No other details for this place.'), findsOneWidget);
      expect(m.rig.backend.linkCalls, ['attraction:Shoshone Falls']);
      expect(m.rig.backend.calls.where((c) => c.startsWith('search:')), isEmpty);
      await m.finish(tester);
    });

    testWidgets('a chip with no name: a card named by its kind, no lookup of a name', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.camera.pois.add(_raw('Point', [-113.5, 42.5], {'kind': 'drinking_water'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.name, 'Drinking water');
      expect(m.rig.backend.calls.where((c) => c.startsWith('search:')), isEmpty);
      expect(find.byKey(const ValueKey('place-card-no-details')), findsOneWidget);
      await m.finish(tester);
    });

    testWidgets('while a route is shown, a chip opens nothing', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.rig.backend.onRoute = (to, mode, from) async => MapRoute.fromJson(driveRouteJson(withStop: false));
      await tester.runAsync(() => m.nav.openDirections(driveDestination));
      await tester.pump();
      m.camera.pois.add(_raw('Point', [-113.5, 42.5], {'name': 'Cascade Park', 'kind': 'park'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.phase, NavPhase.previewing);
      expect(m.nav.selected?.name, isNot('Cascade Park'));
      await m.finish(tester);
    });

    testWidgets('a label the places data does not have: a card with its name, Directions to its point', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.camera.labels.add(_raw('Point', [-113.51, 42.51], {'name': 'Larkspur Flats'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.name, 'Larkspur Flats');
      expect(m.nav.selected?.id, 'loc:42.510000,-113.510000');
      expect(find.text('Larkspur Flats'), findsWidgets);
      expect(find.byKey(const ValueKey('place-directions')), findsOneWidget);
      expect(find.byKey(const ValueKey('place-open-entry')), findsNothing);
      await m.finish(tester);
    });

    testWidgets('a trail of an overlay: a card with its name and its layer, Directions to the tapped spot', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.camera.trails.add(_raw('LineString', [[-113.6, 42.5], [-113.4, 42.5]], {'TRAIL_NAME': 'Hollow Fern Trail'}));
      await m.tap(tester, 42.5001, -113.5);
      expect(m.nav.selected?.name, 'Hollow Fern Trail');
      expect(m.nav.selected?.kind, 'Test trails');
      expect(m.nav.selected?.lat, 42.5001);
      expect(find.byKey(const ValueKey('place-directions')), findsOneWidget);
      expect(m.rig.backend.calls.where((c) => c.startsWith('search:')), isEmpty, reason: 'only a label is looked up');
      await m.finish(tester);
    });

    testWidgets('a trail\'s thin line with no label near it opens its card; the query asks for the line layers the style has', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.camera.trails.add(_raw('LineString', [[-113.6, 42.5], [-113.4, 42.5]], {'TRAIL_NAME': 'Hollow Fern Trail'}));
      await m.tap(tester, 42.5, -113.5);
      final asked = m.camera.asked.firstWhere((l) => l.any((x) => x.startsWith('test-trails-')));
      expect(asked, containsAll(['test-trails-line', 'test-trails-casing']));
      expect(m.nav.selected?.name, 'Hollow Fern Trail');
      expect(find.byKey(const ValueKey('place-card-name')), findsOneWidget);
      await m.finish(tester);
    });

    testWidgets('a named path of the base map, with no label or overlay there: the card of that name at the tapped spot', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.camera.baseLines.add(_raw('LineString', [[-113.6, 42.5], [-113.4, 42.5]], {'name': 'Canyon Rim Trail', 'class': 'path'}));
      await m.tap(tester, 42.5001, -113.5);
      expect(m.nav.selected?.name, 'Canyon Rim Trail');
      expect(m.nav.selected?.lat, 42.5001);
      expect(find.byKey(const ValueKey('place-directions')), findsOneWidget);
      final lineAsk = m.camera.asked.where((l) => !l.contains('places_locality') && !l.any((x) => x.startsWith('test-trails-')) && !l.contains(kUserLines));
      expect(lineAsk, isNotEmpty, reason: 'the base map\'s line layers are asked');
      expect(lineAsk.first.any((x) => x == 'places_locality'), isFalse);
      await m.finish(tester);
    });

    testWidgets('an unnamed line of the base map opens no card of its own', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.camera.baseLines.add(_raw('LineString', [[-113.6, 42.5], [-113.4, 42.5]], {'class': 'track'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.matched, 'pin', reason: 'no card of the line (it has no name): the spot is open ground, a pin');
      await m.finish(tester);
    });

    testWidgets('an area of a file imported into a Places notebook: a card named by it, with Open to its notebook', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.camera.user.add(_raw('Polygon', [[[-113.6, 42.4], [-113.4, 42.4], [-113.4, 42.6], [-113.6, 42.4]]], {'layer': 'L1', 'name': 'Camp area'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.selected?.name, 'Camp area');
      expect(m.nav.selected?.kind, 'Test book');
      expect(find.byKey(const ValueKey('place-save')), findsNothing);
      final open = find.byKey(const ValueKey('place-open-entry'));
      expect(open, findsOneWidget);
      await tester.ensureVisible(open);
      await tester.tap(open);
      await tester.pump();
      expect(m.openedBooks, ['nb-1']);
      await m.finish(tester);
    });

    testWidgets('search opens the imported feature and repeater cards and keeps both layers hidden', (tester) async {
      final m = _Maps();
      const bbox = [42.4, -113.6, 42.6, -113.4];
      final kinds = [
        ('layer_pin', 'Point', [-113.5, 42.5], null),
        ('line', 'LineString', [[-113.6, 42.4], [-113.4, 42.6]], bbox),
        ('area', 'Polygon', [[[-113.6, 42.4], [-113.4, 42.4], [-113.4, 42.6], [-113.6, 42.4]]], bbox),
      ];
      for (final (i, spec) in kinds.indexed) {
        m.layerFeatures.add({..._raw(spec.$2, spec.$3, {'layer': 'y2', 'name': 'Camp ${spec.$1}'}), 'id': i + 1});
      }
      await m.pump(tester);
      Future<void> pick(MapPlace row) async {
        m.rig.backend.onSearch = (q, {near, meaning}) async =>
            MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [row]);
        m.nav.onQueryChanged(row.name);
        await m.nav.submitSearch();
        await tester.pump();
        await tester.tap(find.byKey(ValueKey('map-result-${row.id}')));
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }
      }
      for (final (i, spec) in kinds.indexed) {
        final id = 'item:y2/${i + 1}';
        final name = 'Camp ${spec.$1}';
        await pick(MapPlace(id: id, ref: id, type: spec.$1, name: name, kind: '',
          lat: 42.5, lon: -113.5, source: 'mine', detail: 'Camp route', hidden: true, bbox: spec.$4));
        expect(m.nav.selected?.name, name);
        expect(m.nav.selected?.kind, 'Camp route');
        expect(m.nav.selected?.bbox, spec.$4);
      }
      expect(m.camera.cameras.whereType<List>().any((u) => u.first == 'newLatLngBounds'), isTrue);
      m.camera.cameras.clear();
      m.layerFeatures.add({..._raw('LineString', [[-113.5, 42.5], [-113.5, 42.5]], {'name': 'Single spot'}), 'id': 4});
      await pick(const MapPlace(id: 'item:y2/4', ref: 'item:y2/4', type: 'line', name: 'Single spot', kind: '',
        lat: 42.5, lon: -113.5, source: 'mine', bbox: [42.5, -113.5, 42.5, -113.5]));
      expect(m.camera.cameras.whereType<List>().map((u) => u.first), contains('newCameraPosition'));
      expect(m.camera.cameras.whereType<List>().map((u) => u.first), isNot(contains('newLatLngBounds')));
      await pick(const MapPlace(id: 'item:y2/5', ref: 'item:y2/5', type: 'line', name: 'Removed route', kind: '',
        lat: 42.5, lon: -113.5, source: 'mine'));
      expect(find.text('No longer available'), findsOneWidget);
      expect(m.nav.searchOpen, isTrue);
      await pick(const MapPlace(id: 'item:l3/1', ref: 'item:l3/1', type: 'repeater', name: 'KM7ABC',
        kind: '', source: 'mine', lat: 42.5, lon: -113.5, detail: 'Camp radio', hidden: true));
      expect(m.userLayers.selectedRepeater.value?.name, 'KM7ABC');
      expect(m.layerWrites, isEmpty);
      expect(m.userLayers.layerById('y2')?.visible, isFalse);
      expect(m.userLayers.layerById('l3')?.visible, isFalse);
      await m.finish(tester);
    });

    testWidgets('search opens a notebook repeater with its radio settings and entry action', (tester) async {
      final notebooks = fakeNotebook(FakeNotebookBackend());
      final book = await notebooks.saveNotebook(template: 'repeaters', map: false,
        def: const NotebookDef(name: 'Camp radio', fields: [LogField(label: 'Frequency', type: FieldType.text)]));
      final pin = await notebooks.saveEntry(notebookId: book.id, occurredAt: '2026-12-21T15:00:00-07:00',
        title: 'KM7DEF', place: const NbPlace(lat: 42.5, lon: -113.5),
        values: {book.def.visible.single.fid!: '440.125 MHz'});
      final opened = <String>[];
      final m = _Maps()
        ..notebooks = notebooks
        ..onOpenEntry = (entry) => opened.add(entry.id);
      await m.pump(tester);
      final id = 'entry:${pin.id}';
      m.rig.backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [
        MapPlace(id: id, ref: id, source: 'mine', type: 'repeater', name: 'KM7DEF', kind: '', lat: 42.5, lon: -113.5, hidden: true),
      ]);
      m.nav.onQueryChanged('KM7DEF');
      await m.nav.submitSearch();
      await tester.pump();
      await tester.tap(find.byKey(ValueKey('map-result-$id')));
      await tester.pump();
      expect(find.byKey(const ValueKey('repeater-card')), findsOneWidget);
      expect(find.text('440.125 MHz'), findsOneWidget);
      expect(find.byType(NotebookPinSheet), findsNothing);
      await tester.tap(find.byKey(const ValueKey('repeater-open-list')));
      expect(opened, [pin.id]);
      expect(notebooks.notebook(book.id)?.map, isFalse);
      await m.finish(tester);
      notebooks.dispose();
    });

    testWidgets('a saved search row removed before the tap reports that it is gone', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.rig.backend.saved.add(('Camp', 42.5, -113.5));
      m.rig.backend.onSearch = (q, {near, meaning}) async =>
          MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: const []);
      m.nav.onQueryChanged('Camp');
      await m.nav.submitSearch();
      await tester.pump();
      m.rig.backend.saved.clear();
      await tester.tap(find.byKey(const ValueKey('map-result-saved:k0')));
      await tester.pump();
      expect(find.text('No longer available'), findsOneWidget);
      expect(m.nav.selected, isNull);
      await m.finish(tester);
    });

    testWidgets('search opens the notebook pin and approximate member sheets', (tester) async {
      final g = await GroupsRig.create(tester);
      g.fake
        ..add('g1', 'Family', who: [member('sam', 'Sam')])
        ..positions['g1'] = [position('sam', 'Sam', precision: 'approx', at: g.clock.subtract(const Duration(minutes: 3)))];
      await g.start(tester);
      final notebookBackend = FakeNotebookBackend();
      final notebooks = fakeNotebook(notebookBackend);
      final book = await notebooks.ensureSavedPlaces();
      final pin = await notebooks.saveEntry(notebookId: book.id, occurredAt: '2026-12-21T15:00:00-07:00',
        title: 'Quiet spring', place: const NbPlace(lat: 42.5, lon: -113.5, key: 'k0'));
      final oldPin = await notebooks.saveEntry(notebookId: book.id, occurredAt: '2026-12-21T15:00:00-07:00',
        title: 'Quiet camp', place: const NbPlace(lat: 42.5, lon: -113.5));
      (notebookBackend.entries.singleWhere((e) => e['id'] == oldPin.id)['place'] as Map).remove('key');
      final m = _Maps()
        ..groups = g.map
        ..notebooks = notebooks;
      await m.pump(tester);
      await g.settle(tester);
      Future<void> pick(MapPlace row) async {
        m.rig.backend.onSearch = (q, {near, meaning}) async =>
            MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [row]);
        m.nav.onQueryChanged(row.name);
        await m.nav.submitSearch();
        await tester.pump();
        await tester.tap(find.byKey(ValueKey('map-result-${row.id}')));
        await g.settle(tester);
      }
      final id = 'entry:${pin.id}';
      await pick(MapPlace(id: id, ref: id, source: 'mine', type: 'entry',
        name: 'Quiet spring', kind: '', lat: 42.5, lon: -113.5, detail: book.name));
      expect(find.byType(NotebookPinSheet), findsOneWidget);
      expect(find.byKey(const ValueKey('pin-directions')), findsOneWidget);
      Navigator.of(tester.element(find.byType(NotebookPinSheet))).pop();
      await g.settle(tester);
      m.rig.backend.saved.addAll([('Quiet spring', 42.5, -113.5), ('Quiet camp', 42.5, -113.5)]);
      m.rig.backend.onSearch = (q, {near, meaning}) async =>
          MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: const []);
      m.nav.onQueryChanged('uiet');
      await m.nav.submitSearch();
      await tester.pump();
      expect(find.byKey(const ValueKey('map-result-saved:k0')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-result-saved:k1')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('map-result-saved:k0')));
      await g.settle(tester);
      expect(tester.widget<NotebookPinSheet>(find.byType(NotebookPinSheet)).entry.id, pin.id);
      Navigator.of(tester.element(find.byType(NotebookPinSheet))).pop();
      await g.settle(tester);
      m.nav.onQueryChanged('uiet');
      await m.nav.submitSearch();
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('map-result-saved:k1')));
      await g.settle(tester);
      expect(tester.widget<NotebookPinSheet>(find.byType(NotebookPinSheet)).entry.id, oldPin.id);
      Navigator.of(tester.element(find.byType(NotebookPinSheet))).pop();
      await g.settle(tester);
      g.map.setMemberShown('sam', false);
      await pick(const MapPlace(id: 'member:sam', ref: 'sam', source: 'member', type: 'member',
        name: 'Sam', kind: 'Group', lat: 43.6, lon: -116.2, hidden: true, approximate: true, detail: 'Family · 3 min ago · Approximate area'));
      expect(find.byKey(const ValueKey('member-sheet-name')), findsOneWidget);
      expect(find.byKey(const ValueKey('member-show-area')), findsOneWidget);
      expect(find.byKey(const ValueKey('member-directions')), findsNothing);
      expect(g.map.memberShown('sam'), isFalse);
      await m.finish(tester);
      notebooks.dispose();
      await g.dispose(tester);
    });

    testWidgets('a tap on nothing drops a pin where it was, in place of the card that was open (no search of a name)', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.nav.select(_place('place:test:x', 'Sorrel Bakery', 42.5, -113.5, kind: 'Bakery'));
      await tester.pump();
      await m.tap(tester, 42.7, -113.2);
      expect(m.nav.selected?.id, 'loc:42.700000,-113.200000');
      expect(m.nav.selected?.matched, 'pin');
      expect(m.rig.backend.calls.where((c) => c.startsWith('search:') && !c.startsWith('search:42.7')), isEmpty);
      await m.finish(tester);
    });

    testWidgets('while a route is shown, a label opens nothing', (tester) async {
      final m = _Maps();
      await m.pump(tester);
      m.rig.backend.onRoute = (to, mode, from) async => MapRoute.fromJson(driveRouteJson(withStop: false));
      await tester.runAsync(() => m.nav.openDirections(driveDestination));
      await tester.pump();
      expect(m.nav.phase, NavPhase.previewing);
      m.camera.labels.add(_raw('Point', [-113.5, 42.5], {'name': 'Quillmoor'}));
      await m.tap(tester, 42.5, -113.5);
      expect(m.nav.phase, NavPhase.previewing);
      expect(m.rig.backend.calls.where((c) => c.startsWith('search:')), isEmpty);
      await m.finish(tester);
    });
  });
}

void main() {
  test('a layer point is readable for search without drawing it in the user layer', () async {
    final point = {..._raw('Point', [-113.5, 42.5], {'name': 'Camp'}), 'id': 1};
    final line = {..._raw('LineString', [[-113.5, 42.5], [-113.6, 42.6]], {'name': 'Approach'}), 'id': 2};
    final layers = UserLayersState((op, [id]) async => op == 'list'
        ? {'layers': [{'id': 'layer', 'kind': 'layer', 'name': 'Camp', 'visible': true}]}
        : {'features': [point, line]});
    addTearDown(layers.dispose);
    await layers.reload();
    expect((await layers.layerFeature('layer', 1))?.$2, point);
    final features = (await layers.mapGeoJson())['features'] as List;
    expect(features.single['geometry'], line['geometry']);
  });
  areaFitSettle = Duration.zero;
  TestWidgetsFlutterBinding.ensureInitialized();
  _pureTests();
  _screenTests();
  _areaScreenTests();
}
