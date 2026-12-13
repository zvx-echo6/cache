import 'package:cache/nav/guidance.dart';
import 'package:cache/nav/ui/lane_strip.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/nav/voice_guidance/voice_level.dart';
import 'package:cache/nav/voice_guidance/voice_note.dart';
import 'package:cache/nav/voice_guidance/voice_scheduler.dart';
import 'package:cache/nav/voice_guidance/voice_tail.dart';
import 'package:cache/nav/voice_guidance/voice_wording.dart' show wordCount;
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/lane_rig.dart' show laneJson;

typedef D = LaneDirection;

/// One maneuver of a made-up route: its Valhalla type, instruction, the street names in it (so the tail can leave them out), the
/// length of the stretch that starts there and its lanes.
class S {
  const S(this.type, this.text, this.len, {this.streets = const [], this.lanes = const [], this.dur});
  final String type;
  final String text;
  final double len;
  final List<String> streets;
  final List<Map<String, dynamic>> lanes;
  final int? dur;
}

/// A route of [steps] (the first is the start, the last the arrival) and the progress at any distance along it.
class Route {
  Route(this.steps) {
    var at = 0.0;
    for (final s in steps) {
      begin.add(at);
      at += s.len;
    }
    total = at;
  }

  final List<S> steps;
  final List<double> begin = [];
  late final double total;

  List<Maneuver> get maneuvers => [
        for (var i = 0; i < steps.length; i++)
          Maneuver.fromJson({
            'index': i, 'kind': 'road', 'type': steps[i].type, 'instruction': steps[i].text, 'street_names': steps[i].streets,
            'streets': [for (final n in steps[i].streets) {'text': n, 'is_route_number': false}],
            'distance_m': steps[i].len, 'duration_s': steps[i].dur ?? (steps[i].len / 15).round(), 'lat': 42.5, 'lon': -113.8, 'begin_index': 0, 'end_index': 0,
            if (steps[i].lanes.isNotEmpty) 'lanes': steps[i].lanes,
          }),
      ];

  Map<String, dynamic> _view(int i, double d) => {
        'index': i, 'kind': 'road', 'type': steps[i].type, 'instruction': steps[i].text, 'street_names': steps[i].streets,
        'streets': [for (final n in steps[i].streets) {'text': n, 'is_route_number': false}],
        'travel': 'drive', 'lat': 42.5, 'lon': -113.8, 'distance_m': d, 'length_m': steps[i].len, 'cardinal': 'E', 'bearing_deg': 90,
        if (steps[i].lanes.isNotEmpty) 'lanes': steps[i].lanes,
      };

  MapProgress at(double along) {
    var ci = 0;
    for (var i = 0; i < steps.length - 1; i++) {
      if (begin[i] <= along + 1e-6) ci = i;
    }
    final next = ci + 1 < steps.length ? _view(ci + 1, begin[ci + 1] - along) : null;
    final then = ci + 2 < steps.length ? _view(ci + 2, begin[ci + 2] - begin[ci + 1]) : null;
    return MapProgress.fromJson({
      'route_id': 'r', 'fix': 1,
      'matched': {'lat': 42.5, 'lon': -113.8, 'distance_along_m': along, 'offset_m': 0, 'segment': 1, 'route_bearing_deg': 90},
      'on_route': true, 'off_route': false, 'off_route_count': 0, 'arrived': false, 'progress': along / total,
      'remaining': {'distance_m': total - along, 'duration_s': 100}, 'total': {'distance_m': total, 'duration_s': 100},
      'current': _view(ci, 0), 'next': next, 'then': then,
    });
  }

  /// Maneuver [i]'s landmark note, as the core writes it, valid for the last kilometre before it.
  VoiceNote note(int i, {String phrase = 'the Shell', String id = 'lm', String relation = 'after'}) => VoiceNote.tryParse({
        'id': id, 'kind': 'turn_landmark', 'maneuver_index': i, 'priority': 1, 'from_m': begin[i] - 1000, 'to_m': begin[i], 'phrase': phrase,
        'relation': relation, 'daylight': true, 'place': {'id': 'p-$id', 'name': phrase, 'kind_id': 'fuel', 'lat': 42.5, 'lon': -113.7},
      })!;
}

void main() {
  const fmt = Fmt(UnitSystem.imperial);
  final t0 = DateTime(2026, 12, 12, 12);

  GuidanceEngine engine(Route r, VoiceScheduler? v, {String mode = 'drive'}) => GuidanceEngine(fmt: fmt, mode: mode, destination: 'Home', voice: v, maneuvers: r.maneuvers);

  /// Drives [r] from [from] to [to] (default: to the last turn) in 25 m steps at [speed] m/s: each line with where it was said.
  List<String> drive(GuidanceEngine g, Route r, {double from = 0, double? to, double speed = 15}) {
    final out = <String>[];
    for (var m = from; m <= (to ?? r.begin[r.steps.length - 1]); m += 25) {
      final now = t0.add(Duration(milliseconds: ((m - from) / speed * 1000).round()));
      for (final line in g.update(r.at(m), now: now, speedMps: speed)) {
        out.add('${m.round()}: $line');
      }
    }
    return out;
  }

  String lineOf(String s) => s.substring(s.indexOf(': ') + 2);
  List<String> said(GuidanceEngine g, Route r, {double speed = 15, double? to}) => drive(g, r, speed: speed, to: to).map(lineOf).toList();

  List<Map<String, dynamic>> five(Set<int> use, {int active = -1}) => [
        for (var i = 0; i < 5; i++) use.contains(i) ? laneJson({D.through}, active: i == active ? D.through : null, valid: i == active ? null : D.through) : laneJson({D.right}),
      ];

  group('the lanes, said', () {
    test('every wording of the spoken lane clause', () {
      Lane l(bool on) => on ? const Lane(directions: {D.through}, valid: D.through) : const Lane(directions: {D.right});
      List<Lane> lanes(List<bool> on) => [for (final b in on) l(b)];
      expect(spokenLaneClause(lanes([true, false, false])), 'use the left lane');
      expect(spokenLaneClause(lanes([false, false, true])), 'use the right lane');
      expect(spokenLaneClause(lanes([true, true, false, false, false])), 'use the two left lanes');
      expect(spokenLaneClause(lanes([false, false, true, true])), 'use the two right lanes');
      expect(spokenLaneClause(lanes([false, true, false])), 'use the middle lane');
      expect(spokenLaneClause(lanes([false, true, false, false])), 'use the second lane from the left');
      expect(spokenLaneClause(lanes([false, false, true, false, false, false])), 'use the third lane from the left');
      expect(spokenLaneClause(lanes([false, true, false, true, false, false])), 'use the second or fourth lane from the left');
      expect(spokenLaneClause(lanes([true, true, true])), isNull, reason: 'every lane works: nothing to say');
      expect(spokenLaneClause(lanes([false, false])), isNull, reason: 'none marked: nothing to say');
      expect(spokenLaneClause(const []), isNull);
      // The screen reader's label is the same words, in digits, with the old "keep left".
      expect(laneLabel(lanes([true, false, false])), 'Lanes: keep left');
      expect(laneLabel(lanes([true, true, false, false, false])), 'Lanes: use the 2 left lanes');
      expect(laneLabel(lanes([false, true, false, false])), 'Lanes: use the 2nd lane from the left');
      expect(laneAdvice(lanes([false, true, false]), spoken: true), 'use the middle lane');
    });
  });

  group('lane lead-up and the next-maneuver preview, golden transcripts', () {
    test('Boise: an exit, then the two left lanes 315 m later', () {
      final r = Route([
        const S('start', 'Drive east on I 84.', 5000),
        const S('exit_right', 'Take exit 2 toward Curtis Road.', 315, streets: ['Curtis Road']),
        S('stay_left', 'Keep left to take I 84 East.', 3000, streets: const ['I 84 East'], lanes: five({0, 1})),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      expect(said(engine(r, VoiceScheduler()), r, to: 4999), [
        'In half a mile, take exit 2 toward Curtis Road.',
        'In 1000 feet, take exit 2 toward Curtis Road.',
        'Take exit 2 toward Curtis Road, then use the two left lanes.',
      ]);
    });

    test('Boise: a left turn, then the right lane 667 m on', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto Capitol Boulevard.', 667, streets: ['Capitol Boulevard']),
        S('right', 'Turn right onto Front Street.', 2000, streets: const ['Front Street'], lanes: [laneJson({D.left}), laneJson({D.through}), laneJson({D.right}, active: D.right)]),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      expect(said(engine(r, VoiceScheduler()), r, to: 2999), [
        'In half a mile, turn left onto Capitol Boulevard.',
        'In 1000 feet, turn left onto Capitol Boulevard.',
        'Turn left onto Capitol Boulevard, then use the right lane.',
      ]);
    });

    test('Boise: a ramp on the left with two of five lanes, in the near prompt', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        S('ramp_left', 'Take the I 84 East ramp on the left.', 4000, lanes: five({0, 1}, active: 0)),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final g = engine(r, VoiceScheduler());
      expect(said(g, r, to: 2999), [
        'In half a mile, take the I 84 East ramp on the left.',
        'In 1000 feet, take the I 84 East ramp on the left, use the two left lanes.',
        'Take the I 84 East ramp on the left, then, in 2.5 miles, you reach your destination.',
      ]);
    });

    test('a plain tail with no lane data', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('right', 'Turn right onto East Front Street.', 1650, streets: ['East Front Street']),
        const S('stay_left', 'Keep left to take I 84.', 3000, streets: ['I 84']),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      expect(said(engine(r, VoiceScheduler()), r, to: 2999).last, 'Turn right onto East Front Street, then, in 1 mile, keep left.');
    });

    test('plain continues and name changes are skipped and their distance added', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto Oak Street.', 400, streets: ['Oak Street']),
        const S('continue', 'Continue on Oak Street.', 300, streets: ['Oak Street']),
        const S('becomes', 'Oak Street becomes Elm Street.', 200, streets: ['Elm Street']),
        const S('right', 'Turn right onto Pine Street.', 2000, streets: ['Pine Street']),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      expect(said(engine(r, VoiceScheduler()), r, to: 2999).last, 'Turn left onto Oak Street, then, in half a mile, turn right.');
    });

    test('an immediate tail (within 150 m)', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto A Street.', 100, streets: ['A Street']),
        const S('right', 'Turn right onto B Street.', 2000, streets: ['B Street']),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      expect(said(engine(r, VoiceScheduler()), r, to: 2999).last, 'Turn left onto A Street, then immediately, turn right.');
    });

    test('a tail past 16 km does not name the maneuver', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto Main Street.', 19000, streets: ['Main Street']),
        const S('right', 'Turn right onto B Street.', 2000, streets: ['B Street']),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      expect(said(engine(r, VoiceScheduler()), r, to: 2999).last, 'Turn left onto Main Street, then continue for 12 miles.');
    });

    test('a roundabout', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto Oak Street.', 800, streets: ['Oak Street']),
        const S('roundabout_enter', 'Enter the roundabout and take the 2nd exit onto Elm Street.', 150, streets: ['Elm Street']),
        const S('roundabout_exit', 'Exit the roundabout onto Elm Street.', 2000, streets: ['Elm Street']),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      expect(said(engine(r, VoiceScheduler()), r, to: 2999).last, 'Turn left onto Oak Street, then, in half a mile, at the roundabout, take the second exit.');
    });

    test('the arrival, immediate and far', () {
      Route arrive(double gap, String type) => Route([
            const S('start', 'Drive east on Main Street.', 3000),
            S('right', 'Turn right onto Oak Street.', gap, streets: const ['Oak Street']),
            S(type, 'Your destination is on the right.', 0),
          ]);
      final near = arrive(100, 'destination_right');
      expect(said(engine(near, VoiceScheduler()), near, to: 2999).last, 'Turn right onto Oak Street, then your destination is on the right.');
      final far = arrive(3219, 'destination_right');
      expect(said(engine(far, VoiceScheduler()), far, to: 2999).last, 'Turn right onto Oak Street, then, in 2 miles, your destination, on the right.');
      final noSide = arrive(100, 'destination');
      expect(said(engine(noSide, VoiceScheduler()), noSide, to: 2999).last, 'Turn right onto Oak Street, then you reach your destination.');
    });

    test('a tail with lanes farther than 800 m or 45 s says the maneuver and the lanes', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto Oak Street.', 3219, streets: ['Oak Street']),
        S('stay_left', 'Keep left to take I 84 East.', 3000, streets: const ['I 84 East'], lanes: five({0, 1})),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      expect(said(engine(r, VoiceScheduler()), r, to: 2999).last, 'Turn left onto Oak Street, then, in 2 miles, keep left, using the two left lanes.');
    });

    test('45 seconds counts as near when the road is slow', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto Oak Street.', 1000, dur: 40, streets: ['Oak Street']),
        S('stay_left', 'Keep left to take I 84 East.', 3000, streets: const ['I 84 East'], lanes: five({0, 1})),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      expect(said(engine(r, VoiceScheduler()), r, to: 2999).last, 'Turn left onto Oak Street, then use the two left lanes.');
    });

    test('a landmark and a tail: the landmark first', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto Fairview.', 4830, streets: ['Fairview']),
        const S('right', 'Turn right onto Oak Street.', 2000, streets: ['Oak Street']),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final v = VoiceScheduler()..setNotes([r.note(1)]);
      expect(said(engine(r, v), r, to: 2999), [
        'In half a mile, turn left onto Fairview.',
        'In 1000 feet, turn left onto Fairview, after the Shell.',
        'After the Shell, turn left onto Fairview, then, in 3 miles, turn right.',
      ]);
    });

    test('a landmark stays in the at-turn line while the shortened tail keeps it within 20 words (the tail says only the move)', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto Fairview Street.', 4830, streets: ['Fairview Street']),
        const S('ramp_left', 'Take the I 84 East ramp on the left.', 2000),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final v = VoiceScheduler()..setNotes([r.note(1, phrase: 'the big red barn')]);
      final out = said(engine(r, v), r, to: 2999);
      expect(out, [
        'In half a mile, turn left onto Fairview Street.',
        'In 1000 feet, turn left onto Fairview Street, after the big red barn.',
        'After the big red barn, turn left onto Fairview Street, then, in 3 miles, take the ramp on the left.',
      ]);
      expect(v.spoken.map((n) => n.id), ['lm']);
    });

    test('over 20 words with lanes in the near prompt: the landmark is dropped, the tail stays', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        S('ramp_left', 'Take the I 84 East ramp on the left, then keep left at the fork.', 4830, lanes: five({0, 1}, active: 0)),
        const S('right', 'Turn right onto Oak Street.', 2000, streets: ['Oak Street']),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final v = VoiceScheduler()..setNotes([r.note(1, phrase: 'the big red barn')]);
      final out = said(engine(r, v), r, to: 2999);
      expect(out[1], 'In 1000 feet, take the I 84 East ramp on the left, then keep left at the fork, use the two left lanes.');
      expect(out.last, 'Take the I 84 East ramp on the left, then keep left at the fork, then, in 3 miles, turn right.');
      expect(v.spoken, isEmpty);
    });

    test('lanes and a landmark on one maneuver: the lanes in the near prompt, the landmark in the at-turn prompt', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        S('ramp_right', 'Take the ramp on the right.', 4830, lanes: five({3, 4}, active: 4)),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final v = VoiceScheduler()..setNotes([r.note(1)]);
      final g = engine(r, v);
      final near = g.update(r.at(2700), now: t0, speedMps: 15);
      expect(near, ['In 1000 feet, take the ramp on the right, use the two right lanes.']);
      expect(v.displayFor(1), isNull, reason: 'the landmark has not been said yet');
      final at = g.update(r.at(2875), now: t0.add(const Duration(seconds: 12)), speedMps: 15);
      expect(at, ['After the Shell, take the ramp on the right, then, in 3 miles, you reach your destination.']);
      expect(v.displayFor(1)!.text, 'After the Shell');
    });

    test('a hazard outranks the lanes in the near prompt', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        S('ramp_right', 'Take the ramp on the right.', 4830, lanes: five({3, 4}, active: 4)),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final v = VoiceScheduler(hazardClause: (m, stage) => stage == PromptStage.near ? 'with a crash reported ahead' : null);
      final out = said(engine(r, v), r);
      expect(out[1], 'In 1000 feet, take the ramp on the right, with a crash reported ahead.');
    });

    test('the tail is not charged to the pace budget, and neither are the lanes', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        S('ramp_right', 'Take the ramp on the right.', 400, lanes: five({3, 4}, active: 4)),
        S('stay_left', 'Keep left to take I 84 East.', 3000, lanes: five({0, 1})),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final v = VoiceScheduler();
      said(engine(r, v), r, to: 3500);
      expect(v.spentIn(t0), Duration.zero);
    });

    test('Directions only still says the lanes and the tail (they are guidance, not landmarks)', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        S('ramp_right', 'Take the ramp on the right.', 4830, lanes: five({3, 4}, active: 4)),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final out = said(engine(r, VoiceScheduler()..level = _directionsOnly), r, to: 2999);
      expect(out[1], 'In 1000 feet, take the ramp on the right, use the two right lanes.');
      expect(out.last, 'Take the ramp on the right, then, in 3 miles, you reach your destination.');
    });

    test('voice off is silence: no lanes, no tail, nothing shown', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        S('ramp_right', 'Take the ramp on the right.', 400, lanes: five({3, 4}, active: 4)),
        S('stay_left', 'Keep left to take I 84 East.', 3000, lanes: five({0, 1})),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final v = VoiceScheduler()..voiceOn = false;
      expect(drive(engine(r, v), r), isEmpty);
      expect(v.spokenLanesFor(r.at(3000).next!), isNull);
    });

    test('no route given: the tail looks one maneuver ahead, at the progress answer\'s then', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto Oak Street.', 1650, streets: ['Oak Street']),
        const S('right', 'Turn right onto Elm Street.', 2000, streets: ['Elm Street']),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final g = GuidanceEngine(fmt: fmt, mode: 'drive', destination: 'Home', voice: VoiceScheduler());
      expect(drive(g, r, to: 2999).map(lineOf).last, 'Turn left onto Oak Street, then, in 1 mile, turn right.');
    });
  });

  group('the banner shows the next maneuver\'s lanes once the "then" is said', () {
    test('from the at-turn prompt, through the turn, at any distance', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto Oak Street.', 3219, streets: ['Oak Street']),
        S('stay_left', 'Keep left to take I 84 East.', 3000, streets: const ['I 84 East'], lanes: five({0, 1})),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final v = VoiceScheduler();
      final g = engine(r, v);
      expect(v.spokenLanesFor(r.at(2800).next!), isNull);
      drive(g, r, to: 2999);
      final during = v.spokenLanesFor(r.at(2950).next!);
      expect(during, isNotNull);
      expect(during, r.maneuvers[2].lanes, reason: 'while the turn is still ahead: the next maneuver\'s lanes, not the turn\'s');
      // The turn is made; the next one is 2 miles away, past the usual 800 m, and its lanes are shown all the same.
      final after = v.spokenLanesFor(r.at(3000 + 50).next!);
      expect(after, r.maneuvers[2].lanes);
    });
  });

  group('the at-turn line finishes before the turn', () {
    test('at speed the at-turn prompt is said earlier, as far out as just short of the near prompt', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto Fairview Street.', 4830, streets: ['Fairview Street']),
        const S('right', 'Turn right onto Oak Street.', 2000, streets: ['Oak Street']),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      double sayAt(double speed) {
        final out = drive(engine(r, VoiceScheduler()), r, to: 3000 + 1, speed: speed, from: 1800).where((l) => l.contains('then')).toList();
        return 3000 - double.parse(out.single.split(':').first);
      }

      final line = 'Turn left onto Fairview Street, then, in 3 miles, turn right.';
      final seconds = estimateSpoken(line).inMilliseconds / 1000;
      // Walking pace behind the stage: 90 m is plenty.
      expect(sayAt(10), 75.0, reason: 'a 10 m/s line needs ${10 * seconds + 10} m, under the stage 90 m: the stage stands (first 25 m step inside 90 m)');
      // 25 m/s: 90 m is 3.6 s, the line takes $seconds s: it goes out as early as the line needs.
      final early = sayAt(25);
      expect(early, greaterThanOrEqualTo(25 * seconds), reason: 'said with room to finish at 25 m/s');
      expect(early, lessThanOrEqualTo(250));
      expect(sayAt(40), lessThanOrEqualTo(250));
    });

    test('a line that cannot finish even from just short of the near prompt is said at that point (a reported case)', () {
      final r = Route([
        const S('start', 'Drive east on Main Street.', 3000),
        const S('left', 'Turn left onto Northwest Old Ridgeview Heights Boulevard Extension.', 4830, streets: ['Northwest Old Ridgeview Heights Boulevard Extension']),
        const S('ramp_left', 'Take the I 84 East ramp on the left.', 2000),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final out = drive(engine(r, VoiceScheduler()), r, to: 2999, speed: 40, from: 1800).last;
      final line = lineOf(out);
      expect(line, 'Turn left onto Northwest Old Ridgeview Heights Boulevard Extension, then take the ramp on the left.');
      expect(40 * estimateSpoken(line).inMilliseconds / 1000, greaterThan(250), reason: 'at 40 m/s (90 mph) this line outruns the room before the near prompt');
      expect(3000 - double.parse(out.split(':').first), lessThanOrEqualTo(250));
    });
  });

  group('voice guidance fit: real lines from listen pack 2', () {
    // A step of a made-up route as the tail reads it.
    String words(String type, String text, {List<String> streets = const []}) {
      final r = Route([const S('start', 'Drive east.', 100), S(type, text, 100, streets: streets), const S('destination', 'You have arrived at your destination.', 0)]);
      return maneuverWords(AheadStep.fromManeuver(r.maneuvers[1]));
    }

    test('the tail says only the move: every Valhalla instruction form', () {
      expect(words('stay_left', 'Keep left to stay on North Capitol Boulevard.', streets: ['North Capitol Boulevard']), 'keep left');
      expect(words('stay_left', 'Keep left to take I 84 East toward Boise.', streets: ['I 84 East']), 'keep left');
      expect(words('stay_right', 'Keep right to take Boise Connector.', streets: ['Boise Connector']), 'keep right');
      expect(words('stay_straight', 'Keep straight to take I 84 East.', streets: ['I 84 East']), 'keep straight');
      expect(words('stay_left', 'Keep left to take exit 49 onto I 184 East/Boise Connector.'), 'keep left to take exit 49');
      expect(words('exit_right', 'Take exit 2 toward Curtis Road/Fairview Avenue.'), 'take exit 2');
      expect(words('exit_right', 'Take the US 20 West/US 26 West exit toward Garden City/Fairgrounds.'), 'take the exit on the right');
      expect(words('exit_left', 'Take exit 12B on the left onto I 84.'), 'take exit 12B');
      expect(words('ramp_left', 'Take the I 84 East ramp on the left toward Boise.'), 'take the ramp on the left');
      expect(words('ramp_right', 'Take the ramp on the right onto Main Street.', streets: ['Main Street']), 'take the ramp on the right');
      expect(words('ramp_straight', 'Take the ramp.'), 'take the ramp');
      expect(words('merge_left', 'Merge left onto I 84 East.', streets: ['I 84 East']), 'merge left');
      expect(words('merge', 'Merge onto I 84 East toward Boise.'), 'merge');
      expect(words('roundabout_enter', 'Enter the roundabout and take the 2nd exit onto Elm Street.', streets: ['Elm Street']), 'at the roundabout, take the second exit');
      expect(words('continue', 'Continue on Oak Street for 2 miles.', streets: ['Oak Street']), 'continue');
      expect(words('becomes', 'Oak Street becomes Elm Street.', streets: ['Elm Street']), 'continue');
      expect(words('destination_left', 'Your destination is on the left.'), 'your destination is on the left');
      expect(words('right', 'Turn right onto West Front Street. Continue on US 20/US 26.', streets: ['West Front Street']), 'turn right');
      expect(words('left', 'Turn left.'), 'turn left');
    });

    test('drive 1: the "to stay" tail is "keep left", not "keep left to stay"', () {
      final r = Route([
        const S('start', 'Drive southeast on Upper West Airport Way.', 3400),
        const S('left', 'Turn left onto South Capitol Boulevard.', 1609, streets: ['South Capitol Boulevard']),
        const S('stay_left', 'Keep left to stay on North Capitol Boulevard.', 3000, streets: ['North Capitol Boulevard']),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final out = said(engine(r, VoiceScheduler()), r, speed: 14, to: 3499);
      expect(out.last, 'Turn left onto South Capitol Boulevard, then, in 1 mile, keep left.');
    });

    Route frontStreet() => Route([
          const S('start', 'Drive east on Main Street.', 3000),
          const S('left', 'Turn left onto West Front Street. Continue on US 20/US 26.', 2414, streets: ['West Front Street']),
          S('exit_right', 'Take the US 20 West/US 26 West exit toward Garden City/Fairgrounds.', 3000, lanes: five({4}, active: 4)),
          const S('destination', 'You have arrived at your destination.', 0),
        ]);

    test('drive 9: the 30-word Front Street line fits at 142 m and 12 m/s', () {
      final r = frontStreet();
      final out = drive(engine(r, VoiceScheduler()), r, speed: 12, from: 2700, to: 3001);
      final line = lineOf(out.last);
      expect(line, 'Turn left onto West Front Street, then, in 1.5 miles, take the exit on the right, using the right lane.');
      expect(wordCount(line), lessThan(21));
      expect(12 * estimateSpoken(line).inMilliseconds / 1000, lessThan(142), reason: 'finished before the turn from 142 m at 12 m/s');
      // The old line, for the record: 30 words, 12 m/s * 12.3 s = 148 m.
      const old = 'Turn left onto West Front Street. Continue on US 20/US 26, then, in 1.5 miles, take the US 20 West/US 26 West exit toward Garden City/Fairgrounds, using the right lane.';
      expect(12 * estimateSpoken(old).inMilliseconds / 1000, greaterThan(142));
    });

    test('the second sentence stays when no tail follows', () {
      final f = fitAtLine(clause: 'turn left onto West Front Street. Continue on US 20/US 26', speedMps: 12, duration: estimateSpoken);
      expect(f.line, 'Turn left onto West Front Street. Continue on US 20/US 26.');
    });

    Route pair({String second = 'Keep left to take I 84 East toward Boise.', String secondType = 'stay_left', String firstText = 'Take the I 84 East ramp on the left toward Boise.', String firstType = 'ramp_left'}) => Route([
          const S('start', 'Drive south on North Meridian Road.', 2000),
          S(firstType, firstText, 64),
          S(secondType, second, 8000, streets: const ['I 84 East'], lanes: five({0, 1, 2, 3}, active: 0)),
          const S('destination', 'You have arrived at your destination.', 0),
        ]);

    test('drive 6: a 64 m pair is one line, with no prompt of its own for the second', () {
      final r = pair();
      final g = engine(r, VoiceScheduler());
      final out = drive(g, r, to: 2064 + 100);
      expect(out.map(lineOf).toList(), [
        'In half a mile, take the I 84 East ramp on the left toward Boise.',
        'In 1000 feet, take the I 84 East ramp on the left toward Boise.',
        'Take the I 84 East ramp on the left toward Boise, then immediately, keep left, using the four left lanes.',
      ]);
    });

    test('a pair with the same move says "again"', () {
      final r = pair(firstType: 'stay_left', firstText: 'Keep left to stay on I 84 East.');
      final out = said(engine(r, VoiceScheduler()), r, to: 2064 + 100);
      expect(out.last, 'Keep left to stay on I 84 East, then immediately, keep left again, using the four left lanes.');
      expect(out.where((l) => l.startsWith('In ')).length, 2, reason: 'far and near of the first only');
    });

    test('nothing else is said inside the spacing after a merged line', () {
      // A third maneuver 200 m after the pair: its near prompt falls inside the 8 s after the merged line and is dropped.
      final r = Route([
        const S('start', 'Drive south on North Meridian Road.', 2000),
        const S('ramp_left', 'Take the I 84 East ramp on the left toward Boise.', 64),
        const S('stay_left', 'Keep left to take I 84 East toward Boise.', 200, streets: ['I 84 East']),
        const S('right', 'Turn right onto Oak Street.', 3000, streets: ['Oak Street']),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final times = <(double, String)>[];
      final g = engine(r, VoiceScheduler());
      for (var m = 1500.0; m <= 2400; m += 15) {
        final now = t0.add(Duration(milliseconds: ((m - 1500) / 15 * 1000).round()));
        for (final l in g.update(r.at(m), now: now, speedMps: 15)) {
          times.add(((m - 1500) / 15, l));
        }
      }
      final merged = times.indexWhere((e) => e.$2.contains('then immediately'));
      expect(merged, greaterThan(0));
      for (var i = merged + 1; i < times.length; i++) {
        if (!times[i].$2.startsWith('In ')) continue;
        expect(times[i].$1 - times[merged].$1, greaterThanOrEqualTo(8), reason: 'a far or near prompt ${times[i].$2} inside the spacing');
      }
      expect(times.where((e) => e.$2.startsWith('In ') && e.$2.contains('Oak Street')).length, lessThanOrEqualTo(1));
    });

    test('drive 3: a short leg does not say the same near prompt twice', () {
      final r = Route([
        const S('start', 'Drive southeast on East Bannock Street.', 84),
        const S('right', 'Turn right onto North Avenue B.', 334, streets: ['North Avenue B']),
        const S('right', 'Turn right onto South Broadway Avenue.', 2000, streets: ['South Broadway Avenue']),
        const S('destination', 'You have arrived at your destination.', 0),
      ]);
      final out = said(engine(r, VoiceScheduler()), r, speed: 9.8, to: 600);
      expect(out.where((l) => l == 'In 1000 feet, turn right onto South Broadway Avenue.').length, 1);
      // Without the voice layer too.
      final plain = said(GuidanceEngine(fmt: fmt, mode: 'drive', destination: 'Home', maneuvers: r.maneuvers), r, speed: 9.8, to: 600);
      expect(plain.where((l) => l == 'In 1000 feet, turn right onto South Broadway Avenue.').length, 1);
    });
  });

  group('the fit rule, over many cases', () {
    test('an at-turn line fits the distance left after already queued speech', () {
      final r = Route([
        const S('start', 'Drive east.', 1500),
        const S('right', 'Turn right onto Elm Street.', 4830),
        S('left', 'Turn left onto Oak Street.', 550, lanes: five({4})),
        const S('destination', 'You have arrived.', 0),
      ]);
      Duration duration(String line) => Duration(seconds: line == 'Previous prompt.' ? 2 :
          line.contains('in 3 miles') ? 8 : line.contains('using the right lane') ? 5 : 3);
      for (final (remaining, expected) in [
        (175.0, 'Turn right onto Elm Street, then turn left, using the right lane.'),
        (125.0, 'Turn right onto Elm Street, then turn left.'),
      ]) {
        final v = VoiceScheduler(spokenDuration: duration)..turnPromptSaid('Previous prompt.', t0);
        final g = engine(r, v);
        final line = g.update(r.at(1500 - remaining), now: t0, speedMps: 20).single;
        expect(line, expected);
        expect(2 + duration(line).inSeconds, lessThan(remaining / 20));
        expect(v.spokenLanesFor(r.at(1500 - remaining).next!) != null, line.contains('using'));
      }
    });

    test('late first fix skips near only when it would make even the shortest at-turn line late', () {
      final r = Route([
        const S('start', 'Drive east.', 1500),
        const S('right', 'Turn right onto Elm Street.', 1609),
        const S('left', 'Turn left.', 500),
        const S('destination', 'You have arrived.', 0),
      ]);
      Duration duration(String line) => Duration(seconds: line.startsWith('In ') ? 9 : line.contains('in 1 mile') ? 6 : 4);
      for (final (firstFixM, nearFits) in [(225.0, false), (400.0, true)]) {
        const speed = 25.0;
        final g = engine(r, VoiceScheduler(spokenDuration: duration));
        final spoken = <String>[];
        var ends = t0;
        for (var d = firstFixM; d > 0; d -= 25) {
          final now = t0.add(Duration(seconds: ((firstFixM - d) / speed).round()));
          for (final line in g.update(r.at(1500 - d), now: now, speedMps: speed)) {
            spoken.add(line);
            ends = (ends.isAfter(now) ? ends : now).add(duration(line));
          }
        }
        final available = firstFixM / speed;
        expect(ends.difference(t0).inMilliseconds / 1000, lessThan(available),
            reason: '$firstFixM m, $speed m/s, $available s until the turn, queued: $spoken');
        expect(spoken.any((l) => l.startsWith('In ')), nearFits);
        expect(spoken.last, contains('turn left.'));
      }
    });

    test('a long near prompt leaves time in the playback queue for the at-turn line', () {
      final r = Route([
        const S('start', 'Drive east.', 2000),
        const S('right', 'Turn right onto Elm Street.', 1609),
        const S('left', 'Turn left.', 500),
        const S('destination', 'You have arrived.', 0),
      ]);
      const speed = 25.0;
      const speech = Duration(seconds: 8);
      final v = VoiceScheduler(spokenDuration: (_) => speech);
      final g = engine(r, v);
      var playbackEnd = t0;
      final queued = <String>[];
      for (var m = 1000.0; m < 2000; m += 25) {
        final now = t0.add(Duration(seconds: ((m - 1000) / speed).round()));
        for (final line in g.update(r.at(m), now: now, speedMps: speed)) {
          queued.add(line);
          if (now.isAfter(playbackEnd)) playbackEnd = now;
          playbackEnd = playbackEnd.add(speech);
          if (queued.length == 2) {
            // Callout protection predicts the earlier at-turn trigger.
            final wait = g.secondsToNextPrompt(r.at(m), speed)!;
            expect(wait, lessThan((2000 - m - 90) / speed));
          }
        }
      }
      expect(queued, hasLength(3));
      expect(queued.last, 'Turn right onto Elm Street, then, in 1 mile, turn left.');
      expect(playbackEnd.isBefore(t0.add(const Duration(seconds: 40))), isTrue);
    });

    // Listen pack 3: approach speed, phase of the 25 m progress fixes, and the
    // duration of the actual Joe PCM, independent of the production estimator.
    // Each approach has room for its full instruction before the near-stage cap.
    final pack3 = [
      (
        turn: const S('exit_right', 'Take exit 2 toward Curtis Road/Fairview Avenue.', 315.9),
        next: S('left', 'Turn left onto North Curtis Road.', 667.8, lanes: five({0, 1})),
        speed: 26.379553, phaseM: 6.3, audioSeconds: 5.479909,
        line: 'Take exit 2 toward Curtis Road/Fairview Avenue, then use the two left lanes.',
      ),
      (
        turn: const S('stay_left', 'Keep left to take exit 49 onto Boise Connector.', 8776.8),
        next: const S('right', 'Turn right onto South 3rd Street.', 250.7),
        speed: 26.707288, phaseM: 13.0, audioSeconds: 6.629297,
        line: 'Keep left to take exit 49 onto Boise Connector, then, in 5.5 miles, turn right.',
      ),
      (
        turn: const S('right', 'Turn right onto South 3rd Street.', 250.7),
        next: const S('left', 'Turn left.', 72.5),
        speed: 23.280642, phaseM: 14.8, audioSeconds: 4.992290,
        line: 'Turn right onto South 3rd Street, then, in 800 feet, turn left.',
      ),
      (
        turn: const S('exit_right', 'Take the US 20 West/US 26 West exit toward Garden City/Fairgrounds.', 5300.7),
        next: S('right', 'Turn right onto North Glenwood Street.', 2154, lanes: five({4})),
        speed: 19.021000, phaseM: 12.2, audioSeconds: 9.833651,
        line: 'Take the US 20 West/US 26 West exit toward Garden City/Fairgrounds, then, in 3.5 miles, turn right, using the right lane.',
      ),
    ];
    for (final sample in pack3) {
      test('Joe finishes before the point on the sampled approach: ${sample.turn.text}', () {
        // Check the recorded phase first, then move the point through a fix interval.
        for (final phase in {sample.phaseM, 0.0, 6.25, 12.5, 18.75, 24.99}) {
          final point = 1000 + phase;
          final r = Route([S('start', 'Drive east.', point), sample.turn, sample.next, const S('destination', 'You have arrived.', 0)]);
          final at = drive(engine(r, VoiceScheduler()), r, speed: sample.speed, to: point - 1).where((l) => lineOf(l).contains(', then')).single;
          expect(lineOf(at), sample.line);
          final remaining = point - double.parse(at.split(':').first);
          expect(remaining / sample.speed, greaterThan(sample.audioSeconds),
              reason: '$remaining m at ${sample.speed} m/s, Joe ${sample.audioSeconds} s');
        }
      });
    }

    const speeds = [5.0, 12.0, 25.0, 33.0];
    const streetsOf = ['Oak Street', 'Northwest Old Ridgeview Heights Boulevard', 'Northwest Old Ridgeview Heights Boulevard Extension Road North'];
    final laneSets = [const <Lane>[], [for (var i = 0; i < 5; i++) i < 2 ? const Lane(directions: {D.through}, active: D.through, valid: D.through) : const Lane(directions: {D.right})]];
    final nextSteps = [
      ('right', 'Turn right onto Pine Street.'),
      ('exit_right', 'Take the US 20 West/US 26 West exit toward Garden City/Fairgrounds.'),
      ('exit_left', 'Take exit 49 toward Boise Connector.'),
      ('stay_left', 'Keep left to take I 84 East toward Boise.'),
      ('ramp_left', 'Take the I 84 East ramp on the left toward Boise.'),
    ];

    test('every at-turn line fits before the turn at its speed, or is its shortest form', () {
      var fitted = 0, shortestOnly = 0, cases = 0;
      for (final speed in speeds) {
        for (final street in streetsOf) {
          for (final second in [false, true]) {
            for (final (type, text) in nextSteps) {
              for (final lanes in laneSets) {
                for (final dist in [90.0, 400.0, 3000.0]) {
                  for (final lm in [null, 'the Shell', 'the big red barn']) {
                    final step = AheadStep(index: 2, type: type, kind: 'road', instruction: text, lanes: lanes, lengthM: 1000);
                    final from = AheadStep(index: 1, type: 'left', kind: 'road', instruction: 'x', lengthM: dist);
                    final tt = tailClause((step: step, distanceM: dist, seconds: dist / 15), fmt, nearM: 800, immediateM: 150, from: from);
                    final tail = Tail(text: tt.text, nextIndex: 2, lanes: tt.lanes ? lanes : const [], shorter: tt.shorter, immediate: dist <= 150);
                    final clause = 'turn left onto $street${second ? '. Continue on US 20/US 26' : ''}';
                    final note = lm == null
                        ? null
                        : VoiceNote.tryParse({
                            'id': 'n', 'kind': 'turn_landmark', 'maneuver_index': 1, 'priority': 1, 'from_m': 0, 'to_m': 10, 'phrase': lm, 'relation': 'after',
                            'daylight': true, 'place': {'id': 'p', 'name': lm, 'kind_id': 'fuel', 'lat': 42.5, 'lon': -113.7},
                          });
                    final f = fitAtLine(clause: clause, landmark: note, tail: tail, speedMps: speed, duration: estimateSpoken);
                    final secs = estimateSpoken(f.line).inMilliseconds / 1000;
                    cases++;
                    if (f.fits) {
                      fitted++;
                      expect(speed * secs + 10, lessThanOrEqualTo(250), reason: '"${f.line}" at $speed m/s');
                    } else {
                      shortestOnly++;
                      expect(f.shortest, isTrue, reason: '"${f.line}" does not fit at $speed m/s and is not the shortest form');
                      final shortest = fitAtLine(clause: clause, landmark: note, tail: tail, speedMps: 1e9, duration: estimateSpoken);
                      expect(f.line, shortest.line);
                      expect(f.landmark, isFalse, reason: 'the landmark goes before the line is given up');
                      expect(f.tail?.text, tail.forms.last.text, reason: 'the core "then <move>" is what is left');
                    }
                    if (tail.text.contains('using')) {
                      // The lane phrase is only spoken, and so only shown, when the wording keeps it.
                      expect(f.tail!.lanes.isNotEmpty, f.tail!.text.contains('using') || f.tail!.text.contains('lanes') || f.tail!.text.contains('lane'));
                    }
                  }
                }
              }
            }
          }
        }
      }
      expect(cases, greaterThan(1000));
      expect(fitted, greaterThan(0));
      expect(shortestOnly, greaterThan(0), reason: 'the grid holds cases that cannot fit (long names at 25 and 33 m/s), recorded as the shortest form');
    });

    test('the case that still cannot fit: the shortest form at 33 m/s (recorded)', () {
      final step = AheadStep(index: 2, type: 'exit_right', kind: 'road', instruction: 'Take the US 20 West/US 26 West exit toward Garden City/Fairgrounds.', lanes: laneSets[1], lengthM: 1000);
      final tt = tailClause((step: step, distanceM: 2414, seconds: 160), fmt, nearM: 800, immediateM: 150);
      final tail = Tail(text: tt.text, nextIndex: 2, lanes: laneSets[1], shorter: tt.shorter);
      final f = fitAtLine(clause: 'turn left onto Northwest Old Ridgeview Heights Boulevard Extension Road North', tail: tail, speedMps: 33, duration: estimateSpoken);
      expect(f.fits, isFalse);
      expect(f.shortest, isTrue);
      expect(f.line, 'Turn left onto Northwest Old Ridgeview Heights Boulevard Extension Road North, then take the exit on the right.');
    });
  });
}

const _directionsOnly = VoiceLevel.directionsOnly;
