import 'package:cache/nav/guidance.dart';
import 'package:cache/nav/ui/lane_strip.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/nav/voice_guidance/voice_level.dart';
import 'package:cache/nav/voice_guidance/voice_note.dart';
import 'package:cache/nav/voice_guidance/voice_scheduler.dart';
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

    test('a landmark that would take the at-turn line past 20 words moves to the near prompt; the tail stays', () {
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
        'Turn left onto Fairview Street, then, in 3 miles, take the I 84 East ramp on the left.',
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
      final at = g.update(r.at(2910), now: t0.add(const Duration(seconds: 20)), speedMps: 15);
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
      expect(line, 'Turn left onto Northwest Old Ridgeview Heights Boulevard Extension, then, in 3 miles, take the I 84 East ramp on the left.');
      expect(40 * estimateSpoken(line).inMilliseconds / 1000, greaterThan(250), reason: 'at 40 m/s (90 mph) this line outruns the room before the near prompt');
      expect(3000 - double.parse(out.split(':').first), lessThanOrEqualTo(250));
    });
  });
}

const _directionsOnly = VoiceLevel.directionsOnly;
