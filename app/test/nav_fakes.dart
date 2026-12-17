import 'dart:async';
import 'dart:math' as math;

import 'package:cache/location/position_source.dart';
import 'package:cache/nav/nav_backend.dart';
import 'package:cache/nav/nav_position.dart';
import 'package:cache/nav/speaker.dart';
import 'package:cache/nav/voice_guidance/voice_note.dart';
import 'package:cache/roads/road_geo.dart' show LL, distanceM;
import 'package:cache_search/cache_search.dart';

/// polyline6 encoder, so the tests can write the geometry the core writes.
String encodePolyline6(List<GeoPoint> pts) {
  final out = StringBuffer();
  var plat = 0, plon = 0;
  void put(int v) {
    var x = v < 0 ? ~(v << 1) : (v << 1);
    while (x >= 0x20) {
      out.writeCharCode(((0x20 | (x & 0x1f)) + 63));
      x >>= 5;
    }
    out.writeCharCode(x + 63);
  }

  for (final p in pts) {
    final la = (p.lat * 1e6).round(), lo = (p.lon * 1e6).round();
    put(la - plat);
    put(lo - plon);
    plat = la;
    plon = lo;
  }
  return out.toString();
}

double metersBetween(GeoPoint a, GeoPoint b) {
  final k = math.cos(a.lat * math.pi / 180);
  final dx = (b.lon - a.lon) * k * 111320, dy = (b.lat - a.lat) * 110574;
  return math.sqrt(dx * dx + dy * dy);
}

/// A route east along 42.5N from -113.8, with a stretch of open ground in the middle when [offroad]: maneuvers are
/// start, left onto Road 1, right onto Road 2, (off-road leg), arrival.
Map<String, dynamic> fakeRouteJson({String id = 'r1', String mode = 'drive', bool offroad = false, int alt = 0, String name = 'Cassia Regional Hospital'}) {
  const n = 40;
  final pts = [for (var i = 0; i <= n; i++) GeoPoint(42.5 + (alt > 0 ? 0.002 * alt * math.sin(i / n * math.pi) : 0), -113.8 + 0.3 * i / n)];
  final total = metersBetween(pts.first, pts.last);
  double at(int i) => total * i / n;
  final cuts = offroad ? [0, 10, 20, 30, n] : [0, 13, 27, n];
  final types = offroad ? ['start', 'left', 'right', 'none', 'destination'] : ['start', 'left', 'right', 'destination'];
  final kinds = offroad ? ['road', 'road', 'road', 'offroad', 'road'] : ['road', 'road', 'road', 'road'];
  final instr = offroad
      ? ['Drive east on Main Street.', 'Turn left onto Road 1.', 'Turn right onto Road 2.', 'Off-road E 0.1 mi, steep (+30 m)', 'You have arrived at your destination.']
      : ['Drive east on Main Street.', 'Turn left onto Road 1.', 'Turn right onto Road 2.', 'You have arrived at your destination.'];
  final maneuvers = <Map<String, dynamic>>[];
  for (var i = 0; i < types.length; i++) {
    final b = cuts[math.min(i, cuts.length - 1)];
    final e = i + 1 < cuts.length ? cuts[i + 1] : cuts.last;
    final isOff = kinds[i] == 'offroad';
    maneuvers.add({
      'index': i, 'kind': isOff ? 'offroad' : 'road', 'type': types[i], 'instruction': instr[i], 'street_names': isOff ? [] : ['Road $i'],
      'distance_m': at(e) - at(b), 'duration_s': ((at(e) - at(b)) / 20).round(), 'lat': pts[b].lat, 'lon': pts[b].lon,
      'begin_index': b, 'end_index': e, 'bearing_deg': 90, 'cardinal': 'E', 'travel': isOff ? 'foot' : mode,
      if (isOff) ...{'grade_class': 'steep', 'elev_gain_m': 30, 'elev_loss_m': 0, 'terrain': 'shrubland'},
    });
  }
  final segments = <Map<String, dynamic>>[
    if (!offroad) {'kind': 'road', 'travel': mode, 'start_index': 0, 'end_index': n, 'distance_m': total}
    else ...[
      {'kind': 'road', 'travel': mode, 'start_index': 0, 'end_index': 30, 'distance_m': at(30)},
      {'kind': 'offroad', 'travel': 'foot', 'start_index': 30, 'end_index': n, 'distance_m': total - at(30)},
    ],
  ];
  return {
    'ok': true, 'route_id': id, 'mode': mode, 'land_access': 'pragmatic', 'routing': offroad ? 'offroad' : 'road',
    'from': {'id': null, 'name': 'Your location', 'lat': 42.5, 'lon': -113.8, 'snap_distance_m': 3},
    'via': <Object>[],
    'to': {'id': 'place:osm:n4', 'name': name, 'lat': 42.5, 'lon': -113.5, 'snap_distance_m': 5},
    'distance_m': total, 'duration_s': (total / 20).round(),
    'totals': {'distance_m': total, 'duration_s': (total / 20).round(), 'road_m': offroad ? at(30) : total, 'offroad_m': offroad ? total - at(30) : 0.0, 'ascent_m': offroad ? 30 : 0, 'descent_m': 0},
    'geometry': encodePolyline6(pts), 'point_count': pts.length, 'segments': segments, 'maneuvers': maneuvers,
    'major_roads': [{'name': 'Road $alt', 'distance_km': total / 1000}], 'warnings': <Object>[], 'alternatives': <Object>[],
  };
}

/// [fakeRouteJson] with roads named as a town's are, the names in the order the map gives them and with its word on which is a
/// route number (the core's `streets`): it starts on a street with two names, turns left onto a street that is also a business
/// route (the map lists the number first, as Valhalla writes it into the instruction), then right onto a highway with only a
/// number. The main road is the business route.
Map<String, dynamic> namedRoadsRouteJson() {
  final j = fakeRouteJson();
  final mans = (j['maneuvers'] as List).cast<Map<String, dynamic>>();
  Map<String, dynamic> st(String text, {bool number = false}) => {'text': text, 'is_route_number': number};
  void name(int i, String instruction, List<Map<String, dynamic>> streets) {
    mans[i]['instruction'] = instruction;
    mans[i]['street_names'] = [for (final s in streets) s['text']];
    mans[i]['streets'] = streets;
    mans[i]['begin_streets'] = const <Object>[];
  }

  name(0, 'Drive east on Lakeside Boulevard/Lakeview Drive.', [st('Lakeside Boulevard'), st('Lakeview Drive')]);
  name(1, 'Turn left onto US 99 Bus/Lakeside Boulevard.', [st('US 99 Bus', number: true), st('Lakeside Boulevard')]);
  name(2, 'Turn right onto SH 99.', [st('SH 99', number: true)]);
  j['major_roads'] = [
    {'name': 'US 99 Bus', 'distance_km': (j['distance_m'] as num) / 1000, 'streets': mans[1]['streets']},
  ];
  return j;
}

Map<String, dynamic> fakeProgressJson(Map<String, dynamic> route, double fraction, {double offset = 0, bool offRoute = false, int offCount = 0, bool arrived = false, double? now}) {
  final total = (route['distance_m'] as num).toDouble();
  final along = total * fraction;
  final mans = (route['maneuvers'] as List).cast<Map<String, dynamic>>();
  final lastReal = mans.length - 2;
  var ci = 0;
  for (var i = 0; i <= lastReal; i++) {
    final b = (route['maneuvers'][i]['begin_index'] as int) / 40 * total;
    if (b <= along + 1e-6) ci = i;
  }
  Map<String, dynamic> view(int i, double d) {
    final m = mans[i];
    return {'index': i, 'kind': m['kind'], 'type': m['type'], 'instruction': m['instruction'], 'street_names': m['street_names'],
      if (m['streets'] != null) 'streets': m['streets'], if (m['begin_streets'] != null) 'begin_streets': m['begin_streets'], 'travel': m['travel'], 'lat': m['lat'], 'lon': m['lon'], 'distance_m': d, 'length_m': m['distance_m'], 'cardinal': 'E', 'bearing_deg': 90,
      if (m['kind'] == 'offroad') ...{'elev_gain_m': 30, 'elev_loss_m': 0, 'grade_class': 'steep', 'follow': null}};
  }

  double begin(int i) => (mans[i]['begin_index'] as int) / 40 * total;
  final next = ci + 1 < mans.length ? view(ci + 1, begin(ci + 1) - along) : null;
  final then = ci + 2 < mans.length ? view(ci + 2, begin(ci + 2) - begin(ci + 1)) : null;
  final remaining = total - along;
  final cur = mans[ci];
  return {
    'route_id': route['route_id'], 'fix': 1,
    'matched': {'lat': 42.5, 'lon': -113.8 + 0.3 * fraction, 'distance_along_m': along, 'offset_m': offset, 'segment': 1, 'route_bearing_deg': 90},
    'on_route': !offRoute && offset <= 50, 'off_route': offRoute, 'off_route_count': offCount, 'arrived': arrived, 'progress': fraction,
    'remaining': {'distance_m': remaining, 'duration_s': (remaining / 20).round()},
    'total': {'distance_m': total, 'duration_s': route['duration_s']},
    'current': view(ci, 0), 'next': next, 'then': then,
    'leg': cur['kind'] == 'offroad'
        ? {'kind': 'offroad', 'target': {'lat': 42.5, 'lon': -113.5}, 'bearing_deg': 87, 'cardinal': 'E', 'distance_m': begin(ci + 1) - along, 'climb_m': 30, 'descent_m': 0, 'grade_class': 'steep', 'travel': 'foot'}
        : null,
  };
}

class FakeBackend implements MapBackend {
  FakeBackend({this.available = true});

  @override
  bool available;

  final List<String> calls = [];

  /// The start and the stops sent with each route call.
  final List<Map<String, dynamic>?> froms = [];
  final List<List<Map<String, dynamic>>> vias = [];

  /// The land access sent with each route call (null: none sent).
  final List<String?> landAccesses = [];

  /// The (avoid highways, avoid tolls) sent with each route call.
  final List<(bool, bool)> avoids = [];
  final List<bool> driveChoices = [];
  final List<String?> baseRouteIds = [];
  final List<Map<String, dynamic>> destinations = [];
  final List<int> alternativeCounts = [];
  Future<MapSearchResponse> Function(String query, {GeoPoint? near, bool? meaning})? onSearch;
  Future<MapRoute> Function(Map<String, dynamic> to, String mode, Map<String, dynamic>? from)? onRoute;
  final List<MapProgress> progressQueue = [];
  Future<MapProgress> Function(MapRoute route, double lat, double lon)? onProgress;
  final List<({MapRoute route, double lat, double lon, bool sendRoute, bool reset})> progressRequests = [];
  final List<(String, double, double)> saved = [];
  bool saveFails = false;

  /// The link of a chip by (kind, name): what the places build would have linked it to. Absent: no link.
  final Map<(String, String), MapPlace> links = {};
  final List<String> linkCalls = [];

  @override
  Future<MapPoiLink> poiLink({required String kind, required String name, required double lat, required double lon}) async {
    linkCalls.add('$kind:$name');
    return MapPoiLink(place: links[(kind, name)], linksPresent: linksPresent);
  }

  /// False: the places data is from before the links (an old build).
  bool linksPresent = true;

  @override
  Future<MapSearchResponse> search(String query, {GeoPoint? near, int limit = 10, bool meaning = true}) async {
    calls.add('search:$query:${meaning ? 'm' : 'k'}');
    final h = onSearch;
    if (h == null) return MapSearchResponse(query: query, kind: 'text', meaning: 'off', results: const []);
    return h(query, near: near, meaning: meaning);
  }

  @override
  Future<MapRoute> route({Map<String, dynamic>? from, required Map<String, dynamic> to, List<Map<String, dynamic>> via = const [], String mode = 'drive', String? landAccess, int alternatives = 2, bool avoidHighways = false, bool avoidTolls = false, bool driveChoice = false, String? baseRouteId}) async {
    calls.add('route:$mode:${to['name']}:${from == null ? 'nofrom' : 'from'}');
    froms.add(from);
    vias.add(via);
    landAccesses.add(landAccess);
    avoids.add((avoidHighways, avoidTolls));
    driveChoices.add(driveChoice);
    baseRouteIds.add(baseRouteId);
    destinations.add(to);
    alternativeCounts.add(alternatives);
    final h = onRoute;
    if (h == null) throw StateError('no route handler');
    return h(to, mode, from);
  }

  @override
  Future<MapProgress> progress(MapRoute route, {required double lat, required double lon, double? accuracyM, DateTime? now, bool reset = false, bool sendRoute = false}) async {
    calls.add('progress:${sendRoute ? 'send' : 'id'}');
    progressRequests.add((route: route, lat: lat, lon: lon, sendRoute: sendRoute, reset: reset));
    final h = onProgress;
    if (h != null) return h(route, lat, lon);
    return progressQueue.removeAt(0);
  }

  /// The notes [voiceNotes] returns (canned), and the options each call sent.
  List<VoiceNote> voiceNotesToReturn = [];
  final List<Map<String, dynamic>> voiceNoteOptions = [];

  /// One line per [voiceNotes] call (kept out of [calls], which tests compare whole).
  final List<String> voiceCalls = [];

  @override
  Future<List<VoiceNote>> voiceNotes(MapRoute route, {required int departEpochS, String travel = 'drive', List<String> hiddenPlaceIds = const []}) async {
    voiceCalls.add('voice_notes:$departEpochS:$travel:${hiddenPlaceIds.join(',')}');
    voiceNoteOptions.add({'depart_epoch_s': departEpochS, 'travel': travel, 'hidden_place_ids': hiddenPlaceIds});
    return voiceNotesToReturn;
  }

  @override
  Future<void> savePlace({required String name, required double lat, required double lon, String? label}) async {
    if (saveFails) throw const CacheSearchException('unsupported', 'no');
    saved.add((name, lat, lon));
  }

  final List<String> deleted = [];

  @override
  Future<List<SavedPlaceRecord>> savedPlaces() async => [
        for (final (i, s) in saved.indexed)
          if (!deleted.contains('k$i')) SavedPlaceRecord(key: 'k$i', name: s.$1, lat: s.$2, lon: s.$3),
      ];

  @override
  Future<void> deletePlace(String key) async => deleted.add(key);

  /// How many times the road router was let go.
  int routerReleases = 0;
  /// What the core answers to a release: true when it had a router.
  bool routerHeld = false;
  bool releaseFails = false;

  @override
  Future<bool> releaseRouter() async {
    routerReleases++;
    if (releaseFails) throw StateError('release failed');
    return routerHeld;
  }
}

class FakeSpeaker implements Speaker {
  final List<String> said = [];
  int stops = 0;

  @override
  Future<void> speak(String text) async => said.add(text);

  @override
  Future<void> stop() async => stops++;
}

class FakeNavPosition implements NavPositionSource {
  final StreamController<Fix> controller = StreamController<Fix>.broadcast();
  int starts = 0;
  int stops = 0;
  String? title;
  String? text;

  @override
  Stream<Fix> start({required String title, required String text}) {
    starts++;
    this.title = title;
    this.text = text;
    return controller.stream;
  }

  @override
  Future<void> stop() async => stops++;
}

Fix fixAt(double lat, double lon, {double? heading, double acc = 8}) => Fix(lat: lat, lon: lon, accuracyM: acc, time: DateTime(2026, 10, 26, 12), heading: heading);

GeoPoint choicePoint(num east, [num north = 0]) => GeoPoint(north / 111195.08, east / 111195.08);

double choiceDistance(GeoPoint a, GeoPoint b) => distanceM(LL(a.lat, a.lon), LL(b.lat, b.lon));

/// Test routes with distances in metres and a named shared approach, branch
/// and join. Stops, when provided, name the exact snapped vertex.
MapRoute choiceRoute({
  String id = 'active',
  String road = 'Main Road',
  int durationS = 1000,
  int? approachS,
  List<GeoPoint>? shape,
  Map<int, MapPlace> stops = const {},
  List<MapRoute> alternatives = const [],
  bool detour = false,
  bool actions = true,
}) {
  final points = shape ?? [
    choicePoint(0), choicePoint(600),
    if (detour) ...[choicePoint(600, 100), choicePoint(2200, 100)],
    choicePoint(2200), choicePoint(4000),
  ];
  final encoded = encodePolyline6(points);
  final decoded = decodePolyline6(encoded);
  final meters = [0.0];
  for (var i = 1; i < decoded.length; i++) {
    meters.add(meters.last + choiceDistance(decoded[i - 1], decoded[i]));
  }
  final first = approachS ?? (durationS * meters[1] / meters.last).round();
  int timeAt(int i) => i == 0 ? 0 :
      first + ((durationS - first) * (meters[i] - meters[1]) / (meters.last - meters[1])).round();
  final steps = [
    for (var i = 0; i < points.length; i++)
      {
        'index': i,
        'kind': 'road',
        'type': i == 0 ? 'start' : i == points.length - 1 ? 'destination' :
            stops.containsKey(i) ? 'via' : (detour && actions && i == 1) ? 'left' : 'continue',
        'instruction': 'Follow ${i == 0 ? 'Main Road' : road}',
        'street_names': [i == 0 ? 'Main Road' : road],
        'lat': decoded[i].lat,
        'lon': decoded[i].lon,
        'begin_index': i,
        'end_index': math.min(i + 1, points.length - 1),
        'distance_m': meters[math.min(i + 1, points.length - 1)] - meters[i],
        'duration_s': timeAt(math.min(i + 1, points.length - 1)) - timeAt(i),
      },
  ];
  return MapRoute.fromJson({
    'ok': true,
    'routing': 'road',
    'mode': 'drive',
    'route_id': id,
    'from': {'lat': points.first.lat, 'lon': points.first.lon},
    'to': {'id': 'destination', 'name': 'Destination', 'lat': points.last.lat, 'lon': points.last.lon, 'snap_distance_m': 0},
    'via': [for (final p in stops.values) {...p.toEnd(), 'snap_distance_m': null}],
    'geometry': encoded,
    'distance_m': meters.last,
    'duration_s': durationS,
    'segments': [
      {'kind': 'road', 'travel': 'drive', 'start_index': 0, 'end_index': points.length - 1, 'distance_m': meters.last},
    ],
    'maneuvers': steps,
    'alternatives': [for (final r in alternatives) r.raw],
  });
}

MapProgress choiceProgress(
  MapRoute route,
  GeoPoint fix, {
  int? remainingS,
  int stopsReached = 0,
  bool onRoute = true,
  bool offRoute = false,
  bool arrived = false,
  double? alongM,
  double? nextDistanceM,
  DateTime? eta,
}) {
  final points = route.points;
  var along = 0.0, offset = double.infinity;
  final meters = [0.0];
  for (var i = 1; i < points.length; i++) {
    final a = points[i - 1], b = points[i];
    final dx = b.lon - a.lon, dy = b.lat - a.lat;
    final t = (((fix.lon - a.lon) * dx + (fix.lat - a.lat) * dy) / (dx * dx + dy * dy)).clamp(0.0, 1.0);
    final matched = GeoPoint(a.lat + dy * t, a.lon + dx * t);
    final d = choiceDistance(fix, matched);
    final span = choiceDistance(a, b);
    if (d < offset) {
      offset = d;
      along = meters.last + span * t;
    }
    meters.add(meters.last + span);
  }
  along = alongM ?? along;
  final maneuvers = route.maneuvers;
  final i = maneuvers.lastIndexWhere((m) => meters[m.beginIndex] <= along && m.type != 'destination');
  final current = maneuvers[math.max(0, i)];
  final start = meters[current.beginIndex], end = meters[current.endIndex];
  final frac = end > start ? ((end - along) / (end - start)).clamp(0.0, 1.0) : 0.0;
  final tailS = maneuvers.skip(i + 1).fold(0, (s, m) => s + m.durationS);
  final raw = (route.raw['maneuvers'] as List).cast<Map<String, dynamic>>();
  return MapProgress.fromJson({
    'route_id': route.routeId,
    'on_route': onRoute && !offRoute,
    'off_route': offRoute,
    'off_route_count': offRoute ? 3 : onRoute ? 0 : 1,
    'stops_reached': stopsReached,
    'arrived': arrived,
    'matched': {'lat': fix.lat, 'lon': fix.lon, 'distance_along_m': along, 'offset_m': offset, 'route_bearing_deg': 90},
    'total': {'distance_m': meters.last, 'duration_s': route.durationS},
    'remaining': {'distance_m': meters.last - along, 'duration_s': remainingS ?? (current.durationS * frac + tailS).round(),
      'eta': ?eta?.toIso8601String()},
    'current': raw[math.max(0, i)],
    if (i + 1 < raw.length)
      'next': {...raw[i + 1], 'distance_m': nextDistanceM ?? meters[maneuvers[i + 1].beginIndex] - along},
  });
}
