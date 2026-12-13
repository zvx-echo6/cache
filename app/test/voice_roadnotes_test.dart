import 'dart:math' as math;

import 'package:cache/nav/elevation/elevation_profile.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/nav/voice_guidance/voice_callouts.dart';
import 'package:cache/nav/voice_guidance/voice_crests.dart';
import 'package:cache/nav/voice_guidance/voice_level.dart';
import 'package:cache/nav/voice_guidance/voice_note.dart';
import 'package:cache/nav/voice_guidance/voice_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

import 'voice_roadnotes_fixtures.dart';

VoiceNote parse(Map<String, dynamic> j) => VoiceNote.tryParse(j)!;

void main() {
  const imperial = Fmt(UnitSystem.imperial);
  const metric = Fmt(UnitSystem.metric);

  group('parsing the new kinds (INTERFACE-2)', () {
    test('section, speed_drop, town, scenery, curve and road', () {
      final sec = parse({'id': 's', 'kind': 'section', 'priority': 3, 'from_m': 1, 'to_m': 2, 'subtype': 'hairpins', 'at_m': 12400, 'end_m': 18800, 'count': 7});
      expect((sec.kind, sec.subtype, sec.atM, sec.endM, sec.count), ('section', 'hairpins', 12400, 18800, 7));
      final drop = parse({'id': 'd', 'kind': 'speed_drop', 'from_m': 1, 'to_m': 2, 'at_m': 5300, 'from_kph': 89, 'to_kph': 56});
      expect((drop.fromKph, drop.toKph), (89, 56));
      final town = parse({'id': 't', 'kind': 'town', 'from_m': 1, 'to_m': 2, 'at_m': 40210, 'name': 'Idaho City', 'place_id': 'x'});
      expect((town.name, town.place?.id), ('Idaho City', 'x'));
      final sc = parse({'id': 'c', 'kind': 'scenery', 'from_m': 1, 'to_m': 2, 'subtype': 'pass', 'at_m': 21600, 'name': 'Mores Creek Summit', 'elevation_m': 1865, 'side': 'left', 'place_id': 'p'});
      expect((sc.subtype, sc.elevationM, sc.side), ('pass', 1865, 'left'));
      final cv = parse({'id': 'v', 'kind': 'curve', 'from_m': 1, 'to_m': 2, 'at_m': 23110, 'direction': 'left', 'radius_m': 42, 'min_radius_m': 35, 'length_m': 120, 'hairpin': false, 'tightens': true, 'opens': false, 'rally': 3, 'into_next': true, 'gap_to_next_m': 60, 'over_crest': false});
      expect((cv.direction, cv.minRadiusM, cv.rally, cv.tightens, cv.intoNext, cv.gapToNextM), ('left', 35, 3, true, true, 60));
      final road = parse({'id': 'r', 'kind': 'road', 'from_m': 1, 'to_m': 2, 'at_m': 15000, 'end_m': 15600, 'subtype': 'gravel', 'detail': 'x'});
      expect((road.kind, road.subtype, road.endM), ('road', 'gravel', 15600));
      expect(sec.isLandmark, isFalse);
    });

    test('unknown kinds are ignored, and so are damaged notes; the list keeps the rest', () {
      expect(VoiceNote.tryParse({'id': 'x', 'kind': 'weather', 'at_m': 1, 'from_m': 0, 'to_m': 2}), isNull);
      expect(VoiceNote.tryParse({'id': 'x', 'kind': 'hazard', 'at_m': 1, 'from_m': 0, 'to_m': 2}), isNull, reason: 'not worded until the hazards are built');
      expect(VoiceNote.tryParse({'id': 'x', 'kind': 'section', 'subtype': 'hairpins', 'at_m': 5, 'end_m': 3, 'from_m': 0, 'to_m': 2}), isNull, reason: 'ends before it starts');
      expect(VoiceNote.tryParse({'id': 'x', 'kind': 'speed_drop', 'at_m': 5, 'from_m': 0, 'to_m': 2, 'from_kph': 40, 'to_kph': 60}), isNull, reason: 'increases are never notes');
      expect(VoiceNote.tryParse({'id': 'x', 'kind': 'town', 'at_m': 5, 'from_m': 0, 'to_m': 2}), isNull, reason: 'no name');
      expect(VoiceNote.tryParse({'id': 'x', 'kind': 'curve', 'at_m': 5, 'from_m': 0, 'to_m': 2, 'direction': 'up', 'radius_m': 30}), isNull);
      expect(VoiceNote.tryParse('nonsense'), isNull);
      final list = VoiceNote.listFromJson({
        'version': 1,
        'notes': [
          {'id': 'x', 'kind': 'weather'},
          {'id': 't', 'kind': 'town', 'from_m': 1, 'to_m': 2, 'at_m': 3, 'name': 'Boise'},
          {'id': 'lm', 'kind': 'turn_landmark', 'maneuver_index': 1, 'from_m': 0, 'to_m': 5, 'phrase': 'the Shell', 'relation': 'after'},
        ],
      });
      expect(list.map((n) => n.kind), ['town', 'turn_landmark']);
    });
  });

  group('wording', () {
    test('sections, speed-limit drops in the app\'s units, towns, scenery with the height', () {
      final hp = parse({'id': 's', 'kind': 'section', 'from_m': 0, 'to_m': 1, 'subtype': 'hairpins', 'at_m': 0, 'end_m': 6437, 'count': 3});
      final wd = parse({'id': 's', 'kind': 'section', 'from_m': 0, 'to_m': 1, 'subtype': 'winding', 'at_m': 0, 'end_m': 4828, 'count': 6});
      expect(sectionLine(hp, imperial), 'Hairpins for the next 4 miles.');
      expect(sectionLine(wd, imperial), 'Winding road for the next 3 miles.');
      expect(sectionLine(hp, metric), 'Hairpins for the next 6.5 kilometers.');
      final d = parse({'id': 'd', 'kind': 'speed_drop', 'from_m': 0, 'to_m': 1, 'at_m': 5, 'from_kph': 72, 'to_kph': 56});
      expect(speedDropLine(d, imperial), 'Speed limit 35.');
      expect(speedDropLine(d, metric), 'Speed limit 55.');
      final t = parse({'id': 't', 'kind': 'town', 'from_m': 0, 'to_m': 1, 'at_m': 5, 'name': 'Idaho City'});
      expect(townLine(t), 'Entering Idaho City.');
      final pass = parse({'id': 'c', 'kind': 'scenery', 'from_m': 0, 'to_m': 1, 'subtype': 'pass', 'at_m': 5, 'name': 'Mores Creek Summit', 'elevation_m': 1865});
      expect(sceneryForms(pass, imperial), ['Mores Creek Summit ahead, 6,120 feet.', 'Mores Creek Summit ahead.']);
      expect(sceneryForms(pass, metric).first, 'Mores Creek Summit ahead, 1,865 meters.');
      final peak = parse({'id': 'k', 'kind': 'scenery', 'from_m': 0, 'to_m': 1, 'subtype': 'peak', 'at_m': 5, 'name': 'Galena Peak', 'elevation_m': 3000, 'side': 'left'});
      expect(sceneryForms(peak, imperial).first, 'Galena Peak ahead on your left, 9,840 feet.');
      final lake = parse({'id': 'w', 'kind': 'scenery', 'from_m': 0, 'to_m': 1, 'subtype': 'water', 'at_m': 5, 'name': 'Redfish Lake', 'elevation_m': 1900});
      expect(sceneryForms(lake, imperial), ['Redfish Lake ahead.'], reason: 'water is named without a height');
    });

    test('Co-pilot words by radius, hairpins, then and tightens; Rally notes, modifiers and distance calls', () {
      Map<String, dynamic> cv(String dir, double r, {bool hp = false, bool tight = false, int rally = 3, double len = 80}) =>
          {'id': 'v$dir$r', 'kind': 'curve', 'from_m': 0, 'to_m': 1, 'at_m': 100, 'direction': dir, 'min_radius_m': r, 'length_m': len, 'hairpin': hp, 'tightens': tight, 'rally': rally};
      expect(copilotWord(parse(cv('left', 150))), 'curve left');
      expect(copilotWord(parse(cv('right', 75))), 'sharp right');
      expect(copilotWord(parse(cv('left', 30))), 'very sharp left');
      expect(copilotWord(parse(cv('right', 400, hp: true))), 'hairpin right');
      expect(rallyNote(parse(cv('left', 70, tight: true, rally: 3, len: 250))), 'left 3 long tightens');
      expect(rallyNote(parse(cv('right', 40, hp: true, rally: 0, tight: true))), 'hairpin right tightens');
      expect(rallyNote(parse(cv('left', 70, rally: 3)), overCrest: true), 'left 3 over crest');
      expect(distanceCall(95, imperial), '300', reason: '312 feet is nearest 300');
      expect(distanceCall(95, metric), '100');
      expect(distanceCall(320, metric), isNull, reason: 'over 300 m there is no link');
      expect(comfortableKph(100).round(), 62);
    });

    test('which curves are called at Co-pilot: tighter than the posted limit suggests, hairpins always; Rally 6s only at 55 mph and up', () {
      VoiceNote c(double r, {bool hp = false, int rally = 3}) => parse({'id': 'v', 'kind': 'curve', 'from_m': 0, 'to_m': 1, 'at_m': 1, 'direction': 'left', 'min_radius_m': r, 'length_m': 200, 'hairpin': hp, 'rally': rally});
      expect(copilotCalls(c(133), 72), isFalse, reason: 'comfortable at 45 mph');
      expect(copilotCalls(c(80), 72), isTrue);
      expect(copilotCalls(c(80), 56), isFalse, reason: 'comfortable at 35 mph');
      expect(copilotCalls(c(40), 56), isTrue);
      expect(copilotCalls(c(500, hp: true), 120), isTrue);
      expect(rallyCalls(c(300, rally: 6), 72), isFalse);
      expect(rallyCalls(c(300, rally: 6), 90), isTrue);
      expect(rallyCalls(c(300, rally: 5), 72), isTrue);
    });
  });

  group('the fit rule: every line finishes before its point at the current speed', () {
    test('property: over speeds and positions, any line offered to start finishes before its point; none when it cannot', () {
      final rng = math.Random(7);
      final notes = id21Notes();
      for (final level in [VoiceLevel.callouts, VoiceLevel.copilot, VoiceLevel.rally]) {
        final v = schedulerFor(level, notes);
        var checked = 0, shortened = 0, tooLate = 0;
        for (var i = 0; i < 4000; i++) {
          final along = rng.nextDouble() * 10000;
          final speed = 3 + rng.nextDouble() * 32;
          final cands = v.calloutsFor(fmt: imperial, alongM: along, speedMps: speed);
          for (final c in cands) {
            if (c.pointM == null) continue;
            if (along > c.latestM) {
              tooLate++;
              continue;
            }
            // Offered: said from here it ends before its point.
            expect(along + speed * spokenS(c.text) <= c.pointM! + 1e-6, isTrue, reason: '${c.text} at $along, $speed m/s, point ${c.pointM}');
            checked++;
            if (c.text.length < 25 && c.text.contains('ahead.')) shortened++;
          }
        }
        expect(checked, greaterThan(100), reason: '$level');
        expect(tooLate, greaterThan(0), reason: 'at times the line cannot fit, and then it is late (dropped), never said');
        // A scenery line that cannot fit in full is shortened first.
        if (level == VoiceLevel.callouts) expect(shortened, greaterThan(0));
      }
    });

    test('a pass too close for the full line is said short, and one too close for any is dropped', () {
      final pass = parse({'id': 'c', 'kind': 'scenery', 'from_m': 0, 'to_m': 5000, 'subtype': 'pass', 'at_m': 5000, 'name': 'Mores Creek Summit', 'elevation_m': 1865, 'place_id': 'p'});
      final v = schedulerFor(VoiceLevel.callouts, [pass]);
      // At 20 m/s the full line (2.7 s) plus 3 s needs 114 m before the pass; the short one (1.9 s) needs 98 m.
      final full = v.calloutsFor(fmt: imperial, alongM: 4500, speedMps: 20).single;
      expect(full.text, 'Mores Creek Summit ahead, 6,120 feet.');
      final short = v.calloutsFor(fmt: imperial, alongM: 4895, speedMps: 20).single;
      expect(short.text, 'Mores Creek Summit ahead.');
      expect(4895 <= short.latestM, isTrue);
      final late = v.calloutsFor(fmt: imperial, alongM: 4950, speedMps: 20).single;
      expect(4950 > late.latestM, isTrue);
      expect(v.nextExtra([late], now: DateTime(2026), alongM: 4950), isNull);
      expect(v.dropped, 1);
    });
  });

  group('the scheduler', () {
    VoiceExtra extra(String id, int rank, String text, {double start = 0, double latest = 1000, int sub = 0, bool exempt = false}) => VoiceExtra(id: id, rank: rank, text: text, startM: start, latestM: latest, sub: sub, exempt: exempt);
    final t0 = DateTime(2026, 12, 12, 12);

    test('priority: hazards, road notes, speed drops, towns, then scenery (passes, peaks, water)', () {
      final order = <String>[];
      final v = VoiceScheduler(level: VoiceLevel.callouts);
      final cands = [
        extra('water', 6, 'Lake ahead.', sub: 2),
        extra('peak', 6, 'Peak ahead.', sub: 1),
        extra('pass', 6, 'Pass ahead.', sub: 0),
        extra('town', 5, 'Entering Town.'),
        extra('drop', 4, 'Speed limit 35.'),
        extra('road', 3, 'Sharp left.'),
        extra('hazard', 2, 'Crash reported ahead.'),
      ];
      var now = t0;
      for (var i = 0; i < 8; i++) {
        final line = v.nextExtra(cands, now: now, alongM: 10);
        if (line != null) order.add(line);
        now = now.add(const Duration(seconds: 6));
      }
      expect(order, ['Crash reported ahead.', 'Sharp left.', 'Speed limit 35.', 'Entering Town.', 'Pass ahead.', 'Peak ahead.', 'Lake ahead.']);
    });

    test('spacing: nothing starts within 8 s of a turn prompt, and the next line waits 3 s after one ends', () {
      final v = VoiceScheduler(level: VoiceLevel.callouts);
      final c = [extra('a', 4, 'Speed limit 35.'), extra('b', 5, 'Entering Town.')];
      expect(v.nextExtra(c, now: t0, alongM: 10, secondsToTurnPrompt: 7.9), isNull);
      expect(v.nextExtra(c, now: t0, alongM: 10, secondsToTurnPrompt: 8), 'Speed limit 35.');
      // The line ends at 0.3 + 3 x 0.4 = 1.5 s; extras resume 3 s after.
      expect(v.nextExtra(c, now: t0.add(const Duration(seconds: 4)), alongM: 10), isNull);
      expect(v.nextExtra(c, now: t0.add(const Duration(milliseconds: 4600)), alongM: 10), 'Entering Town.');
      // A turn prompt that is playing holds extras too.
      final w = VoiceScheduler(level: VoiceLevel.callouts)..turnPromptSaid('In 800 feet, turn left onto Road 1.', t0);
      expect(w.nextExtra([extra('a', 4, 'Speed limit 35.')], now: t0.add(const Duration(seconds: 5)), alongM: 10), isNull);
      expect(w.nextExtra([extra('a', 4, 'Speed limit 35.')], now: t0.add(const Duration(seconds: 9)), alongM: 10), 'Speed limit 35.');
    });

    test('the pace budget: 30 s in 5 minutes at the default step, more at Co-pilot and Rally; the lower rank is dropped first', () {
      final v = VoiceScheduler(level: VoiceLevel.callouts);
      expect(v.budget.inSeconds, 30);
      expect(VoiceScheduler(level: VoiceLevel.copilot).budget.inSeconds, 75);
      expect(VoiceScheduler(level: VoiceLevel.rally).budget.inSeconds, 150);
      final long = List.filled(30, 'word').join(' '); // 12.3 s
      final cands = [extra('s1', 6, long), extra('s2', 6, long), extra('s3', 6, long), extra('drop', 4, 'Speed limit 35.')];
      var now = t0;
      final said = <String>[];
      for (var i = 0; i < 6; i++) {
        final l = v.nextExtra(cands, now: now, alongM: 10);
        if (l != null) said.add(l == long ? 'long' : l);
        now = now.add(const Duration(seconds: 20));
      }
      // The drop (rank 4) first, then two long lines (12.3 s each: 1.5 + 12.3 + 12.3 = 26 s); the third would pass 30 s and waits.
      expect(said, ['Speed limit 35.', 'long', 'long']);
      // After the window moves on (5 minutes), the budget is free again.
      expect(v.nextExtra(cands, now: t0.add(const Duration(minutes: 6)), alongM: 10), long);
    });

    test('a note that passes its latest point is dropped, never said late', () {
      final v = VoiceScheduler(level: VoiceLevel.callouts);
      final c = [extra('a', 4, 'Speed limit 35.', latest: 100)];
      expect(v.nextExtra(c, now: t0, alongM: 101), isNull);
      expect(v.dropped, 1);
      expect(v.nextExtra(c, now: t0, alongM: 50), isNull, reason: 'it is gone');
    });

    test('scenery: not within 30 s of a turn prompt, and not again for 5 minutes (10 on foot)', () {
      final notes = [
        parse({'id': 'a', 'kind': 'scenery', 'from_m': 0, 'to_m': 3000, 'subtype': 'pass', 'at_m': 3000, 'name': 'First Pass', 'place_id': 'a'}),
        parse({'id': 'b', 'kind': 'scenery', 'from_m': 0, 'to_m': 9000, 'subtype': 'peak', 'at_m': 9000, 'name': 'Second Peak', 'place_id': 'b'}),
      ];
      final v = schedulerFor(VoiceLevel.callouts, notes);
      var c = v.calloutsFor(fmt: imperial, alongM: 2000, speedMps: 20);
      expect(v.nextExtra(c, now: t0, alongM: 2000, secondsToTurnPrompt: 20), isNull, reason: 'a turn prompt is under 30 s away');
      expect(v.nextExtra(c, now: t0, alongM: 2000, secondsToTurnPrompt: 40), 'First Pass ahead.');
      c = v.calloutsFor(fmt: imperial, alongM: 8000, speedMps: 20);
      expect(v.nextExtra(c, now: t0.add(const Duration(minutes: 2)), alongM: 8000), isNull, reason: 'the 5 minute gap');
      expect(v.nextExtra(c, now: t0.add(const Duration(minutes: 6)), alongM: 8000), 'Second Peak ahead.');
      final f = schedulerFor(VoiceLevel.callouts, notes, group: VoiceTravelGroup.foot);
      expect(f.nextExtra(f.calloutsFor(fmt: imperial, alongM: 2000, speedMps: 1.4), now: t0, alongM: 2000), 'First Pass ahead.');
      expect(f.nextExtra(f.calloutsFor(fmt: imperial, alongM: 3200, speedMps: 1.4), now: t0.add(const Duration(minutes: 6)), alongM: 3200), isNull, reason: '10 minutes on foot');
    });

    test('scenery waits while a hairpin or a curve under 60 m is within 10 s', () {
      final notes = [
        parse({'id': 'a', 'kind': 'scenery', 'from_m': 0, 'to_m': 3000, 'subtype': 'pass', 'at_m': 3000, 'name': 'First Pass', 'place_id': 'a'}),
        parse({'id': 'c', 'kind': 'curve', 'from_m': 0, 'to_m': 2100, 'at_m': 2100, 'direction': 'left', 'min_radius_m': 40, 'length_m': 60, 'hairpin': false, 'rally': 2}),
      ];
      final v = schedulerFor(VoiceLevel.callouts, notes);
      expect(v.calloutsFor(fmt: imperial, alongM: 1950, speedMps: 20), isEmpty, reason: 'the curve is 7.5 s ahead');
      expect(v.calloutsFor(fmt: imperial, alongM: 2200, speedMps: 20), isNotEmpty);
    });

    test('once per drive, across a re-route: a named place or a section already said is not said again', () {
      final notes = id21Notes(curves: false);
      final v = schedulerFor(VoiceLevel.callouts, notes);
      driveExtras(v, fmt: imperial);
      final first = v.saidKeys.where((k) => k.startsWith('extra:')).length;
      expect(first, 3);
      // A re-route: the same things come with new ids and other metres (the new route starts elsewhere).
      final again = [
        for (final n in notes)
          VoiceNote.tryParse({
            'id': 'new:${n.id}',
            'kind': n.kind,
            'from_m': n.fromM - 500,
            'to_m': n.toM - 500,
            'at_m': n.atM! - 500,
            if (n.endM != null) 'end_m': n.endM! - 500,
            'subtype': n.subtype,
            'count': n.count,
            'name': n.name,
            'elevation_m': n.elevationM,
            'place_id': n.place?.id,
            'from_kph': n.fromKph,
            'to_kph': n.toKph,
          })!,
      ];
      v.setNotes(again);
      final repeat = driveExtras(v, fmt: imperial, fromM: 0, toM: 9700, startSecond: 100000);
      expect(repeat, isEmpty);
    });

    test('voice off is silence, and the steps below Landmarks and callouts say nothing of their own', () {
      final notes = id21Notes();
      final off = schedulerFor(VoiceLevel.rally, notes)..voiceOn = false;
      expect(driveExtras(off, fmt: imperial), isEmpty);
      for (final l in [VoiceLevel.directionsOnly, VoiceLevel.landmarks]) {
        expect(driveExtras(schedulerFor(l, notes), fmt: imperial), isEmpty, reason: l.title);
      }
    });

    test('walking ignores curve and speed notes at every level; towns and scenery still come', () {
      final notes = [...id21Notes(), parse({'id': 'tw', 'kind': 'town', 'from_m': 0, 'to_m': 9000, 'at_m': 9000, 'name': 'Idaho City'})];
      for (final l in [VoiceLevel.callouts, VoiceLevel.copilot, VoiceLevel.rally]) {
        final lines = driveExtras(schedulerFor(l, notes, group: VoiceTravelGroup.foot), fmt: imperial, speedAt: (_) => 1.4, toM: 9100).map((e) => e.$2).toList();
        expect(lines.any((s) => s.startsWith('Speed limit') || s.startsWith('Hairpins') || s.contains('left') || s.contains('right')), isFalse, reason: '${l.title}: $lines');
        expect(lines, contains('Entering Idaho City.'), reason: l.title);
        expect(lines, contains('Mores Creek Summit ahead, 6,120 feet.'));
      }
    });
  });

  group('golden transcripts: 10 minutes of ID-21 over Mores Creek Summit', () {
    String show(List<(int, String)> t) => [for (final e in t) '${(e.$1 ~/ 60)}:${(e.$1 % 60).toString().padLeft(2, '0')}  ${e.$2}'].join('\n');
    double secs(List<(int, String)> t) => t.fold(0.0, (a, e) => a + spokenS(e.$2));

    test('Landmarks and callouts: the speed drop, the hairpin section and the summit', () {
      final t = driveExtras(schedulerFor(VoiceLevel.callouts, id21Notes()), fmt: imperial);
      // ignore: avoid_print
      print('--- callouts ---\n${show(t)}');
      expect(t.map((e) => e.$2), ['Speed limit 35.', 'Hairpins for the next 4 miles.', 'Mores Creek Summit ahead, 6,120 feet.']);
      expect(secs(t), lessThan(30));
      // The section is said before its first curve; the speed drop before its point.
      expect(t[1].$1, greaterThan(t[0].$1), reason: 'the speed limit, then the section just before its first curve');
    });

    test('Co-pilot: about 12 lines, the curves the posted limit makes worth a word, chained and with tightens', () {
      final t = driveExtras(schedulerFor(VoiceLevel.copilot, id21Notes()), fmt: imperial);
      // ignore: avoid_print
      print('--- copilot ---\n${show(t)}');
      final lines = t.map((e) => e.$2).toList();
      expect(lines.length, inInclusiveRange(10, 16));
      expect(lines, containsAll(['Speed limit 35.', 'Hairpins for the next 4 miles.', 'Mores Creek Summit ahead, 6,120 feet.']));
      expect(lines, contains('Sharp right, then very sharp left.'));
      expect(lines, contains('Hairpin left, then hairpin right, tightens.'));
      expect(lines.where((s) => s.startsWith('Hairpin') || s.contains('hairpin')).length, greaterThanOrEqualTo(5));
      expect(secs(t), lessThan(75));
    });

    test('Rally: about 16 lines carrying the 35 numbered notes, under the 150 s budget; no section line', () {
      final t = driveExtras(schedulerFor(VoiceLevel.rally, id21Notes()), fmt: imperial);
      // ignore: avoid_print
      print('--- rally ---\n${show(t)}');
      final lines = t.map((e) => e.$2).toList();
      expect(lines.length, inInclusiveRange(14, 19));
      expect(lines.first, 'Left 5 long, into right 3 long, into left 2 long.');
      expect(lines, contains('Into right 4 opens.'));
      expect(lines.where((s) => s.startsWith('Hairpins for')), isEmpty, reason: 'the notes cover the section at Rally');
      expect(lines, contains('Speed limit 35.'));
      expect(secs(t), lessThan(150));
      final said = lines.where((s) => !s.startsWith('Speed') && !s.startsWith('Mores')).join(' ').split(RegExp(r'[,.]')).where((s) => RegExp(r'(left|right) \d|hairpin').hasMatch(s)).length;
      expect(said, inInclusiveRange(30, 40));
    });

    test('with a reported closure at km 20.0 and the pavement ending at km 22.5: hazards come first, at every step, ahead of the callouts', () {
      VoiceNote hz(String stage, double from, double to) => VoiceNote(id: 'hz:e1:$stage', kind: VoiceNote.hazard, priority: 2, fromM: routeM(20.0) + from, toM: routeM(20.0) + to, atM: routeM(20.0), endM: routeM(20.0) + 200, subtype: 'closure', name: 'ID-21');
      final extra = [
        hz('far', -2400, -1200),
        hz('near', -450, -300),
        VoiceNote.tryParse({'id': 'pe', 'kind': 'road', 'from_m': routeM(22.5) - 2000, 'to_m': routeM(22.5), 'at_m': routeM(22.5), 'subtype': 'pavement_ends'})!,
      ];
      for (final l in [VoiceLevel.callouts, VoiceLevel.copilot, VoiceLevel.rally]) {
        final v = schedulerFor(l, id21Notes());
        v.setHazardNotes([extra[0], extra[1]]);
        v.setNotes([...id21Notes(), extra[2]]);
        final t = driveExtras(v, fmt: imperial);
        // ignore: avoid_print
        print('--- ${l.title} with hazards ---\n${t.map((e) => '${e.$1 ~/ 60}:${(e.$1 % 60).toString().padLeft(2, '0')}  ${e.$2}').join('\n')}');
        final lines = t.map((e) => e.$2).toList();
        expect(lines, contains('Road closure reported ahead on your route.'), reason: l.title);
        expect(lines.where((x) => x.startsWith('Road closure reported ahead, in')), hasLength(1), reason: l.title);
        expect(lines, contains('Pavement ends ahead.'), reason: l.title);
        expect(lines.where((x) => x.startsWith('Speed limit')), hasLength(1));
      }
    });

    test('a mountain road in a town says nothing; one already inside a town gets no curve calls', () {
      final notes = [for (final j in id21CurveJson()) VoiceNote.tryParse({...j, 'in_town': true})!];
      expect(driveExtras(schedulerFor(VoiceLevel.rally, notes), fmt: imperial), isEmpty);
    });

    test('curves within 100 m of a maneuver are part of the turn and are not called', () {
      final v = schedulerFor(VoiceLevel.copilot, id21Notes())..maneuverPoints = [routeM(16.37) + 20, routeM(17.02) - 60, routeM(17.24) + 100];
      final lines = driveExtras(v, fmt: imperial).map((e) => e.$2).join(' ');
      expect(lines.contains('Sharp left, then sharp right.'), isFalse, reason: 'the 16.37 and 16.48 curves');
    });
  });

  group('the section chip and the card', () {
    test('the chip shows in the section from the first curve to the end of the last, with the distance left; at Rally too; never on foot', () {
      final v = schedulerFor(VoiceLevel.callouts, id21Notes(curves: false));
      expect(v.sectionChip(routeM(17.0), imperial), isNull);
      final c = v.sectionChip(routeM(17.02) + 10, imperial)!;
      expect(c.text, startsWith('Hairpins · '));
      expect(c.text, endsWith(' mi'));
      expect(v.sectionChip(routeM(23.6), imperial), isNull);
      v.level = VoiceLevel.rally;
      expect(v.sectionChip(routeM(20), imperial), isNotNull);
      v.level = VoiceLevel.landmarks;
      expect(v.sectionChip(routeM(20), imperial), isNull);
      v.level = VoiceLevel.callouts;
      v.group = VoiceTravelGroup.foot;
      expect(v.sectionChip(routeM(20), imperial), isNull);
      v.group = VoiceTravelGroup.road;
      v.voiceOn = false;
      expect(v.sectionChip(routeM(20), imperial), isNull);
    });

    test('the card shows for about 10 seconds after a scenery, town or speed-limit line is said, and only what was said', () {
      final v = schedulerFor(VoiceLevel.callouts, id21Notes(curves: false));
      final t0 = DateTime(2026, 12, 12, 12);
      expect(v.cardAt(t0), isNull);
      final c = v.calloutsFor(fmt: imperial, alongM: routeM(16.6), speedMps: 20);
      expect(v.nextExtra(c, now: t0, alongM: routeM(16.6)), 'Speed limit 35.');
      expect(v.cardAt(t0.add(const Duration(seconds: 9)))!.text, 'Speed limit 35.');
      expect(v.cardAt(t0.add(const Duration(seconds: 9)))!.kind, 'speed_drop');
      expect(v.cardAt(t0.add(const Duration(seconds: 11))), isNull);
      v.voiceOn = false;
      expect(v.cardAt(t0.add(const Duration(seconds: 1))), isNull);
    });
  });

  group('crests and dips from the elevation profile (design 3.3)', () {
    ElevationProfile profile(double Function(double m) h, {double length = 1200}) {
      final d = [for (var m = 0.0; m <= length; m += 40) m];
      return ElevationProfile.fromSamples(d, [for (final m in d) h(m)], totalM: length);
    }

    test('a sharp crest is blind at highway speed; a gentle one is not found; a dip is deep enough or not called', () {
      final crest = profile((m) => m < 600 ? m * 0.08 : 48 - (m - 600) * 0.08);
      final c = crestsAndDips(crest, routeM: 1200, postedKphAt: (_) => 90);
      expect(c.where((n) => n.kind == 'crest').length, 1);
      expect(c.single.atM, closeTo(600, 30));
      expect(c.single.blind, isTrue);
      expect(crestsAndDips(crest, routeM: 1200, postedKphAt: (_) => 20), isEmpty, reason: 'a car at 20 kph can stop in the sight line');
      expect(crestsAndDips(profile((m) => m < 600 ? m * 0.02 : 12 - (m - 600) * 0.02), routeM: 1200), isEmpty, reason: 'under 4%');
      final dip = profile((m) => m < 600 ? 48 - m * 0.08 : (m - 600) * 0.08);
      final d = crestsAndDips(dip, routeM: 1200);
      expect(d.single.kind, 'dip');
      expect(d.single.atM, closeTo(600, 30));
      expect(crestsAndDips(ElevationProfile.none(1000), routeM: 1000), isEmpty);
    });

    test('the places are scaled to the route, and the sight distance and stopping distance are the standard ones', () {
      final crest = profile((m) => m < 600 ? m * 0.08 : 48 - (m - 600) * 0.08);
      final c = crestsAndDips(crest, routeM: 2400, postedKphAt: (_) => 90);
      expect(c.single.atM, closeTo(1200, 60));
      expect(stoppingDistanceM(90).round(), 154);
      expect(crestSightM(12, 100), lessThan(stoppingDistanceM(90)));
      expect(crestSightM(2, 100), greaterThan(stoppingDistanceM(90)));
    });

    test('Co-pilot says "Blind crest." and "Dip."; Rally "Crest." and "Dip."; a crest inside a Rally curve is "over crest" there; none below Co-pilot', () {
      final crest = VoiceNote(id: 'dem:crest:1', kind: 'crest', fromM: 0, toM: 1000, atM: 1000, blind: true);
      final dip = VoiceNote(id: 'dem:dip:1', kind: 'dip', fromM: 0, toM: 1500, atM: 1500);
      String? first(VoiceLevel l, List<VoiceNote> notes) {
        final v = schedulerFor(l, [])..setDemNotes(notes);
        final out = driveExtras(v, fmt: imperial, toM: 1600, speedAt: (_) => 20).map((e) => e.$2).toList();
        return out.join(' | ');
      }

      expect(first(VoiceLevel.copilot, [crest, dip]), 'Blind crest. | Dip.');
      expect(first(VoiceLevel.rally, [crest, dip]), 'Crest. | Dip.');
      expect(first(VoiceLevel.callouts, [crest, dip]), '');
      final curve = parse({'id': 'v', 'kind': 'curve', 'from_m': 0, 'to_m': 1020, 'at_m': 1020, 'direction': 'left', 'min_radius_m': 60, 'length_m': 90, 'hairpin': false, 'rally': 3});
      final v = schedulerFor(VoiceLevel.rally, [curve])..setDemNotes([crest]);
      expect(driveExtras(v, fmt: imperial, toM: 1100, speedAt: (_) => 20).map((e) => e.$2), ['Left 3 over crest.']);
    });
  });
}
