import 'dart:async';

import 'package:cache/sharing/groups_models.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_rig.dart';
import 'support/sync_fake.dart';

/// A timer a test fires by hand.
class _ManualTimer implements Timer {
  _ManualTimer(this.run);

  final void Function() run;
  bool cancelled = false;
  int ticks = 0;

  void fire() {
    if (cancelled) return;
    ticks++;
    run();
  }

  @override
  void cancel() => cancelled = true;
  @override
  bool get isActive => !cancelled;
  @override
  int get tick => ticks;
}

/// The engine's group calls, answered from fields a test sets.
class _GroupsFake extends FakeSync {
  int positionsRev = 1;
  List<Map<String, Object?>> rows = [];
  Object? positionsError;

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) async {
    switch (method) {
      case 'status':
        return {...await super.call(method, args), 'positions_rev': positionsRev, 'groups_rev': 5};
      case 'group_positions':
        calls.add(method);
        argsOf.putIfAbsent(method, () => []).add(Map.of(args));
        final err = positionsError;
        if (err != null) throw err;
        return {'group': args['group'], 'rev': positionsRev, 'positions': rows};
      case 'groups':
        super.calls.add(method);
        return {
          'groups': [
            {'group': 'g1', 'name': 'Family', 'members': 2, 'admin': true, 'version': 2, 'location': {'state': 'off', 'precision': 'approx', 'paused_until': null}, 'events': []},
          ],
        };
      case 'group_create':
        await super.call(method, args);
        return {'group': 'newgroup'};
      case 'group_set_location':
        await super.call(method, args);
        return {'ok': true, 'group': args['group'], 'location': {'state': 'paused', 'precision': 'exact', 'paused_until': args['paused_until']}};
      case 'group_invite_code':
        await super.call(method, args);
        return {'code': 'CACHE-AAAA-BBBB-CCCC-DDDD', 'expires': 1700000900000, 'valid_secs': 900};
      case 'group_join_code':
        await super.call(method, args);
        return {'ok': true, 'group': 'joined'};
      case 'group_answer':
        await super.call(method, args);
        return args['join'] == true ? {'ok': true, 'group': 'joined'} : {'ok': true};
      default:
        return super.call(method, args);
    }
  }
}

Map<String, Object?> _row(String dev, double lat) => {'dev': dev, 'name': dev, 'this_device': false, 'state': 'live', 'lat': lat, 'lon': 1.0, 'acc': 10, 't': 1700000000, 'precision': 'exact', 'until': null, 'hops': 0};

void main() {
  testWidgets('the group calls send the engine\'s arguments and give typed answers', (tester) async {
    final r = await SettingsRig.create(tester);
    final fake = _GroupsFake();
    final s = SharingState(policy: r.policy, supportDir: () async => r.dir, kinds: const [], opener: (_) async => fake);
    await tester.runAsync(s.setUp);

    await tester.runAsync(() async {
      final groups = await s.groups();
      expect(groups.single.name, 'Family');
      expect(groups.single.isAdmin, isTrue);

      expect(await s.createGroup('Trip'), 'newgroup');
      expect(fake.argsOf['group_create']!.last, {'name': 'Trip'});

      await s.renameGroup('g1', 'Family trip');
      expect(fake.argsOf['group_rename']!.last, {'group': 'g1', 'name': 'Family trip'});

      await s.addLinkedToGroup('g1', 'peer1');
      expect(fake.argsOf['group_add_linked']!.last, {'group': 'g1', 'peer': 'peer1'});

      final code = await s.groupInviteCode('g1');
      expect(code.code, 'CACHE-AAAA-BBBB-CCCC-DDDD');
      expect(code.validFor, const Duration(minutes: 15));

      final joined = await s.joinGroupWithCode('CACHE-AAAA-BBBB-CCCC-DDDD');
      expect(joined.group, 'joined');
      expect(fake.argsOf['group_join_code']!.last, {'code': 'CACHE-AAAA-BBBB-CCCC-DDDD'});

      await s.confirmGroupInvite('i1');
      expect(fake.argsOf['group_invite_confirm']!.last, {'invite': 'i1'});

      expect((await s.answerGroupInvite('i1', join: true))!.group, 'joined');
      expect(await s.answerGroupInvite('i1', join: false), isNull);
      expect(fake.argsOf['group_answer']!.map((a) => a['join']), [true, false]);

      await s.leaveGroup('g1');
      expect(fake.argsOf['group_leave']!.last, {'group': 'g1'});
      await s.removeFromGroup('g1', 'dev9');
      expect(fake.argsOf['group_remove']!.last, {'group': 'g1', 'dev': 'dev9'});

      // Only what is given is sent; a pause goes in Unix seconds, and clearing it sends null.
      await s.setGroupLocation('g1', on: true);
      expect(fake.argsOf['group_set_location']!.last, {'group': 'g1', 'on': true});
      final end = DateTime.fromMillisecondsSinceEpoch(1800000000 * 1000);
      final shared = await s.setGroupLocation('g1', precision: GroupPrecision.exact, pausedUntil: end);
      expect(fake.argsOf['group_set_location']!.last, {'group': 'g1', 'precision': 'exact', 'paused_until': 1800000000});
      expect(shared.state, GroupShareState.paused);
      expect(shared.precision, GroupPrecision.exact);
      expect(shared.pausedUntil, end);
      await s.setGroupLocation('g1', clearPause: true);
      expect(fake.argsOf['group_set_location']!.last, {'group': 'g1', 'paused_until': null});

      await s.pauseAllGroups(end);
      expect(fake.argsOf['group_pause_all']!.last, {'paused_until': 1800000000});
      await s.pauseAllGroups(null);
      expect(fake.argsOf['group_pause_all']!.last, {'paused_until': null});

      await s.reportGroupPosition(43.6, -116.2, accuracyM: 12.5, at: DateTime.fromMillisecondsSinceEpoch(1700000000000));
      expect(fake.argsOf['group_report_position']!.last, {'lat': 43.6, 'lon': -116.2, 'acc': 12.5, 't': 1700000000000});
      await s.reportGroupPosition(1, 2);
      expect(fake.argsOf['group_report_position']!.last, {'lat': 1, 'lon': 2, 'acc': 0.0});
    });

    expect(s.groupsRev, 5);
    expect(s.positionsRev, 1);
    s.dispose();
    await r.dispose(tester);
  });

  testWidgets('a refused call throws the engine\'s reason', (tester) async {
    final r = await SettingsRig.create(tester);
    final s = SharingState(policy: r.policy, supportDir: () async => r.dir, kinds: const [], opener: (_) async => _Refuses());
    await tester.runAsync(s.setUp);
    await tester.runAsync(() async {
      await expectLater(s.leaveGroup('g1'), throwsA(isA<CacheSearchException>().having((e) => e.message, 'message', contains('only admin'))));
    });
    s.dispose();
    await r.dispose(tester);
  });

  testWidgets('the positions stream polls positions_rev only while it is listened to', (tester) async {
    final r = await SettingsRig.create(tester);
    final fake = _GroupsFake()..rows = [_row('a', 1)];
    final timers = <_ManualTimer>[];
    final s = SharingState(
      policy: r.policy,
      supportDir: () async => r.dir,
      kinds: const [],
      opener: (_) async => fake,
      positionsEvery: (every, run) {
        expect(every, SharingState.kPositionsEvery);
        expect(every, const Duration(seconds: 2));
        final t = _ManualTimer(run);
        timers.add(t);
        return t;
      },
    );
    await tester.runAsync(s.setUp);
    int count(String m) => fake.calls.where((c) => c == m).length;
    Future<void> settle() => tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));

    // Making the stream asks for nothing, and nothing ticks.
    final stream = s.positions('g1');
    await settle();
    expect(timers, isEmpty);
    final before = count('group_positions');
    expect(count('group_positions'), before);

    final seen = <List<GroupPosition>>[];
    final errors = <Object>[];
    final sub = stream.listen(seen.add, onError: errors.add);
    await settle();
    expect(timers, hasLength(1));
    expect(seen, hasLength(1), reason: 'the rows now, at once');
    expect(seen.single.single.dev, 'a');
    expect(seen.single.single.lat, 1);
    expect(count('group_positions'), before + 1);

    // A tick with the counter unchanged asks status and nothing more.
    final statusBefore = count('status');
    timers.single.fire();
    await settle();
    expect(count('status'), statusBefore + 1);
    expect(count('group_positions'), before + 1);
    expect(seen, hasLength(1));

    // The counter moved: the rows are fetched again and given.
    fake
      ..positionsRev = 2
      ..rows = [_row('a', 2), _row('b', 3)];
    timers.single.fire();
    await settle();
    expect(seen, hasLength(2));
    expect(seen.last.map((p) => p.dev), ['a', 'b']);
    expect(count('group_positions'), before + 2);

    // A failed ask is an error event, and the polling goes on.
    fake
      ..positionsRev = 3
      ..positionsError = const CacheSearchException('sync', 'no such group');
    timers.single.fire();
    await settle();
    expect(errors.single, isA<CacheSearchException>());
    fake.positionsError = null;
    timers.single.fire();
    await settle();
    expect(seen, hasLength(3));

    // The last listener leaves: the timer stops and nothing more is asked.
    await tester.runAsync(sub.cancel);
    expect(timers.single.cancelled, isTrue);
    final calls = fake.calls.length;
    timers.single.fire();
    await settle();
    expect(fake.calls.length, calls);

    // Listening again starts it again (a new timer).
    final again = <List<GroupPosition>>[];
    final sub2 = s.positions('g1').listen(again.add);
    await settle();
    expect(timers, hasLength(2));
    expect(again, hasLength(1));
    await tester.runAsync(sub2.cancel);
    expect(timers.every((t) => t.cancelled), isTrue);

    s.dispose();
    await r.dispose(tester);
  });
}


class _Refuses extends FakeSync {
  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) async {
    if (method == 'group_leave') throw const CacheSearchException('sync', 'you are the only admin of this group: make another device an admin before leaving');
    return super.call(method, args);
  }
}
