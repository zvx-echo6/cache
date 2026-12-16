/// One thing the core says may be spoken on a route: the output of the core's `map_voice_notes` operation. The core builds the
/// list; the scheduler (voice_scheduler.dart) decides when and in what words. The shape is the contract in the voice guidance
/// INTERFACE (phase 1) and INTERFACE-2 (phases 2 and 3): `{version: 1, notes: [...]}`. Every note has `id`, `kind`, `priority`,
/// `from_m` and `to_m`; the kinds beyond the landmarks add their own fields.
library;

/// The place a note names, as the places build knows it.
class VoicePlace {
  const VoicePlace({required this.id, this.name = '', this.kindId = '', this.brand, this.lat = 0, this.lon = 0});

  factory VoicePlace.fromJson(Map<String, dynamic> j) => VoicePlace(
        id: '${j['id'] ?? ''}',
        name: '${j['name'] ?? ''}',
        kindId: '${j['kind_id'] ?? ''}',
        brand: j['brand'] is String && (j['brand'] as String).isNotEmpty ? j['brand'] as String : null,
        lat: j['lat'] is num && j['lon'] is num ? (j['lat'] as num).toDouble() : 0,
        lon: j['lat'] is num && j['lon'] is num ? (j['lon'] as num).toDouble() : 0,
      );

  final String id;
  final String name;

  /// The kind table's id ("fuel", "church"...). Picks the map icon on the banner.
  final String kindId;
  final String? brand;
  final double lat;
  final double lon;
}

/// How the place sits against the turn: `after` (drive past it, then turn), `at` (on the corner), `before` (just past the
/// junction on the road being left), `past` (arrival only).
enum VoiceRelation {
  after,
  at,
  before,
  past;

  static VoiceRelation? parse(Object? v) {
    for (final r in values) {
      if (r.name == v) return r;
    }
    return null;
  }
}

class VoiceNote {
  const VoiceNote({
    required this.id,
    required this.kind,
    this.maneuverIndex = -1,
    this.priority = 1,
    required this.fromM,
    required this.toM,
    this.phrase = '',
    this.spokenName,
    this.relation = VoiceRelation.after,
    this.side,
    this.daylight = true,
    this.place,
    this.subtype,
    this.atM,
    this.endM,
    this.count = 0,
    this.fromKph,
    this.toKph,
    this.name = '',
    this.elevationM,
    this.direction,
    this.radiusM,
    this.minRadiusM,
    this.lengthM,
    this.hairpin = false,
    this.tightens = false,
    this.opens = false,
    this.rally,
    this.intoNext = false,
    this.gapToNextM,
    this.overCrest = false,
    this.blind = false,
    this.detail,
    this.postedKph,
    this.inTown = false,
    this.source,
    this.angleDeg,
    this.limitPosted,
  });

  /// A landmark for a turn ("the Shell" after which to turn).
  static const String turnLandmark = 'turn_landmark';

  /// A landmark for the arrival ("just past the Shell").
  static const String arrivalLandmark = 'arrival_landmark';

  /// Phase 2 (Landmarks and callouts): a stretch of hairpins or winding road, a speed-limit drop, a town, scenery.
  static const String section = 'section';
  static const String speedDrop = 'speed_drop';
  static const String town = 'town';
  static const String scenery = 'scenery';

  /// Phase 3 (Co-pilot and Rally): a curve, a road attribute; crests and dips are made by the app from its elevation profile.
  static const String curve = 'curve';
  static const String road = 'road';
  static const String crest = 'crest';
  static const String dip = 'dip';

  /// A reported closure, crash or work zone on the route: made by the app from the stored road events (roads/road_route_match.dart), not
  /// read from the core. [subtype] is `closure`, `crash` or `work`; [name] the road; [detail] the event's id; [source] "Idaho 511, 40 minutes old".
  static const String hazard = 'hazard';

  static double? _num(Object? v) => v is num && v.isFinite ? v.toDouble() : null;

  /// The note as the core writes it; null when it is damaged or of a kind this app does not know: a note the app cannot word
  /// is left out, never guessed, and an unknown kind (a newer core) is ignored.
  static VoiceNote? tryParse(Object? j) {
    if (j is! Map) return null;
    final id = j['id'], kind = j['kind'];
    if (id is! String || id.isEmpty || kind is! String) return null;
    final priority = (j['priority'] as num?)?.toInt() ?? 1;
    if (kind == turnLandmark || kind == arrivalLandmark) return _landmark(j, id, kind, priority);
    final at = _num(j['at_m']);
    final from = _num(j['from_m']) ?? at, to = _num(j['to_m']) ?? _num(j['end_m']) ?? at;
    if (at == null || from == null || to == null) return null;
    final subtype = j['subtype'] is String ? j['subtype'] as String : null;
    final name = j['name'] is String ? (j['name'] as String).trim() : '';
    final placeId = j['place_id'];
    final place = placeId is String && placeId.isNotEmpty
        ? VoicePlace.fromJson({'id': placeId, 'name': name, 'lat': j['lat'], 'lon': j['lon']})
        : null;
    final direction = j['direction'] == 'left' || j['direction'] == 'right' ? j['direction'] as String : null;
    VoiceNote make({String? subtype, double? endM, int count = 0}) => VoiceNote(
          id: id,
          kind: kind,
          priority: priority,
          fromM: from,
          toM: to,
          atM: at,
          endM: endM,
          count: count,
          subtype: subtype,
          name: name,
          fromKph: _num(j['from_kph']),
          toKph: _num(j['to_kph']),
          elevationM: _num(j['elevation_m']),
          side: j['side'] == 'left' || j['side'] == 'right' ? j['side'] as String : null,
          place: place,
          direction: direction,
          radiusM: _num(j['radius_m']),
          minRadiusM: _num(j['min_radius_m']),
          lengthM: _num(j['length_m']),
          hairpin: j['hairpin'] == true,
          tightens: j['tightens'] == true,
          opens: j['opens'] == true,
          rally: (j['rally'] as num?)?.toInt(),
          intoNext: j['into_next'] == true,
          gapToNextM: _num(j['gap_to_next_m']),
          overCrest: j['over_crest'] == true,
          blind: j['blind'] == true,
          detail: j['detail'] is String ? j['detail'] as String : null,
          postedKph: _num(j['limit_kph']) ?? _num(j['posted_kph']),
          limitPosted: j['limit_posted'] is bool ? j['limit_posted'] as bool : null,
          angleDeg: _num(j['angle_deg']),
          inTown: j['in_town'] == true,
        );
    switch (kind) {
      case section:
        final end = _num(j['end_m']);
        if (subtype != 'hairpins' && subtype != 'winding' || end == null || end <= at) return null;
        return make(subtype: subtype, endM: end, count: (j['count'] as num?)?.toInt() ?? 0);
      case speedDrop:
        final a = _num(j['from_kph']), b = _num(j['to_kph']);
        if (a == null || b == null || b >= a) return null;
        return make();
      case town:
        return name.isEmpty ? null : make();
      case scenery:
        if (name.isEmpty || (subtype != 'pass' && subtype != 'peak' && subtype != 'water')) return null;
        return make(subtype: subtype);
      case curve:
        if (direction == null) return null;
        final r = _num(j['min_radius_m']) ?? _num(j['radius_m']);
        if (r == null || r <= 0) return null;
        return make();
      case road:
        return make(subtype: subtype, endM: _num(j['end_m']));
      case crest:
      case dip:
        return make();
    }
    return null;
  }

  static VoiceNote? _landmark(Map j, String id, String kind, int priority) {
    final rawPhrase = j['phrase'];
    final rel = VoiceRelation.parse(j['relation']);
    final from = (j['from_m'] as num?)?.toDouble(), to = (j['to_m'] as num?)?.toDouble();
    if (rawPhrase is! String || rawPhrase.trim().isEmpty || rel == null || from == null || to == null) return null;
    final phrase = rawPhrase.trim();
    final trimStart = rawPhrase.length - rawPhrase.trimLeft().length;
    final source = j['spoken_name'];
    ({int start, int end})? spokenName;
    if (source case [final int start, final int end]) {
      bool boundary(int offset) => offset == rawPhrase.length || (rawPhrase.codeUnitAt(offset) & 0xfc00) != 0xdc00;
      if (start >= trimStart && start < end && end <= trimStart + phrase.length && boundary(start) && boundary(end)) {
        spokenName = (start: start - trimStart, end: end - trimStart);
      }
    }
    final side = j['side'];
    return VoiceNote(
      id: id,
      kind: kind,
      maneuverIndex: (j['maneuver_index'] as num?)?.toInt() ?? -1,
      priority: priority,
      fromM: from,
      toM: to,
      phrase: phrase,
      spokenName: spokenName,
      relation: rel,
      side: side == 'left' || side == 'right' ? side as String : null,
      daylight: j['daylight'] != false,
      place: j['place'] is Map ? VoicePlace.fromJson((j['place'] as Map).cast<String, dynamic>()) : null,
    );
  }

  /// The notes in the core's reply (`{version, notes}`); an unknown version or a damaged list gives none.
  static List<VoiceNote> listFromJson(Object? reply) {
    if (reply is! Map || reply['version'] != 1 || reply['notes'] is! List) return const [];
    return [
      for (final n in reply['notes'] as List) ?tryParse(n),
    ];
  }

  final String id;
  final String kind;

  /// The maneuver (as `ProgressManeuver.index`) the note belongs to; for the arrival, the arrival maneuver. -1 for the road notes.
  final int maneuverIndex;

  /// 1 is the turn and arrival prompts' own rank (see the design, 1.5).
  final int priority;

  /// Distance along the route (metres from the start) inside which the note may be used.
  final double fromM;
  final double toM;

  /// The whole noun phrase to speak and show ("the Shell").
  final String phrase;
  /// The name or brand selected by the core, in UTF-16 offsets in [phrase].
  final ({int start, int end})? spokenName;
  final VoiceRelation relation;

  /// `left` or `right`: for a landmark, set only when the place is across the road from the turn side; for scenery, the side of
  /// the road it is on.
  final String? side;
  final bool daylight;
  final VoicePlace? place;

  /// The road notes (INTERFACE-2). [atM] is where the thing is along the route; a section runs from [atM] to [endM].
  final String? subtype;
  final double? atM;
  final double? endM;
  final int count;
  final double? fromKph;
  final double? toKph;
  final String name;
  final double? elevationM;

  /// A curve: `left` or `right`, the radii and length (metres), and how it is shaped. [rally] is 1 (tightest) to 6 (gentlest);
  /// a hairpin is 0.
  final String? direction;
  final double? radiusM;
  final double? minRadiusM;
  final double? lengthM;
  final bool hairpin;
  final bool tightens;
  final bool opens;
  final int? rally;
  final bool intoNext;
  final double? gapToNextM;
  final bool overCrest;

  /// A crest that hides the road beyond it.
  final bool blind;
  final String? detail;

  /// The limit at the curve, kph (the core's `limit_kph`; null: not known, and the limit is inferred from the speed-limit drops), and whether it is inside a town.
  final double? postedKph;

  /// For a curve: the turn in degrees (the core's `angle_deg`), and whether the limit is tagged in the map (`limit_posted`) or defaulted by road class.
  final double? angleDeg;
  final bool? limitPosted;
  final bool inTown;

  /// For a hazard: where it came from and how old the stored copy is.
  final String? source;

  bool get isTurnLandmark => kind == turnLandmark;
  bool get isArrivalLandmark => kind == arrivalLandmark;
  bool get isLandmark => isTurnLandmark || isArrivalLandmark;
  bool get isCurve => kind == curve;

  bool windowHas(double alongM) => alongM >= fromM && alongM <= toM;
}
