import 'dart:async';

import 'package:cache/groups/groups_location_feed.dart';
import 'package:cache/groups/groups_map_layers.dart';
import 'package:cache/groups/groups_map_state.dart';
import 'package:cache/groups/groups_map_ui.dart';
import 'package:cache/groups/groups_text.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/notebook/places.dart' show distanceM;
import 'package:cache/sharing/groups_models.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';

Future<void> show(WidgetTester tester, GroupsRig g, Widget page) async {
  await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: Scaffold(body: page)));
  await g.settle(tester);
}

Future<void> tapKey(WidgetTester tester, GroupsRig g, String key) async {
  final f = find.byKey(ValueKey(key));
  await tester.ensureVisible(f);
  await tester.tap(f);
  await g.settle(tester);
}

Future<void> hideMemberThroughCard(WidgetTester tester, GroupsRig g, MapMember member) async {
  await show(tester, g, Builder(builder: (c) => Center(child: TextButton(
    key: const ValueKey('open-shared-member'),
    onPressed: () => showMemberSheet(c, state: g.map, member: member, fmt: const Fmt(UnitSystem.imperial)),
    child: const Text('open'),
  ))));
  await tapKey(tester, g, 'open-shared-member');
  await tapKey(tester, g, 'member-hide');
}

Future<GroupsRig> rigWithMembers(WidgetTester tester) async {
  final g = await GroupsRig.create(tester);
  // Positions and their rendered ages must share the rig's frozen clock.
  final now = g.clock;
  g.fake
    ..add('g1', 'Family', state: 'sharing', precision: 'exact', who: [member('me', 'Matt\'s Pixel', admin: true, me: true), member('iph', 'iPhone'), member('jake', 'Jake\'s phone'), member('kid', 'Kids\' tablet'), member('dad', 'Dad\'s phone'), member('mom', 'Mom\'s phone')])
    ..add('g2', 'Hunting camp', who: [member('me', 'Matt\'s Pixel', admin: true, me: true), member('bob', 'Bob')])
    ..positions['g1'] = [
      position('me', 'Matt\'s Pixel', me: true),
      position('iph', 'iPhone', lat: 43.60, lon: -116.20, at: now.subtract(const Duration(seconds: 20))),
      position('jake', 'Jake\'s phone', precision: 'approx', lat: 43.62, lon: -116.25, acc: 1609, at: now.subtract(const Duration(minutes: 10))),
      position('kid', 'Kids\' tablet', state: 'last_known', lat: 43.58, lon: -116.30, at: now.subtract(const Duration(hours: 2))),
      position('dad', 'Dad\'s phone', state: 'paused', lat: null, lon: null, until: now.add(const Duration(hours: 1))),
      position('mom', 'Mom\'s phone', state: 'off', lat: null, lon: null),
    ]
    ..positions['g2'] = [position('bob', 'Bob', lat: 43.7, lon: -116.1, at: now.subtract(const Duration(minutes: 3)))];
  await g.start(tester);
  g.map.setActive(true);
  await g.settle(tester, ms: 80);
  return g;
}

void main() {
  _extraMap();
  test('position choice prefers exact, then the most recent position at that precision', () {
    final oldExact = MapMember(
      group: 'g1', groupName: 'Family', label: 'Sam (1)',
      position: GroupPosition(dev: 'same', name: 'Sam', thisDevice: false, state: GroupPositionState.live, precision: GroupPrecision.exact, lat: 43.6, lon: -116.2, at: DateTime(2026, 12, 19, 12)),
    );
    final newerApprox = MapMember(
      group: 'g2', groupName: 'The Boys', label: 'Sam (2)',
      position: GroupPosition(dev: 'same', name: 'Sam', thisDevice: false, state: GroupPositionState.live, precision: GroupPrecision.approx, lat: 43.7, lon: -116.1, at: DateTime(2026, 12, 19, 13)),
    );
    final newestExact = MapMember(
      group: 'g3', groupName: 'Hiking', label: 'Sam',
      position: GroupPosition(dev: 'same', name: 'Sam', thisDevice: false, state: GroupPositionState.live, precision: GroupPrecision.exact, lat: 43.8, lon: -116.0, at: DateTime(2026, 12, 19, 12, 30)),
    );
    expect(MapMember.prefer(oldExact, newerApprox), same(oldExact), reason: 'an approximate place never replaces an available exact place');
    expect(MapMember.prefer(oldExact, newestExact), same(newestExact), reason: 'newest wins when precision matches');
  });

  test('a member has one colour and one initial, whatever the list says', () {
    expect(memberColor('abc'), memberColor('abc'));
    expect({for (var i = 0; i < 40; i++) memberColor('dev$i')}.length, greaterThan(5));
    expect(memberInitial('iPhone'), 'I');
    expect(memberInitial('  jake\'s phone'), 'J');
    expect(memberInitial(null), 'A', reason: 'an unknown device is "A device"');
    expect(cssColor(const Color(0xFF26A69A)), '#26A69A');
  });

  test('the words for a member\'s place are one vocabulary', () {
    final now = DateTime(2026, 12, 9, 15, 0);
    GroupPosition p(String state, {String precision = 'exact', DateTime? at, DateTime? until}) =>
        GroupPosition.fromJson({'dev': 'x', 'state': state, 'precision': precision, 't': at == null ? null : at.millisecondsSinceEpoch ~/ 1000, 'until': until == null ? null : until.millisecondsSinceEpoch ~/ 1000, 'lat': 1, 'lon': 2});
    expect(memberStatusText(p('live', at: now.subtract(const Duration(minutes: 2))), now), 'Sharing location · 2 min ago');
    expect(memberStatusText(p('live', at: now.subtract(const Duration(seconds: 5))), now), 'Sharing location · now');
    expect(memberStatusText(p('live', precision: 'approx', at: now.subtract(const Duration(minutes: 10))), now), 'Sharing approximate location · 10 min ago');
    expect(memberStatusText(p('last_known', at: DateTime(2026, 12, 9, 13, 5)), now), 'Last shared 1:05 PM');
    expect(memberStatusText(p('last_known', at: DateTime(2026, 12, 8, 13, 5)), now), 'Last shared yesterday 1:05 PM');
    expect(memberStatusText(p('paused', until: DateTime(2026, 12, 9, 15, 15)), now), 'Paused until 3:15 PM');
    expect(memberStatusText(p('paused', until: DateTime(2026, 12, 10, 8)), now), 'Paused until tomorrow 8:00 AM');
    expect(memberStatusText(p('off'), now), 'Not sharing location');
    expect(memberStatusText(null, now), 'No location update received yet', reason: 'nothing heard yet is not "off"');
    expect(yourSharingText(const GroupSharing(state: GroupShareState.sharing, precision: GroupPrecision.exact), now), 'Sharing your location');
    expect(yourSharingText(const GroupSharing(state: GroupShareState.off, precision: GroupPrecision.exact), now), "You're not sharing your location");
  });

  testWidgets('the map shows other members with a place: dots, an area for approximate, faded last known; not paused, off or this device', (tester) async {
    final g = await rigWithMembers(tester);
    final byName = {for (final m in g.map.members) m.name: m};
    expect(byName.keys.toSet(), {'iPhone', 'Jake\'s phone', 'Kids\' tablet', 'Bob'});
    expect(byName['Jake\'s phone']!.approximate, isTrue);
    expect(byName['Kids\' tablet']!.lastKnown, isTrue);

    final json = g.map.geoJson();
    final f = (json['features'] as List).cast<Map<String, dynamic>>();
    Map<String, dynamic> prop(String id, String role) => f.firstWhere((x) => (x['properties'] as Map)['id'] == id && (x['properties'] as Map)['role'] == role)['properties'] as Map<String, dynamic>;
    // iPhone: a dot with its initial and "now"
    expect(prop('iph', 'dot'), containsPair('initial', 'I'));
    expect(prop('iph', 'dot')['label'], 'iPhone · now');
    expect(prop('iph', 'dot')['color'], cssColor(memberColor('iph')));
    // Jake: an area (a polygon) and its centre, no dot
    expect(f.where((x) => (x['properties'] as Map)['id'] == 'jake').map((x) => (x['properties'] as Map)['role']).toSet(), {'area', 'area-centre'});
    final area = f.firstWhere((x) => (x['properties'] as Map)['id'] == 'jake' && (x['geometry'] as Map)['type'] == 'Polygon');
    final ring = ((area['geometry'] as Map)['coordinates'] as List).first as List;
    final far = distanceM(43.62, -116.25, (ring[7] as List)[1] as double, (ring[7] as List)[0] as double);
    expect(far, closeTo(805, 25), reason: 'the area is as wide as the engine says: a mile across here');
    expect(prop('jake', 'area')['label'], 'Jake\'s phone · 10 min');
    // Kids' tablet: faded and "last known"
    expect(prop('kid', 'dot')['dim'], true);
    expect(prop('kid', 'dot')['label'], 'Kids\' tablet · last known 2 h');
    // nothing for paused, off or this device
    expect(f.any((x) => ['dad', 'mom', 'me'].contains((x['properties'] as Map)['id'])), isFalse);
    await g.dispose(tester);
  });

  testWidgets('one shared device is one map member and one dot, with the groups joined on its card', (tester) async {
    final g = await GroupsRig.create(tester);
    final now = g.clock;
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g2', 'The Boys', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..positions['g1'] = [position('same', 'Sam', lat: 43.6, lon: -116.2, at: now)]
      ..positions['g2'] = [position('same', 'Sam', lat: 43.6, lon: -116.2, at: now)];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);

    expect(g.map.members, hasLength(1));
    final features = (g.map.geoJson()['features'] as List).cast<Map>();
    expect(features, hasLength(1));
    expect((features.single['properties'] as Map)['id'], 'same');

    final m = g.map.members.single;
    await show(tester, g, Builder(builder: (c) => Center(child: TextButton(
      key: const ValueKey('open-shared-member'),
      onPressed: () => showMemberSheet(c, state: g.map, member: m, fmt: const Fmt(UnitSystem.imperial)),
      child: const Text('open'),
    ))));
    await tapKey(tester, g, 'open-shared-member');
    expect(find.text('Family · The Boys'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('Show hidden counts a shared device once across three groups', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g2', 'The Boys', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g3', 'Hiking', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..positions['g1'] = [position('same', 'Sam', lat: 43.6, lon: -116.2, at: g.clock)]
      ..positions['g2'] = [position('same', 'Sam', lat: 43.7, lon: -116.1, at: g.clock)]
      ..positions['g3'] = [position('same', 'Sam', lat: 43.8, lon: -116.0, at: g.clock)];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);

    await hideMemberThroughCard(tester, g, g.map.members.single);
    expect(g.map.members, isEmpty);
    expect((g.map.geoJson()['features'] as List), isEmpty);
    await show(tester, g, GroupsLayerSection(state: g.map));
    expect(find.text('Show 1 hidden member'), findsOneWidget);
    await tapKey(tester, g, 'show-hidden-members');
    expect(g.map.members, hasLength(1));
    expect(g.map.members.single.groupName, 'Family · The Boys · Hiking');
    await g.dispose(tester);
  });

  testWidgets('the exact position wins over an approximate position across shown groups', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g2', 'The Boys', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..positions['g1'] = [position('same', 'Sam', precision: 'approx', lat: 43.6, lon: -116.2, at: g.clock)]
      ..positions['g2'] = [position('same', 'Sam', lat: 43.7, lon: -116.1, at: g.clock.subtract(const Duration(minutes: 1)))];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);

    expect(g.map.members, hasLength(1));
    expect(g.map.members.single.group, 'g2');
    expect(g.map.members.single.approximate, isFalse);
    await g.dispose(tester);
  });

  testWidgets('a live approximate position wins over a last-known exact position', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g2', 'The Boys', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..positions['g1'] = [position('same', 'Sam', state: 'last_known', lat: 43.6, lon: -116.2, at: g.clock.subtract(const Duration(hours: 6)))]
      ..positions['g2'] = [position('same', 'Sam', precision: 'approx', lat: 43.7, lon: -116.1, at: g.clock)];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);

    expect(g.map.members, hasLength(1));
    expect(g.map.members.single.group, 'g2');
    expect(g.map.members.single.lastKnown, isFalse);
    expect(g.map.members.single.approximate, isTrue);
    await g.dispose(tester);
  });

  testWidgets('position rows with an empty device id are skipped', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true)])
      ..add('g2', 'The Boys', who: [member('me', 'Me', me: true)])
      ..positions['g1'] = [position('', 'Unknown', lat: 43.6, lon: -116.2, at: g.clock)]
      ..positions['g2'] = [position('', 'Unknown', lat: 43.7, lon: -116.1, at: g.clock)];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);

    expect(g.map.members, isEmpty);
    await g.dispose(tester);
  });

  testWidgets('paused and stopped copies do not replace a live position or appear on the card', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g2', 'The Boys', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g3', 'Hiking', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..positions['g1'] = [position('same', 'Sam', state: 'paused', lat: 43.6, lon: -116.2, at: g.clock)]
      ..positions['g2'] = [position('same', 'Sam', lat: 43.7, lon: -116.1, at: g.clock)]
      ..positions['g3'] = [position('same', 'Sam', state: 'off', lat: 43.8, lon: -116.0, at: g.clock)];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);

    final chosen = g.map.members.single;
    expect(chosen.group, 'g2');
    expect(chosen.groupName, 'The Boys');
    expect(chosen.position.lat, 43.7);
    await show(tester, g, Builder(builder: (c) => Center(child: TextButton(
      key: const ValueKey('open-live-member'),
      onPressed: () => showMemberSheet(c, state: g.map, member: chosen, fmt: const Fmt(UnitSystem.imperial)),
      child: const Text('open'),
    ))));
    await tapKey(tester, g, 'open-live-member');
    expect(find.text('The Boys'), findsOneWidget);
    expect(find.text('Family'), findsNothing);
    expect(find.text('Hiking'), findsNothing);
    await g.dispose(tester);
  });

  testWidgets('the newest exact position wins through members', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g2', 'The Boys', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..positions['g1'] = [position('same', 'Sam', lat: 43.6, lon: -116.2, at: g.clock.subtract(const Duration(minutes: 4)))]
      ..positions['g2'] = [position('same', 'Sam', lat: 43.7, lon: -116.1, at: g.clock.subtract(const Duration(minutes: 1)))];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);

    expect(g.map.members.single.group, 'g2');
    expect(g.map.members.single.position.lat, 43.7);
    await g.dispose(tester);
  });

  testWidgets('the first group wins when exact positions tie', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g2', 'The Boys', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..positions['g1'] = [position('same', 'Sam', lat: 43.6, lon: -116.2, at: g.clock)]
      ..positions['g2'] = [position('same', 'Sam', lat: 43.7, lon: -116.1, at: g.clock)];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);

    expect(g.map.members.single.group, 'g1');
    expect(g.map.members.single.position.lat, 43.6);
    await g.dispose(tester);
  });

  testWidgets('Hide on map hides all copies of a shared device and Show hidden restores it', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g2', 'The Boys', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..positions['g1'] = [position('same', 'Sam', lat: 43.6, lon: -116.2, at: g.clock)]
      ..positions['g2'] = [position('same', 'Sam', lat: 43.7, lon: -116.1, at: g.clock)];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);
    final chosen = g.map.members.single;

    await hideMemberThroughCard(tester, g, chosen);
    expect(g.map.members, isEmpty, reason: 'Hide on map must hide the device from each group that contributed it');

    await show(tester, g, GroupsLayerSection(state: g.map));
    expect(find.text('Show 1 hidden member'), findsOneWidget);
    await tapKey(tester, g, 'show-hidden-members');
    expect(g.map.members, hasLength(1), reason: 'Show hidden restores every group copy');
    expect(g.map.members.single.groupName, 'Family · The Boys');
    await g.dispose(tester);
  });

  testWidgets('a device hidden while paused in Family stays hidden after it resumes there', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g2', 'The Boys', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..positions['g1'] = [position('same', 'Sam', state: 'paused', lat: null, lon: null, until: g.clock.add(const Duration(hours: 1)))]
      ..positions['g2'] = [position('same', 'Sam', lat: 43.7, lon: -116.1, at: g.clock)];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);
    expect(g.map.members.single.group, 'g2');
    await hideMemberThroughCard(tester, g, g.map.members.single);

    g.fake.positions['g1'] = [position('same', 'Sam', lat: 43.6, lon: -116.2, at: g.clock)];
    g.map.setActive(false);
    await g.settle(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);
    expect(g.map.members, isEmpty);
    expect(find.text('Show 1 hidden member'), findsNothing, reason: 'the card is closed; the hidden device remains counted once in the layer sheet');
    await show(tester, g, GroupsLayerSection(state: g.map));
    expect(find.text('Show 1 hidden member'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('a device stays hidden when a previously hidden Family layer is turned back on', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g2', 'The Boys', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..positions['g1'] = [position('same', 'Sam', lat: 43.6, lon: -116.2, at: g.clock)]
      ..positions['g2'] = [position('same', 'Sam', lat: 43.7, lon: -116.1, at: g.clock)];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);

    await show(tester, g, GroupsLayerSection(state: g.map));
    await tester.tap(find.byKey(const ValueKey('group-layer-g1')));
    await g.settle(tester);
    expect(g.map.members.single.group, 'g2');
    await hideMemberThroughCard(tester, g, g.map.members.single);

    await show(tester, g, GroupsLayerSection(state: g.map));
    await tester.tap(find.byKey(const ValueKey('group-layer-g1')));
    await g.settle(tester);
    expect(g.map.members, isEmpty);
    expect(find.text('Show 1 hidden member'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('a device stays hidden when it starts sharing in another group', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g2', 'The Boys', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..positions['g1'] = [position('same', 'Sam', lat: 43.6, lon: -116.2, at: g.clock)]
      ..positions['g2'] = [];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);
    expect(g.map.members.single.group, 'g1');
    await hideMemberThroughCard(tester, g, g.map.members.single);

    g.fake.positions['g2'] = [position('same', 'Sam', lat: 43.7, lon: -116.1, at: g.clock)];
    g.map.setActive(false);
    await g.settle(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);
    expect(g.map.members, isEmpty);
    await show(tester, g, GroupsLayerSection(state: g.map));
    expect(find.text('Show 1 hidden member'), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('sharing counts remain per group when a device belongs to both', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', state: 'sharing', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..add('g2', 'The Boys', state: 'sharing', who: [member('me', 'Me', me: true), member('same', 'Sam')])
      ..positions['g1'] = [position('same', 'Sam', lat: 43.6, lon: -116.2, at: g.clock)]
      ..positions['g2'] = [position('same', 'Sam', lat: 43.6, lon: -116.2, at: g.clock)];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);
    expect(g.map.sharingCount('g1'), 1);
    expect(g.map.sharingCount('g2'), 1);
    await g.dispose(tester);
  });

  testWidgets('an approximate member with a small accuracy is still drawn about a mile across', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('j', 'Jake')])
      ..positions['g1'] = [position('j', 'Jake', precision: 'approx', acc: 50)];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);
    final area = (g.map.geoJson()['features'] as List).cast<Map>().firstWhere((x) => (x['geometry'] as Map)['type'] == 'Polygon');
    final ring = ((area['geometry'] as Map)['coordinates'] as List).first as List;
    expect(distanceM(43.6, -116.2, (ring[0] as List)[1] as double, (ring[0] as List)[0] as double), closeTo(kApproxRadiusM, 20));
    await g.dispose(tester);
  });

  testWidgets('a group hidden in the layers sheet, or a member hidden from their sheet, leaves the map; Show hidden brings them back', (tester) async {
    final g = await rigWithMembers(tester);
    await show(tester, g, GroupsLayerSection(state: g.map));
    expect(find.text('GROUPS'), findsOneWidget);
    expect(find.text('Family'), findsOneWidget);
    expect(find.text('2 sharing'), findsOneWidget, reason: 'iPhone and Jake are live; Kids\' tablet is last known, and this device is not counted');
    expect(find.text('Hunting camp'), findsOneWidget);
    expect(find.text('1 sharing'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('group-layer-g1')));
    await g.settle(tester);
    expect(g.map.members.map((m) => m.name), ['Bob']);
    await tester.tap(find.byKey(const ValueKey('group-layer-g1')));
    await g.settle(tester);
    await hideMemberThroughCard(tester, g, g.map.members.firstWhere((m) => m.dev == 'iph'));
    expect(g.map.members.map((m) => m.name), isNot(contains('iPhone')));
    await show(tester, g, GroupsLayerSection(state: g.map));
    expect(find.text('Show 1 hidden member'), findsOneWidget);
    await tapKey(tester, g, 'show-hidden-members');
    await g.settle(tester);
    expect(g.map.members.map((m) => m.name), contains('iPhone'));
    await g.dispose(tester);
  });

  testWidgets('the layers section is not there with no groups', (tester) async {
    final g = await GroupsRig.create(tester);
    await g.start(tester);
    await show(tester, g, GroupsLayerSection(state: g.map));
    expect(find.text('GROUPS'), findsNothing);
    await g.dispose(tester);
  });

  testWidgets('the chip says who location is shared with, and what it says follows pause and stop', (tester) async {
    final g = await rigWithMembers(tester);
    await show(tester, g, GroupSharingChip(state: g.map, onTap: () {}));
    expect(find.text('Sharing with Family'), findsOneWidget);
    g.fake.groups.last['location'] = {'state': 'sharing', 'precision': 'exact', 'paused_until': null};
    g.fake.bump();
    await g.sharing.refresh();
    await g.settle(tester, ms: 80);
    expect(find.text('Sharing with Family and 1 more'), findsOneWidget);
    for (final x in g.fake.groups) {
      x['location'] = {'state': 'off', 'precision': 'exact', 'paused_until': null};
    }
    g.fake.bump();
    await g.sharing.refresh();
    await g.settle(tester, ms: 80);
    expect(find.byKey(const ValueKey('group-chip')), findsNothing, reason: 'nothing shared: no chip');
    await g.dispose(tester);
  });

  testWidgets('the sharing sheet: each group\'s state, Pause for 1 hour, Until 8 AM tomorrow, Stop; Share again now while paused', (tester) async {
    final g = await rigWithMembers(tester);
    Future<void> open() async {
      await show(tester, g, Builder(builder: (c) => Center(child: TextButton(key: const ValueKey('open'), onPressed: () => showGroupSharingSheet(c, g.map), child: const Text('open')))));
      await tapKey(tester, g, 'open');
    }

    await open();
    expect(find.text('Sharing with Family'), findsOneWidget);
    expect(find.text('Family: Sharing your location'), findsOneWidget, reason: 'each group says what it is doing');
    expect(find.text('Pause for 1 hour'), findsOneWidget);
    expect(find.text('Until 8 AM tomorrow'), findsOneWidget);
    expect(find.text('Stop sharing'), findsOneWidget);
    expect(find.text('Pause all my groups'), findsNothing, reason: 'the actions already cover every group shared with');
    expect(find.byKey(const ValueKey('sheet-resume')), findsNothing, reason: 'nothing paused');
    await tapKey(tester, g, 'sheet-pause-hour');
    final secs = g.fake.argsOf['group_set_location']!.last['paused_until']! as int;
    expect(secs - DateTime.now().millisecondsSinceEpoch ~/ 1000, inInclusiveRange(3590, 3604));
    expect(g.fake.argsOf['group_set_location']!.last['group'], 'g1');
    expect(find.byKey(const ValueKey('sharing-sheet-title')), findsNothing, reason: 'it went through: the sheet closes');

    await open();
    expect(find.textContaining('Family: Paused until'), findsOneWidget);
    expect(find.text('Share again now'), findsOneWidget);
    expect(find.byKey(const ValueKey('sheet-pause-hour')), findsNothing, reason: 'nothing is sharing to pause');
    await tapKey(tester, g, 'sheet-resume');
    expect(g.fake.argsOf['group_set_location']!.last, containsPair('on', true));

    // Two groups: one sharing, one paused. Stop fails: the sheet stays, names the group, and Try again goes through.
    g.fake.groups.last['location'] = {'state': 'paused', 'precision': 'exact', 'paused_until': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000};
    g.fake.bump();
    await g.sharing.refresh();
    await g.settle(tester, ms: 80);
    await open();
    expect(find.text('Share again now'), findsOneWidget, reason: 'one group paused: "Resume all groups" is for several');
    g.fake.refuse['group_set_location'] = 'no route';
    await tapKey(tester, g, 'sheet-stop');
    expect(find.byKey(const ValueKey('sharing-sheet-title')), findsOneWidget, reason: 'a failed action keeps the sheet open');
    expect(find.text('Still sharing with Family. Try again.'), findsOneWidget, reason: 'the fake refuses once: Hunting camp stopped, Family did not');
    await tapKey(tester, g, 'sheet-try-again');
    expect(g.fake.argsOf['group_set_location']!.last['on'], false);
    expect(find.byKey(const ValueKey('sharing-sheet-title')), findsNothing);
    await g.dispose(tester);
  });

  test('the failed line names the groups', () {
    expect(sheetFailedText(['Family'], stillSharing: true), 'Still sharing with Family. Try again.');
    expect(sheetFailedText(['A', 'B', 'C'], stillSharing: true), 'Still sharing with A, B and C. Try again.');
    expect(sheetFailedText(['A'], stillSharing: false), 'That did not go through for A. Try again.');
  });

  testWidgets('an approximate member\'s sheet offers Show approximate area, not Directions', (tester) async {
    final g = await rigWithMembers(tester);
    final m = g.map.members.firstWhere((m) => m.name == 'Jake\'s phone');
    MapMember? area;
    await show(tester, g, Builder(builder: (c) => Center(child: TextButton(key: const ValueKey('open'), onPressed: () => showMemberSheet(c, state: g.map, member: m, fmt: const Fmt(UnitSystem.imperial), onDirections: (_) {}, onShowArea: (x) => area = x), child: const Text('open')))));
    await tapKey(tester, g, 'open');
    expect(find.byKey(const ValueKey('member-directions')), findsNothing);
    await tapKey(tester, g, 'member-show-area');
    expect(area?.dev, 'jake');
    final b = groupAreaBox(m.position);
    expect(b.north, greaterThan(43.62));
    expect(b.south, lessThan(43.62));
    await g.dispose(tester);
  });

  testWidgets('two members with the same name are numbered on the map, the same way as on the group page', (tester) async {
    final g = await GroupsRig.create(tester);
    final now = DateTime.now();
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Matt\'s Pixel', me: true), member('a2', 'Android phone'), member('a1', 'Android phone')])
      ..positions['g1'] = [
        position('a2', 'Android phone', lat: 43.6, lon: -116.2, at: now),
        position('a1', 'Android phone', lat: 43.7, lon: -116.1, at: now),
      ];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);
    expect({for (final m in g.map.members) m.dev: m.name}, {'a1': 'Android phone (1)', 'a2': 'Android phone (2)'});
    await g.dispose(tester);
  });

  testWidgets('the member sheet: name, group, the status line, how far, Directions and Hide on map', (tester) async {
    final g = await rigWithMembers(tester);
    final m = g.map.members.firstWhere((m) => m.name == 'iPhone');
    MapMember? asked;
    await show(tester, g, Builder(builder: (c) => Center(child: TextButton(key: const ValueKey('open'), onPressed: () => showMemberSheet(c, state: g.map, member: m, fmt: const Fmt(UnitSystem.imperial), from: (lat: 43.58, lon: -116.20), onDirections: (x) => asked = x), child: const Text('open')))));
    await tapKey(tester, g, 'open');
    expect(find.text('iPhone'), findsOneWidget);
    expect(find.text('Family'), findsOneWidget);
    expect(find.text('Sharing location · now'), findsOneWidget);
    expect(find.textContaining('mi away'), findsOneWidget);
    await tapKey(tester, g, 'member-directions');
    expect(asked?.dev, 'iph');
    await tapKey(tester, g, 'open');
    await tapKey(tester, g, 'member-hide');
    expect(g.map.members.map((m) => m.name), isNot(contains('iPhone')));
    await g.dispose(tester);
  });

  test('the members layer\'s style: a source and layers for dots, areas, initials and labels, all reading the member\'s colour', () {
    final ids = [for (final l in groupMemberLayers()) l['id']];
    expect(ids, [kGroupAreaFill, kGroupAreaLine, kGroupDots, kGroupInitials, kGroupLabels]);
    for (final l in groupMemberLayers()) {
      expect(l['source'], kGroupMembersSource);
    }
    expect(groupMemberLayers().firstWhere((l) => l['id'] == kGroupDots)['paint'], containsPair('circle-color', ['get', 'color']));
    expect(groupTapLayers, containsAll([kGroupDots, kGroupAreaFill]));
  });

  // ---- the location feed ----
  Fix fix(double lat, double lon, DateTime t) => Fix(lat: lat, lon: lon, accuracyM: 8, time: t);

  test('a fix is due after 100 m and 30 s, or after the 15 minute heartbeat', () {
    final t0 = DateTime(2026, 12, 9, 12);
    final a = fix(43.6, -116.2, t0);
    bool due(Fix f, Duration after, {bool heartbeat = false}) => GroupsLocationFeed.due(last: a, lastAt: t0, fix: f, now: t0.add(after), heartbeat: heartbeat);
    final near = fix(43.6003, -116.2, t0); // about 33 m
    final far = fix(43.6012, -116.2, t0); // about 133 m
    expect(GroupsLocationFeed.due(last: null, lastAt: null, fix: a, now: t0), isTrue, reason: 'the first fix goes at once');
    expect(due(far, const Duration(seconds: 10)), isFalse, reason: 'moved, but not 30 s yet');
    expect(due(far, const Duration(seconds: 31)), isTrue);
    expect(due(near, const Duration(minutes: 5)), isFalse, reason: 'not 100 m');
    expect(due(a, const Duration(minutes: 14), heartbeat: true), isFalse, reason: 'still, and not 15 minutes');
    expect(due(a, const Duration(minutes: 15), heartbeat: true), isTrue, reason: 'the heartbeat when still');
  });

  test('the feed sends while some group is shared with, with the rule, and stops when none is', () async {
    var now = DateTime(2026, 12, 9, 12);
    final changes = ChangeNotifier();
    Fix? current;
    var sharing = false;
    final sent = <Fix>[];
    final timers = <_Tick>[];
    final feed = GroupsLocationFeed(
      fixes: changes,
      currentFix: () => current,
      sharingOn: () => sharing,
      send: (f) async => sent.add(f),
      clock: () => now,
      every: (d, run) {
        expect(d, GroupsLocationFeed.kCheckEvery);
        final t = _Tick(run);
        timers.add(t);
        return t;
      },
    );
    Future<void> fixAt(double lat, double lon) async {
      current = fix(lat, lon, now);
      changes.notifyListeners();
      await Future<void>.delayed(Duration.zero);
    }

    feed.attach();
    await fixAt(43.6, -116.2);
    expect(sent, isEmpty, reason: 'nothing is sent while no group is shared with');
    expect(timers, isEmpty);

    sharing = true;
    feed.onSharingChanged();
    await Future<void>.delayed(Duration.zero);
    expect(sent, hasLength(1), reason: 'sharing just turned on: the fix goes at once');
    expect(timers, hasLength(1));

    now = now.add(const Duration(seconds: 40));
    await fixAt(43.6015, -116.2);
    expect(sent, hasLength(2), reason: 'moved 167 m after 40 s');

    now = now.add(const Duration(seconds: 40));
    await fixAt(43.6016, -116.2);
    expect(sent, hasLength(2), reason: 'moved 11 m only');

    now = now.add(const Duration(minutes: 14));
    timers.single.fire();
    await Future<void>.delayed(Duration.zero);
    expect(sent, hasLength(2), reason: 'not 15 minutes since the last send');
    now = now.add(const Duration(minutes: 2));
    timers.single.fire();
    await Future<void>.delayed(Duration.zero);
    expect(sent, hasLength(3), reason: 'the heartbeat, standing still');

    sharing = false;
    feed.onSharingChanged();
    expect(timers.single.cancelled, isTrue);
    now = now.add(const Duration(minutes: 5));
    await fixAt(43.7, -116.2);
    expect(sent, hasLength(3));
    feed.detach();
  });

  test('a stationary heartbeat asks for a new reading and leaves cached timestamps alone', () async {
    var now = DateTime.utc(2026, 12, 21);
    final initial = fix(43.6, -116.2, now);
    var cached = initial;
    var canRead = true;
    var requests = 0;
    final sent = <Fix>[];
    final changes = ChangeNotifier();
    late _Tick timer;
    final feed = GroupsLocationFeed(
      fixes: changes,
      currentFix: () => cached,
      sharingOn: () => true,
      send: (f) async => sent.add(f),
      refreshFix: () async {
        requests++;
        if (!canRead) return null;
        return cached = fix(initial.lat, initial.lon, now.subtract(const Duration(seconds: 3)));
      },
      clock: () => now,
      every: (_, run) => timer = _Tick(run),
    )..attach();
    await Future<void>.delayed(Duration.zero);
    now = now.add(const Duration(minutes: 14));
    timer.fire();
    expect(requests, 0);
    now = now.add(const Duration(minutes: 2));
    timer.fire();
    await Future<void>.delayed(Duration.zero);
    expect(requests, 1);
    expect(sent.last.time, now.subtract(const Duration(seconds: 3)));

    canRead = false;
    now = now.add(const Duration(minutes: 15));
    timer.fire();
    await Future<void>.delayed(Duration.zero);
    expect(requests, 2);
    expect(sent, [initial, cached, cached]);
    canRead = true;
    now = now.add(const Duration(minutes: 5));
    await feed.onBackgroundHeartbeat();
    expect(requests, 3, reason: 'the native wakeup can drive the feed without its Dart timer');
    expect(sent.last.time, now.subtract(const Duration(seconds: 3)));
    feed.detach();
    changes.dispose();
  });
}

class _Tick implements Timer {
  _Tick(this.run);

  final void Function() run;
  bool cancelled = false;

  void fire() => run();

  @override
  void cancel() => cancelled = true;
  @override
  bool get isActive => !cancelled;
  @override
  int get tick => 0;
}

void _extraMap() {
  testWidgets('an approximate member whose accuracy says the area is wider is drawn that wide', (tester) async {
    final g = await GroupsRig.create(tester);
    g.fake
      ..add('g1', 'Family', who: [member('me', 'Me', me: true), member('j', 'Jake')])
      ..positions['g1'] = [position('j', 'Jake', precision: 'approx', acc: 4000)];
    await g.start(tester);
    g.map.setActive(true);
    await g.settle(tester, ms: 80);
    final area = (g.map.geoJson()['features'] as List).cast<Map>().firstWhere((x) => (x['geometry'] as Map)['type'] == 'Polygon');
    final ring = ((area['geometry'] as Map)['coordinates'] as List).first as List;
    expect(distanceM(43.6, -116.2, (ring[0] as List)[1] as double, (ring[0] as List)[0] as double), closeTo(2000, 40));
    await g.dispose(tester);
  });
}
