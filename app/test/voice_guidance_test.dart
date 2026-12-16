import 'dart:convert';
import 'package:cache/nav/guidance.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/nav/voice_guidance/voice_level.dart';
import 'package:cache/nav/voice_guidance/voice_callouts.dart';
import 'package:cache/nav/voice_guidance/voice_note.dart';
import 'package:cache/nav/voice_guidance/voice_scheduler.dart';
import 'package:cache/nav/voice_guidance/voice_wording.dart';
import 'package:cache/nav/voice_names.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';

/// The notes the core would write for [fakeRouteJson]: turn 1 (left onto Road 1) at 13/40 of the way, turn 2 at 27/40, the
/// arrival at the end.
void main() {
  const fmt = Fmt(UnitSystem.imperial);
  final t0 = DateTime(2026, 12, 12, 12);

  Map<String, dynamic> routeWith({String? turnInstruction, String? arrival}) {
    final j = fakeRouteJson();
    final mans = (j['maneuvers'] as List).cast<Map<String, dynamic>>();
    if (turnInstruction != null) mans[1]['instruction'] = turnInstruction;
    if (arrival != null) mans[3]['instruction'] = arrival;
    return j;
  }

  final route = fakeRouteJson();
  final total = (route['distance_m'] as num).toDouble();
  double turnAt(int i) => ((route['maneuvers'] as List)[i]['begin_index'] as int) / 40 * total;

  Map<String, dynamic> noteJson(String id,
          {int maneuver = 1, String kind = 'turn_landmark', String phrase = 'the Shell', String relation = 'after', String? side, String placeId = 'p1', String kindId = 'fuel', double? from, double? to, int priority = 1}) =>
      {
        'id': id,
        'kind': kind,
        'maneuver_index': maneuver,
        'priority': priority,
        'from_m': from ?? turnAt(maneuver) - 1000,
        'to_m': to ?? turnAt(maneuver),
        'phrase': phrase,
        'relation': relation,
        'side': side,
        'daylight': true,
        'place': {'id': placeId, 'name': phrase, 'kind_id': kindId, 'lat': 42.5, 'lon': -113.7},
      };

  VoiceNote note(String id,
          {int maneuver = 1, String kind = 'turn_landmark', String phrase = 'the Shell', String relation = 'after', String? side, String placeId = 'p1', String kindId = 'fuel', double? from, double? to, int priority = 1}) =>
      VoiceNote.tryParse(noteJson(id, maneuver: maneuver, kind: kind, phrase: phrase, relation: relation, side: side, placeId: placeId, kindId: kindId, from: from, to: to, priority: priority))!;

  MapProgress at(Map<String, dynamic> r, double alongM) => MapProgress.fromJson(fakeProgressJson(r, alongM / total));

  String lineOf(String s) => s.substring(s.indexOf(': ') + 2);

  /// Drives the route from [fromM] to [toM] in 25 m steps at [speed] m/s, returning each line with where it was said.
  List<String> drive(GuidanceEngine g, Map<String, dynamic> r, {double fromM = 0, double? toM, double speed = 15, DateTime? start}) {
    final out = <String>[];
    final begin = start ?? t0;
    for (var m = fromM; m <= (toM ?? total); m += 25) {
      final now = begin.add(Duration(milliseconds: ((m - fromM) / speed * 1000).round()));
      for (final line in g.update(at(r, m), now: now, speedMps: speed)) {
        out.add('${m.round()}: $line');
      }
    }
    return out;
  }

  GuidanceEngine engine(VoiceScheduler? v, {String mode = 'drive'}) => GuidanceEngine(fmt: fmt, mode: mode, destination: 'Cassia Regional Hospital', voice: v);

  group('VoiceNote', () {
    test('selected town and scenery forms carry names at the correct locations', () {
      final town = VoiceNote.tryParse({
        'id': 'town', 'kind': 'town', 'from_m': 0, 'to_m': 600, 'at_m': 600,
        'name': 'Boise', 'place_id': 'town:boise', 'lat': 43.61, 'lon': -116.2,
      })!;
      const scenery = VoiceNote(id: 'peak', kind: VoiceNote.scenery, fromM: 0, toM: 900, atM: 900,
        name: 'Cœur Peak', subtype: 'peak', side: 'left', elevationM: 1800,
        place: VoicePlace(id: 'peak:1'));
      final points = noteNamePoints(MapRoute.fromJson(route), [town, scenery]);
      final entry = townPrompt(town, points[town]);
      expect(entry.text, 'Entering Boise.');
      expect(entry.ranges.single.name.point, const GeoPoint(43.61, -116.2));
      final scheduler = VoiceScheduler(level: VoiceLevel.callouts)
        ..setNotes([town, scenery], namePoints: points);
      final candidates = scheduler.calloutsFor(fmt: fmt, alongM: 520, speedMps: 10);
      final selected = scheduler.nextNamedExtra(candidates, now: t0, alongM: 520)!;
      expect(selected.text, entry.text);
      expect(selected.ranges, entry.ranges);
      expect(scheduler.cardAt(t0)?.text, entry.text);
      expect(points[scenery]!.lat, closeTo(42.5, 1e-6));
      expect(points[scenery]!.lon, closeTo(-113.789, .001));
      final forms = sceneryPrompts(scenery, fmt, points[scenery]);
      expect(forms.map((p) => p.text), sceneryForms(scenery, fmt));
      expect(forms.last.text, 'Cœur Peak ahead.');
      for (final prompt in forms) {
        final span = prompt.ranges.single;
        expect(prompt.text.substring(span.start, span.end), 'Cœur Peak');
        expect(span.name.point, points[scenery]);
      }
    });

    test('the winning landmark supplies only its brand span; generic wording stays plain', () {
      final brand = VoiceNote.tryParse({
        ...noteJson('lm:brand', phrase: 'the Boise shop', side: 'left'),
        'spoken_name': [4, 9],
        'place': {'id': 'brand', 'name': 'Local shop', 'brand': 'Boise', 'lat': 43.61, 'lon': -116.20},
      })!;
      final generic = VoiceNote.tryParse({
        ...noteJson('lm:generic', phrase: 'the church'),
        'place': {'id': 'church', 'name': 'church', 'lat': 43.62, 'lon': -116.20},
      })!;
      final points = noteNamePoints(MapRoute.fromJson(route), [brand, generic]);
      expect(landmarkNamePrompt(generic, points[generic]).ranges, isEmpty);
      final v = VoiceScheduler()..setNotes([brand], namePoints: points);
      final g = engine(v);
      final progress = at(route, turnAt(1) - 250);
      final prompt = g.updatePrompts(progress, now: t0).single;
      final range = prompt.ranges.last;
      expect(prompt.text.substring(range.start, range.end), 'Boise');
      expect(range.name.point, const GeoPoint(43.61, -116.20));
      expect(v.displayFor(1)!.text, 'After the Boise shop on your left');
      expect(prompt.text, engine(VoiceScheduler()..setNotes([brand])).update(progress, now: t0).single);
    });

    test('parses the core reply and leaves out damaged notes', () {
      final notes = VoiceNote.listFromJson({
        'version': 1,
        'notes': [
          noteJson('lm:1', side: 'left', relation: 'at'),
          {'id': 'bad', 'kind': 'turn_landmark'},
          noteJson('lm:x', kind: 'rumble'),
          noteJson('lm:y', relation: 'near'),
          noteJson('arr', kind: 'arrival_landmark', maneuver: 3, relation: 'past'),
        ],
      });
      expect(notes.map((n) => n.id), ['lm:1', 'arr']);
      expect(notes.first.side, 'left');
      expect(notes.first.relation, VoiceRelation.at);
      expect(notes.first.place!.kindId, 'fuel');
      expect(notes.last.isArrivalLandmark, isTrue);
      expect(VoiceNote.listFromJson({'version': 2, 'notes': [noteJson('a')]}), isEmpty);
      expect(VoiceNote.listFromJson(null), isEmpty);
    });
  });

  group('VoiceNote from the core output', () {
    // The shape `map_voice_notes` writes (packages/cache_search/native/cache_navigate/src/voice.rs, as the core's test
    // after_a_place_beside_the_road_before_the_turn reads it): a turn landmark with a chain place, then the arrival.
    const coreJson = '{"version":1,"notes":['
        '{"id":"lm:1","kind":"turn_landmark","maneuver_index":1,"priority":1,"from_m":0.0,"to_m":300.0,"phrase":"the Shell",'
        '"relation":"after","side":null,"daylight":true,'
        '"place":{"id":"place:shell","name":"Shell","kind_id":"fuel","brand":"Shell","lat":43.5996,"lon":-116.19985}},'
        '{"id":"lm:2","kind":"arrival_landmark","maneuver_index":2,"priority":2,"from_m":270.0,"to_m":600.0,"phrase":"the church",'
        '"relation":"past","side":"left","daylight":false,'
        '"place":{"id":"place:c","name":"St Mary","kind_id":"place_of_worship","brand":null,"lat":43.6,"lon":-116.2}}]}';

    test('parses into the expected notes', () {
      final notes = VoiceNote.listFromJson(jsonDecode(coreJson));
      expect(notes.map((n) => n.id), ['lm:1', 'lm:2']);
      final a = notes[0], b = notes[1];
      expect((a.kind, a.maneuverIndex, a.priority, a.fromM, a.toM), (VoiceNote.turnLandmark, 1, 1, 0.0, 300.0));
      expect((a.phrase, a.relation, a.side, a.daylight), ('the Shell', VoiceRelation.after, null, true));
      expect((a.place!.id, a.place!.name, a.place!.kindId, a.place!.brand), ('place:shell', 'Shell', 'fuel', 'Shell'));
      expect(a.place!.lat, closeTo(43.5996, 1e-9));
      expect((b.isArrivalLandmark, b.priority, b.relation, b.side, b.daylight), (true, 2, VoiceRelation.past, 'left', false));
      expect(b.place!.brand, isNull);
      expect(b.windowHas(300), isTrue);
    });
  });

  group('wording', () {
    final shell = note('a');
    test('near, at-turn, side, no-name road', () {
      expect(nearLine('1000 feet', 'turn left onto Fairview', shell), 'In 1000 feet, turn left onto Fairview, after the Shell.');
      expect(atLine('turn left onto Fairview', shell), 'After the Shell, turn left onto Fairview.');
      final church = note('b', phrase: 'the church', relation: 'at', side: 'left');
      expect(atLine('turn right onto Fairview', church), 'At the church on your left, turn right onto Fairview.');
      expect(nearLine('1000 feet', 'turn right onto Fairview', church), 'In 1000 feet, turn right onto Fairview, at the church on your left.');
      final mc = note('c', phrase: "the McDonald's");
      expect(atLine('turn left', mc), "After the McDonald's, turn left.");
      expect(nearLine('1000 feet', 'turn left', mc), "In 1000 feet, turn left, after the McDonald's.");
      expect(landmarkBannerText(church), 'At the church on your left');
    });
    test('arrival words by relation', () {
      expect(landmarkTail(note('d', kind: 'arrival_landmark', maneuver: 3, relation: 'past')), 'just past the Shell');
      expect(landmarkTail(note('d', kind: 'arrival_landmark', maneuver: 3, relation: 'before')), 'just before the Shell');
      expect(landmarkTail(note('d', kind: 'arrival_landmark', maneuver: 3, relation: 'at')), 'next to the Shell');
    });
    test('a near prompt over 16 words gives up the landmark; a phrase over 4 words is not used', () {
      final barn = note('e', phrase: 'the big red barn');
      expect(nearLine('1000 feet', 'turn left onto Northwest Old Ridgeview Heights Boulevard Extension', barn), isNull);
      expect(nearLine('1000 feet', 'turn left onto Fairview', barn), isNotNull);
      expect(noteIsWordable(note('f', phrase: 'the old red brick barn')), isFalse);
      expect(noteIsWordable(barn), isTrue);
    });
  });

  group('levels', () {
    test('three defaults, steps offered per group, unbuilt steps hidden', () {
      expect(VoiceTravelGroup.of('drive').defaultLevel, VoiceLevel.callouts);
      expect(VoiceTravelGroup.of('bike').defaultLevel, VoiceLevel.callouts);
      expect(VoiceTravelGroup.of('offroad_moto').defaultLevel, VoiceLevel.copilot);
      expect(VoiceTravelGroup.of('offroad_4w'), VoiceTravelGroup.offroadVehicle);
      expect(VoiceTravelGroup.of('walk').defaultLevel, VoiceLevel.callouts);
      expect(VoiceTravelGroup.of('offroad_foot'), VoiceTravelGroup.foot);
      // Every step is built: nothing is hidden, and the defaults stand (Rally only off-road on a vehicle).
      expect(VoiceTravelGroup.road.offered, [VoiceLevel.directionsOnly, VoiceLevel.landmarks, VoiceLevel.callouts, VoiceLevel.copilot]);
      expect(VoiceTravelGroup.offroadVehicle.offered, VoiceLevel.values);
      expect(VoiceTravelGroup.foot.offered, [VoiceLevel.directionsOnly, VoiceLevel.landmarks, VoiceLevel.callouts]);
      expect(VoiceTravelGroup.road.effective(null), VoiceLevel.callouts);
      expect(VoiceTravelGroup.offroadVehicle.effective(null), VoiceLevel.copilot);
      expect(VoiceTravelGroup.road.effective(VoiceLevel.rally), VoiceLevel.copilot, reason: 'on-road modes top out at Co-pilot');
      expect(VoiceTravelGroup.foot.effective(VoiceLevel.copilot), VoiceLevel.callouts);
      expect(VoiceTravelGroup.road.effective(VoiceLevel.directionsOnly), VoiceLevel.directionsOnly);
      expect(VoiceLevel.parse('rally'), VoiceLevel.rally);
      expect(VoiceLevel.parse('nope'), isNull);
    });
  });

  group('turn landmarks in the prompts', () {
    test('no notes: the prompts are the plain ones', () {
      final plain = drive(engine(null), route);
      final withVoice = drive(engine(VoiceScheduler()), route);
      // The plain prompts, but for the "then" that ends every at-turn prompt (the next maneuver that needs action).
      expect(withVoice.map(lineOf).toList(), [
        for (final l in plain.map(lineOf)) switch (l) {
          'Turn left onto Road 1.' => 'Turn left onto Road 1, then, in 5.5 miles, turn right.',
          'Turn right onto Road 2.' => 'Turn right onto Road 2, then, in 5 miles, you reach your destination.',
          _ => l,
        },
      ]);
    });

    test('golden: a landmark on turn 1 and one on the arrival, in the near and at-turn prompts only', () {
      final r = routeWith(arrival: 'Your destination is on the right.');
      final v = VoiceScheduler()..setNotes([note('lm:1'), note('arr', kind: 'arrival_landmark', maneuver: 3, relation: 'past', phrase: 'the library', placeId: 'p9')]);
      final said = drive(engine(v), r);
      expect(said.map(lineOf).toList(), [
        'In half a mile, turn left onto Road 1.',
        'In 900 feet, turn left onto Road 1, after the Shell.',
        'After the Shell, turn left onto Road 1, then, in 5.5 miles, turn right.',
        'In half a mile, turn right onto Road 2.',
        'In 1000 feet, turn right onto Road 2.',
        'Turn right onto Road 2, then, in 5 miles, you reach your destination.',
        'In half a mile, you reach your destination.',
        'In 1000 feet, your destination is on the right, just past the library.',
        'Your destination is on the right, just past the library.',
      ]);
      expect(said.where((s) => s.contains('half a mile')).any((s) => s.contains('Shell') || s.contains('library')), isFalse, reason: 'never in the far prompt');
      expect(v.spoken.map((n) => n.id), ['lm:1', 'arr']);
    });

    test('a landmark with a street: the street stays at the turn', () {
      final r = routeWith(turnInstruction: 'Turn left onto Fairview Street.');
      final v = VoiceScheduler()..setNotes([note('lm:1')]);
      final said = drive(engine(v), r, toM: turnAt(1));
      expect(lineOf(said.last), 'After the Shell, turn left onto Fairview Street, then, in 5.5 miles, turn right.');
    });

    test('a no-name road keeps no street', () {
      final r = routeWith(turnInstruction: 'Turn left.');
      final v = VoiceScheduler()..setNotes([note('lm:1', phrase: "the McDonald's")]);
      final said = drive(engine(v), r, toM: turnAt(1)).map(lineOf);
      expect(said, contains("After the McDonald's, turn left, then, in 5.5 miles, turn right."));
      expect(said, contains("In 900 feet, turn left, after the McDonald's."));
    });

    test('a near prompt too long leaves the landmark for the at-turn prompt, and the choice holds', () {
      final r = routeWith(turnInstruction: 'Turn left onto Northwest Old Ridgeview Heights Boulevard Extension.');
      final v = VoiceScheduler()..setNotes([note('lm:1', phrase: 'the big red barn')]);
      final said = drive(engine(v), r, toM: turnAt(1)).map(lineOf).toList();
      expect(said.where((s) => s.startsWith('In ') && !s.contains('half a mile')).single, isNot(contains('barn')));
      expect(said.last, 'After the big red barn, turn left onto Northwest Old Ridgeview Heights Boulevard Extension, then, in 5.5 miles, turn right.');
      expect(v.displayFor(1)!.text, 'After the big red barn');
    });

    test('the choice is fixed from the near prompt on, even when a better note comes into its window later', () {
      final v = VoiceScheduler()..setNotes([note('lm:1', priority: 2), note('lm:b', phrase: 'the bank', placeId: 'p2', priority: 1, from: turnAt(1) - 200)]);
      final g = engine(v);
      expect(g.update(at(route, turnAt(1) - 250), now: t0).single, 'In 800 feet, turn left onto Road 1, after the Shell.');
      expect(g.update(at(route, turnAt(1) - 60), now: t0).single, 'After the Shell, turn left onto Road 1, then, in 5.5 miles, turn right.');
    });

    test('one maneuver, two notes: the better (lower priority number) is chosen and kept to the at-turn prompt', () {
      final v = VoiceScheduler()..setNotes([note('lm:a', phrase: 'the bank', placeId: 'p2', priority: 2), note('lm:b')]);
      final said = drive(engine(v), route, toM: turnAt(1)).map(lineOf).toList();
      expect(said.where((s) => s.contains('Shell')).length, 2);
      expect(said.any((s) => s.contains('bank')), isFalse);
    });

    test('the banner item exists from the near prompt and goes with the turn', () {
      final v = VoiceScheduler()..setNotes([note('lm:1', phrase: 'the church', relation: 'at', side: 'right', placeId: 'c1', kindId: 'church')]);
      final g = engine(v);
      g.update(at(route, turnAt(1) - 700), now: t0);
      expect(v.displayFor(1), isNull, reason: 'the far prompt shows nothing');
      g.update(at(route, turnAt(1) - 250), now: t0);
      expect(v.displayFor(1)!.text, 'At the church on your right');
      expect(v.displayFor(1)!.kindId, 'church');
      expect(v.displayFor(2), isNull);
    });

    test('a note that is late (past its window at the first fix) is dropped; the prompts stay plain', () {
      final v = VoiceScheduler()..setNotes([note('lm:1', to: turnAt(1) - 300)]);
      final said = engine(v).update(at(route, turnAt(1) - 200), now: t0);
      expect(said.single, 'In 700 feet, turn left onto Road 1.');
      expect(v.dropped, 1);
      expect(v.spoken, isEmpty);
    });

    test('a note not yet in its window is not used, and not fixed', () {
      final v = VoiceScheduler()..setNotes([note('lm:1', from: turnAt(1) - 100)]);
      final g = engine(v);
      expect(g.update(at(route, turnAt(1) - 250), now: t0).single, 'In 800 feet, turn left onto Road 1.');
      expect(g.update(at(route, turnAt(1) - 60), now: t0).single, 'After the Shell, turn left onto Road 1, then, in 5.5 miles, turn right.');
    });

    test('Directions only: no landmarks; Landmarks and up: landmarks', () {
      final v = VoiceScheduler(level: VoiceLevel.directionsOnly)..setNotes([note('lm:1')]);
      expect(drive(engine(v), route, toM: turnAt(1)).any((s) => s.contains('Shell')), isFalse);
      final w = VoiceScheduler(level: VoiceLevel.copilot)..setNotes([note('lm:1')]);
      expect(drive(engine(w), route, toM: turnAt(1)).any((s) => s.contains('Shell')), isTrue);
    });

    test('voice off is silence: nothing said, shown or recorded, and the stages still pass', () {
      final v = VoiceScheduler()
        ..setNotes([note('lm:1')])
        ..voiceOn = false;
      final g = engine(v);
      expect(drive(g, route, toM: turnAt(1) - 100), isEmpty);
      expect(v.spoken, isEmpty);
      expect(v.displayFor(1), isNull);
      expect(v.nextExtra([const VoiceExtra(id: 'x', rank: 2, text: 'Road closed ahead.', startM: 0, latestM: 1e9)], now: t0, alongM: 10), isNull);
      // Voice back on: the stages already passed are not said late.
      v.voiceOn = true;
      expect(g.update(at(route, turnAt(1) - 100), now: t0), isEmpty);
    });

    test('once per drive: a re-route keeps what was said', () {
      final v = VoiceScheduler()..setNotes([note('lm:1'), note('lm:2', maneuver: 2, phrase: 'the bank', placeId: 'p2')]);
      drive(engine(v), route, toM: turnAt(1) + 50);
      expect(v.spoken.map((n) => n.id), ['lm:1']);
      // A re-route: a new engine, the same scheduler, new notes (the Shell again at the same place, and a new one).
      v.setNotes([note('lm:1'), note('lm:2', maneuver: 2, phrase: 'the bank', placeId: 'p2'), note('lm:3', phrase: 'the park', placeId: 'p3')]);
      expect(v.notes.map((n) => n.id), ['lm:2', 'lm:3']);
      final said = drive(engine(v), route, fromM: turnAt(1) - 900, toM: turnAt(1), start: t0.add(const Duration(minutes: 10)));
      expect(said.any((s) => s.contains('Shell')), isFalse, reason: 'the Shell was named already');
      expect(said.any((s) => s.contains('park')), isTrue);
    });

    test('a hazard takes the near prompt\'s one clause and the landmark goes in the at-turn prompt', () {
      final v = VoiceScheduler(hazardClause: (m, stage) => m.index == 1 && stage == PromptStage.near ? 'with a crash reported ahead' : null)..setNotes([note('lm:1')]);
      final said = drive(engine(v), route, toM: turnAt(1)).map(lineOf).toList();
      expect(said, [
        'In half a mile, turn left onto Road 1.',
        'In 900 feet, turn left onto Road 1, with a crash reported ahead.',
        'After the Shell, turn left onto Road 1, then, in 5.5 miles, turn right.',
      ]);
    });

    test('walking uses the walking distances', () {
      final v = VoiceScheduler()..setNotes([note('lm:1', from: turnAt(1) - 200)]);
      final g = engine(v, mode: 'walk');
      expect(g.update(at(route, turnAt(1) - 140), now: t0).single, startsWith('In 500 feet'));
      expect(g.update(at(route, turnAt(1) - 55), now: t0).single, endsWith(', after the Shell.'));
      expect(g.update(at(route, turnAt(1) - 10), now: t0).single, 'After the Shell, turn left onto Road 1, then, in 5.5 miles, turn right.');
    });
  });

  group('spacing and the pace budget (separate lines)', () {
    String words(int n) => List.filled(n, 'word').join(' ');
    VoiceExtra extra(String id, {int rank = 5, int n = 4, double start = 0, double latest = 100000}) => VoiceExtra(id: id, rank: rank, text: words(n), startM: start, latestM: latest);

    test('no extra line within 8 seconds before a turn prompt, and none while one plays or for 3 seconds after', () {
      final v = VoiceScheduler();
      final e = [extra('a')];
      expect(v.nextExtra(e, now: t0, alongM: 100, secondsToTurnPrompt: 7.9), isNull);
      expect(v.nextExtra(e, now: t0, alongM: 100, secondsToTurnPrompt: 8), isNotNull);
      final w = VoiceScheduler();
      final said = w.promptLine(next: at(route, 0).next!, stage: PromptStage.near, alongM: 0, clause: 'turn left', distance: '1000 feet', plain: 'In 1000 feet, turn left.', now: t0);
      final ends = t0.add(estimateSpoken(said));
      expect(w.nextExtra([extra('b')], now: t0.add(const Duration(milliseconds: 500)), alongM: 100), isNull, reason: 'while it plays');
      expect(w.nextExtra([extra('b')], now: ends.add(const Duration(milliseconds: 2900)), alongM: 100), isNull, reason: 'within 3 s after');
      expect(w.nextExtra([extra('b')], now: ends.add(const Duration(milliseconds: 3100)), alongM: 100), words(4));
    });

    test('a late note is dropped, never said late; each note once', () {
      final v = VoiceScheduler();
      expect(v.nextExtra([extra('a', latest: 90)], now: t0, alongM: 100), isNull);
      expect(v.dropped, 1);
      expect(v.nextExtra([extra('a', latest: 1000)], now: t0, alongM: 100), isNull, reason: 'dropped is dropped');
      expect(v.nextExtra([extra('b')], now: t0, alongM: 100), isNotNull);
      expect(v.nextExtra([extra('b')], now: t0.add(const Duration(minutes: 1)), alongM: 200), isNull, reason: 'once');
      expect(v.nextExtra([extra('c', start: 500)], now: t0, alongM: 100), isNull, reason: 'not yet');
    });

    test('at most one line per call, the most important first', () {
      final v = VoiceScheduler();
      expect(v.nextExtra([extra('scenery', rank: 6), extra('hazard', rank: 2, n: 3), extra('town', rank: 5)], now: t0, alongM: 10), words(3));
    });

    test('the budget refuses the line that would pass 30 seconds in 5 minutes, takes it when the window has moved on; hazards are outside it', () {
      final v = VoiceScheduler(level: VoiceLevel.callouts);
      var now = t0;
      expect(estimateSpoken(words(40)).inMilliseconds, 16300);
      expect(v.nextExtra([extra('a', n: 40)], now: now, alongM: 0), isNotNull);
      now = now.add(const Duration(seconds: 30));
      expect(v.nextExtra([extra('b', n: 40)], now: now, alongM: 0), isNull, reason: '32.6 s would pass 30 s');
      expect(v.nextExtra([extra('hazard', rank: 2, n: 40)], now: now, alongM: 0), isNotNull, reason: 'hazards are not held to it');
      now = t0.add(const Duration(minutes: 5, seconds: 31));
      expect(v.nextExtra([extra('b', n: 40)], now: now, alongM: 0), isNotNull);
    });

    test('the landmark clause counts toward the budget', () {
      final v = VoiceScheduler()..setNotes([note('lm:1')]);
      engine(v).update(at(route, turnAt(1) - 250), now: t0);
      expect(v.spentIn(t0), estimateSpoken('after the Shell'));
    });

    test('Co-pilot and Rally have bigger budgets', () {
      expect(VoiceScheduler(level: VoiceLevel.copilot).budget.inSeconds, 75);
      expect(VoiceScheduler(level: VoiceLevel.rally).budget.inSeconds, 150);
    });

    test('the engine works out the time to the next prompt from speed', () {
      final g = engine(VoiceScheduler());
      // 1000 m before the turn at 15 m/s: the far prompt (800 m) is due in (1000 - 800) / 15 s.
      expect(g.secondsToNextPrompt(at(route, turnAt(1) - 1000), 15), closeTo(200 / 15, 0.2));
      expect(g.secondsToNextPrompt(at(route, turnAt(1) - 1000), 0), isNull);
      expect(g.extraLine([extra('a')], at(route, turnAt(1) - 1000), now: t0, speedMps: 15), isNotNull);
      expect(g.extraLine([extra('b')], at(route, turnAt(1) - 810), now: t0.add(const Duration(minutes: 1)), speedMps: 15), isNull, reason: 'the far prompt is under 8 s away');
    });
  });
}
