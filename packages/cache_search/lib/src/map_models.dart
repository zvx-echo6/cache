// The map calls of the core (cs_map_search, cs_map_route, cs_map_progress) as Dart values. The JSON shapes are
// documented in native/include/cache_search.h; these classes only read them.
/// [t] as RFC 3339 with its UTC offset, as the core reads a time ("now" of a progress request). Dart's own
/// toIso8601String leaves the offset out of a local time, and the core cannot place such a time (no arrival time came back).
String rfc3339(DateTime t) {
  if (t.isUtc) return t.toIso8601String();
  final o = t.timeZoneOffset;
  final m = o.inMinutes.abs();
  return '${t.toIso8601String()}${o.isNegative ? '-' : '+'}${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
}

/// A point on the earth, in degrees.
class GeoPoint {
  const GeoPoint(this.lat, this.lon);

  final double lat;
  final double lon;

  Map<String, dynamic> toJson() => {'lat': lat, 'lon': lon};

  @override
  bool operator ==(Object other) => other is GeoPoint && other.lat == lat && other.lon == lon;

  @override
  int get hashCode => Object.hash(lat, lon);

  @override
  String toString() => '$lat,$lon';
}

double? _d(Object? v) => v is num ? v.toDouble() : null;
int? _i(Object? v) => v is num ? v.round() : null;
String? _s(Object? v) => v is String && v.isNotEmpty ? v : null;
/// The core's `hours_week`: seven days of `[start, end]` pairs, or null when it is not exactly that.
List<List<List<int>>>? _week(Object? v) {
  if (v is! List || v.length != 7) return null;
  final out = <List<List<int>>>[];
  for (final d in v) {
    if (d is! List) return null;
    final day = <List<int>>[];
    for (final r in d) {
      if (r is! List || r.length != 2 || r[0] is! num || r[1] is! num) return null;
      day.add([(r[0] as num).round(), (r[1] as num).round()]);
    }
    out.add(day);
  }
  return out;
}

Map<String, dynamic> _m(Object? v) => v is Map ? v.cast<String, dynamic>() : const {};
List<dynamic> _l(Object? v) => v is List ? v : const [];

/// Polyline6 (Google's polyline algorithm at 1e-6 degrees, as Valhalla writes route shapes) to points.
List<GeoPoint> decodePolyline6(String encoded) {
  final out = <GeoPoint>[];
  var i = 0, lat = 0, lon = 0;
  while (i < encoded.length) {
    for (var axis = 0; axis < 2; axis++) {
      var shift = 0, result = 0;
      int c;
      do {
        if (i >= encoded.length) return out;
        c = encoded.codeUnitAt(i++) - 63;
        result |= (c & 0x1f) << shift;
        shift += 5;
      } while (c >= 0x20);
      // -(x + 1), not ~x: compiled for a browser, ~ gives an unsigned 32-bit number, so every step west or south became a jump of
      // 2^32 millionths of a degree (no route line, the camera on the whole world). The two are equal on the Dart VM.
      final delta = (result & 1) != 0 ? -((result >> 1) + 1) : (result >> 1);
      if (axis == 0) {
        lat += delta;
      } else {
        lon += delta;
      }
    }
    out.add(GeoPoint(lat / 1e6, lon / 1e6));
  }
  return out;
}

/// A query vector made by the app's embedder: the model id (it must equal the one the places pack was embedded with)
/// and the vector.
class MapQueryVector {
  const MapQueryVector(this.model, this.vector);

  final String model;
  final List<double> vector;

  Map<String, dynamic> toJson() => {'model': model, 'vector': vector};
}

/// One row of the search box's answer: a place, a town, a category, or a point from coordinates.
class MapPlace {
  const MapPlace({
    required this.id,
    required this.type,
    required this.name,
    required this.kind,
    this.category,
    this.address = '',
    this.town,
    required this.lat,
    required this.lon,
    this.distanceM,
    this.direction,
    this.bearingDeg,
    this.matched = '',
    this.score = 0,
    this.phone,
    this.hours,
    this.hoursWeek,
    this.hoursExact = true,
    this.timezone,
    this.utcOffsetMin,
    this.website,
    this.summary,
    this.about,
    this.wikipediaTitle,
    this.wikidataId,
    this.formats = const {},
    this.format,
    this.precisionM,
    this.source = 'places',
    this.ref,
    this.bbox,
    this.detail,
    this.hidden = false,
    this.approximate = false,
    this.pinColor,
  });

  factory MapPlace.fromJson(Map<String, dynamic> j) => MapPlace(
        id: j['id'] as String,
        type: (j['type'] ?? 'place') as String,
        name: (j['name'] ?? '') as String,
        kind: (j['kind'] ?? '') as String,
        category: _s(j['category']),
        address: (j['address'] ?? '') as String,
        town: _s(j['town']),
        lat: _d(j['lat']) ?? 0,
        lon: _d(j['lon']) ?? 0,
        distanceM: _d(j['distance_m']),
        direction: _s(j['direction']),
        bearingDeg: _i(j['bearing_deg']),
        matched: (j['matched'] ?? '') as String,
        score: _d(j['score']) ?? 0,
        phone: _s(j['phone']),
        hours: _s(j['hours']),
        hoursWeek: _week(j['hours_week']),
        hoursExact: j['hours_exact'] != false,
        timezone: _s(j['timezone']),
        utcOffsetMin: _i(j['utc_offset_min']),
        website: _s(j['website']),
        summary: _s(j['summary']),
        about: _s(j['about']),
        wikipediaTitle: _s(j['wikipedia_title']),
        wikidataId: _s(j['wikidata_id']),
        formats: {for (final e in _m(j['formats']).entries) e.key: e.value.toString()},
        format: _s(j['format']),
        precisionM: _d(j['precision_m']),
        source: _s(j['source']) ?? 'places',
        ref: _s(j['ref']),
        bbox: _bounds(j['bbox']),
        detail: _s(j['detail']),
        hidden: j['hidden'] == true,
        approximate: j['approximate'] == true,
        pinColor: _s(j['pin_color']),
      );

  static List<double>? _bounds(Object? value) {
    if (value is! List || value.length != 4 || value.any((v) => v is! num || !v.isFinite)) return null;
    final [south, west, north, east] = value.cast<num>();
    if (south < -90 || north > 90 || west < -180 || east > 180 || south > north || west > east) return null;
    return List.unmodifiable(value.cast<num>().map((n) => n.toDouble()));
  }

  /// A point the user dropped on the map (long-press): shown as [name] ("Dropped pin" unless given) with its coordinates.
  factory MapPlace.pin(double lat, double lon, {Map<String, String> formats = const {}, String name = 'Dropped pin'}) => MapPlace(
        id: 'loc:${lat.toStringAsFixed(6)},${lon.toStringAsFixed(6)}',
        type: 'coordinates',
        name: name,
        kind: 'Coordinates',
        lat: lat,
        lon: lon,
        matched: 'pin',
        formats: formats,
      );

  /// `place:<id>`, `town:<id>`, `loc:<lat>,<lon>` or `category:<id>`; what cs_map_route takes as an end.
  final String id;

  /// "place", "town", "category" or "coordinates".
  final String type;
  final String name;

  /// "Pharmacy", "City", "Coordinates": what it is, in plain words.
  final String kind;
  final String? category;
  final String address;

  /// For coordinates: the nearest town as data ("Burley, ID"), null when the places data has none near.
  final String? town;
  final double lat;
  final double lon;
  final double? distanceM;
  final String? direction;
  final int? bearingDeg;

  /// "name", "category", "meaning", "coordinates" (or "pin").
  final String matched;
  final double score;
  final String? phone;
  final String? hours;

  /// `hours` as a week, when it is a plain weekly pattern (no holidays, sun events, months or comments; the core decides): Monday
  /// first, each day the open ranges that START that day as `[start, end]` minutes from that day's midnight, `end` past 1440 when
  /// the range runs past midnight. Null: show `hours` as it is, and no Open or Closed.
  final List<List<List<int>>>? hoursWeek;

  /// False: the week is what the value says, but whether the place is open just after midnight is not certain, so the card
  /// says no Open or Closed.
  final bool hoursExact;

  /// The IANA zone of the place's position and its offset from UTC in minutes when the search was made (null: not known).
  final String? timezone;
  final int? utcOffsetMin;
  final String? website;

  /// The first paragraph of the place's Wikipedia article, where the pack has one.
  final String? summary;

  /// The data build's clean cut of the summary (whole sentences, at most 400 characters); null in a pack built without it.
  final String? about;
  final String? wikipediaTitle;
  final String? wikidataId;

  /// For coordinates: decimal, dms, ddm, utm, usng, plus_code.
  final Map<String, String> formats;
  final String? format;
  final double? precisionM;
  final String source;
  final String? ref;
  /// South, west, north, east.
  final List<double>? bbox;
  final String? detail;
  final bool hidden;
  final bool approximate;
  final String? pinColor;

  bool get isMine => source == 'mine';
  bool get isMember => source == 'member';

  bool get isCategory => type == 'category';
  bool get isCoordinates => type == 'coordinates';

  /// A place the app made from an entry of a Places notebook (the pin's sheet on the map): it is in that notebook already, so it
  /// is not offered for saving.
  bool get isNotebookPlace => id.startsWith('notebook:');
  GeoPoint get point => GeoPoint(lat, lon);

  /// The end object cs_map_route takes.
  Map<String, dynamic> toEnd() => {
    if (!isCategory && !isMine && !isMember && type != 'street') 'id': id,
    'lat': lat, 'lon': lon, 'name': name,
  };
}

/// What places data the phone has for a map search (cs_map_search's `places`).
class PlacesCoverage {
  const PlacesCoverage({required this.installed, required this.covers, this.pending = 0});

  factory PlacesCoverage.fromJson(Map<String, dynamic> j) =>
      PlacesCoverage(installed: j['installed'] == true, covers: j['covers'] == true, pending: _i(j['pending']) ?? 0);

  /// Any places data is on the phone.
  final bool installed;

  /// A tile (or pack) on the phone holds the search centre.
  final bool covers;

  /// Tiles for this search still on their way.
  final int pending;
}

/// The answer to a chip's link lookup: the linked [place] (null: no link), and whether the places data has links at all.
/// [linksPresent] false is data from before the links (an old build): the app then falls back to matching by name and distance.
class MapPoiLink {
  const MapPoiLink({this.place, this.linksPresent = true});

  final MapPlace? place;
  final bool linksPresent;
}

class MapSearchResponse {
  const MapSearchResponse({
    required this.query,
    required this.kind,
    this.anchorName,
    this.categories = const [],
    required this.meaning,
    required this.results,
    this.warning,
    this.warningCode,
    this.places,
  });

  factory MapSearchResponse.fromJson(Map<String, dynamic> j) {
    final interp = _m(j['interpreted']);
    return MapSearchResponse(
      query: (j['query'] ?? '') as String,
      kind: (interp['kind'] ?? 'text') as String,
      anchorName: _s(_m(interp['anchor'])['name']),
      categories: [for (final c in _l(interp['categories'])) c.toString()],
      meaning: (j['meaning'] ?? 'off') as String,
      results: [for (final r in _l(j['results'])) MapPlace.fromJson(_m(r))],
      warning: _s(j['warning']),
      warningCode: _s(j['warning_code']),
      places: j['places'] is Map ? PlacesCoverage.fromJson(_m(j['places'])) : null,
    );
  }

  final String query;

  /// "coordinates", "text" or "empty".
  final String kind;

  /// The town the query named ("pharmacy near Burley" -> "Burley").
  final String? anchorName;
  final List<String> categories;

  /// "used", "off", "no_embedder", "no_vectors" or "model_mismatch": whether the meaning step ran.
  final String meaning;
  final List<MapPlace> results;
  final String? warning;

  /// "no_places", "not_here" or "fetching", or null when there is nothing to say about the places data.
  final String? warningCode;

  /// What places data the phone has here; null from a core older than the places tiles.
  final PlacesCoverage? places;
}

/// A stretch of the route drawn one way: "road" (Valhalla), "offroad" (straight legs over the grid) or "follow"
/// (along a mapped track or trail).
class RouteSegment {
  const RouteSegment({required this.kind, required this.travel, required this.startIndex, required this.endIndex, required this.distanceM});

  factory RouteSegment.fromJson(Map<String, dynamic> j) => RouteSegment(
        kind: (j['kind'] ?? 'road') as String,
        travel: (j['travel'] ?? '') as String,
        startIndex: _i(j['start_index']) ?? 0,
        endIndex: _i(j['end_index']) ?? 0,
        distanceM: _d(j['distance_m']) ?? 0,
      );

  final String kind;

  /// The trip's mode (drive/walk/bike/offroad_foot/offroad_vehicle) for road stretches; foot, 2w, 4w, vehicle off-road.
  final String travel;
  final int startIndex;
  final int endIndex;
  final double distanceM;

  bool get isRoad => kind == 'road';
}

/// One name of a road as the map gives it: the text, and whether the map says it is a route number (a highway's number) rather
/// than the road's name. The core passes Valhalla's own flag (`StreetName.is_route_number`); nothing here reads the text to decide.
class StreetName {
  const StreetName(this.text, {this.isRouteNumber = false});

  final String text;
  final bool isRouteNumber;

  /// A maneuver's `streets` (`[{"text": ..., "is_route_number": ...}]`), or, when it has none (a core that does not send
  /// them), its plain `street_names` [fallback] taken as names in the map's order.
  static List<StreetName> listFrom(Object? v, {Object? fallback}) {
    final out = [
      for (final e in _l(v))
        if (e is Map && e['text'] is String && (e['text'] as String).isNotEmpty) StreetName(e['text'] as String, isRouteNumber: e['is_route_number'] == true),
    ];
    if (out.isNotEmpty) return out;
    return [for (final s in _l(fallback)) if (s.toString().isNotEmpty) StreetName(s.toString())];
  }

  @override
  bool operator ==(Object other) => other is StreetName && other.text == text && other.isRouteNumber == isRouteNumber;

  @override
  int get hashCode => Object.hash(text, isRouteNumber);

  @override
  String toString() => 'StreetName($text${isRouteNumber ? ', route number' : ''})';
}

class Maneuver {
  const Maneuver({
    required this.index,
    required this.kind,
    required this.type,
    required this.instruction,
    this.streetNames = const [],
    this.streets = const [],
    this.beginStreets = const [],
    required this.distanceM,
    required this.durationS,
    required this.lat,
    required this.lon,
    required this.beginIndex,
    required this.endIndex,
    this.bearingDeg,
    this.cardinal,
    this.travel,
    this.gradeClass,
    this.elevGainM,
    this.elevLossM,
    this.terrain,
    this.lanes = const [],
  });

  factory Maneuver.fromJson(Map<String, dynamic> j) => Maneuver(
        index: _i(j['index']) ?? 0,
        kind: (j['kind'] ?? 'road') as String,
        type: (j['type'] ?? '') as String,
        instruction: (j['instruction'] ?? '') as String,
        streetNames: [for (final s in _l(j['street_names'])) s.toString()],
        streets: StreetName.listFrom(j['streets'], fallback: j['street_names']),
        beginStreets: StreetName.listFrom(j['begin_streets']),
        distanceM: _d(j['distance_m']) ?? 0,
        durationS: _i(j['duration_s']) ?? 0,
        lat: _d(j['lat']) ?? 0,
        lon: _d(j['lon']) ?? 0,
        beginIndex: _i(j['begin_index']) ?? 0,
        endIndex: _i(j['end_index']) ?? 0,
        bearingDeg: _i(j['bearing_deg']),
        cardinal: _s(j['cardinal']),
        travel: _s(j['travel']),
        gradeClass: _s(j['grade_class']),
        elevGainM: _i(j['elev_gain_m']),
        elevLossM: _i(j['elev_loss_m']),
        terrain: _s(j['terrain']),
        lanes: Lane.listFrom(j['lanes']),
      );

  final int index;

  /// "road", "offroad" or "offroad_follow".
  final String kind;

  /// Valhalla's maneuver type ("left", "destination", "roundabout_enter", ...), "via" for a stop.
  final String type;
  final String instruction;
  final List<String> streetNames;

  /// [streetNames] with the map's word on which are route numbers; [beginStreets] the names where the maneuver starts, when
  /// Valhalla gives different ones ("turn onto A, continue on B").
  final List<StreetName> streets;
  final List<StreetName> beginStreets;
  final double distanceM;
  final int durationS;
  final double lat;
  final double lon;
  final int beginIndex;
  final int endIndex;
  final int? bearingDeg;
  final String? cardinal;
  final String? travel;
  final String? gradeClass;
  final int? elevGainM;
  final int? elevLossM;
  final String? terrain;

  /// The lanes of the road at this maneuver, when the tiles gave them; empty means none (as [ProgressManeuver.lanes]).
  final List<Lane> lanes;

  bool get isOffroad => kind != 'road';
  bool get isArrival => type.startsWith('destination');
}

class RouteTotals {
  const RouteTotals({required this.distanceM, required this.durationS, required this.roadM, required this.offroadM, required this.ascentM, required this.descentM, this.footM = 0, this.unpavedM = 0});

  factory RouteTotals.fromJson(Map<String, dynamic> j) => RouteTotals(
        footM: _d(j['foot_m']) ?? 0,
        unpavedM: _d(j['unpaved_m']) ?? 0,
        distanceM: _d(j['distance_m']) ?? 0,
        durationS: _i(j['duration_s']) ?? 0,
        roadM: _d(j['road_m']) ?? 0,
        offroadM: _d(j['offroad_m']) ?? 0,
        ascentM: _i(j['ascent_m']) ?? 0,
        descentM: _i(j['descent_m']) ?? 0,
      );

  final double distanceM;
  final int durationS;
  final double roadM;
  final double offroadM;
  final int ascentM;
  final int descentM;

  /// A Drive route that goes on foot past the road end: the distance on foot, in metres (0 when it has no foot part).
  final double footM;

  /// A Drive on tiles with track grade data: the unpaved road the route includes, in metres (0 when none or not known).
  final double unpavedM;
}

class RouteWarning {
  const RouteWarning({required this.code, this.end, this.gapM, this.reason, this.offerOffroad = false});

  final String code;
  final String? end;
  final int? gapM;

  /// Why that end got no off-road leg (`not_downloaded`, `no_data`, `no_way_found`); null when the core does not say.
  final String? reason;

  /// `rough_track` only: the route stops before a track a car may not take, and the off-road way in can be offered from there.
  final bool offerOffroad;
}

/// A route error: the router's own code (no_route, too_far, out_of_coverage, route_too_long, ...).
class RouteError {
  const RouteError(this.code, this.message);

  final String code;
  final String message;
}

/// The complete route of cs_map_route (or one of its alternatives).
class MapRoute {
  MapRoute._({
    required this.ok,
    required this.routeId,
    required this.mode,
    required this.landAccess,
    required this.routing,
    required this.distanceM,
    required this.durationS,
    required this.totals,
    required this.geometry,
    required this.segments,
    required this.maneuvers,
    required this.warnings,
    required this.notes,
    required this.alternatives,
    required this.errors,
    required this.from,
    required this.to,
    required this.via,
    required this.raw,
  });

  factory MapRoute.fromJson(Map<String, dynamic> j) {
    final ok = j['ok'] != false;
    return MapRoute._(
      ok: ok,
      routeId: (j['route_id'] ?? '') as String,
      mode: (j['mode'] ?? 'drive') as String,
      landAccess: (j['land_access'] ?? 'pragmatic') as String,
      routing: (j['routing'] ?? 'road') as String,
      distanceM: _d(j['distance_m']) ?? 0,
      durationS: _i(j['duration_s']) ?? 0,
      totals: RouteTotals.fromJson(_m(j['totals'])),
      geometry: (j['geometry'] ?? '') as String,
      segments: [for (final s in _l(j['segments'])) RouteSegment.fromJson(_m(s))],
      maneuvers: [for (final m in _l(j['maneuvers'])) Maneuver.fromJson(_m(m))],
      warnings: [
        for (final w in _l(j['warnings']))
          RouteWarning(code: (_m(w)['code'] ?? '') as String, end: _s(_m(w)['end']), gapM: _i(_m(w)['gap_m']), reason: _s(_m(w)['reason']), offerOffroad: _m(w)['offer_offroad'] == true),
      ],
      notes: [for (final n in _l(j['notes'])) if (n is String && n.isNotEmpty) n],
      alternatives: [for (final a in _l(j['alternatives'])) MapRoute.fromJson(_m(a))],
      errors: [for (final e in _l(j['errors'])) RouteError((_m(e)['code'] ?? 'internal') as String, (_m(e)['message'] ?? '') as String)],
      from: _m(j['from']),
      to: _m(j['to']),
      via: [for (final v in _l(j['via'])) _m(v)],
      raw: j,
    );
  }

  final bool ok;
  final String routeId;
  final String mode;
  final String landAccess;

  /// "road" or "offroad" (the route has off-road legs).
  final String routing;
  final double distanceM;
  final int durationS;
  final RouteTotals totals;

  /// Polyline6; [points] decodes it.
  final String geometry;
  final List<RouteSegment> segments;
  final List<Maneuver> maneuvers;
  final List<RouteWarning> warnings;

  /// How the route was made, in plain words (data the area lacks and what was used instead); shown with the route.
  final List<String> notes;
  final List<MapRoute> alternatives;
  final List<RouteError> errors;
  final Map<String, dynamic> from;
  final Map<String, dynamic> to;
  final List<Map<String, dynamic>> via;

  /// The route object as the core wrote it: cs_map_progress is given this again after a restart.
  final Map<String, dynamic> raw;

  List<GeoPoint>? _points;

  List<GeoPoint> get points => _points ??= decodePolyline6(geometry);

  bool get hasOffroad => segments.any((s) => !s.isRoad);

  String get destinationName => (to['name'] ?? '') as String;
  GeoPoint get destination => GeoPoint(_d(to['lat']) ?? points.last.lat, _d(to['lon']) ?? points.last.lon);

  /// The points of a segment, ends included.
  List<GeoPoint> segmentPoints(RouteSegment s) => points.sublist(s.startIndex.clamp(0, points.length - 1), (s.endIndex + 1).clamp(1, points.length));

  /// The bounding box of the route: south, west, north, east.
  List<double> get bounds {
    var s = 90.0, w = 180.0, n = -90.0, e = -180.0;
    for (final p in points) {
      if (p.lat < s) s = p.lat;
      if (p.lat > n) n = p.lat;
      if (p.lon < w) w = p.lon;
      if (p.lon > e) e = p.lon;
    }
    return [s, w, n, e];
  }
}

/// A direction a lane allows: Valhalla's `kTurnLane*` bits (baldr/turnlanes.h), in bit order from 1 << 0.
enum LaneDirection { none, through, sharpLeft, left, slightLeft, slightRight, right, sharpRight, reverse, mergeToLeft, mergeToRight }

/// One lane of the road at a maneuver: the directions it allows, the one the route takes from it (`active`, set on the lane to
/// be in) and the one a lane that also works carries (`valid`). Null when the reply did not say.
class Lane {
  const Lane({this.directions = const {}, this.active, this.valid});

  /// From Valhalla's `{"directions": bits, "active": bit, "valid": bit}`; bits that are not known are left out.
  factory Lane.fromJson(Map<String, dynamic> j) => Lane(directions: _laneSet(_i(j['directions'])), active: _laneBit(_i(j['active'])), valid: _laneBit(_i(j['valid'])));

  final Set<LaneDirection> directions;
  final LaneDirection? active;
  final LaneDirection? valid;

  @override
  bool operator ==(Object other) => other is Lane && other.active == active && other.valid == valid && other.directions.length == directions.length && other.directions.containsAll(directions);

  @override
  int get hashCode => Object.hash(active, valid, Object.hashAllUnordered(directions));

  @override
  String toString() => 'Lane($directions, active: $active, valid: $valid)';

  /// The lanes of a maneuver's JSON `lanes`: absent, empty or not a list is an empty list ("no lanes").
  static List<Lane> listFrom(Object? v) => [for (final l in _l(v)) if (l is Map) Lane.fromJson(l.cast<String, dynamic>())];
}

Set<LaneDirection> _laneSet(int? bits) => bits == null ? const {} : {for (final d in LaneDirection.values) if (bits & (1 << d.index) != 0) d};

LaneDirection? _laneBit(int? bits) {
  final s = _laneSet(bits);
  return s.isEmpty ? null : s.first;
}

class ProgressManeuver {
  const ProgressManeuver({
    required this.index,
    required this.kind,
    required this.type,
    required this.instruction,
    this.streetNames = const [],
    this.streets = const [],
    this.beginStreets = const [],
    this.travel,
    required this.lat,
    required this.lon,
    required this.distanceM,
    this.lengthM = 0,
    this.cardinal,
    this.bearingDeg,
    this.elevGainM,
    this.elevLossM,
    this.gradeClass,
    this.followName,
    this.trailKind,
    this.lanes = const [],
  });

  factory ProgressManeuver.fromJson(Map<String, dynamic> j) => ProgressManeuver(
        index: _i(j['index']) ?? 0,
        kind: (j['kind'] ?? 'road') as String,
        type: (j['type'] ?? '') as String,
        instruction: (j['instruction'] ?? '') as String,
        streetNames: [for (final s in _l(j['street_names'])) s.toString()],
        streets: StreetName.listFrom(j['streets'], fallback: j['street_names']),
        beginStreets: StreetName.listFrom(j['begin_streets']),
        travel: _s(j['travel']),
        lat: _d(j['lat']) ?? 0,
        lon: _d(j['lon']) ?? 0,
        distanceM: _d(j['distance_m']) ?? 0,
        lengthM: _d(j['length_m']) ?? 0,
        cardinal: _s(j['cardinal']),
        bearingDeg: _i(j['bearing_deg']),
        elevGainM: _i(j['elev_gain_m']),
        elevLossM: _i(j['elev_loss_m']),
        gradeClass: _s(j['grade_class']),
        followName: _s(_m(j['follow'])['name']),
        trailKind: _s(_m(j['follow'])['trail_kind']),
        lanes: Lane.listFrom(j['lanes']),
      );

  final int index;
  final String kind;
  final String type;
  final String instruction;
  final List<String> streetNames;

  /// As [Maneuver.streets] and [Maneuver.beginStreets].
  final List<StreetName> streets;
  final List<StreetName> beginStreets;
  final String? travel;
  final double lat;
  final double lon;

  /// To this maneuver from the fix (for `next`), or from `next` to it (for `then`).
  final double distanceM;

  /// How long the stretch that starts at this maneuver is.
  final double lengthM;
  final String? cardinal;
  final int? bearingDeg;
  final int? elevGainM;
  final int? elevLossM;
  final String? gradeClass;

  /// A leg that follows a mapped track or trail: its name (null when it has none) and kind (road, track, trail).
  final String? followName;
  final String? trailKind;

  /// The lanes of the road here, when the tiles gave them; empty means none (older packs, off-road, walking).
  final List<Lane> lanes;

  bool get isOffroad => kind != 'road';
  bool get isArrival => type.startsWith('destination');
}

/// Off-road leg guidance: where to head from here.
class OffroadLeg {
  const OffroadLeg({required this.kind, required this.target, required this.bearingDeg, required this.cardinal, required this.distanceM, this.climbM, this.descentM, this.gradeClass, this.travel});

  factory OffroadLeg.fromJson(Map<String, dynamic> j) {
    final t = _m(j['target']);
    return OffroadLeg(
      kind: (j['kind'] ?? 'offroad') as String,
      target: GeoPoint(_d(t['lat']) ?? 0, _d(t['lon']) ?? 0),
      bearingDeg: _i(j['bearing_deg']) ?? 0,
      cardinal: (j['cardinal'] ?? '') as String,
      distanceM: _d(j['distance_m']) ?? 0,
      climbM: _i(j['climb_m']),
      descentM: _i(j['descent_m']),
      gradeClass: _s(j['grade_class']),
      travel: _s(j['travel']),
    );
  }

  final String kind;
  final GeoPoint target;
  final int bearingDeg;
  final String cardinal;
  final double distanceM;
  final int? climbM;
  final int? descentM;
  final String? gradeClass;
  final String? travel;
}

/// Where a GPS fix is on the route (cs_map_progress).
class MapProgress {
  const MapProgress({
    required this.routeId,
    required this.matched,
    required this.distanceAlongM,
    required this.offsetM,
    required this.routeBearingDeg,
    required this.onRoute,
    required this.offRoute,
    required this.offRouteCount,
    required this.arrived,
    this.stopsReached = 0,
    required this.fraction,
    required this.remainingM,
    required this.remainingS,
    this.eta,
    required this.totalM,
    required this.totalS,
    required this.current,
    this.next,
    this.then,
    this.leg,
  });

  factory MapProgress.fromJson(Map<String, dynamic> j) {
    final m = _m(j['matched']);
    final r = _m(j['remaining']);
    final t = _m(j['total']);
    return MapProgress(
      routeId: (j['route_id'] ?? '') as String,
      matched: GeoPoint(_d(m['lat']) ?? 0, _d(m['lon']) ?? 0),
      distanceAlongM: _d(m['distance_along_m']) ?? 0,
      offsetM: _d(m['offset_m']) ?? 0,
      routeBearingDeg: _i(m['route_bearing_deg']) ?? 0,
      onRoute: j['on_route'] == true,
      offRoute: j['off_route'] == true,
      offRouteCount: _i(j['off_route_count']) ?? 0,
      arrived: j['arrived'] == true,
      stopsReached: _i(j['stops_reached']) ?? 0,
      fraction: _d(j['progress']) ?? 0,
      remainingM: _d(r['distance_m']) ?? 0,
      remainingS: _i(r['duration_s']) ?? 0,
      eta: _s(r['eta']) == null ? null : DateTime.tryParse(r['eta'] as String),
      totalM: _d(t['distance_m']) ?? 0,
      totalS: _i(t['duration_s']) ?? 0,
      current: ProgressManeuver.fromJson(_m(j['current'])),
      next: j['next'] is Map ? ProgressManeuver.fromJson(_m(j['next'])) : null,
      then: j['then'] is Map ? ProgressManeuver.fromJson(_m(j['then'])) : null,
      leg: j['leg'] is Map ? OffroadLeg.fromJson(_m(j['leg'])) : null,
    );
  }

  final String routeId;
  final GeoPoint matched;
  final double distanceAlongM;
  final double offsetM;
  final int routeBearingDeg;
  final bool onRoute;

  /// True after several fixes in a row off the route: the app asks for a new route from here.
  final bool offRoute;
  final int offRouteCount;
  final bool arrived;

  /// How many of the route's stops (its via points, in order) the fixes have reached. A fix is never matched beyond the next
  /// stop that has not been reached.
  final int stopsReached;
  final double fraction;
  final double remainingM;
  final int remainingS;
  final DateTime? eta;
  final double totalM;
  final int totalS;
  final ProgressManeuver current;
  final ProgressManeuver? next;
  final ProgressManeuver? then;
  final OffroadLeg? leg;
}

/// A saved place of the core (cs_place_save / cs_places_list).
class SavedPlaceRecord {
  const SavedPlaceRecord({required this.key, required this.name, required this.lat, required this.lon, this.label});

  factory SavedPlaceRecord.fromJson(Map<String, dynamic> j) => SavedPlaceRecord(
        key: (j['key'] ?? '') as String,
        name: (j['name'] ?? '') as String,
        lat: _d(j['lat']) ?? 0,
        lon: _d(j['lon']) ?? 0,
        label: _s(j['label']),
      );

  final String key;
  final String name;
  final double lat;
  final double lon;
  final String? label;
}
