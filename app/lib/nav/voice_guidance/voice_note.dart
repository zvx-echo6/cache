/// One thing the core says may be spoken on a route: the output of the core's `map_voice_notes` operation (phase 1: turn and
/// arrival landmarks). The core builds the list; the scheduler (voice_scheduler.dart) decides when and in what words. The shape
/// is the contract in the voice guidance phase 1 INTERFACE: `{version: 1, notes: [...]}`.
library;

/// The place a note names, as the places build knows it.
class VoicePlace {
  const VoicePlace({required this.id, this.name = '', this.kindId = '', this.brand, this.lat = 0, this.lon = 0});

  factory VoicePlace.fromJson(Map<String, dynamic> j) => VoicePlace(
        id: '${j['id'] ?? ''}',
        name: '${j['name'] ?? ''}',
        kindId: '${j['kind_id'] ?? ''}',
        brand: j['brand'] is String && (j['brand'] as String).isNotEmpty ? j['brand'] as String : null,
        lat: (j['lat'] as num?)?.toDouble() ?? 0,
        lon: (j['lon'] as num?)?.toDouble() ?? 0,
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
    required this.maneuverIndex,
    this.priority = 1,
    required this.fromM,
    required this.toM,
    required this.phrase,
    required this.relation,
    this.side,
    this.daylight = true,
    this.place,
  });

  /// A landmark for a turn ("the Shell" after which to turn).
  static const String turnLandmark = 'turn_landmark';

  /// A landmark for the arrival ("just past the Shell").
  static const String arrivalLandmark = 'arrival_landmark';

  /// The note as the core writes it; null when it is damaged (no id, no phrase, a kind or relation not known): a note the app
  /// cannot word is left out, never guessed.
  static VoiceNote? tryParse(Object? j) {
    if (j is! Map) return null;
    final id = j['id'], kind = j['kind'], phrase = j['phrase'];
    final rel = VoiceRelation.parse(j['relation']);
    final from = (j['from_m'] as num?)?.toDouble(), to = (j['to_m'] as num?)?.toDouble();
    if (id is! String || id.isEmpty || phrase is! String || phrase.trim().isEmpty || rel == null || from == null || to == null) return null;
    if (kind != turnLandmark && kind != arrivalLandmark) return null;
    final side = j['side'];
    return VoiceNote(
      id: id,
      kind: kind as String,
      maneuverIndex: (j['maneuver_index'] as num?)?.toInt() ?? -1,
      priority: (j['priority'] as num?)?.toInt() ?? 1,
      fromM: from,
      toM: to,
      phrase: phrase.trim(),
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

  /// The maneuver (as `ProgressManeuver.index`) the note belongs to; for the arrival, the arrival maneuver.
  final int maneuverIndex;

  /// 1 is the turn and arrival prompts' own rank (see the design, 1.5).
  final int priority;

  /// Distance along the route (metres from the start) inside which the note may be used.
  final double fromM;
  final double toM;

  /// The whole noun phrase to speak and show ("the Shell").
  final String phrase;
  final VoiceRelation relation;

  /// `left` or `right`, set only when the place is across the road from the turn side.
  final String? side;
  final bool daylight;
  final VoicePlace? place;

  bool get isTurnLandmark => kind == turnLandmark;
  bool get isArrivalLandmark => kind == arrivalLandmark;

  bool windowHas(double alongM) => alongM >= fromM && alongM <= toM;
}
