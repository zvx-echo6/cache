import 'dart:convert';
import 'dart:math';

const tcccFormVersion = 'DD Form 1380 · July 2025';
/// Causes that can be chosen for a new injury mark.
const tcccMechanisms = ['Blunt', 'Burn', 'Fall', 'GSW', 'MVC', 'Other'];

/// Combat-only causes no longer offered; marks saved with them still load and show them read-only.
const tcccRetiredMechanisms = ['Artillery', 'Grenade', 'IED', 'Landmine', 'RPG'];
const _tcccKnownMechanisms = [...tcccMechanisms, ...tcccRetiredMechanisms];
const tcccLimbs = {
  'right_arm': 'Right arm',
  'left_arm': 'Left arm',
  'right_leg': 'Right leg',
  'left_leg': 'Left leg',
};

class TcccField {
  const TcccField(
    this.key,
    this.label, {
    this.choices = const [],
    this.flag = false,
    this.lines = 1,
  });
  final String key, label;
  final List<String> choices;
  final bool flag;
  final int lines;
}

/// Fixed source-form fields, not natural-language rules. Empty text means unrecorded; "0" remains a recorded zero.
Map<String, List<TcccField>> get tcccGroups => {
  'Patient & evacuation': [
    const TcccField('name', 'Name (last, first)'),
    const TcccField('sex', 'Sex', choices: ['M', 'F']),
    const TcccField(
      'evac',
      'Evacuation priority',
      choices: ['Urgent', 'Priority', 'Routine'],
    ),
    const TcccField('date', 'Date of injury (DD-MMM-YY)'),
    const TcccField('time', 'Time of injury (24-hour, L or Z)'),
    const TcccField('allergies', 'Known drug allergies'),
    const TcccField('mechanism_other', 'Other mechanism'),
    for (final m in tcccMechanisms) TcccField('mechanism_$m', m, flag: true),
  ],
  'Tourniquets': [
    for (final e in tcccLimbs.entries) ...[
      TcccField('tq_${e.key}_type', '${e.value}: type'),
      TcccField('tq_${e.key}_time', '${e.value}: time applied (L or Z)'),
    ],
  ],
  for (var i = 1; i <= 4; i++)
    'Observation $i': [
      TcccField('v${i}_time', 'Time (24-hour, L or Z)'),
      TcccField('v${i}_pulse', 'Pulse rate'),
      TcccField('v${i}_location', 'Pulse location'),
      TcccField('v${i}_systolic', 'Blood pressure: systolic'),
      TcccField('v${i}_diastolic', 'Blood pressure: diastolic'),
      TcccField('v${i}_respiratory', 'Respiratory rate'),
      TcccField('v${i}_oxygen', 'Oxygen saturation (%)'),
      TcccField('v${i}_avpu', 'AVPU', choices: ['A', 'V', 'P', 'U']),
      TcccField('v${i}_pain', 'Pain scale (0–10)'),
    ],
  'Treatments': [
    for (final s in ['Extremity', 'Junctional', 'Truncal'])
      TcccField('tq_category_$s', 'TQ: $s', flag: true),
    const TcccField('tq_types', 'Tourniquet type(s)'),
    for (final s in ['Hemostatic', 'Pressure', 'Other'])
      TcccField('dressing_$s', 'Dressing: $s', flag: true),
    const TcccField('dressing_types', 'Dressing type(s)'),
    for (final s in ['Intact', 'NPA', 'CRIC', 'ET-Tube', 'SGA'])
      TcccField('airway_$s', 'Airway: $s', flag: true),
    const TcccField('airway_types', 'Airway device type(s)'),
    for (final s in ['O2', 'Needle-D', 'Chest-Tube', 'Chest-Seal'])
      TcccField('breathing_$s', 'Breathing: $s', flag: true),
    const TcccField('breathing_types', 'Breathing device type(s)'),
  ],
  for (final entry in {
    'Fluid': 2,
    'Blood product': 2,
    'Analgesic': 3,
    'Antibiotic': 2,
    'Other medication': 2,
  }.entries)
    entry.key: [
      for (var i = 1; i <= entry.value; i++) ...[
        TcccField('${entry.key}_${i}_name', 'Row $i: name'),
        TcccField(
          '${entry.key}_${i}_amount',
          'Row $i: ${entry.key == 'Fluid' || entry.key == 'Blood product' ? 'volume' : 'dose'} (include units)',
        ),
        TcccField('${entry.key}_${i}_route', 'Row $i: route'),
        TcccField('${entry.key}_${i}_time', 'Row $i: time (L or Z)'),
      ],
    ],
  'Other & responder': [
    for (final s in ['Eye shield', 'Splint', 'Hypothermia prevention'])
      TcccField('other_$s', s, flag: true),
    const TcccField('eye_right', 'Eye shield: right', flag: true),
    const TcccField('eye_left', 'Eye shield: left', flag: true),
    const TcccField('hypothermia_type', 'Hypothermia prevention type'),
    const TcccField('other_types', 'Other device type(s)'),
    const TcccField('notes', 'Notes', lines: 5),
    const TcccField('responder', 'First responder name (last, first)'),
  ],
};

/// Combat-only fields removed from the card. Saved values stay in storage and show read-only under
/// "Older card details"; the PDF leaves their boxes blank.
const tcccRetiredFields = <TcccField>[
  TcccField('roster', 'Battle roster number'),
  TcccField('last4', 'Last 4'),
  TcccField('service', 'Service'),
  TcccField('unit', 'Unit'),
  TcccField('responder_last4', 'First responder last 4'),
  TcccField('other_Combat pill pack', 'Combat pill pack', flag: true),
  TcccField('mechanism_Artillery', 'Artillery', flag: true),
  TcccField('mechanism_Grenade', 'Grenade', flag: true),
  TcccField('mechanism_IED', 'IED', flag: true),
  TcccField('mechanism_Landmine', 'Landmine', flag: true),
  TcccField('mechanism_RPG', 'RPG', flag: true),
];

String tcccId() => List.generate(
  16,
  (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
).join();

class TcccMark {
  TcccMark({
    required this.id,
    required this.side,
    required this.x,
    required this.y,
    List<String>? mechanisms,
    this.tqLimb,
    this.tqType = '',
    this.tqTime = '',
    this.other = '',
  }) : mechanisms = mechanisms ?? [];
  final String id;
  String side;
  double x, y;
  List<String> mechanisms;
  String other;

  /// null: no TQ. Empty: added TQ, limb unrecorded. A limb key references the card's canonical source fields.
  String? tqLimb;
  String tqType, tqTime;
  Map<String, dynamic> toJson() => {
    'id': id,
    'side': side,
    'x': x,
    'y': y,
    'mechanisms': mechanisms,
    'other': other,
    'tq_limb': tqLimb,
    'tq_type': tqType,
    'tq_time': tqTime,
  };
  factory TcccMark.fromJson(Map<String, dynamic> j) {
    final x = j['x'], y = j['y'];
    if (x is! num ||
        y is! num ||
        !x.isFinite ||
        !y.isFinite ||
        x < 0 ||
        x > 1 ||
        y < 0 ||
        y > 1 ||
        !['front', 'back'].contains(j['side'])) {
      throw const FormatException('Invalid injury location');
    }
    final limb = j['tq_limb'];
    if (limb != null && limb != '' && !tcccLimbs.containsKey(limb)) {
      throw const FormatException('Invalid tourniquet limb');
    }
    final mechanisms = (j['mechanisms'] as List).cast<String>();
    if (mechanisms.any((m) => !_tcccKnownMechanisms.contains(m))) {
      throw const FormatException('Unknown mechanism');
    }
    return TcccMark(
      id: j['id'] as String,
      side: j['side'] as String,
      x: x.toDouble(),
      y: y.toDouble(),
      mechanisms: mechanisms.toList(),
      other: j['other'] as String? ?? '',
      tqLimb: limb as String?,
      tqType: j['tq_type'] as String? ?? '',
      tqTime: j['tq_time'] as String? ?? '',
    );
  }
}

class TcccRecord {
  TcccRecord({
    required this.id,
    required this.created,
    required this.updated,
    Map<String, String>? fields,
    List<TcccMark>? marks,
    Map<String, Map<String, String>>? tqOrigins,
    Set<String>? tqReviewLimbs,
  }) : fields = fields ?? {},
       marks = marks ?? [],
       tqOrigins = tqOrigins ?? {},
       tqReviewLimbs = tqReviewLimbs ?? {};
  factory TcccRecord.empty() {
    final now = DateTime.now().toUtc().toIso8601String();
    return TcccRecord(id: tcccId(), created: now, updated: now);
  }
  final String id, created;
  String updated;
  Map<String, String> fields;
  List<TcccMark> marks;
  final Map<String, Map<String, String>> tqOrigins;
  final Set<String> tqReviewLimbs;
  String value(String key) => fields[key] ?? '';
  String get title => value('name').trim().isNotEmpty
      ? value('name')
      : 'Unidentified patient';
  /// Removed fields that still hold a value on this card (label, value), for the read-only older details.
  List<(String, String)> get olderDetails => [
    for (final f in tcccRetiredFields)
      if (value(f.key).trim().isNotEmpty)
        (f.label, f.flag ? 'Yes' : value(f.key)),
  ];
  TcccRecord copy() => TcccRecord.fromJson(
    jsonDecode(jsonEncode(toJson())) as Map<String, dynamic>,
  );
  Map<String, dynamic> toJson() => {
    'version': 1,
    'form': '1380-2025-07',
    'id': id,
    'created': created,
    'updated': updated,
    'fields': fields,
    'marks': marks.map((m) => m.toJson()).toList(),
    'tq_origins': tqOrigins,
    'tq_review_limbs': tqReviewLimbs.toList(),
  };
  factory TcccRecord.fromJson(Map<String, dynamic> j) {
    if (j['version'] != 1 || j['form'] != '1380-2025-07') {
      throw const FormatException('Unsupported TCCC record version');
    }
    final id = j['id'] as String;
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
      throw const FormatException('Invalid record identifier');
    }
    if (DateTime.tryParse(j['created'] as String) == null ||
        DateTime.tryParse(j['updated'] as String) == null) {
      throw const FormatException('Invalid record timestamp');
    }
    return TcccRecord(
      id: id,
      created: j['created'] as String,
      updated: j['updated'] as String,
      fields: Map<String, String>.from(j['fields'] as Map),
      tqOrigins: {
        for (final e in (j['tq_origins'] as Map? ?? {}).entries)
          e.key as String: Map<String, String>.from(e.value as Map),
      },
      tqReviewLimbs: (j['tq_review_limbs'] as List? ?? [])
          .cast<String>()
          .toSet(),
      marks: [
        for (final m in j['marks'] as List)
          TcccMark.fromJson((m as Map).cast<String, dynamic>()),
      ],
    );
  }
  String tqType(TcccMark m) =>
      m.tqLimb?.isNotEmpty == true ? value('tq_${m.tqLimb}_type') : m.tqType;
  String tqTime(TcccMark m) =>
      m.tqLimb?.isNotEmpty == true ? value('tq_${m.tqLimb}_time') : m.tqTime;
  bool _ownedTq(String limb) {
    final origin = tqOrigins[limb];
    return origin != null &&
        origin['type'] == value('tq_${limb}_type') &&
        origin['time'] == value('tq_${limb}_time');
  }

  /// Called for deliberate canonical details edits, even when the submitted value stays the same.
  void canonicalTqEdited(String fieldKey) {
    for (final limb in tcccLimbs.keys) {
      if (fieldKey == 'tq_${limb}_type' || fieldKey == 'tq_${limb}_time') {
        tqOrigins.remove(limb);
        tqReviewLimbs.remove(limb);
        return;
      }
    }
  }

  String? _releaseTq(TcccMark mark, String? limb) {
    if (limb == null ||
        limb.isEmpty ||
        marks.any((other) => other.id != mark.id && other.tqLimb == limb)) {
      return null;
    }
    if (_ownedTq(limb)) {
      fields.remove('tq_${limb}_type');
      fields.remove('tq_${limb}_time');
      tqOrigins.remove(limb);
      tqReviewLimbs.remove(limb);
      return null;
    }
    if (value('tq_${limb}_type').isNotEmpty ||
        value('tq_${limb}_time').isNotEmpty) {
      tqOrigins.remove(limb);
      tqReviewLimbs.add(limb);
      return '${tcccLimbs[limb]} tourniquet details were retained. Review them in More details.';
    }
    return null;
  }

  /// Validate the destination before touching either source limb, mark or provenance.
  String? setTq(
    TcccMark m, {
    required String limb,
    required String type,
    required String time,
  }) {
    if (limb.isNotEmpty && !tcccLimbs.containsKey(limb)) {
      throw const FormatException('Invalid tourniquet limb');
    }
    final old = m.tqLimb;
    final targetType = value('tq_${limb}_type'),
        targetTime = value('tq_${limb}_time');
    final occupied = targetType.isNotEmpty || targetTime.isNotEmpty;
    final otherReferences = marks.any(
      (other) => other.id != m.id && other.tqLimb == limb,
    );
    final owned = _ownedTq(limb);
    if (limb.isNotEmpty &&
        occupied &&
        (targetType != type || targetTime != time) &&
        (old != limb || otherReferences || !owned)) {
      throw const TcccTqConflict(
        'This limb has different recorded details. Your typed edits are kept. Use recorded details to continue. Shared values can then be edited in Card details.',
      );
    }
    final warning = old != limb ? _releaseTq(m, old) : null;
    m.tqLimb = limb;
    if (limb.isEmpty) {
      m.tqType = type;
      m.tqTime = time;
    } else {
      fields['tq_${limb}_type'] = type;
      fields['tq_${limb}_time'] = time;
      if (!occupied || owned) tqOrigins[limb] = {'type': type, 'time': time};
      m.tqType = '';
      m.tqTime = '';
    }
    return warning;
  }

  String? removeTq(TcccMark m) {
    final warning = _releaseTq(m, m.tqLimb);
    m.tqLimb = null;
    m.tqType = '';
    m.tqTime = '';
    return warning;
  }
}

class TcccTqConflict implements Exception {
  const TcccTqConflict(this.message);
  final String message;
}
