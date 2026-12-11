/// Location events in a group, as the engine gives them (`group_place_events`): "arrived in", "landed in" and stops. Typed values, the
/// words each one is shown in, and where tapping one goes on the Maps tab. No screens are in here.
///
/// The engine works the events out on the traveller's own phone, only while it shares its location with the group, and tells the other
/// members. How exactly a place is told depends on how precisely that member shares: an approximate sharer's stop says the town only
/// and its map point is an area; an exact sharer's stop says the nearest address (or coordinates).
///
/// **For the group's Activity list:** `SharingState.groupPlaceEvents(group: id)` gives every event of a group, newest change last; a stop keeps its
/// [GroupPlaceEvent.id] while it is updated and closed, so a list shows one row for it (replace by id). [placeEventText] is the row's
/// words and `openPlaceEventOnMap` (group_place_map.dart) is what tapping it does.
library;

import 'dart:math' as math;

import 'package:cache_search/cache_search.dart' show GeoPoint;

import '../maps/geo.dart';
import '../sharing/groups_models.dart';
import 'groups_text.dart';

enum PlaceEventKind {
  arrived,
  landed,
  stop;

  static PlaceEventKind parse(Object? v) => switch (v) {
    'landed' => landed,
    'stop' => stop,
    _ => arrived,
  };

  /// Arrivals and landings notify; a stop never does.
  bool get notifies => this != stop;
}

/// One location event of one member of a group.
class GroupPlaceEvent {
  const GroupPlaceEvent({
    required this.id,
    required this.group,
    required this.seq,
    required this.mine,
    required this.kind,
    required this.dev,
    required this.name,
    required this.at,
    required this.lat,
    required this.lon,
    required this.precision,
    required this.radiusM,
    this.until,
    this.closed = false,
    this.stopped = false,
    this.town,
    this.region,
    this.near = false,
    this.place,
  });

  /// A stop keeps its id while it is updated and closed.
  final String id;
  final String group;

  /// Grows with every change the engine makes to its record of events (what a reader that kept the last one asks "since").
  final int seq;

  /// Made by this device.
  final bool mine;
  final PlaceEventKind kind;
  final String dev;
  final String name;

  /// When the member got there (a stop: when it stopped).
  final DateTime at;

  /// A stop: when it was last there (when [closed], when it left).
  final DateTime? until;
  final bool closed;

  /// A stop that was closed because the member stopped or paused sharing (not because it left the place).
  final bool stopped;
  final String? town;
  final String? region;

  /// The town is the nearest known one, not one the place is in.
  final bool near;

  /// A stop: what to say for the place ("1414 Overland Avenue, Burley", "a stop in Twin Falls"); never an address or coordinates
  /// for a member that shares approximately.
  final String? place;

  /// The map point as the member shares it, and its radius in metres (0 for a pin).
  final double lat, lon, radiusM;
  final GroupPrecision precision;

  /// "Sioux Falls, SD", or the town alone.
  String? get townLabel {
    final t = town;
    if (t == null || t.isEmpty) return null;
    final r = region;
    return r == null || r.isEmpty ? t : '$t, $r';
  }

  /// How long a stop lasted, or has lasted so far.
  Duration? get lasted => kind == PlaceEventKind.stop && until != null ? until!.difference(at) : null;

  static GroupPlaceEvent? tryParse(Object? v) {
    if (v is! Map) return null;
    final m = Map<String, dynamic>.from(v);
    final id = m['id'], group = m['group'], t = m['t'], lat = m['lat'], lon = m['lon'];
    if (id is! String || group is! String || t is! num || lat is! num || lon is! num) return null;
    DateTime? secs(Object? s) => s is num ? DateTime.fromMillisecondsSinceEpoch(s.toInt() * 1000) : null;
    String? text(Object? s) => s is String && s.isNotEmpty ? s : null;
    return GroupPlaceEvent(
      id: id,
      group: group,
      seq: (m['seq'] as num?)?.toInt() ?? 0,
      mine: m['mine'] == true,
      kind: PlaceEventKind.parse(m['kind']),
      dev: (m['dev'] as String?) ?? '',
      name: (m['name'] as String?) ?? '',
      at: secs(t)!,
      until: secs(m['until']),
      closed: m['closed'] == true,
      stopped: m['stopped'] == true,
      town: text(m['town']),
      region: text(m['region']),
      near: m['near'] == true,
      place: text(m['place']),
      lat: lat.toDouble(),
      lon: lon.toDouble(),
      precision: GroupPrecision.parse(m['precision']),
      radiusM: (m['radius_m'] as num?)?.toDouble() ?? 0,
    );
  }
}

/// What `group_place_events` answers.
class GroupPlaceEvents {
  const GroupPlaceEvents({required this.seq, required this.events, required this.arrivalNotices});

  /// The newest number the engine holds; ask "since" it to get only what changes later.
  final int seq;
  final List<GroupPlaceEvent> events;

  /// Per group (id): this phone's "Arrival notifications" switch.
  final Map<String, bool> arrivalNotices;

  /// Whether this phone notifies about arrivals and landings in [group] (on until turned off).
  bool noticesOn(String group) => arrivalNotices[group] ?? true;

  static GroupPlaceEvents fromJson(Map<String, dynamic> j) => GroupPlaceEvents(
    seq: (j['seq'] as num?)?.toInt() ?? 0,
    events: [for (final e in (j['events'] as List?) ?? const []) ?GroupPlaceEvent.tryParse(e)],
    arrivalNotices: {
      for (final g in (j['groups'] as List?) ?? const [])
        if (g is Map && g['group'] is String) g['group'] as String: g['arrival_notices'] != false,
    },
  );
}

/// The words of an event as the Activity list and a notification show it.
///
/// - "Pixel arrived in Sioux Falls, SD", "Pixel landed in Boise, ID", "Pixel arrived near Burley, ID"
/// - "Pixel at 1414 Overland Avenue, Burley · since 2:05 PM (1 h 20 min)" while a stop lasts
/// - "Pixel at a stop in Twin Falls · left after 2 h" when it is over
///
/// [clock] writes a time of day (the phone's own, 12-hour, by default).
String placeEventText(GroupPlaceEvent e, {String Function(DateTime)? clock}) {
  final who = memberName(e.name);
  final town = e.townLabel;
  switch (e.kind) {
    case PlaceEventKind.arrived:
      return town == null ? '$who arrived' : '$who arrived ${e.near ? 'near' : 'in'} $town';
    case PlaceEventKind.landed:
      return town == null ? '$who landed' : '$who landed ${e.near ? 'near' : 'in'} $town';
    case PlaceEventKind.stop:
      final place = e.place ?? 'a stop';
      final d = e.lasted;
      if (e.closed && e.stopped) return '$who at $place · stopped sharing';
      if (e.closed) return '$who at $place · left after ${placeDurationText(d ?? Duration.zero)}';
      final since = (clock ?? clockText)(e.at);
      return d == null ? '$who at $place · since $since' : '$who at $place · since $since (${placeDurationText(d)})';
  }
}

/// "45 min", "2 h", "1 h 20 min": whole minutes, hours first.
String placeDurationText(Duration d) {
  final mins = d.inMinutes < 0 ? 0 : d.inMinutes;
  if (mins < 60) return '$mins min';
  final h = mins ~/ 60, m = mins % 60;
  return m == 0 ? '$h h' : '$h h $m min';
}

/// Where tapping an event goes on the Maps tab: a pin for a member that shares exactly, an area (not a pin) for one that shares
/// approximately.
({GeoPoint? point, GeoBounds? area}) placeEventMapTarget(GroupPlaceEvent e) {
  if (e.precision == GroupPrecision.exact || e.radiusM <= 0) return (point: GeoPoint(e.lat, e.lon), area: null);
  // metres to degrees (a degree of latitude is about 111,320 m; of longitude, that times the cosine of the latitude)
  final dLat = e.radiusM / 111320.0;
  final cos = math.cos(e.lat * math.pi / 180).abs().clamp(0.01, 1.0);
  final dLon = e.radiusM / (111320.0 * cos);
  return (point: null, area: GeoBounds(south: e.lat - dLat, west: e.lon - dLon, north: e.lat + dLat, east: e.lon + dLon));
}


/// The place event an Activity entry of kind `place` carries (null for any other entry, or one that cannot be read). The list holds one
/// entry for each event, and a stop's entry changes as the stop goes on, so the row always says where it stands.
GroupPlaceEvent? placeEventOf(ActivityEntry e) {
  if (e.kind != 'place') return null;
  final id = e.text('id');
  if (id == null) return null;
  return GroupPlaceEvent.tryParse({...e.data, 'group': e.group, 'id': id, 'mine': e.byThisDevice});
}
