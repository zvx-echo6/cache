import 'dart:convert';

import 'package:cache/sharing/groups_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a group row: name, members, admin, version, sharing and events', () {
    final answer = jsonDecode('''
      {"groups": [
        {"group": "ab12", "name": "Family", "members": 3, "admin": true, "version": 4,
         "location": {"state": "paused", "precision": "exact", "paused_until": 1800000000},
         "events": [{"t": 1700000000000, "kind": "joined", "dev": "d1", "name": "Tablet"}]},
        {"group": "cd34", "name": "Hike", "members": 1, "admin": false, "version": 1,
         "location": {"state": "off", "precision": "approx", "paused_until": null}, "events": []}
      ]}
    ''') as Map<String, dynamic>;
    final groups = Group.listFrom(answer);
    expect(groups.map((g) => g.name), ['Family', 'Hike']);
    final f = groups.first;
    expect((f.id, f.memberCount, f.isAdmin, f.version), ('ab12', 3, true, 4));
    expect(f.sharing.state, GroupShareState.paused);
    expect(f.sharing.isPaused, isTrue);
    expect(f.sharing.precision, GroupPrecision.exact);
    expect(f.sharing.pausedUntil, DateTime.fromMillisecondsSinceEpoch(1800000000 * 1000));
    expect(f.events.single.kind, 'joined');
    expect(f.events.single.name, 'Tablet');
    expect(f.events.single.at, DateTime.fromMillisecondsSinceEpoch(1700000000000));
    final h = groups.last;
    expect(h.isAdmin, isFalse);
    expect(h.sharing, const GroupSharing(state: GroupShareState.off, precision: GroupPrecision.approx));
  });

  test('a pause with no end time (the engine\'s largest number) has no end', () {
    final big = jsonDecode('{"state": "paused", "precision": "approx", "paused_until": 18446744073709551615}');
    final s = GroupSharing.fromJson(big);
    expect(s.isPaused, isTrue);
    expect(s.pausedUntil, isNull);
  });

  test('missing or odd values fall back instead of throwing', () {
    final g = Group.fromJson({'group': 'x'});
    expect((g.name, g.memberCount, g.isAdmin), ('', 0, false));
    expect(g.events, isEmpty);
    expect(g.sharing.state, GroupShareState.off);
    expect(Group.listFrom(const {}), isEmpty);
    expect(GroupMember.listFrom(const {}), isEmpty);
    expect(GroupInvite.listFrom(const {}), isEmpty);
    expect(GroupPosition.listFrom(const {}), isEmpty);
    expect(GroupSharing.fromJson('nonsense').state, GroupShareState.off);
  });

  test('member rows', () {
    final ms = GroupMember.listFrom({
      'members': [
        {'dev': 'a', 'name': 'Desk', 'admin': true, 'added_at': 1700000000000, 'this_device': true},
        {'dev': 'b', 'name': null, 'admin': false, 'added_at': 0, 'this_device': false},
      ],
    });
    expect((ms[0].dev, ms[0].name, ms[0].isAdmin, ms[0].thisDevice), ('a', 'Desk', true, true));
    expect(ms[0].addedAt, DateTime.fromMillisecondsSinceEpoch(1700000000000));
    expect((ms[1].name, ms[1].isAdmin, ms[1].thisDevice), (null, false, false));
  });

  test('incoming Nearby invites and the codes and invites this device made', () {
    final inv = GroupInvite.listFrom({
      'invites': [
        {'invite': 'i1', 'group': 'g1', 'name': 'Family', 'members': 2, 'from': 'Desk', 'words': ['amber', 'tiger', 'pine'], 'expires': 1700000900000},
      ],
    }).single;
    expect((inv.id, inv.group, inv.name, inv.memberCount, inv.from), ('i1', 'g1', 'Family', 2, 'Desk'));
    expect(inv.words, ['amber', 'tiger', 'pine']);
    expect(inv.expires, DateTime.fromMillisecondsSinceEpoch(1700000900000));

    final code = GroupInviteCode.fromJson({'code': 'CACHE-ABCD-EFGH-JKLM-NPQR', 'expires': 1700000900000, 'valid_secs': 900});
    expect(code.code, 'CACHE-ABCD-EFGH-JKLM-NPQR');
    expect(code.validFor, const Duration(minutes: 15));

    final n = GroupNearbyInvite.fromJson({'invite': 'i2', 'words': ['a', 'b', 'c'], 'expires': 1700000900000, 'valid_secs': 900});
    expect(n.id, 'i2');
    expect(n.words, ['a', 'b', 'c']);
    expect(n.validFor, const Duration(minutes: 15));
  });

  test('positions: live with a place, paused with an end, off, last known', () {
    final p = GroupPositions.fromJson({
      'group': 'g',
      'rev': 7,
      'positions': [
        {'dev': 'a', 'name': 'Me', 'this_device': true, 'state': 'live', 'lat': 43.6, 'lon': -116.2, 'acc': 20, 't': 1700000000, 'precision': 'exact', 'until': null, 'hops': 0},
        {'dev': 'b', 'name': 'Sam', 'this_device': false, 'state': 'paused', 'lat': null, 'lon': null, 'acc': null, 't': 1700000000, 'precision': 'approx', 'until': 1800000000, 'hops': 2},
        {'dev': 'c', 'name': null, 'this_device': false, 'state': 'off', 'lat': null, 'lon': null, 'acc': null, 't': 1700000000, 'precision': 'approx', 'until': null, 'hops': 1},
        {'dev': 'd', 'name': 'Old', 'this_device': false, 'state': 'last_known', 'lat': 1.5, 'lon': 2.5, 'acc': 100.5, 't': 1700000000, 'precision': 'approx', 'until': null, 'hops': 3},
      ],
    });
    expect(p.rev, 7);
    final [a, b, c, d] = p.positions;
    expect(a.state, GroupPositionState.live);
    expect(a.hasPlace, isTrue);
    expect((a.lat, a.lon, a.accuracyM, a.precision, a.thisDevice), (43.6, -116.2, 20.0, GroupPrecision.exact, true));
    expect(a.at, DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000));
    expect(b.state, GroupPositionState.paused);
    expect(b.hasPlace, isFalse);
    expect(b.until, DateTime.fromMillisecondsSinceEpoch(1800000000 * 1000));
    expect(b.hops, 2);
    expect(c.state, GroupPositionState.off);
    expect(c.name, isNull);
    expect(d.state, GroupPositionState.lastKnown);
    expect(d.accuracyM, 100.5);
    expect(d.precision, GroupPrecision.approx);
  });
}
