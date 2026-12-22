import 'dart:async';
import 'dart:io';

import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/maps/maps_state.dart';
import 'package:cache/nav/map_search_results.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/units.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';
import 'support/groups_rig.dart';

class _StationaryPhonePosition implements PositionSource {
  @override
  Future<LocationPermissionState> permission() async => LocationPermissionState.granted;
  @override
  Future<LocationPermissionState> requestPermission() async => LocationPermissionState.granted;
  @override
  Future<bool> serviceEnabled() async => true;
  @override
  Future<Fix> current() async => fixAt(42.5, -113.8);
  @override
  // A held position remains subscribed while the phone stands still.
  Stream<Fix> stream() => StreamController<Fix>().stream;
  @override
  Future<void> openAppSettings() async {}
  @override
  Future<void> openLocationSettings() async {}
}

MapPlace place(String id, String name, {String type = 'place', double lat = 42.5, double lon = -113.5, String kind = 'Hospital'}) =>
    MapPlace(id: id, type: type, name: name, kind: kind, address: '1501 Hiland Ave, Burley, ID', lat: lat, lon: lon, matched: 'name');

Future<void> settle([int ms = 40]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late LocationService location;
  late FakeBackend backend;
  late FakeSpeaker speaker;
  late FakeNavPosition gps;
  late List<FollowMode> follows;
  late NavState nav;
  late List<NavEvent> events;
  var now = DateTime(2026, 10, 26, 12);

  final routeJson = fakeRouteJson();

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('nav');
    location = LocationService(source: _StationaryPhonePosition(), settingsDirOverride: dir);
    await location.init();
    backend = FakeBackend();
    speaker = FakeSpeaker();
    gps = FakeNavPosition();
    follows = [];
    events = [];
    now = DateTime(2026, 10, 26, 12);
    nav = NavState(
      backend: backend,
      location: location,
      speaker: speaker,
      positionSource: gps,
      fmt: const Fmt(UnitSystem.imperial),
      onFollow: follows.add,
      clock: () => now,
      searchDebounce: const Duration(milliseconds: 5),
      meaningDebounce: const Duration(milliseconds: 25),
      rerouteCooldown: const Duration(seconds: 8),
    );
    nav.events.listen(events.add);
  });

  tearDown(() {
    nav.dispose();
    location.dispose();
    dir.deleteSync(recursive: true);
  });

  test('snapshot opens exact preview without routing or guidance; restart sends full route', () async {
    final snapshot = MapRoute.fromJson(fakeRouteJson(id: 'saved-exact', mode: 'walk'));
    expect(nav.previewSnapshot(snapshot), isTrue);
    expect(nav.phase, NavPhase.previewing);
    expect(nav.route, same(snapshot));
    expect(nav.routes, hasLength(1));
    expect(nav.selected!.name, snapshot.destinationName);
    expect(nav.mode, 'walk');
    expect(nav.routeStart!.lat, snapshot.from['lat']);
    expect(backend.calls, isEmpty);
    expect(gps.starts, 0);
    expect(speaker.said, isEmpty);
    MapRoute? sent;
    backend.onProgress = (r, lat, lon) async {
      sent = r;
      return MapProgress.fromJson(fakeProgressJson(r.raw, 0));
    };
    location.publish(fixAt(42.5, -113.8));
    await nav.start();
    await settle();
    expect(sent!.raw, snapshot.raw);
    expect(backend.calls.first, 'progress:send');
    expect(nav.guiding, isTrue);
    final replacement = MapRoute.fromJson(fakeRouteJson(id: 'different'));
    expect(nav.previewSnapshot(replacement), isFalse);
    expect(nav.route!.routeId, 'saved-exact');
    await nav.end();
  });

  test('snapshot supersedes pending preview without a late recomputation replacing it', () async {
    final pending = Completer<MapRoute>();
    backend.onRoute = (_, mode, from) => pending.future;
    location.publish(fixAt(42.5, -113.8));
    final fetching = nav.openDirections(place('p', 'Old destination'));
    final snapshot = MapRoute.fromJson(fakeRouteJson(id: 'saved-exact'));
    nav.previewSnapshot(snapshot);
    pending.complete(MapRoute.fromJson(fakeRouteJson(id: 'late-old')));
    await fetching;
    expect(nav.route, same(snapshot));
    expect(nav.routing, isFalse);
  });

  group('search', () {
    test('a street from the keyword pass stays available when meaning fills the page', () async {
      const street = MapPlace(id: 'street:1', type: 'street', name: 'Kimberly Rd', kind: 'Street', lat: 42.5, lon: -114.4, score: 0.8);
      backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'off',
        results: meaning == true
          ? [for (var i = 0; i < 10; i++) place('place:$i', 'Market $i')]
          : [street]);
      nav.onQueryChanged('Kimberly Rd');
      await settle(16);
      expect(nav.results, [street]);
      await nav.submitSearch();
      expect(nav.results.where((p) => p.isCoordinates), isEmpty);
      expect(nav.results.where((p) => p.id == street.id), [street]);
      expect(nav.results.where((p) => p.type == 'place'), hasLength(10));
      const replacement = MapPlace(id: 'street:2', type: 'street', name: 'Kimberly Rd', kind: 'Street', lat: 42.5, lon: -114.4);
      backend.onSearch = (q, {near, meaning}) async =>
          MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [replacement]);
      await nav.placesChanged();
      expect(nav.results.where((p) => p.type == 'street'), [replacement]);
      backend.onSearch = (q, {near, meaning}) async =>
          MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: const []);
      await nav.placesChanged();
      expect(nav.results.where((p) => p.type == 'street'), isEmpty);
      nav.onQueryChanged('other text');
      await nav.submitSearch();
      expect(nav.results.where((p) => p.id == street.id), isEmpty);
    });

    testWidgets('live member rows update without a core search and a stale answer cannot replace them', (tester) async {
      final g = await GroupsRig.create(tester);
      final at = g.clock.subtract(const Duration(minutes: 3));
      g.fake
        ..add('g1', 'Family', who: [member('sam', 'Sam')])
        ..positions['g1'] = [position('sam', 'Sam', state: 'last_known', precision: 'approx', at: at)];
      await g.start(tester);
      g.map.setActive(true);
      await g.settle(tester);
      final maps = NavState(backend: backend, location: location, speaker: speaker, positionSource: gps,
        fmt: const Fmt(UnitSystem.imperial), groupsMap: g.map);
      final pending = Completer<MapSearchResponse>();
      final started = Completer<void>();
      backend.onSearch = (q, {near, meaning}) {
        if (q == 'old') {
          started.complete();
          return pending.future;
        }
        return Future.value(MapSearchResponse(query: q, kind: 'text', meaning: 'off', warningCode: 'no_places', results: const []));
      };
      maps.onQueryChanged('old');
      final earlier = maps.submitSearch();
      await started.future;
      maps.onQueryChanged('Sam');
      await maps.submitSearch();
      pending.complete(MapSearchResponse(query: 'old', kind: 'text', meaning: 'off', results: [place('old', 'Old')]));
      await earlier;
      expect(maps.results.single.ref, 'sam');
      expect(maps.results.single.detail, 'Family · Last known 3 min ago · Approximate area');
      expect(maps.placesState, PlacesState.none);
      final calls = backend.calls.length;
      g.map.setMemberShown('sam', false);
      expect(maps.results.single.hidden, isTrue);
      expect(g.map.members, isEmpty);
      g.map.setMemberShown('sam', true);
      expect(maps.results.single.name, 'Sam');
      expect(maps.results.single.hidden, isFalse);
      g.map.setGroupShown('g1', false);
      expect(maps.results.single.hidden, isTrue);
      g.map.setGroupShown('g1', true);
      g.clock = g.clock.add(const Duration(minutes: 1));
      await tester.pump(const Duration(seconds: 15));
      expect(maps.results.single.detail, 'Family · Last known 4 min ago · Approximate area');
      expect(backend.calls.length, calls);
      final members = List.generate(20, (_) => g.map.members.single);
      final samples = <int>[];
      for (var i = 0; i < 100; i++) {
        final watch = Stopwatch()..start();
        memberSearchResults('Sam', members, const GeoPoint(43.6, -116.24), g.clock);
        samples.add(watch.elapsedMicroseconds);
      }
      samples.sort();
      debugPrint('Member filter, 20 positions, 100 calls, p95 ${samples[94] / 1000} ms');
      maps.dispose();
      await g.dispose(tester);
    });

    test('typing shows the quick answer first and the answer by meaning when typing pauses', () async {
      backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(
            query: q,
            kind: 'text',
            meaning: meaning == true ? 'used' : 'off',
            results: [place('place:1', meaning == true ? 'By meaning' : 'By name')],
          );
      nav.setMapCentre(42.5, -113.8);
      nav.onQueryChanged('doctor');
      expect(nav.searching, isTrue);
      await settle(15);
      expect(nav.results.single.name, 'By name');
      await settle(60);
      expect(nav.results.single.name, 'By meaning');
      expect(backend.calls, ['search:doctor:k', 'search:doctor:m']);
      expect(nav.searching, isFalse);
    });

    test('an older answer never replaces a newer one, and typing on cancels the wait', () async {
      final slow = Completer<MapSearchResponse>();
      backend.onSearch = (q, {near, meaning}) {
        if (q == 'bur') return slow.future;
        return Future.value(MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [place('place:2', 'Burley')]));
      };
      nav.onQueryChanged('bur');
      await settle(12);
      nav.onQueryChanged('burley');
      await settle(60);
      slow.complete(MapSearchResponse(query: 'bur', kind: 'text', meaning: 'off', results: [place('place:9', 'Old')]));
      await settle();
      expect(nav.results.map((r) => r.name), ['Burley']);
    });

    test('clearing the field empties the list and closes nothing else', () async {
      backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [place('place:1', 'X')]);
      nav.onQueryChanged('x');
      await settle(60);
      nav.onQueryChanged('');
      expect(nav.results, isEmpty);
      expect(nav.searching, isFalse);
      expect(nav.searchOpen, isTrue);
    });

    test('a failed search says so; missing meaning search is told plainly', () async {
      backend.onSearch = (q, {near, meaning}) async => throw const CacheSearchException('not_configured', 'map search needs a places pack');
      nav.onQueryChanged('x');
      await settle(60);
      expect(nav.searchError, 'map search needs a places pack');
      backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'no_embedder', results: [place('place:1', 'X')]);
      await nav.submitSearch();
      expect(nav.searchError, isNull);
      // no query vector came (the search model is missing): no note; the search model comes with the first chat model
      expect(nav.searchNote, isNull);
      backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'no_vectors', results: [place('place:1', 'X')]);
      await nav.submitSearch();
      expect(nav.searchNote, contains('Matching words only'));
      // coordinates never get the note
      backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'coordinates', meaning: 'off', results: const []);
      await nav.submitSearch();
      expect(nav.searchNote, isNull);
    });

    test('choosing a result selects it and closes the list; choosing a category lists that kind of place', () async {
      backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [place('place:1', 'Walgreens', kind: 'Pharmacy')]);
      nav.select(place('place:1', 'Walgreens', kind: 'Pharmacy'));
      expect(nav.selected!.name, 'Walgreens');
      expect(nav.searchOpen, isFalse);
      nav.select(MapPlace(id: 'category:pharmacy', type: 'category', name: 'Pharmacy', kind: 'Category', lat: 0, lon: 0));
      expect(nav.query, 'Pharmacy');
      expect(nav.searchOpen, isTrue);
      await settle(60);
      expect(backend.calls.last, 'search:Pharmacy:m');
    });
  });

  group('the selected place', () {
    test('a dropped pin shows coordinates at once and the grid and Plus Code when the core answers', () async {
      backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'coordinates', meaning: 'off', results: [
            MapPlace(id: 'loc:1', type: 'coordinates', name: '43.6, -116.2', kind: 'Coordinates', address: '3.2 mi NE of Boise, ID', lat: 43.6, lon: -116.2, formats: {
              'decimal': '43.60000, -116.20000',
              'usng': '11T NK 12345 67890',
              'plus_code': '85M9G8VC+MM',
            }),
          ]);
      final done = nav.dropPin(43.6, -116.2);
      expect(nav.selected!.name, 'Pin 43.60, -116.20');
      expect(nav.selectedIsPin, isTrue);
      expect(nav.selected!.formats.keys, containsAll(['decimal', 'dms']));
      expect(nav.selected!.formats.containsKey('usng'), isFalse);
      await done;
      expect(nav.selected!.formats['usng'], '11T NK 12345 67890');
      expect(nav.selected!.formats['plus_code'], '85M9G8VC+MM');
      expect(nav.selected!.formats['dms'], contains('N'));
      expect(nav.selected!.address, '3.2 mi NE of Boise, ID');
      expect(nav.selected!.name, 'Pin 43.60, -116.20');
    });

    test('a pin still works when the core cannot answer', () async {
      backend.onSearch = (q, {near, meaning}) async => throw const CacheSearchException('not_configured', 'x');
      await nav.dropPin(43.6, -116.2);
      expect(nav.selected!.formats.keys, ['decimal', 'dms']);
    });

    test('a saved pin keeps its "Pin" name, so it reads as one place in a list', () async {
      backend.onSearch = (q, {near, meaning}) async => throw const CacheSearchException('not_configured', 'x');
      await nav.dropPin(40.7608, -111.891);
      await nav.savePlace(nav.selected!);
      await settle(5);
      expect(backend.saved.single.$1, 'Pin 40.76, -111.89');
    });

    test('distance is from the phone; clearing needs the map, not a route', () async {
      location.publish(fixAt(42.5, -113.8));
      final p = place('place:1', 'Far', lat: 42.5, lon: -113.5);
      nav.select(p);
      expect(nav.distanceFromHere(p)!, closeTo(24600, 800));
      nav.clearSelection();
      expect(nav.selected, isNull);
    });

    test('Save place saves it; Add to Home sends the stub event; an old core says it cannot', () async {
      final p = place('place:1', 'Walgreens', kind: 'Pharmacy');
      await nav.savePlace(p);
      await settle(5);
      expect(backend.saved.single.$1, 'Walgreens');
      expect(events.whereType<PlaceSaved>().single.place.id, 'place:1');
      nav.addToHome(p);
      await settle(5);
      expect(events.whereType<AddToHomeRequested>().single.place.name, 'Walgreens');
      backend.saveFails = true;
      await nav.savePlace(p);
      await settle(5);
      expect((events.last as NavNotice).text, contains('not available'));
    });
  });

  group('directions', () {
    test('routes come from the phone to the place, with their alternatives', () async {
      location.publish(fixAt(42.5, -113.8));
      final alt = fakeRouteJson(id: 'r2', alt: 1);
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson({...routeJson, 'alternatives': [alt]});
      await nav.openDirections(place('place:4', 'Cassia Regional Hospital'));
      expect(nav.phase, NavPhase.previewing);
      expect(nav.routes.map((r) => r.routeId), ['r1', 'r2']);
      expect(nav.route!.routeId, 'r1');
      nav.selectRoute(1);
      expect(nav.route!.routeId, 'r2');
      nav.selectRoute(7);
      expect(nav.route!.routeId, 'r2');
      expect(backend.calls.single, 'route:drive:Cassia Regional Hospital:from');
    });

    test('changing the way of travel asks again', () async {
      location.publish(fixAt(42.5, -113.8));
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(fakeRouteJson(id: 'r-$mode', mode: mode));
      await nav.openDirections(place('place:4', 'Cassia Regional Hospital'));
      await nav.setMode('walk');
      await nav.setMode('bike');
      expect(nav.route!.routeId, 'r-bike');
      expect(backend.calls, ['route:drive:Cassia Regional Hospital:from', 'route:walk:Cassia Regional Hospital:from', 'route:bike:Cassia Regional Hospital:from']);
      await nav.setMode('bike');
      expect(backend.calls.length, 3);
    });

    test('off-road: the mode and the land access are sent, and land access only with an off-road mode', () async {
      location.publish(fixAt(42.5, -113.8));
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(fakeRouteJson(id: 'r-$mode', mode: mode, offroad: true));
      await nav.openDirections(place('place:4', 'Cassia Regional Hospital'));
      expect(nav.offroad, isFalse);
      await nav.setMode('offroad_foot');
      expect(nav.offroad, isTrue);
      await nav.setLandAccess('strict');
      await nav.setMode('offroad_vehicle');
      await nav.setLandAccess('emergency');
      expect(nav.mode, 'offroad_vehicle');
      expect(nav.travel, isNull, reason: 'no choice on the screen is the assistant\'s vehicle route');
      await nav.setMode('drive');
      // the land access stays for the next off-road route, but is not sent with drive
      await nav.setLandAccess('pragmatic');
      expect(backend.calls, [
        'route:drive:Cassia Regional Hospital:from',
        'route:offroad_foot:Cassia Regional Hospital:from',
        'route:offroad_foot:Cassia Regional Hospital:from',
        'route:offroad_vehicle:Cassia Regional Hospital:from',
        'route:offroad_vehicle:Cassia Regional Hospital:from',
        'route:drive:Cassia Regional Hospital:from',
      ]);
      expect(backend.landAccesses, [null, 'pragmatic', 'strict', 'strict', 'emergency', null]);
      expect(nav.route!.routeId, 'r-drive');
    });

    test('off-road without off-road data for the area says what is needed', () async {
      location.publish(fixAt(42.5, -113.8));
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson({
            'ok': false, 'route_id': 'x', 'mode': mode,
            'errors': [{'code': 'not_set_up', 'message': 'Off-road directions need off-road data for this area'}],
          });
      await nav.setMode('offroad_foot');
      await nav.openDirections(place('place:4', 'Far'));
      expect(nav.routeError, 'Off-road needs off-road data for this area');
      expect(nav.offroadDataMissing, isTrue);
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(fakeRouteJson(mode: mode));
      await nav.setMode('walk');
      expect(nav.offroadDataMissing, isFalse);
      expect(nav.routeError, isNull);
      expect(nav.routes, isNotEmpty);
    });

    test('a trip whose road data is not on the device says so, and what to do; 170, 171 and 442 are never "too far"', () async {
      location.publish(fixAt(42.5, -113.8));
      for (final end in ['from', 'to', 'via']) {
        backend.onRoute = (to, mode, from) async => MapRoute.fromJson({
              'ok': false, 'route_id': 'x', 'mode': 'drive',
              'errors': [{'code': 'no_road_data', 'message': 'No path could be found for input', 'end': end}],
            });
        await nav.openDirections(place('place:4', 'Far'));
        expect(nav.routeError, "Road data for this trip isn't on this device yet. Connect and try again.", reason: end);
      }
      expect(NavState.routeErrorText(MapRoute.fromJson({'ok': false, 'route_id': 'x', 'mode': 'drive', 'errors': [{'code': 'too_far', 'message': 'm'}]})),
          'These places are too far apart for one trip');
    });

    test('no position is said plainly; a route that cannot be made is explained', () async {
      await nav.openDirections(place('place:4', 'Far'));
      expect(nav.routeError, contains('position is not known'));
      expect(nav.routes, isEmpty);
      location.publish(fixAt(42.5, -113.8));
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson({
            'ok': false, 'route_id': 'x', 'mode': 'drive', 'errors': [{'code': 'no_route', 'message': 'No route found'}],
          });
      await nav.setMode('walk');
      await nav.openDirections(place('place:4', 'Far'));
      expect(nav.routeError, 'No way found between these places');
      backend.onRoute = (to, mode, from) async => throw const CacheSearchException('unsupported', 'x');
      await nav.openDirections(place('place:4', 'Far'));
      expect(nav.routeError, contains('not available in this build'));
    });

    test('an off-road route with no off-road data on the phone is flagged', () async {
      location.publish(fixAt(42.5, -113.8));
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson({...routeJson, 'warnings': [{'code': 'offroad_unavailable', 'end': 'to', 'gap_m': 900}]});
      await nav.openDirections(place('place:4', 'Far'));
      await settle(5);
      expect((events.last as NavNotice).text, contains('off the roads'));
    });

    for (final (reasons, text) in [
      (['not_downloaded'], 'Part of this trip is off the roads, and the off-road data for this area isn\'t on the phone.'),
      (['no_data'], 'Part of this trip is off the roads, and there is no off-road data for this area.'),
      (['no_way_found'], 'Part of this trip is off the roads, and Cache couldn\'t find an off-road way there.'),
      (['something_new'], 'Part of this trip is off the roads, and the off-road map data is not on this device'),
      (<String>[], 'Part of this trip is off the roads, and the off-road map data is not on this device'),
      (['no_data', 'not_downloaded'], 'Part of this trip is off the roads, and there is no off-road data for this area.'),
    ]) {
      test('the off-road notice follows the warning\'s reason: $reasons', () async {
        location.publish(fixAt(42.5, -113.8));
        backend.onRoute = (to, mode, from) async => MapRoute.fromJson({
              ...routeJson,
              'warnings': [
                if (reasons.isEmpty) {'code': 'offroad_unavailable', 'end': 'to', 'gap_m': 900},
                for (final r in reasons) {'code': 'offroad_unavailable', 'end': 'to', 'gap_m': 900, 'reason': r},
              ],
            });
        await nav.openDirections(place('place:4', 'Far'));
        await settle(5);
        expect((events.last as NavNotice).text, text);
      });
    }

    test('a route with the off-road data gap warning shows the notice; a route without it shows none', () async {
      location.publish(fixAt(42.5, -113.8));
      const text = 'Off-road data missing here, so the route goes around it.';
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson({
            ...routeJson,
            'warnings': [
              {'code': 'offroad_data_gap', 'reason': 'missing_data'},
            ],
          });
      await nav.openDirections(place('place:4', 'Far'));
      await settle(5);
      expect([for (final e in events) if (e is NavNotice) e.text], [text]);
      events.clear();
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(routeJson);
      await nav.openDirections(place('place:5', 'Near'));
      await settle(5);
      expect(events.whereType<NavNotice>().where((n) => n.text.contains('Off-road data missing')), isEmpty);
    });

    test('both warnings: the off-road-unavailable notice first, then the data gap notice', () async {
      location.publish(fixAt(42.5, -113.8));
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson({
            ...routeJson,
            'warnings': [
              {'code': 'offroad_data_gap', 'reason': 'missing_data'},
              {'code': 'offroad_unavailable', 'end': 'to', 'gap_m': 900, 'reason': 'no_data'},
            ],
          });
      await nav.openDirections(place('place:4', 'Far'));
      await settle(5);
      final texts = [for (final e in events) if (e is NavNotice) e.text];
      expect(texts, ['Part of this trip is off the roads, and there is no off-road data for this area.', 'Off-road data missing here, so the route goes around it.']);
    });

    test('backing out returns to the map with the place still chosen', () async {
      location.publish(fixAt(42.5, -113.8));
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(routeJson);
      await nav.openDirections(place('place:4', 'Far'));
      nav.cancelDirections();
      expect(nav.phase, NavPhase.browsing);
      expect(nav.selected!.name, 'Far');
      expect(nav.routes, isEmpty);
    });
  });

  group('guidance', () {
    Future<void> startOn(Map<String, dynamic> json) async {
      location.publish(fixAt(42.5, -113.8));
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(json);
      await nav.openDirections(place('place:4', 'Cassia Regional Hospital'));
      await nav.start();
    }

    MapProgress p(Map<String, dynamic> json, double f, {double offset = 0, bool off = false, int count = 0, bool arrived = false}) =>
        MapProgress.fromJson(fakeProgressJson(json, f, offset: offset, offRoute: off, offCount: count, arrived: arrived));

    test('Start turns the map to the heading, starts the position service with its notification, and speaks the opening', () async {
      await startOn(routeJson);
      expect(nav.phase, NavPhase.guiding);
      expect(follows, [FollowMode.headingUp]);
      expect(gps.starts, 1);
      expect(gps.title, 'Cassia Regional Hospital'.isEmpty ? '' : 'Cache navigation');
      expect(gps.text, contains('Cassia Regional Hospital'));
      backend.progressQueue.add(p(routeJson, 0.01));
      gps.controller.add(fixAt(42.5, -113.797, heading: 90));
      await settle();
      expect(nav.progress!.current.index, 0);
      expect(speaker.said.first, startsWith('Starting navigation to Cassia Regional Hospital.'));
      expect(speaker.said.first, contains('Drive east on Main Street.'));
      // the fix went on to the map's position
      expect(location.fix!.lon, -113.797);
    });

    test('Start never waits on a permission prompt: the position service starts at once', () async {
      location.publish(fixAt(42.5, -113.8));
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(routeJson);
      await nav.openDirections(place('place:4', 'Cassia Regional Hospital'));
      final started = nav.start();
      expect(gps.starts, 1, reason: 'started before anything is awaited');
      await started;
      expect(nav.phase, NavPhase.guiding);
    });

    test('a late route selection during guidance is ignored', () async {
      location.publish(fixAt(42.5, -113.8));
      final alt = fakeRouteJson(id: 'late-alt', alt: 1);
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson({...routeJson, 'alternatives': [alt]});
      await nav.openDirections(place('place:4', 'Cassia Regional Hospital'));
      await nav.start();

      final selectedBefore = nav.route;
      final indexBefore = nav.routeIndex;
      nav.selectRoute(1);

      expect(nav.phase, NavPhase.guiding);
      expect(nav.route, same(selectedBefore));
      expect(nav.routeIndex, indexBefore);
    });

    test('each turn is announced as it comes, once per stage', () async {
      await startOn(routeJson);
      for (final f in [0.01, 0.2, 0.3, 0.31, 0.32, 0.325, 0.33]) {
        backend.progressQueue.add(p(routeJson, f));
        gps.controller.add(fixAt(42.5, -113.8 + 0.3 * f));
        await settle(15);
      }
      final turns = speaker.said.skip(1).toList();
      // total 24.6 km: the turn at 13/40 is 8 km along; the stages are 800, 300 and 90 m before it
      expect(turns.where((t) => t.contains('turn left onto Road 1')).length, greaterThanOrEqualTo(1));
      expect(turns.toSet().length, turns.length, reason: 'nothing is said twice');
    });

    test('the voice can be switched off and on; End stops the speech', () async {
      await startOn(routeJson);
      nav.toggleVoice();
      expect(nav.voiceOn, isFalse);
      expect(speaker.stops, 1);
      backend.progressQueue.add(p(routeJson, 0.01));
      gps.controller.add(fixAt(42.5, -113.799));
      await settle();
      expect(speaker.said, isEmpty);
      nav.toggleVoice();
      expect(nav.voiceOn, isTrue);
    });

    test('leaving the route for a few fixes asks for a new one from the fix, once, and says so', () async {
      await startOn(routeJson);
      backend.progressQueue.add(p(routeJson, 0.1));
      gps.controller.add(fixAt(42.5, -113.77));
      await settle();
      final newRoute = fakeRouteJson(id: 'r-new');
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(newRoute);
      backend.progressQueue.add(p(routeJson, 0.12, offset: 200, off: true, count: 3));
      gps.controller.add(fixAt(42.51, -113.76));
      await settle(60);
      expect(speaker.said, contains('Rerouting.'));
      expect(nav.route!.routeId, 'r-new');
      expect(nav.rerouting, isFalse);
      expect(backend.calls.where((c) => c.startsWith('route:')).length, 2);
      // the new route is sent whole to the core with the next fix
      backend.onProgress = (r, lat, lon) async => p(newRoute, 0.0);
      gps.controller.add(fixAt(42.51, -113.76));
      await settle();
      expect(backend.calls.last, 'progress:send');
      expect(nav.progress!.routeId, 'r-new');
    });

    test('a second off-route answer inside the cooldown does not reroute again', () async {
      await startOn(routeJson);
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(fakeRouteJson(id: 'r-new'));
      backend.onProgress = (r, lat, lon) async => p(routeJson, 0.12, offset: 200, off: true, count: 4);
      gps.controller.add(fixAt(42.51, -113.76));
      await settle(40);
      // the new route is also "off" in this stand-in core
      gps.controller.add(fixAt(42.512, -113.76));
      await settle(40);
      expect(backend.calls.where((c) => c.startsWith('route:')).length, 2, reason: 'one to preview, one reroute');
      now = now.add(const Duration(seconds: 20));
      gps.controller.add(fixAt(42.513, -113.76));
      await settle(40);
      expect(backend.calls.where((c) => c.startsWith('route:')).length, 3);
    });

    test('arriving says so, shows it, and Done clears the place', () async {
      await startOn(routeJson);
      backend.progressQueue.add(p(routeJson, 1.0, arrived: true));
      gps.controller.add(fixAt(42.5, -113.5));
      await settle();
      expect(nav.arrived, isTrue);
      expect(speaker.said.last, 'You have arrived at Cassia Regional Hospital.');
      await nav.finish();
      expect(nav.phase, NavPhase.browsing);
      expect(nav.selected, isNull);
      expect(gps.stops, greaterThanOrEqualTo(1));
      expect(follows.last, FollowMode.follow);
    });

    test('End stops the position service and the voice and leaves the place selected', () async {
      await startOn(routeJson);
      await nav.end();
      expect(nav.phase, NavPhase.browsing);
      expect(nav.selected!.name, 'Cassia Regional Hospital');
      expect(gps.stops, 1);
      expect(speaker.stops, 1);
      // fixes after the end are ignored
      final before = backend.calls.where((c) => c.startsWith('progress')).length;
      gps.controller.add(fixAt(42.5, -113.7));
      await settle();
      expect(backend.calls.where((c) => c.startsWith('progress')).length, before);
    });

    test('fixes that come while the core is busy are not queued up: the newest one is used', () async {
      await startOn(routeJson);
      final gate = Completer<void>();
      final seen = <double>[];
      backend.onProgress = (r, lat, lon) async {
        seen.add(lon);
        if (seen.length == 1) await gate.future;
        return p(routeJson, 0.1);
      };
      gps.controller.add(fixAt(42.5, -113.79));
      await settle(10);
      gps.controller.add(fixAt(42.5, -113.78));
      gps.controller.add(fixAt(42.5, -113.77));
      gps.controller.add(fixAt(42.5, -113.76));
      await settle(10);
      gate.complete();
      await settle(40);
      expect(seen, [-113.79, -113.76]);
    });

    test('a core that lost the route is sent it again', () async {
      await startOn(routeJson);
      var calls = 0;
      backend.onProgress = (r, lat, lon) async {
        calls++;
        if (calls == 2) throw const CacheSearchException('not_found', 'no route');
        return p(routeJson, 0.1);
      };
      gps.controller.add(fixAt(42.5, -113.79));
      await settle(20);
      gps.controller.add(fixAt(42.5, -113.78));
      await settle(20);
      gps.controller.add(fixAt(42.5, -113.77));
      await settle(20);
      // (the first call is the one Start makes with the fix it already has; the stand-in had no answer for it)
      expect(backend.calls.where((c) => c.startsWith('progress')).toList().skip(1), ['progress:send', 'progress:id', 'progress:send']);
    });

    test('an off-road leg is announced when it begins, with the way to head', () async {
      final off = fakeRouteJson(offroad: true);
      await startOn(off);
      for (final f in [0.05, 0.6, 0.76, 0.8]) {
        backend.progressQueue.add(p(off, f));
        gps.controller.add(fixAt(42.5, -113.8 + 0.3 * f));
        await settle(15);
      }
      expect(speaker.said.any((s) => s.toLowerCase().contains('leave the road and head east')), isTrue, reason: speaker.said.join(' | '));
      expect(speaker.said.any((s) => s.contains('climbing')), isTrue);
    });
  });

  group('when guidance is over', () {
    MapPlace spot(String id, String name, double lat, double lon) =>
        MapPlace(id: id, type: 'place', name: name, kind: '', lat: lat, lon: lon, matched: 'name');

    /// Guidance running on a route to a made-up place, from the stand-in route's own start.
    Future<Map<String, dynamic>> guideTo(String name) async {
      final json = fakeRouteJson(name: name);
      location.publish(fixAt(42.5, -113.8));
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(json);
      await nav.openDirections(spot('place:20', name, 42.5, -113.5));
      await nav.start();
      return json;
    }

    test('a second request after guidance uses the phone\'s current position, not the last fix of the trip', () async {
      final json = await guideTo('Juniper Depot');
      backend.progressQueue.add(MapProgress.fromJson(fakeProgressJson(json, 0.5)));
      gps.controller.add(fixAt(42.5, -113.65, heading: 90));
      await settle();
      expect(nav.here!.lon, -113.65, reason: 'while guiding, directions start at the guidance fix');
      await nav.end();
      expect(nav.lastFix, isNull);
      // The phone goes somewhere else with no guidance running.
      location.publish(fixAt(42.7, -113.9));
      expect(nav.here!.lat, 42.7);
      expect(nav.here!.lon, -113.9);
      final next = spot('place:21', 'Quartz Landing', 42.7, -113.9);
      expect(nav.distanceFromHere(next), closeTo(0, 0.01), reason: 'a place card measures from the phone too');
      await nav.openDirections(next);
      expect(backend.froms.last!['lat'], 42.7);
      expect(backend.froms.last!['lon'], -113.9);
      expect(nav.routeStart!.lat, 42.7);
      expect(nav.routeStart!.lon, -113.9);
    });

    test('after arrival the position keeps moving (here, the map\'s fix, follow) with no progress or re-route, until End', () async {
      final json = await guideTo('Juniper Depot');
      backend.progressQueue.add(MapProgress.fromJson(fakeProgressJson(json, 1.0, arrived: true)));
      gps.controller.add(fixAt(42.5, -113.5));
      await settle();
      expect(nav.arrived, isTrue);
      expect(nav.phase, NavPhase.guiding, reason: 'the arrived banner stays until End');
      final progressCalls = backend.calls.where((c) => c.startsWith('progress')).length;
      final followsBefore = List.of(follows);
      var notified = 0;
      void count() => notified++;
      nav.addListener(count);
      // The phone moves on after arrival (into a car park).
      gps.controller.add(fixAt(42.501, -113.502, heading: 180));
      await settle();
      expect(nav.lastFix, isNotNull, reason: 'the position after arrival is still the vehicle');
      expect(nav.lastFix!.lon, -113.502);
      expect(nav.here!.lat, 42.501);
      expect(nav.here!.lon, -113.502);
      expect(location.fix!.lon, -113.502, reason: 'the phone map\'s marker and follow camera read this fix');
      expect(notified, greaterThan(0), reason: 'the car bridge and the phone UI are told the position moved');
      gps.controller.add(fixAt(42.502, -113.504, heading: 180));
      await settle();
      expect(location.fix!.lon, -113.504);
      expect(nav.here!.lon, -113.504);
      expect(backend.calls.where((c) => c.startsWith('progress')).length, progressCalls, reason: 'no progress call after arrival');
      expect(backend.calls.where((c) => c.startsWith('route:')), hasLength(1), reason: 'no re-route after arrival');
      expect(follows, followsBefore, reason: 'the follow camera is not switched at arrival');
      expect(nav.arrived, isTrue);
      expect(gps.stops, 0, reason: 'the position service runs until End');
      nav.removeListener(count);
      await nav.end();
      expect(gps.stops, 1, reason: 'End lets the position service go');
      expect(nav.lastFix, isNull);
      expect(location.streamHealthy, isTrue, reason: 'End gives the map its own position stream back');
      final after = backend.calls.length;
      gps.controller.add(fixAt(42.6, -113.6));
      await settle();
      expect(backend.calls.length, after);
      expect(nav.lastFix, isNull);
    });

    Future<void> arriveAt(Map<String, dynamic> json) async {
      backend.progressQueue.add(MapProgress.fromJson(fakeProgressJson(json, 1.0, arrived: true)));
      gps.controller.add(fixAt(42.5, -113.5));
      await settle();
      expect(nav.arrived, isTrue);
    }

    test('with no End after arrival, guidance ends by itself once, the way End does', () async {
      nav.arrivalEndAfter = const Duration(milliseconds: 300);
      final json = await guideTo('Juniper Depot');
      await arriveAt(json);
      expect(nav.guiding, isTrue);
      await settle(60);
      expect(nav.guiding, isTrue, reason: 'not before the time is up');
      expect(gps.stops, 0);
      await settle(400);
      expect(nav.phase, NavPhase.browsing);
      expect(nav.arrived, isFalse);
      expect(nav.selected!.name, 'Juniper Depot', reason: 'as End: the place stays selected');
      expect(gps.stops, 1, reason: 'the position service is let go');
      expect(speaker.stops, 1);
      expect(nav.lastFix, isNull);
      expect(location.streamHealthy, isTrue, reason: 'the map has its own position stream back');
      expect(follows.last, FollowMode.follow);
      await settle(400);
      expect(gps.stops, 1, reason: 'once');
      expect(speaker.stops, 1);
    });

    test('End before the time is up cancels the end by itself: nothing happens later', () async {
      nav.arrivalEndAfter = const Duration(milliseconds: 150);
      final json = await guideTo('Juniper Depot');
      await arriveAt(json);
      await nav.end();
      expect(gps.stops, 1);
      // A new drive at once: the old arrival's timer must not end it.
      backend.onProgress = (r, lat, lon) async => MapProgress.fromJson(fakeProgressJson(r.raw, 0.2));
      await nav.openDirections(spot('place:21', 'Quartz Landing', 42.6, -113.6));
      await nav.start();
      await settle(300);
      expect(nav.guiding, isTrue);
      expect(nav.arrived, isFalse);
      expect(gps.stops, 1);
      expect(speaker.stops, 1);
      await nav.end();
    });

    test('a new route after arrival cancels the end by itself', () async {
      nav.arrivalEndAfter = const Duration(milliseconds: 150);
      final json = await guideTo('Juniper Depot');
      await arriveAt(json);
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(fakeRouteJson(id: 'r-second', name: 'Quartz Landing'));
      await nav.openDirections(spot('place:21', 'Quartz Landing', 42.6, -113.6));
      expect(nav.phase, NavPhase.previewing);
      expect(gps.stops, 1, reason: 'the new route ended the arrived guidance');
      backend.onProgress = (r, lat, lon) async => MapProgress.fromJson(fakeProgressJson(r.raw, 0.2));
      await nav.start();
      await settle(300);
      expect(nav.guiding, isTrue, reason: 'the new drive is not ended by the old arrival');
      expect(nav.route!.routeId, 'r-second');
      expect(gps.stops, 1);
      await nav.end();
    });

    test('arrival is final: later fixes neither reroute nor speak; the position service is let go at End', () async {
      final json = await guideTo('Juniper Depot');
      expect(location.streamHealthy, isFalse, reason: 'guidance holds the map\'s own position stream');
      // The core answers the fix at the door with "arrived", slowly; the next fix, a walk away from the line, is "off route".
      final gate = Completer<void>();
      var asked = 0;
      backend.onProgress = (r, lat, lon) async {
        asked++;
        if (asked == 1) {
          await gate.future;
          return MapProgress.fromJson(fakeProgressJson(json, 1.0, arrived: true));
        }
        return MapProgress.fromJson(fakeProgressJson(json, 0.99, offset: 200, offRoute: true, offCount: 3));
      };
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(fakeRouteJson(id: 'r-new', name: 'Juniper Depot'));
      gps.controller.add(fixAt(42.5, -113.5));
      await settle(10);
      gps.controller.add(fixAt(42.502, -113.5));
      await settle(10);
      gate.complete();
      await settle(40);
      expect(nav.arrived, isTrue);
      expect(nav.phase, NavPhase.guiding, reason: 'the arrived banner stays until it is dismissed');
      expect(nav.progress!.arrived, isTrue);
      expect(speaker.said.last, 'You have arrived at Juniper Depot.');
      expect(asked, 1, reason: 'the fix that was waiting is not followed after arrival');
      expect(gps.stops, 0, reason: 'the position keeps coming after arrival: the service stops at End');
      expect(location.streamHealthy, isFalse, reason: 'guidance still holds the map\'s own position stream');
      // Fixes after arrival reach no progress, re-route or prompt.
      gps.controller.add(fixAt(42.504, -113.5));
      await settle(40);
      expect(asked, 1);
      expect(speaker.said, isNot(contains('Rerouting.')));
      expect(speaker.said.last, 'You have arrived at Juniper Depot.');
      expect(backend.calls.where((c) => c.startsWith('route:')), hasLength(1), reason: 'only the preview asked for a route');
      expect(nav.route!.routeId, 'r1');
      expect(nav.arrived, isTrue);
      await nav.finish();
      expect(gps.stops, 1);
      expect(location.streamHealthy, isTrue, reason: 'the map has its own position stream back');
      expect(nav.phase, NavPhase.browsing);
      expect(nav.arrived, isFalse);
      expect(nav.selected, isNull);
    });

    test('directions asked for while guiding end guidance first: no position service is left running', () async {
      await guideTo('Juniper Depot');
      expect(gps.starts, 1);
      expect(location.streamHealthy, isFalse, reason: 'guidance holds the map\'s own position stream');
      backend.onRoute = (to, mode, from) async => MapRoute.fromJson(fakeRouteJson(id: 'r-second', name: 'Quartz Landing'));
      await nav.openDirections(spot('place:21', 'Quartz Landing', 42.6, -113.6));
      expect(nav.phase, NavPhase.previewing);
      expect(nav.selected!.name, 'Quartz Landing');
      expect(nav.route!.routeId, 'r-second');
      expect(gps.stops, 1, reason: 'the position service was stopped');
      expect(speaker.stops, 1);
      expect(location.streamHealthy, isTrue, reason: 'the hold on the map\'s position stream was released');
      expect(follows.last, FollowMode.follow);
      // No fix reaches guidance any more.
      final before = backend.calls.where((c) => c.startsWith('progress')).length;
      gps.controller.add(fixAt(42.5, -113.7));
      await settle();
      expect(backend.calls.where((c) => c.startsWith('progress')).length, before);
      // Backing out of the preview leaves nothing to stop.
      nav.cancelDirections();
      expect(nav.phase, NavPhase.browsing);
      expect(gps.stops, 1);
    });
  });

  group('the road router is let go after guidance', () {
    Future<void> startGuidance() async {
      backend.onProgress = (r, lat, lon) async => MapProgress.fromJson(fakeProgressJson(r.raw, 0));
      expect(nav.previewSnapshot(MapRoute.fromJson(fakeRouteJson(id: 'rm'))), isTrue);
      location.publish(fixAt(42.5, -113.8));
      await nav.start();
      await settle();
      expect(nav.guiding, isTrue);
    }

    test('guidance ends with no route on screen: one release, and not before', () async {
      await startGuidance();
      expect(backend.routerReleases, 0, reason: 'never during guidance');
      await nav.end();
      await settle();
      expect(nav.routes, isEmpty);
      expect(backend.routerReleases, 1);
      await nav.end();
      nav.cancelDirections();
      await settle();
      expect(backend.routerReleases, 1, reason: 'once per guidance session');
    });

    test('a preview without a drive never releases', () async {
      expect(nav.previewSnapshot(MapRoute.fromJson(fakeRouteJson(id: 'rm'))), isTrue);
      nav.appBackgrounded();
      nav.cancelDirections();
      await settle();
      expect(backend.routerReleases, 0);
    });

    test('clearing a routed preview releases once; background keeps a visible preview', () async {
      location.publish(fixAt(42.5, -113.8));
      backend.routerHeld = true;
      backend.onRoute = (_, _, _) async => MapRoute.fromJson(fakeRouteJson(id: 'preview'));
      await nav.openDirections(place('preview-destination', 'Preview destination'));
      nav.appBackgrounded();
      await settle();
      expect(backend.routerReleases, 0, reason: 'a previewed route still needs its router');
      nav.cancelDirections();
      await settle();
      expect(backend.routerReleases, 1);
      nav.appBackgrounded();
      await settle();
      expect(backend.routerReleases, 1, reason: 'the idle router is released once');
    });

    test('clearing a route during its core call waits for that call before release', () async {
      final pending = Completer<MapRoute>();
      location.publish(fixAt(42.5, -113.8));
      backend.routerHeld = true;
      backend.onRoute = (_, _, _) => pending.future;
      final fetch = nav.openDirections(place('pending-destination', 'Pending destination'));
      await settle(1);
      nav.cancelDirections();
      await settle(1);
      expect(backend.routerReleases, 0, reason: 'the route call is still in flight');
      pending.complete(MapRoute.fromJson(fakeRouteJson(id: 'cancelled')));
      await fetch;
      await settle();
      expect(backend.routerReleases, 1);
    });

    test('backgrounding during guidance keeps the router; End releases it once', () async {
      await startGuidance();
      nav.appBackgrounded();
      await settle();
      expect(backend.routerReleases, 0);
      await nav.end();
      await settle();
      nav.appBackgrounded();
      await settle();
      expect(backend.routerReleases, 1);
    });

    test('a route preview opened as End returns keeps the pending router release from running', () async {
      await startGuidance();
      await nav.end();
      final snapshot = MapRoute.fromJson(fakeRouteJson(id: 'immediate-preview'));
      expect(nav.previewSnapshot(snapshot), isTrue);
      await settle();
      expect(nav.route, same(snapshot));
      expect(backend.routerReleases, 0);
    });

    test('arrival keeps the router while guidance is active, then releases on automatic End', () async {
      nav.arrivalEndAfter = const Duration(milliseconds: 100);
      await startGuidance();
      backend.onProgress = (r, lat, lon) async => MapProgress.fromJson(fakeProgressJson(r.raw, 1, arrived: true));
      gps.controller.add(fixAt(42.5, -113.5));
      await settle();
      expect(nav.arrived, isTrue);
      expect(backend.routerReleases, 0, reason: 'arrival remains active guidance until its end timer');
      await settle(120);
      expect(nav.guiding, isFalse);
      expect(backend.routerReleases, 1);
    });

    test('a preview after the drive does not release again', () async {
      await startGuidance();
      await nav.end();
      await settle();
      expect(nav.previewSnapshot(MapRoute.fromJson(fakeRouteJson(id: 'rm2'))), isTrue);
      nav.cancelDirections();
      await settle();
      expect(backend.routerReleases, 1);
    });

    test('backing out of a drive that has no route left releases once guidance is not running', () async {
      await startGuidance();
      nav.cancelDirections();
      await settle();
      expect(backend.routerReleases, 1);
    });

    test('a failed release is not an error for the app', () async {
      backend.releaseFails = true;
      await startGuidance();
      await nav.end();
      await settle();
      expect(backend.routerReleases, 1);
      expect(nav.guiding, isFalse);
    });
  });
}
