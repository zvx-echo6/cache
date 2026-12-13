/// The Voice guidance control: how much the voice says (design, section 5). Each step adds to the one before.
library;

enum VoiceLevel {
  /// Turn and arrival prompts as today (and, later, reported closures and crashes).
  directionsOnly('Directions only'),

  /// Plus turn and arrival landmarks.
  landmarks('Landmarks'),

  /// Plus winding-road sections, speed-limit drops, towns, passes, peaks and water.
  callouts('Landmarks and callouts'),

  /// Plus single curve calls, crests and dips.
  copilot('Co-pilot'),

  /// Numbered pace notes, offered in the off-road vehicle modes only.
  rally('Rally');

  const VoiceLevel(this.title);

  final String title;

  /// The key the choice is stored under in the Maps settings.
  String get key => name;

  static VoiceLevel? parse(Object? v) {
    for (final l in values) {
      if (l.name == v) return l;
    }
    return null;
  }
}

/// The highest step that is built; the control hides the ones above it. Every step is built now (Landmarks and callouts: phase 2;
/// Co-pilot and Rally: phase 3), so nothing is hidden. This is the one place a step is held back.
const VoiceLevel kVoiceBuiltThrough = VoiceLevel.rally;

/// The ways of travel, grouped for this setting: a level is stored once per group.
enum VoiceTravelGroup {
  /// Drive and bike.
  road,

  /// Dirt bike, ATV, side-by-side, off-road 4x4.
  offroadVehicle,

  /// Walk and off-road on foot.
  foot;

  /// The group for a way of travel by the engine's id: drive, bike, walk, offroad_foot, offroad_moto, offroad_4w, offroad_sxs.
  static VoiceTravelGroup of(String mode) => switch (mode) {
        'walk' || 'offroad_foot' => foot,
        'offroad_moto' || 'offroad_4w' || 'offroad_sxs' => offroadVehicle,
        _ => road,
      };

  String get key => name;

  /// The step used until the person picks one (decision 15: three defaults).
  VoiceLevel get defaultLevel => this == offroadVehicle ? VoiceLevel.copilot : VoiceLevel.callouts;

  /// The steps this group may choose from, in order, with the ones not built yet left out. Rally only off-road on a vehicle; on
  /// foot the top is Landmarks and callouts.
  List<VoiceLevel> get offered => offeredFor(allBuilt: false);

  /// [offered] with every step counted as built ([allBuilt]) or only those through [kVoiceBuiltThrough] (or [builtThrough], tests).
  List<VoiceLevel> offeredFor({required bool allBuilt, VoiceLevel? builtThrough}) {
    final built = allBuilt ? VoiceLevel.rally : (builtThrough ?? kVoiceBuiltThrough);
    final top = switch (this) {
      road => VoiceLevel.copilot,
      offroadVehicle => VoiceLevel.rally,
      foot => VoiceLevel.callouts,
    };
    return [
      for (final l in VoiceLevel.values)
        if (l.index <= top.index && l.index <= built.index) l,
    ];
  }

  /// The level in force for what was stored (null: none): the stored or default one, brought down to the highest step offered.
  VoiceLevel effective(VoiceLevel? stored) {
    final want = stored ?? defaultLevel;
    final steps = offered;
    var pick = steps.first;
    for (final l in steps) {
      if (l.index <= want.index) pick = l;
    }
    return pick;
  }
}
