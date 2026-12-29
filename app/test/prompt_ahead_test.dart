import 'package:cache/nav/guidance.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/nav/voice/prompt_ahead.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';

RoutePrompts route(int maneuvers, {String tag = 'a', List<String> opening = const ['Opening.']}) => RoutePrompts(
      opening: opening,
      groups: [
        for (var i = 1; i <= maneuvers; i++) PromptGroup(i, ['In 500 feet, $tag$i.', '$tag$i.']),
      ],
    );

void main() {
  group('the 4-ahead queue', () {
    test('a new route fills the queue: the opening, then the next four maneuvers, each with all its prompts in order', () {
      final q = AheadQueue()..plan(route(8));
      expect(q.wanted, [
        'Opening.',
        'In 500 feet, a1.', 'a1.',
        'In 500 feet, a2.', 'a2.',
        'In 500 feet, a3.', 'a3.',
        'In 500 feet, a4.', 'a4.',
      ]);
      expect(q.window, [1, 2, 3, 4]);
    });

    test('guidance naming the first maneuver as the next one at Start keeps the opening: it is not said yet', () {
      final q = AheadQueue()..plan(route(8));
      q.advance(1);
      expect(q.wanted.first, 'Opening.');
      expect(q.window, [1, 2, 3, 4]);
      q.advance(0); // no maneuver before the first changes nothing either
      expect(q.wanted.first, 'Opening.');
      q.advance(2); // the first maneuver is passed: the opening goes
      expect(q.wanted, isNot(contains('Opening.')));
    });

    test('advancing moves the window as maneuvers pass: the passed ones go, the next one is added, the opening goes with the first maneuver', () {
      final q = AheadQueue()..plan(route(8));
      q.advance(2);
      expect(q.window, [2, 3, 4, 5]);
      expect(q.wanted, isNot(contains('Opening.')));
      expect(q.wanted, isNot(contains('a1.')));
      expect(q.wanted, containsAll(['a2.', 'a5.', 'In 500 feet, a5.']));
      expect(q.wanted, isNot(contains('a6.')));
      q.advance(3);
      expect(q.window, [3, 4, 5, 6]);
      q.advance(3); // the same fix again changes nothing
      expect(q.window, [3, 4, 5, 6]);
    });

    test('near the end of the route the window is shorter, never past the last maneuver', () {
      final q = AheadQueue()..plan(route(6));
      q.advance(5);
      expect(q.window, [5, 6]);
      q.advance(99);
      expect(q.window, isEmpty);
      expect(q.wanted, isEmpty);
    });

    test('a re-route drops everything prepared for the old route and prepares the new one\'s next four', () {
      final q = AheadQueue()..plan(route(8, tag: 'old'));
      q.advance(4);
      expect(q.wanted, contains('old4.'));
      q.plan(route(5, tag: 'new', opening: const []));
      expect(q.wanted.where((p) => p.startsWith('old')), isEmpty);
      expect(q.window, [1, 2, 3, 4]);
      expect(q.wanted, contains('new1.'));
      expect(q.wanted, isNot(contains('Opening.')), reason: 'a re-route has no opening');
      q.clear();
      expect(q.wanted, isEmpty);
      expect(q.hasRoute, isFalse);
    });

    test('a prompt that two maneuvers share is listed once', () {
      final q = AheadQueue()
        ..plan(const RoutePrompts(groups: [
          PromptGroup(1, ['Keep left.']),
          PromptGroup(2, ['Keep left.', 'Turn right.']),
        ]));
      expect(q.wanted, ['Keep left.', 'Turn right.']);
    });

    test('the number ahead can be set', () {
      final q = AheadQueue(ahead: 2)..plan(route(8));
      expect(q.window, [1, 2]);
    });
  });

  group('every prompt a maneuver may say (variants per maneuver)', () {
    final json = fakeRouteJson();
    final r = MapRoute.fromJson(json);

    test('imperial, driving: the opening, then per maneuver the far and near prompts at each distance they can be said at, then the at-turn prompt', () {
      final g = GuidanceEngine(fmt: const Fmt(UnitSystem.imperial), mode: 'drive', destination: 'Cassia Regional Hospital', maneuvers: r.maneuvers);
      final plan = g.promptsFor(r);
      expect(plan.opening, hasLength(1));
      expect(plan.opening.single, startsWith('Starting navigation to Cassia Regional Hospital. '));
      // The start maneuver has no prompts of its own: the opening says it.
      expect(plan.groups.map((x) => x.key), [1, 2, 3]);
      final first = plan.groups.first.prompts;
      expect(first.first, 'In half a mile, turn left onto Road 1.');
      expect(first, containsAll(['In a quarter mile, turn left onto Road 1.', 'In 1000 feet, turn left onto Road 1.', 'In 800 feet, turn left onto Road 1.']));
      expect(first.last, 'Turn left onto Road 1.');
      expect(first.toSet().length, first.length, reason: 'each variant once');
      // The arrival: the near prompts, the at prompt as Valhalla words it, and the arrival line.
      final arrival = plan.groups.last.prompts;
      expect(arrival.first, 'In half a mile, you reach your destination.');
      expect(arrival, contains('You have arrived at your destination.'));
      expect(arrival.last, 'You have arrived at Cassia Regional Hospital.');
    });

    test('every distance the engine says in a real drive is among the variants', () {
      final g = GuidanceEngine(fmt: const Fmt(UnitSystem.imperial), mode: 'drive', destination: 'X', maneuvers: r.maneuvers);
      final wanted = g.promptsFor(r).groups.first.prompts.toSet();
      final total = (json['distance_m'] as num).toDouble();
      double f(double metersBefore) => 13 / 40 - metersBefore / total;
      final live = GuidanceEngine(fmt: const Fmt(UnitSystem.imperial), mode: 'drive', destination: 'X');
      for (final before in [790.0, 250.0, 60.0]) {
        final said = live.update(MapProgress.fromJson(fakeProgressJson(json, f(before))));
        for (final line in said) {
          expect(wanted, contains(line), reason: 'said at $before m: $line');
        }
      }
    });

    test('a drive that starts close to its first maneuver builds the wording of that distance first, then the nearest ones', () {
      final near = Map<String, dynamic>.from(json);
      final mans = [for (final m in (json['maneuvers'] as List).cast<Map<String, dynamic>>()) Map<String, dynamic>.from(m)];
      mans[0]['distance_m'] = 310.0; // the start is 310 m from the first turn
      near['maneuvers'] = mans;
      final nr = MapRoute.fromJson(near);
      const fmt = Fmt(UnitSystem.imperial);
      final g = GuidanceEngine(fmt: fmt, mode: 'drive', destination: 'X', maneuvers: nr.maneuvers);
      final first = g.promptsFor(nr).groups.first.prompts;
      expect(first.first, 'In ${fmt.spoken(310)}, turn left onto Road 1.');
      expect(first.toSet().length, first.length);
      // the same variants, only in another order
      final far = GuidanceEngine(fmt: fmt, mode: 'drive', destination: 'X', maneuvers: r.maneuvers).promptsFor(r).groups.first.prompts;
      expect(first.toSet(), far.toSet());
      // later maneuvers keep the far-to-near order
      expect(g.promptsFor(nr).groups[1].prompts.first, startsWith('In half a mile, '));
    });

    test('the second prompt is prepared as it is spoken at the first fix, for starts close to the first turn and at rounding boundaries', () {
      MapRoute startingAt(double m) {
        final j = Map<String, dynamic>.from(json);
        final mans = [for (final x in (json['maneuvers'] as List).cast<Map<String, dynamic>>()) Map<String, dynamic>.from(x)];
        mans[0]['distance_m'] = m;
        j['maneuvers'] = mans;
        return MapRoute.fromJson(j);
      }

      for (final unit in [UnitSystem.imperial, UnitSystem.metric]) {
        final fmt = Fmt(unit);
        // Starts shorter than the nearest distance the later prompts are built for (240 m), and ones at boundaries of the wordings:
        // 150 ft, 125 ft, 1000 ft, a quarter mile, 150 m, 95 m, 75 m.
        for (final start in [45.0, 76.2, 91.44, 95.0, 114.3, 150.0, 152.4, 152.5, 200.0, 240.0, 304.8, 322.0, 322.5, 700.0]) {
          final nr = startingAt(start);
          final g = GuidanceEngine(fmt: fmt, mode: 'drive', destination: 'X', maneuvers: nr.maneuvers);
          final prompts = g.promptsFor(nr).groups.first.prompts.toSet();
          // The first fix is anywhere from the start to 60 m along; its prompt is the one the live engine says at that distance.
          for (var along = 0.0; along <= 60 && along < start; along += 0.25) {
            final d = start - along;
            expect(prompts, contains('In ${fmt.spoken(d)}, turn left onto Road 1.'), reason: '$unit start $start m, first fix at $d m');
          }
        }
      }
    });

    test('metric and walking have their own distances', () {
      final metric = GuidanceEngine(fmt: const Fmt(UnitSystem.metric), mode: 'drive', destination: 'X', maneuvers: r.maneuvers).promptsFor(r);
      expect(metric.groups.first.prompts, containsAll(['In 800 meters, turn left onto Road 1.', 'In 300 meters, turn left onto Road 1.']));
      final walk = GuidanceEngine(fmt: const Fmt(UnitSystem.metric), mode: 'walk', destination: 'X', maneuvers: r.maneuvers).promptsFor(r);
      expect(walk.groups.first.prompts, containsAll(['In 150 meters, turn left onto Road 1.', 'In 50 meters, turn left onto Road 1.']));
    });

    test('an off-road leg has its own wording and a route with no maneuvers has no prompts', () {
      final off = MapRoute.fromJson(fakeRouteJson(offroad: true));
      final plan = GuidanceEngine(fmt: const Fmt(UnitSystem.imperial), mode: 'drive', destination: 'X', maneuvers: off.maneuvers).promptsFor(off);
      expect(plan.groups.expand((g) => g.prompts), anyElement(contains('leave the road and head east')));
      final none = MapRoute.fromJson({...json, 'maneuvers': <Object>[]});
      expect(GuidanceEngine(fmt: const Fmt(UnitSystem.imperial), mode: 'drive', destination: 'X').promptsFor(none).groups, isEmpty);
    });
  });
}
