// A device with no GPS (Cache on Linux, seen from a browser at desktop width): the group page's "Your location" shows the place the server
// was told it is in, and "Set this device's location" opens a page to pick it on the map or type it.

import 'package:cache/groups/device_location_page.dart';
import 'package:cache/groups/groups_env.dart';
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/sharing/groups_models.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/groups_rig.dart';

void desktop(WidgetTester tester) {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<GroupsRig> open(WidgetTester tester, {bool fixed = true, Future<FixedLocation?> Function(BuildContext, FixedLocation?)? pick, Map<String, Object?>? place, String state = 'sharing'}) async {
  final g = await GroupsRig.create(tester);
  desktop(tester);
  g.fake.add('g1', 'Family', state: state, precision: 'approx', who: [member('me', 'Linux box', me: true), member('iph', 'iPhone')]);
  g.fake.deviceLocation = place;
  await g.start(tester, makeEnv: (c) => GroupsEnv(groups: c, scanner: null, confirmLock: null, ios: false, fixedLocation: fixed, pickSpot: pick));
  await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: GroupPage(env: g.env, groupId: 'g1')));
  await g.settle(tester);
  return g;
}

Finder placeLine(String text) => find.textContaining(text, findRichText: true);

void main() {
  testWidgets('with no place set, the group page offers to set it, and a phone\'s page does not mention it', (tester) async {
    final g = await open(tester);
    expect(find.byKey(const ValueKey('your-location')), findsOneWidget);
    expect(find.text("Set this device's location"), findsOneWidget);
    expect(find.textContaining('nothing is shared with Family until you set where it is'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await g.dispose(tester);

    final phone = await open(tester, fixed: false);
    expect(find.text("Set this device's location"), findsNothing);
    expect(find.byKey(const ValueKey('device-location')), findsNothing);
    expect(phone.fake.calls, isNot(contains('device_location')), reason: 'a phone never asks the server for a fixed place');
    await phone.dispose(tester);
  });

  testWidgets('the set-location page saves typed coordinates and a name, and the group page then shows them with Change', (tester) async {
    final g = await open(tester);
    await tester.tap(find.byKey(const ValueKey('device-location')));
    await g.settle(tester);
    expect(find.byType(DeviceLocationPage), findsOneWidget);
    expect(find.byKey(const ValueKey('device-location-map')), findsNothing, reason: 'no map picker given: coordinates only');
    expect(find.byKey(const ValueKey('device-location-remove')), findsNothing);
    await tester.enterText(find.byKey(const ValueKey('device-location-lat')), '43.615');
    await tester.enterText(find.byKey(const ValueKey('device-location-lon')), '-116.2023');
    await tester.enterText(find.byKey(const ValueKey('device-location-label')), 'Home');
    await tester.tap(find.byKey(const ValueKey('device-location-save')));
    await g.settle(tester);
    expect(g.fake.argsOf['device_location_set']!.last, {'lat': 43.615, 'lon': -116.2023, 'label': 'Home'});
    expect(find.byType(DeviceLocationPage), findsNothing, reason: 'back on the group page');
    expect(placeLine("This device's location: Home · Change"), findsOneWidget);
    expect(find.text("Set this device's location"), findsNothing);
    expect(tester.takeException(), isNull);
    await g.dispose(tester);
  });

  testWidgets('without a name the coordinates are shown; a wrong coordinate says why and saves nothing', (tester) async {
    final g = await open(tester);
    await tester.tap(find.byKey(const ValueKey('device-location')));
    await g.settle(tester);
    await tester.enterText(find.byKey(const ValueKey('device-location-lat')), '91');
    await tester.enterText(find.byKey(const ValueKey('device-location-lon')), '10');
    await tester.tap(find.byKey(const ValueKey('device-location-save')));
    await g.settle(tester);
    expect(find.byKey(const ValueKey('device-location-error')), findsOneWidget);
    expect(g.fake.argsOf['device_location_set'], isNull);
    await tester.enterText(find.byKey(const ValueKey('device-location-lat')), 'north');
    await tester.tap(find.byKey(const ValueKey('device-location-save')));
    await g.settle(tester);
    expect(g.fake.argsOf['device_location_set'], isNull);
    await tester.enterText(find.byKey(const ValueKey('device-location-lat')), '43.6');
    await tester.tap(find.byKey(const ValueKey('device-location-save')));
    await g.settle(tester);
    expect(g.fake.argsOf['device_location_set']!.last, {'lat': 43.6, 'lon': 10.0});
    expect(placeLine("This device's location: 43.60000, 10.00000 · Change"), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('Change opens the page with the place filled in, and Remove location forgets it', (tester) async {
    final g = await open(tester, place: {'lat': 43.5, 'lon': -116.5, 'label': 'Cabin'});
    expect(placeLine("This device's location: Cabin · Change"), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('device-location')));
    await g.settle(tester);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('device-location-lat'))).controller!.text, '43.5');
    expect(tester.widget<TextField>(find.byKey(const ValueKey('device-location-label'))).controller!.text, 'Cabin');
    await tester.tap(find.byKey(const ValueKey('device-location-remove')));
    await g.settle(tester);
    expect(g.fake.calls, contains('device_location_clear'));
    expect(g.fake.deviceLocation, isNull);
    expect(find.text("Set this device's location"), findsOneWidget);
    await g.dispose(tester);
  });

  testWidgets('Choose on the map fills the coordinates (and the name a search found) from the map picker', (tester) async {
    FixedLocation? startedAt;
    final g = await open(tester, pick: (context, start) async {
      startedAt = start;
      return const FixedLocation(lat: 47.6062, lon: -122.3321, label: 'Seattle');
    });
    await tester.tap(find.byKey(const ValueKey('device-location')));
    await g.settle(tester);
    await tester.tap(find.byKey(const ValueKey('device-location-map')));
    await g.settle(tester);
    expect(startedAt, isNull);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('device-location-lat'))).controller!.text, '47.606200');
    expect(tester.widget<TextField>(find.byKey(const ValueKey('device-location-lon'))).controller!.text, '-122.332100');
    expect(tester.widget<TextField>(find.byKey(const ValueKey('device-location-label'))).controller!.text, 'Seattle');
    await tester.tap(find.byKey(const ValueKey('device-location-save')));
    await g.settle(tester);
    expect(g.fake.argsOf['device_location_set']!.last, {'lat': 47.6062, 'lon': -122.3321, 'label': 'Seattle'});
    await g.dispose(tester);
  });

  testWidgets('the server\'s refusal is shown on the page and nothing closes', (tester) async {
    final g = await open(tester);
    await tester.tap(find.byKey(const ValueKey('device-location')));
    await g.settle(tester);
    await tester.enterText(find.byKey(const ValueKey('device-location-lat')), '10');
    await tester.enterText(find.byKey(const ValueKey('device-location-lon')), '10');
    g.fake.refuse['device_location_set'] = 'The name is too long (80 characters at most)';
    await tester.tap(find.byKey(const ValueKey('device-location-save')));
    await g.settle(tester);
    expect(find.text('The name is too long (80 characters at most)'), findsOneWidget);
    expect(find.byType(DeviceLocationPage), findsOneWidget);
    await g.dispose(tester);
  });
}
