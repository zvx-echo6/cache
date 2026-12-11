
import 'package:cache/groups/group_place_events.dart';
import 'package:cache/groups/group_place_notices.dart';
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/groups/groups_env.dart';
import 'package:cache/sharing/groups_models.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';

GroupPlaceEvent _ev({
  PlaceEventKind kind = PlaceEventKind.arrived,
  String name = 'Pixel',
  String? town = 'Sioux Falls',
  String? region = 'SD',
  bool near = false,
  String? place,
  DateTime? until,
  bool closed = false,
  GroupPrecision precision = GroupPrecision.exact,
  double radiusM = 0,
}) =>
    GroupPlaceEvent(
      id: '0123456789abcdef',
      group: 'g1',
      seq: 1,
      mine: false,
      kind: kind,
      dev: 'dev',
      name: name,
      at: DateTime(2026, 12, 11, 14, 5),
      until: until,
      closed: closed,
      town: town,
      region: region,
      near: near,
      place: place,
      lat: 43.55,
      lon: -96.73,
      precision: precision,
      radiusM: radiusM,
    );

Map<String, Object?> _wire({String id = 'e1', String kind = 'arrived', String group = 'g1', bool mine = false, String name = 'Pixel'}) => {
  'id': id,
  'kind': kind,
  'dev': 'dev',
  'name': name,
  'group': group,
  't': 1797000000,
  'town': 'Sioux Falls',
  'region': 'SD',
  'near': false,
  'lat': 43.55,
  'lon': -96.73,
  'precision': 'exact',
  'radius_m': 0,
  'mine': mine,
};

class _Sink implements GroupPlaceSink {
  final List<({String id, String title, String body})> shown = [];

  @override
  Future<bool> show({required String id, required String title, required String body}) async {
    shown.add((id: id, title: title, body: body));
    return true;
  }
}

Future<void> _heard(WidgetTester tester, GroupsRig g, Map<String, Object?> e) async {
  g.fake.addPlaceEvent(e);
  await tester.runAsync(g.groups.refresh);
  await g.settle(tester);
}

void main() {
  group('the words of an event', () {
    test('an arrival and a landing name the town with its state, and "near" when the town is only the nearest', () {
      expect(placeEventText(_ev()), 'Pixel arrived in Sioux Falls, SD');
      expect(placeEventText(_ev(kind: PlaceEventKind.landed, town: 'Boise', region: 'ID')), 'Pixel landed in Boise, ID');
      expect(placeEventText(_ev(near: true, town: 'Burley', region: 'ID')), 'Pixel arrived near Burley, ID');
      expect(placeEventText(_ev(region: null)), 'Pixel arrived in Sioux Falls');
      expect(placeEventText(_ev(name: '')), 'A device arrived in Sioux Falls, SD');
      expect(placeEventText(_ev(town: null)), 'Pixel arrived');
    });

    test('a stop says where and since when, with how long while it lasts, and how long once it is over', () {
      String clock(DateTime t) => '2:05 PM';
      final at = DateTime(2026, 12, 11, 14, 5);
      final open = _ev(kind: PlaceEventKind.stop, place: '1414 Overland Avenue, Burley', until: at.add(const Duration(minutes: 80)));
      expect(placeEventText(open, clock: clock), 'Pixel at 1414 Overland Avenue, Burley · since 2:05 PM (1 h 20 min)');
      final closed = _ev(kind: PlaceEventKind.stop, place: 'a stop in Twin Falls', until: at.add(const Duration(hours: 2)), closed: true, precision: GroupPrecision.approx);
      expect(placeEventText(closed, clock: clock), 'Pixel at a stop in Twin Falls · left after 2 h');
      expect(placeEventText(_ev(kind: PlaceEventKind.stop, place: 'a stop'), clock: clock), 'Pixel at a stop · since 2:05 PM');
    });

    test('durations read in hours and minutes', () {
      expect([for (final m in [0, 45, 60, 61, 125, 600]) placeDurationText(Duration(minutes: m))], ['0 min', '45 min', '1 h', '1 h 1 min', '2 h 5 min', '10 h']);
    });

    test('an event from the engine is read, and one without a place is not an event', () {
      final e = GroupPlaceEvent.tryParse({..._wire(kind: 'stop'), 'until': 1797003600, 'closed': true, 'place': 'a stop in Twin Falls', 'precision': 'approx', 'radius_m': 806.0, 'seq': 7})!;
      expect((e.kind, e.closed, e.place, e.precision, e.radiusM, e.seq, e.lasted), (PlaceEventKind.stop, true, 'a stop in Twin Falls', GroupPrecision.approx, 806.0, 7, const Duration(hours: 1)));
      expect(GroupPlaceEvent.tryParse({'id': 'x'}), isNull);
      expect(GroupPlaceEvent.tryParse('nope'), isNull);
    });
  });

  group('where tapping an event goes on the map', () {
    test('an exact member is a pin, an approximate member an area around its cell centre', () {
      final pin = placeEventMapTarget(_ev());
      expect((pin.point?.lat, pin.point?.lon, pin.area), (43.55, -96.73, null));
      final area = placeEventMapTarget(_ev(precision: GroupPrecision.approx, radiusM: 806)).area!;
      expect(placeEventMapTarget(_ev(precision: GroupPrecision.approx, radiusM: 806)).point, isNull);
      expect((area.centerLat - 43.55).abs() < 1e-9 && (area.centerLon + 96.73).abs() < 1e-9, isTrue);
      // about 806 m each way: 0.0072 degrees of latitude
      expect(area.north - area.south, closeTo(2 * 806 / 111320, 1e-6));
      expect(area.east - area.west, greaterThan(area.north - area.south));
    });
  });

  group('notifications', () {
    testWidgets('an arrival or a landing in a group notifies with the group as the title; a stop and your own events do not', (tester) async {
      final g = await GroupsRig.create(tester);
      g.fake.add('g1', 'Family');
      await g.start(tester);
      final sink = _Sink();
      final n = GroupPlaceNotices(groups: g.groups, sink: sink);
      await tester.runAsync(n.check);
      await _heard(tester, g, _wire(id: 'a1'));
      await _heard(tester, g, _wire(id: 'l1', kind: 'landed', name: 'Mia\'s phone'));
      await _heard(tester, g, {..._wire(id: 's1', kind: 'stop'), 'place': 'a stop'});
      await _heard(tester, g, _wire(id: 'm1', mine: true));
      expect([for (final s in sink.shown) (s.id, s.title, s.body)], [('a1', 'Family', 'Pixel arrived in Sioux Falls, SD'), ('l1', 'Family', 'Mia\'s phone landed in Sioux Falls, SD')]);
      n.dispose();
      await g.dispose(tester);
    });

    testWidgets('the same event is told once, and what was there before the app looked is not told at all', (tester) async {
      final g = await GroupsRig.create(tester);
      g.fake.add('g1', 'Family');
      g.fake.addPlaceEvent(_wire(id: 'old'));
      await g.start(tester);
      final sink = _Sink();
      final n = GroupPlaceNotices(groups: g.groups, sink: sink);
      await tester.runAsync(n.check);
      await _heard(tester, g, _wire(id: 'new'));
      g.fake.bump();
      await tester.runAsync(g.groups.refresh);
      await g.settle(tester);
      expect(sink.shown.map((s) => s.id), ['new']);
      n.dispose();
      await g.dispose(tester);
    });

    testWidgets('a group whose Arrival notifications switch is off gets none, and the other group still does', (tester) async {
      final g = await GroupsRig.create(tester);
      g.fake
        ..add('g1', 'Family')
        ..add('g2', 'Hikers');
      g.fake.arrivalNotices['g1'] = false;
      await g.start(tester);
      final sink = _Sink();
      final n = GroupPlaceNotices(groups: g.groups, sink: sink);
      await tester.runAsync(n.check);
      await _heard(tester, g, _wire(id: 'a1', group: 'g1'));
      await _heard(tester, g, _wire(id: 'a2', group: 'g2'));
      expect([for (final s in sink.shown) (s.id, s.title)], [('a2', 'Hikers')]);
      n.dispose();
      await g.dispose(tester);
    });
  });

  group('the Arrival notifications switch in the group settings', () {
    Future<void> show(WidgetTester tester, GroupsRig g) async {
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: GroupPage(env: g.env, groupId: 'g1')));
      await g.settle(tester);
    }

    testWidgets('it is on by default, turning it off is kept for that group, and the engine is told', (tester) async {
      final g = await GroupsRig.create(tester);
      g.fake.add('g1', 'Family');
      await g.start(tester);
      await show(tester, g);
      final row = find.byKey(const ValueKey('arrival-notices'));
      await tester.ensureVisible(row);
      expect(find.text('Arrival notifications'), findsOneWidget);
      expect(tester.widget<Switch>(find.descendant(of: row, matching: find.byType(Switch))).value, isTrue);
      await tester.tap(row);
      await g.settle(tester);
      expect(tester.widget<Switch>(find.descendant(of: row, matching: find.byType(Switch))).value, isFalse);
      expect(g.fake.argsOf['group_place_settings']!.last, {'group': 'g1', 'arrival_notices': false});
      expect(g.fake.arrivalNotices['g1'], isFalse);
      // opened again: it reads what is kept
      await tester.pumpWidget(const SizedBox.shrink());
      await show(tester, g);
      expect(tester.widget<Switch>(find.descendant(of: find.byKey(const ValueKey('arrival-notices')), matching: find.byType(Switch))).value, isFalse);
      await g.dispose(tester);
    });
  });

  group('place events in the group Activity list', () {
    Map<String, Object?> row(int n, String id, Map<String, Object?> extra) => activityRow(n, 'place', {
      'id': 'dev/$id',
      'kind': 'stop',
      'dev': 'dev',
      'name': 'Pixel',
      't': 1797000000,
      'town': 'Burley',
      'region': 'ID',
      'lat': 42.5,
      'lon': -113.8,
      'precision': 'exact',
      'radius_m': 0,
      'self': false,
      ...extra,
    });

    testWidgets('a stop is one row that says where it stands, and a tap opens its map target', (tester) async {
      final opened = <GroupPlaceEvent>[];
      final g = await GroupsRig.create(tester);
      g.fake.add('g1', 'Family');
      g.fake.activity.addAll([
        activityRow(1, 'joined', {'name': 'Tim'}),
        row(2, 's1', {'place': '1414 Overland Avenue, Burley', 'until': 1797003600, 'closed': true, 'stopped': true}),
        row(3, 's2', {'kind': 'arrived', 'precision': 'approx', 'radius_m': 806.0}),
      ]);
      await g.start(tester, makeEnv: (groups) => GroupsEnv(groups: groups, ios: false, openPlace: opened.add));
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: GroupPage(env: g.env, groupId: 'g1')));
      await g.settle(tester);
      final act = find.byKey(const ValueKey('group-activity'));
      await tester.ensureVisible(act);
      await tester.tap(act);
      await g.settle(tester);
      expect(find.text('Pixel at 1414 Overland Avenue, Burley · stopped sharing'), findsOneWidget);
      expect(find.text('Pixel arrived in Burley, ID'), findsOneWidget);
      expect(find.text('Tim joined'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('activity-3')));
      await g.settle(tester);
      expect(opened.map((e) => (e.kind, e.precision, e.radiusM)), [(PlaceEventKind.arrived, GroupPrecision.approx, 806.0)]);
      await g.dispose(tester);
    });

    test('an entry of another kind is not a place, and a closed stop reads as stopped sharing only when it was', () {
      expect(placeEventOf(ActivityEntry.fromJson(activityRow(1, 'joined', {'name': 'Tim'}))), isNull);
      final stopped = placeEventOf(ActivityEntry.fromJson(row(2, 's1', {'place': 'a stop', 'until': 1797003600, 'closed': true, 'stopped': true})))!;
      final left = placeEventOf(ActivityEntry.fromJson(row(3, 's1', {'place': 'a stop', 'until': 1797003600, 'closed': true})))!;
      expect(placeEventText(stopped), 'Pixel at a stop · stopped sharing');
      expect(placeEventText(left), 'Pixel at a stop · left after 1 h');
    });
  });
}
