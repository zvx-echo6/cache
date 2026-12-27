import 'dart:io';
import 'dart:math' as math;

import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/ui/guidance_panels.dart';
import 'package:cache/nav/ui/place_card.dart';
import 'package:cache/nav/ui/route_panel.dart';
import 'package:cache/nav/ui/travel_rows.dart';
import 'package:cache/nav/ui/search_panel.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/theme.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';

class _NoSource implements PositionSource {
  @override
  Future<LocationPermissionState> permission() async => LocationPermissionState.granted;
  @override
  Future<LocationPermissionState> requestPermission() async => LocationPermissionState.granted;
  @override
  Future<bool> serviceEnabled() async => true;
  @override
  Future<Fix> current() async => fixAt(42.5, -113.8);
  @override
  Stream<Fix> stream() => const Stream.empty();
  @override
  Future<void> openAppSettings() async {}
  @override
  Future<void> openLocationSettings() async {}
}

class TestNav extends NavState {
  TestNav(FakeBackend b, LocationService l)
      : super(
          backend: b,
          location: l,
          speaker: FakeSpeaker(),
          positionSource: FakeNavPosition(),
          fmt: const Fmt(UnitSystem.imperial),
          searchDebounce: const Duration(milliseconds: 1),
          meaningDebounce: const Duration(milliseconds: 2),
        );

  void poke() => notifyListeners();
}

const hospital = MapPlace(
  id: 'place:osm:n4',
  type: 'place',
  name: 'Cassia Regional Hospital',
  kind: 'Hospital',
  category: 'hospital',
  address: '1501 Hiland Ave, Burley, ID',
  lat: 42.5,
  lon: -113.5,
  distanceM: 24600,
  direction: 'E',
  phone: '+1 208 678 4444',
  hours: '24/7',
  summary: 'Cassia Regional Hospital is a critical access hospital in Burley, Idaho.',
  wikipediaTitle: 'Cassia Regional Hospital',
  matched: 'name',
);

/// A panel that rebuilds when the navigation state changes, as it does on the Maps screen.
Widget live(NavState nav, Widget Function() build) => ListenableBuilder(listenable: nav, builder: (_, _) => build());

Widget host(CacheThemeId theme, Widget child, {double scale = 1.0}) => MaterialApp(
      theme: buildTheme(theme),
      home: MediaQuery(
        data: MediaQueryData(size: const Size(360, 700), textScaler: TextScaler.linear(scale)),
        child: Scaffold(body: SafeArea(child: Padding(padding: const EdgeInsets.all(12), child: Align(alignment: Alignment.bottomCenter, child: child)))),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late LocationService location;
  late FakeBackend backend;
  late TestNav nav;
  const fmt = Fmt(UnitSystem.imperial);

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('navui');
    location = LocationService(source: _NoSource(), settingsDirOverride: dir);
    await location.init();
    location.publish(fixAt(42.5, -113.8));
    backend = FakeBackend();
    nav = TestNav(backend, location);
  });

  tearDown(() {
    nav.dispose();
    location.dispose();
    dir.deleteSync(recursive: true);
  });

  test('when the places change, an open search runs again, and a closed one does not', () async {
    nav.onQueryChanged('pharmacy');
    await nav.submitSearch();
    final before = backend.calls.length;
    await nav.placesChanged();
    expect(backend.calls.length, before + 1);
    expect(backend.calls.last, 'search:pharmacy:m');
    nav.closeSearch();
    await nav.placesChanged();
    expect(backend.calls.length, before + 1);
  });

  testWidgets('map results show their source and dispatch the stable card reference', (tester) async {
    final selected = <String?>[];
    final rows = [
      for (final (type, key) in [('entry', 'entry:e1'), ('repeater', 'item:l1/1'),
        ('layer_pin', 'item:y2/1'), ('line', 'item:y2/2'), ('area', 'item:y2/3'), ('street', 'street:s1'), ('member', 'sam')])
        MapPlace(id: key, ref: key, name: type, type: type, kind: '', lat: 42.5, lon: -113.8,
          hidden: type == 'line' || type == 'member', source: type == 'street' ? 'places' : type == 'member' ? 'member' : 'mine',
          detail: type == 'member' ? 'Family · 3 min ago · Approximate area' : 'Sample layer', approximate: type == 'member'),
    ];
    for (final row in rows) {
      backend.onSearch = (q, {near, meaning}) async =>
        MapSearchResponse(query: q, kind: 'text', meaning: 'off', warningCode: 'no_places', results: [row]);
      await tester.pumpWidget(host(CacheThemeId.dark, NavSearchBar(nav: nav, fmt: fmt, onResult: (p) => selected.add(p.ref))));
      await tester.enterText(find.byKey(const ValueKey('map-search-field')), row.name);
      await tester.pumpAndSettle();
      if (row.hidden && !row.isMember) expect(find.text('Sample layer · hidden'), findsOneWidget);
      if (row.isMember) {
        expect(find.text('Group · hidden · Family · 3 min ago · Approximate area'), findsOneWidget);
        expect(find.byTooltip('Directions to member'), findsNothing);
      }
      expect(find.text('No places on this device.'), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('map-result-${row.id}')));
      await tester.pump();
    }
    expect(selected, [for (final row in rows) row.ref]);
  });

  for (final theme in CacheThemeId.values) {
    group('in the ${theme.label} theme', () {
      testWidgets('route preview omits the internal acceptance closure row by default', (tester) async {
        await nav.openDirections(hospital);
        await tester.pumpWidget(host(theme, live(nav, () => RoutePanel(nav: nav, fmt: fmt))));
        expect(find.byKey(const ValueKey('route-start')), findsOneWidget);
        expect(find.text('Start with test closure'), findsNothing);
      });

      testWidgets('search: typing lists names, kinds and distances; tapping a result chooses it', (tester) async {
        backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [
              hospital,
              const MapPlace(id: 'category:pharmacy', type: 'category', name: 'Pharmacy', kind: 'Category', lat: 0, lon: 0),
              const MapPlace(id: 'town:1', type: 'town', name: 'Burley', kind: 'City', address: 'ID', lat: 42.5357, lon: -113.7928),
            ]);
        await tester.pumpWidget(host(theme, NavSearchBar(nav: nav, fmt: fmt)));
        expect(find.text('Search places and pins'), findsOneWidget);
        await tester.enterText(find.byKey(const ValueKey('map-search-field')), 'hosp');
        await tester.pump(const Duration(milliseconds: 20));
        await tester.pump();
        expect(find.text('Cassia Regional Hospital'), findsOneWidget);
        expect(find.textContaining('Hospital · 1501 Hiland Ave'), findsOneWidget);
        expect(find.text('Pharmacy'), findsOneWidget);
        expect(find.text('All nearby'), findsOneWidget);
        expect(find.text('Burley'), findsOneWidget);
        // 24,600 m east of the phone's position
        expect(find.textContaining('15 mi E'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('Cassia Regional Hospital'));
        await tester.pump();
        expect(nav.selected!.id, 'place:osm:n4');
        expect(nav.searchOpen, isFalse);
        expect(find.text('Pharmacy'), findsNothing, reason: 'the list is gone; the field shows the choice');
      });

      testWidgets('a search result opens its route preview directly; a category has no directions action', (tester) async {
        backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [
          hospital, const MapPlace(id: 'category:pharmacy', type: 'category', name: 'Pharmacy', kind: 'Category', lat: 0, lon: 0),
        ]);
        await tester.pumpWidget(host(theme, NavSearchBar(nav: nav, fmt: fmt)));
        await tester.enterText(find.byKey(const ValueKey('map-search-field')), 'hosp');
        await tester.pump(const Duration(milliseconds: 20));
        await tester.pump();
        expect(find.byTooltip('Directions to Pharmacy'), findsNothing);
        await tester.tap(find.byTooltip('Directions to ${hospital.name}'));
        await tester.pump();
        expect(nav.phase, NavPhase.previewing);
        expect(nav.selected?.id, hospital.id);
        expect(nav.searchOpen, isFalse);
      });

      // After a place was chosen the box shows its name. Tapping the box again left the cursor after the name, so what was
      // typed next was added to it (the name, then "b": a search for "Cassia Regional Hospitalb").
      testWidgets('search: entering the box again selects the chosen place\'s name, so typing replaces it', (tester) async {
        backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: [hospital]);
        await tester.pumpWidget(host(theme, NavSearchBar(nav: nav, fmt: fmt)));
        final field = find.byKey(const ValueKey('map-search-field'));
        TextEditingController box() => tester.widget<TextField>(field).controller!;
        // What the keyboard does when a letter is typed: it goes in place of the selection (at the cursor when nothing is selected).
        Future<void> type(String letter) async {
          tester.testTextInput.updateEditingValue(box().value.replaced(box().selection, letter));
          await tester.pump();
        }

        // Words the person typed are theirs: leaving the box and entering it again selects nothing, and typing adds to them.
        await tester.enterText(field, 'hosp');
        await tester.pump(const Duration(milliseconds: 20));
        await tester.pump();
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump();
        await tester.tap(field);
        await tester.pump();
        expect(box().selection.isCollapsed, isTrue, reason: 'typed words were selected');
        box().selection = const TextSelection.collapsed(offset: 4);
        await type('i');
        expect(nav.query, 'hospi');
        await tester.pump(const Duration(milliseconds: 20));
        await tester.pump();

        // A place is chosen: the box shows its name and the search is closed.
        await tester.tap(find.text(hospital.name));
        await tester.pump();
        expect(nav.selected!.id, hospital.id);
        expect(nav.searchOpen, isFalse);
        expect(box().text, hospital.name);
        // Long enough after the last tap that the next one is a tap of its own, not the second of a double tap.
        await tester.pump(const Duration(seconds: 1));

        // The box is entered again: the search opens with the whole name selected, and a letter typed takes its place.
        await tester.tap(field);
        await tester.pump();
        expect(nav.searchOpen, isTrue);
        expect(box().text, hospital.name);
        expect(box().selection, TextSelection(baseOffset: 0, extentOffset: hospital.name.length), reason: 'the chosen place\'s name is not selected');
        await type('b');
        expect(box().text, 'b');
        expect(nav.query, 'b', reason: 'what was typed was added to the chosen place\'s name');
        // the search for it runs
        await tester.pump(const Duration(milliseconds: 20));
        await tester.pump();
        expect(tester.takeException(), isNull);
      });

      testWidgets('search: nothing found, a note about words only, and the clear and back buttons', (tester) async {
        backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'no_embedder', results: const []);
        await tester.pumpWidget(host(theme, NavSearchBar(nav: nav, fmt: fmt)));
        await tester.enterText(find.byKey(const ValueKey('map-search-field')), 'zzz');
        await tester.pump(const Duration(milliseconds: 20));
        await tester.pump();
        expect(find.text('Nothing found for "zzz"'), findsOneWidget);
        // the search by meaning came back on words only (the search model is missing): no line about it here
        await nav.submitSearch();
        await tester.pump();
        expect(find.text('Meaning search needs the search model.'), findsNothing);
        await tester.tap(find.byTooltip('Clear'));
        await tester.pump();
        expect(nav.query, '');
        await tester.tap(find.byTooltip('Close search'));
        await tester.pump();
        expect(nav.searchOpen, isFalse);
      });

      Future<void> searchWith(WidgetTester tester, String code, List<MapPlace> rows, {String query = 'pharmacy'}) async {
        backend.onSearch = (q, {near, meaning}) async =>
            MapSearchResponse(query: q, kind: 'text', meaning: 'used', results: rows, warning: 'free text for older apps', warningCode: code);
        await tester.pumpWidget(host(theme, NavSearchBar(nav: nav, fmt: fmt)));
        await tester.enterText(find.byKey(const ValueKey('map-search-field')), query);
        await tester.pump(const Duration(milliseconds: 20));
        await tester.pump();
      }

      testWidgets('search: no places on the phone replaces "Nothing found" with a way to get a region', (tester) async {
        await searchWith(tester, 'no_places', const []);
        expect(nav.placesState, PlacesState.none);
        expect(find.byKey(const ValueKey('no-places')), findsOneWidget);
        expect(find.text('No places on this device.'), findsOneWidget);
        expect(find.text('Download a region to search places and addresses.'), findsOneWidget);
        expect(find.text('Nothing found for "pharmacy"'), findsNothing);
        expect(find.text('free text for older apps'), findsNothing, reason: 'the 13 px note is only for words-only search');
        expect(tester.takeException(), isNull);
      });

      testWidgets('search: places not downloaded here is one line under the results', (tester) async {
        await searchWith(tester, 'not_here', [hospital]);
        expect(nav.placesState, PlacesState.notHere);
        expect(find.text('Cassia Regional Hospital'), findsOneWidget);
        expect(find.text('No places downloaded here.'), findsOneWidget);
        expect(tester.getTopLeft(find.text('No places downloaded here.')).dy, greaterThan(tester.getTopLeft(find.text('Cassia Regional Hospital')).dy));
        expect(find.text('No places on this device.'), findsNothing);
        expect(tester.takeException(), isNull);
      });

      testWidgets('search: places on their way say so, with a progress bar, not "Nothing found"', (tester) async {
        await searchWith(tester, 'fetching', const []);
        expect(nav.placesState, PlacesState.fetching);
        expect(find.text('Getting places for this area…'), findsOneWidget);
        expect(find.descendant(of: find.byKey(const ValueKey('fetching-places')), matching: find.byType(LinearProgressIndicator)), findsOneWidget);
        expect(find.text('Nothing found for "pharmacy"'), findsNothing);
        // The tiles land: the core says nothing more, and the line goes.
        backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'used', results: const [hospital]);
        await nav.placesChanged();
        await tester.pump();
        expect(nav.placesState, PlacesState.ok);
        expect(find.text('Getting places for this area…'), findsNothing);
        expect(find.text('Cassia Regional Hospital'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('search rows give the distance from where the search was centred, as they were ranked', (tester) async {
        // The map looks at Idaho Falls while the phone is near Burley: the core measured from the map's centre.
        nav.setMapCentre(43.49, -112.03);
        backend.onSearch = (q, {near, meaning}) async => MapSearchResponse(query: q, kind: 'text', meaning: 'off', results: const [
              MapPlace(id: 'place:osm:n9', type: 'place', name: 'Maverik', kind: 'Gas station', address: 'Idaho Falls, ID', lat: 43.50, lon: -112.02, distanceM: 1609, direction: 'NE'),
            ]);
        await tester.pumpWidget(host(theme, NavSearchBar(nav: nav, fmt: fmt)));
        await tester.enterText(find.byKey(const ValueKey('map-search-field')), 'Maverik');
        await tester.pump(const Duration(milliseconds: 20));
        await tester.pump();
        expect(find.text('Maverik'), findsWidgets);
        expect(find.textContaining('1.0 mi NE'), findsOneWidget);
        expect(find.textContaining('113 mi'), findsNothing, reason: 'not the distance from the phone, 113 mi');
        expect(tester.takeException(), isNull);
      });

      testWidgets('place card: details, copy, and the three actions', (tester) async {
        await tester.pumpWidget(host(theme, PlaceCard(nav: nav, place: hospital, fmt: fmt, onClose: () {})));
        expect(find.text('Cassia Regional Hospital'), findsOneWidget);
        expect(find.text('Hospital · 15 mi E'), findsOneWidget);
        expect(find.text('1501 Hiland Ave, Burley, ID'), findsOneWidget);
        expect(find.text('+1 208 678 4444'), findsOneWidget);
        expect(find.text('24/7'), findsOneWidget);
        expect(find.textContaining('critical access hospital'), findsOneWidget);
        expect(find.text('Wikipedia: Cassia Regional Hospital'), findsOneWidget);
        expect(find.text('Directions'), findsOneWidget);
        expect(find.text('Save place'), findsOneWidget);
        expect(find.text('Add to Home'), findsOneWidget);
        final events = <NavEvent>[];
        nav.events.listen(events.add);
        await tester.tap(find.text('Add to Home'));
        await tester.tap(find.text('Save place'));
        await tester.pump();
        await tester.pump();
        expect(events.whereType<AddToHomeRequested>(), hasLength(1));
        expect(backend.saved, hasLength(1));
        expect(tester.takeException(), isNull);
      });

      testWidgets('place card: Remove place updates the card and emits the remove event directly', (tester) async {
        await tester.pumpWidget(host(theme, ListenableBuilder(
          listenable: nav,
          builder: (context, child) => PlaceCard(nav: nav, place: hospital, fmt: fmt, onClose: () {}),
        )));
        final events = <NavEvent>[];
        nav.events.listen(events.add);
        await tester.tap(find.text('Save place'));
        await tester.pump();
        await tester.pump();
        expect(find.text('Remove place'), findsOneWidget);
        expect(find.text('Save place'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('place-remove')));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(backend.deleted, ['k0']);
        expect(events.whereType<PlaceRemoved>().single.key, 'k0');
        expect(find.text('Save place'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('place card: a dropped pin shows its coordinates in every format and copies one on tap', (tester) async {
        final pin = MapPlace.pin(43.6, -116.2, formats: {'decimal': '43.60000, -116.20000', 'dms': '43°36\'0.0"N 116°12\'0.0"W', 'usng': '11T NK 12345 67890', 'plus_code': '85M9G8VC+MM'});
        String? copied;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
          return null;
        });
        await tester.pumpWidget(host(theme, PlaceCard(nav: nav, place: pin, fmt: fmt, onClose: () {})));
        expect(find.text('Dropped pin'), findsOneWidget);
        for (final label in ['Decimal', 'DMS', 'USNG', 'Plus Code']) {
          expect(find.text(label), findsOneWidget);
        }
        expect(find.text('85M9G8VC+MM'), findsOneWidget);
        await tester.tap(find.text('11T NK 12345 67890'));
        await tester.pump();
        expect(copied, '11T NK 12345 67890');
        expect(find.text('Copied'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('place card at the largest text size still fits', (tester) async {
        await tester.pumpWidget(host(theme, PlaceCard(nav: nav, place: hospital, fmt: fmt, onClose: () {}), scale: 1.6));
        expect(tester.takeException(), isNull);
      });

      testWidgets('directions: the way of travel, one ETA line and Start; the routes and the off-road note are in the Routes sheet', (tester) async {
        backend.onRoute = (to, mode, from) async => MapRoute.fromJson({...fakeRouteJson(offroad: true, mode: mode), 'alternatives': [fakeRouteJson(id: 'r2', alt: 1)]});
        await nav.openDirections(hospital);
        await tester.pumpWidget(host(theme, live(nav, () => RoutePanel(nav: nav, fmt: fmt))));
        for (final m in ['Drive', 'Walk', 'Bike', 'ATV']) {
          expect(find.text(m), findsOneWidget);
        }
        // The short panel: one line for the chosen route (its off-road part and its road), not a card for each route.
        expect(find.byKey(const ValueKey('route-card-0')), findsNothing);
        expect(find.byKey(const ValueKey('route-card-1')), findsNothing);
        expect(find.byKey(const ValueKey('offroad-note')), findsNothing);
        expect(find.text('3.8 mi off-road · via Road 0', findRichText: true), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('route-summary')));
        await tester.pumpAndSettle();
        expect(find.text('Routes'), findsOneWidget);
        expect(find.byKey(const ValueKey('route-card-0')), findsOneWidget);
        expect(find.byKey(const ValueKey('route-card-1')), findsOneWidget);
        expect(find.byKey(const ValueKey('offroad-note')), findsOneWidget);
        // The note says "off-road" (a part that follows a trail is off-road too, not "open ground"), then the climb and descent.
        final totals = nav.route!.totals;
        expect(
          tester.widget<Text>(find.byKey(const ValueKey('offroad-note'))).data,
          'Part of this route is off-road: ${fmt.distance(totals.offroadM)}, shown dashed. Climb ${fmt.height(totals.ascentM)}, descent ${fmt.height(totals.descentM)}.',
        );
        expect(fmt.distance(totals.offroadM), '3.8 mi');
        expect(find.textContaining('no road'), findsNothing);
        expect(find.textContaining('open ground'), findsNothing);
        expect(find.text('Start'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('route-card-1')));
        await tester.pump();
        expect(nav.routeIndex, 1);
        // the second (road only) route has no off-road note
        expect(find.byKey(const ValueKey('offroad-note')), findsNothing);
        // Close the sheet: a tap outside it.
        await tester.tapAt(const Offset(20, 20));
        await tester.pumpAndSettle();
        expect(find.text('Routes'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('mode-walk')));
        await tester.pump();
        expect(nav.mode, 'walk');
        expect(tester.takeException(), isNull);
      });

      testWidgets('directions: a drive that goes on foot past the road end says how far, in the person\'s units', (tester) async {
        Map<String, dynamic> withFoot(String mode) {
          final j = fakeRouteJson(offroad: true, mode: mode);
          (j['totals'] as Map<String, dynamic>)['foot_m'] = 6759.0; // 4.2 mi
          return j;
        }

        backend.onRoute = (to, mode, from) async => MapRoute.fromJson(withFoot(mode));
        await nav.openDirections(hospital);
        await tester.pumpWidget(host(theme, live(nav, () => RoutePanel(nav: nav, fmt: fmt))));
        await tester.tap(find.byKey(const ValueKey('route-summary')));
        await tester.pumpAndSettle();
        final totals = nav.route!.totals;
        expect(totals.footM, 6759.0);
        expect(
          tester.widget<Text>(find.byKey(const ValueKey('offroad-note'))).data,
          'Part of this route is off-road: ${fmt.distance(totals.offroadM)}, shown dashed. 4.2 mi on foot. Climb ${fmt.height(totals.ascentM)}, descent ${fmt.height(totals.descentM)}.',
        );
        // metric phones read it in kilometres
        expect(const Fmt(UnitSystem.metric).distance(totals.footM), '6.8 km');
        expect(tester.takeException(), isNull);
      });

      testWidgets('directions: a drive says how much is unpaved road and how much is track that may need 4WD or high clearance, in the person\'s units, and has no button', (tester) async {
        Map<String, dynamic> advisories(String mode, {double? hov3}) {
          final j = fakeRouteJson(mode: mode);
          (j['totals'] as Map<String, dynamic>)['unpaved_m'] = 4989.0; // 3.1 mi
          if (hov3 != null) (j['totals'] as Map<String, dynamic>)['hov3_m'] = hov3; // 1609.344 m = 1 mi
          return j;
        }

        // unpaved road only (no marker, or no 4WD track on the way): the one line
        backend.onRoute = (to, mode, from) async => MapRoute.fromJson(advisories(mode));
        await nav.openDirections(hospital);
        await tester.pumpWidget(host(theme, live(nav, () => RoutePanel(nav: nav, fmt: fmt))));
        await tester.tap(find.byKey(const ValueKey('route-summary')));
        await tester.pumpAndSettle();
        expect(nav.route!.totals.unpavedM, 4989.0);
        expect(nav.route!.totals.hov3M, 0.0);
        expect(tester.widget<Text>(find.byKey(const ValueKey('offroad-note'))).data, 'Includes ${fmt.distance(4989.0)} of unpaved road.');
        expect(fmt.distance(4989.0), '3.1 mi');

        // both lines, in the same note; metres from the core, miles for this person
        backend.onRoute = (to, mode, from) async => MapRoute.fromJson(advisories(mode, hov3: 2414.0));
        await nav.openDirections(hospital);
        await tester.pumpAndSettle();
        expect(nav.route!.totals.hov3M, 2414.0);
        expect(
          tester.widget<Text>(find.byKey(const ValueKey('offroad-note'))).data,
          'Includes ${fmt.distance(4989.0)} of unpaved road. Includes ${fmt.distance(2414.0)} of track that may need 4WD or high clearance.',
        );
        expect(fmt.distance(2414.0), '1.5 mi');
        // no warning, no button: the route is never cut or refused for a track
        expect(nav.route!.warnings, isEmpty);
        expect(find.byType(OutlinedButton), findsNothing);
        expect(tester.takeException(), isNull);
      });

      testWidgets('directions: off-road, on foot, by dirt bike, quad or side-by-side, with the land access', (tester) async {
        backend.onRoute = (to, mode, from) async => MapRoute.fromJson(fakeRouteJson(offroad: true, mode: mode));
        await nav.openDirections(hospital);
        await tester.pumpWidget(host(theme, live(nav, () => RoutePanel(nav: nav, fmt: fmt))));
        // Drive: no land rules to choose
        expect(find.byKey(const ValueKey('land-pragmatic')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('mode-atv')));
        await tester.pump();
        expect(nav.mode, 'offroad_4w');
        for (final t in ['Quad', 'Side-by-side', 'Standard', 'Emergency']) {
          expect(find.text(t), findsOneWidget);
        }
        expect(find.byKey(const ValueKey('land-emergency-warning')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('opt-offroad_sxs')));
        await tester.pump();
        expect(nav.mode, 'offroad_sxs');
        await tester.tap(find.byKey(const ValueKey('land-emergency')));
        await tester.pump();
        expect(nav.landAccess, 'emergency');
        expect(find.byKey(const ValueKey('land-emergency-warning')), findsOneWidget);
        expect(find.text(TravelChoicesView.emergencyWarning), findsOneWidget);
        // back to drive: the land rules go away; ATV comes back to the side-by-side
        await tester.tap(find.byKey(const ValueKey('mode-drive')));
        await tester.pump();
        expect(find.byKey(const ValueKey('land-pragmatic')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('mode-atv')));
        await tester.pump();
        expect(nav.mode, 'offroad_sxs');
        expect(tester.takeException(), isNull);
      });

      testWidgets('directions: off-road with no off-road data offers Walk and Drive, which switch the mode', (tester) async {
        backend.onRoute = (to, mode, from) async => mode.startsWith('offroad')
            ? MapRoute.fromJson({'ok': false, 'route_id': 'x', 'mode': mode, 'errors': [{'code': 'not_set_up', 'message': 'no data'}]})
            : MapRoute.fromJson(fakeRouteJson(mode: mode));
        await nav.openDirections(hospital);
        await nav.setMode('offroad_foot');
        await tester.pumpWidget(host(theme, live(nav, () => RoutePanel(nav: nav, fmt: fmt))));
        expect(find.text('Off-road needs off-road data for this area'), findsOneWidget);
        expect(find.byKey(const ValueKey('offroad-instead-walk')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('offroad-instead-walk')));
        await tester.pumpAndSettle();
        expect(nav.mode, 'walk');
        expect(find.byKey(const ValueKey('offroad-instead-walk')), findsNothing);
        await nav.setMode('offroad_foot');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('offroad-instead-drive')));
        await tester.pumpAndSettle();
        expect(nav.mode, 'drive');
        expect(tester.takeException(), isNull);
      });

      testWidgets('directions: off-road at the largest text size still fits', (tester) async {
        backend.onRoute = (to, mode, from) async => MapRoute.fromJson(fakeRouteJson(offroad: true, mode: mode));
        await nav.openDirections(hospital);
        await nav.setMode('offroad_sxs');
        await nav.setLandAccess('emergency');
        await tester.pumpWidget(host(theme, live(nav, () => RoutePanel(nav: nav, fmt: fmt)), scale: 1.6));
        expect(find.byKey(const ValueKey('land-emergency-warning')), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('directions: a bar beside the choices shows while there is more of them than fits, and only then', (tester) async {
        // A phone's width; the panel may take only 190 points, so the off-road choices (three rows) are more than its room holds.
        tester.view.physicalSize = const Size(360, 700);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final color = routeChoicesBarColor(cacheTokens[theme]!).toARGB32();
        bool bar(Symbol method, List<dynamic> args) => method == #drawRRect && args.length == 2 && args[1] is Paint && (args[1] as Paint).color.toARGB32() == color;
        backend.onRoute = (to, mode, from) async => MapRoute.fromJson(fakeRouteJson(offroad: mode.startsWith('offroad'), mode: mode));
        await nav.openDirections(hospital);
        await tester.pumpWidget(host(theme, live(nav, () => RoutePanel(nav: nav, fmt: fmt, maxHeight: 190))));
        Future<void> settle() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump(const Duration(milliseconds: 400));
        }

        final choices = find.byKey(const ValueKey('route-choices-bar'));
        ScrollPosition position() => Scrollable.of(tester.element(find.byKey(const ValueKey('mode-drive')))).position;
        // Drive, one route: everything fits, and no bar is drawn.
        await settle();
        expect(position().maxScrollExtent, 0);
        expect(choices, isNot(paints..something(bar)));
        // Off-road: its choices are more than half the window holds.
        await nav.setMode('offroad_foot');
        await settle();
        expect(position().maxScrollExtent, greaterThan(0));
        expect(choices, paints..something(bar));
        // Back to what fits: the bar goes.
        await nav.setMode('drive');
        await settle();
        expect(position().maxScrollExtent, 0);
        expect(choices, isNot(paints..something(bar)));
        expect(tester.takeException(), isNull);
      });

      testWidgets('directions: finding the way, and an error with Start switched off', (tester) async {
        nav.routing = true;
        await tester.pumpWidget(host(theme, live(nav, () => RoutePanel(nav: nav, fmt: fmt))));
        expect(find.text('Finding the way'), findsOneWidget);
        expect(tester.widget<FilledButton>(find.byKey(const ValueKey('route-start'))).onPressed, isNull);
        nav.routing = false;
        nav.routeError = 'No way found between these places';
        nav.poke();
        await tester.pump();
        expect(find.text('No way found between these places'), findsOneWidget);
        expect(tester.widget<FilledButton>(find.byKey(const ValueKey('route-start'))).onPressed, isNull);
      });

      testWidgets('guidance: the next turn with its distance, the one after, and the totals', (tester) async {
        final route = fakeRouteJson();
        await _startGuiding(nav, backend, route);
        nav.progress = MapProgress.fromJson(fakeProgressJson(route, 0.3));
        nav.poke();
        await tester.pumpWidget(host(theme, live(nav, () => Column(mainAxisSize: MainAxisSize.min, children: [GuidanceBanner(nav: nav, fmt: fmt), const SizedBox(height: 8), GuidanceBar(nav: nav, fmt: fmt)]))));
        expect(find.byKey(const ValueKey('banner-distance')), findsOneWidget);
        expect(find.textContaining('· Turn left onto Road 1'), findsOneWidget);
        expect(find.textContaining('Then turn right onto Road 2'), findsOneWidget);
        expect(find.byIcon(Icons.turn_left), findsOneWidget);
        expect(find.text('left'), findsOneWidget);
        expect(find.text('to go'), findsOneWidget);
        expect(find.text('arrive'), findsOneWidget);
        expect(find.text('End'), findsOneWidget);
        expect(find.byTooltip('Turn the voice off'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('guidance-voice')));
        await tester.pump();
        expect(find.byTooltip('Turn the voice on'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('guidance banner: a street with a name and a route number shows the name first, the number after it', (tester) async {
        final route = namedRoadsRouteJson();
        await _startGuiding(nav, backend, route);
        nav.progress = MapProgress.fromJson(fakeProgressJson(route, 0.3));
        nav.poke();
        await tester.pumpWidget(host(theme, live(nav, () => GuidanceBanner(nav: nav, fmt: fmt))));
        final spans = (tester.widget<Text>(find.byKey(const ValueKey('banner-distance'))).textSpan! as TextSpan).children!.cast<TextSpan>();
        expect(spans.last.text, ' · Turn left onto Lakeside Boulevard (US 99 Bus)');
        // A highway with only a number keeps the number.
        expect(tester.widget<Text>(find.byKey(const ValueKey('banner-then'))).data, 'Then turn right onto SH 99');
        expect(tester.takeException(), isNull);
      });

      for (final scale in [1.0, 1.5, 2.0]) {
        testWidgets('guidance banner at text size ${scale}x: the turn, how far and the street on one line, then the next turn', (tester) async {
          final route = fakeRouteJson();
          await _startGuiding(nav, backend, route);
          nav.progress = MapProgress.fromJson(fakeProgressJson(route, 0.3));
          nav.poke();
          await tester.pumpWidget(host(theme, live(nav, () => GuidanceBanner(nav: nav, fmt: fmt)), scale: scale));
          expect(tester.takeException(), isNull);
          expect(find.byIcon(Icons.turn_left), findsOneWidget);
          final line = find.byKey(const ValueKey('banner-distance'));
          final then = find.byKey(const ValueKey('banner-then'));
          expect(line, findsOneWidget);
          // "0.4 mi · Turn left onto Road 1": how far in bold, the turn in regular, on one line (two for a long street name).
          final rich = tester.widget<Text>(line);
          final spans = (rich.textSpan! as TextSpan).children!.cast<TextSpan>();
          expect(spans.first.style!.fontWeight, FontWeight.w800);
          expect(spans.last.text, ' · Turn left onto Road 1');
          expect(spans.last.style!.fontWeight, FontWeight.w400);
          expect(rich.maxLines, 2);
          // The next turn: smaller, one line, cut with an ellipsis.
          final next = tester.widget<Text>(then);
          expect(next.data, startsWith('Then turn right onto Road 2'));
          expect(next.maxLines, 1);
          expect(next.overflow, TextOverflow.ellipsis);
          expect(next.style!.fontSize, lessThan(spans.last.style!.fontSize!));
          // The phone's text size is respected, not capped: the lines grow with it.
          expect(tester.getSize(line).height, greaterThanOrEqualTo(22 * 1.15 * scale - 1));
          expect(tester.getSize(then).height, greaterThanOrEqualTo(13 * 1.2 * scale - 1));
          final banner = tester.getRect(find.byKey(const ValueKey('guidance-banner')));
          // At the usual text size it is about 40-45% lower than the two-line banner it replaced (about 100 pt).
          if (scale == 1.0) expect(banner.height, lessThanOrEqualTo(62));
          // Inside the window, nothing cut off at the sides.
          expect(banner.left, greaterThanOrEqualTo(0));
          expect(banner.right, lessThanOrEqualTo(tester.getSize(find.byType(Scaffold)).width));
          for (final f in [line, then, find.byIcon(Icons.turn_left)]) {
            expect(banner.contains(tester.getRect(f).center), isTrue);
          }
          // Readable in sunlight: solid surface, and the line in the theme's main text colour.
          final k = Theme.of(tester.element(line)).extension<CacheTokens>()!;
          final box = tester.widget<Container>(find.byKey(const ValueKey('guidance-banner'))).decoration as BoxDecoration;
          expect(box.color, k.surface);
          expect(box.color!.a, 1.0);
          expect(rich.style!.color, k.text);
          double contrast(Color a, Color b) {
            final (x, y) = (a.computeLuminance(), b.computeLuminance());
            return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
          }

          expect(contrast(k.text, k.surface), greaterThanOrEqualTo(4.5));
        });
      }

      testWidgets('guidance banner: a long street name wraps to a second line, never a third', (tester) async {
        final route = fakeRouteJson();
        await _startGuiding(nav, backend, route);
        final json = fakeProgressJson(route, 0.3);
        (json['next'] as Map)['instruction'] = 'Turn left onto the Old Oregon Trail Highway Frontage Road toward Twin Falls Regional Airport.';
        nav.progress = MapProgress.fromJson(json);
        nav.poke();
        await tester.pumpWidget(host(theme, live(nav, () => SizedBox(width: 340, child: GuidanceBanner(nav: nav, fmt: fmt)))));
        expect(tester.takeException(), isNull);
        final line = find.byKey(const ValueKey('banner-distance'));
        expect(tester.getSize(line).height, greaterThan(22 * 1.15 + 1));
        expect(tester.getSize(line).height, lessThanOrEqualTo(2 * 22 * 1.15 + 1));
      });

      testWidgets('guidance: on open ground it shows the bearing, how far, and the climb', (tester) async {
        final route = fakeRouteJson(offroad: true);
        await _startGuiding(nav, backend, route);
        nav.progress = MapProgress.fromJson(fakeProgressJson(route, 0.85));
        nav.poke();
        await tester.pumpWidget(host(theme, live(nav, () => GuidanceBanner(nav: nav, fmt: fmt))));
        expect(find.byKey(const ValueKey('banner-offroad')), findsOneWidget);
        expect(find.textContaining('· Head E · 87°'), findsOneWidget);
        expect(find.textContaining('Climb'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('guidance: waiting for a fix, rerouting, and arrival', (tester) async {
        final route = fakeRouteJson();
        await _startGuiding(nav, backend, route);
        await tester.pumpWidget(host(theme, live(nav, () => GuidanceBanner(nav: nav, fmt: fmt))));
        expect(find.textContaining('Getting your position'), findsOneWidget);
        nav.rerouting = true;
        nav.poke();
        await tester.pump();
        expect(find.textContaining('Rerouting'), findsOneWidget);
        nav.rerouting = false;
        nav.arrived = true;
        nav.poke();
        await tester.pump();
        expect(find.textContaining('You have arrived'), findsOneWidget);
        await tester.pumpWidget(host(theme, live(nav, () => GuidanceBar(nav: nav, fmt: fmt))));
        expect(find.text('Done'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('guidance at the largest text size still fits on a narrow screen', (tester) async {
        final route = fakeRouteJson();
        await _startGuiding(nav, backend, route);
        nav.progress = MapProgress.fromJson(fakeProgressJson(route, 0.3));
        nav.poke();
        await tester.pumpWidget(host(theme, live(nav, () => Column(mainAxisSize: MainAxisSize.min, children: [GuidanceBanner(nav: nav, fmt: fmt), const SizedBox(height: 8), GuidanceBar(nav: nav, fmt: fmt)])), scale: 1.4));
        expect(tester.takeException(), isNull);
      });
    });
  }

  // Link audit, batch 2: a route error that names missing data has the button that gets it.
  testWidgets('outside the downloaded maps: Download this area; no off-road data: Add off-road data, with Walk and Drive', (tester) async {
    const theme = CacheThemeId.dark;
    var area = 0, offroad = 0;
    Widget panel({bool buttons = true}) => host(
        theme,
        live(nav, () => RoutePanel(nav: nav, fmt: fmt, onDownloadArea: buttons ? () => area++ : null, onAddOffroad: buttons ? () => offroad++ : null)));
    backend.onRoute = (to, mode, from) async => MapRoute.fromJson({'ok': false, 'route_id': 'x', 'mode': mode, 'errors': [{'code': 'out_of_coverage', 'message': 'outside'}]});
    await nav.openDirections(hospital);
    expect(nav.outsideMaps, isTrue);
    expect(nav.offroadDataMissing, isFalse);
    expect(nav.routeEnds.first, hospital.point, reason: 'where to is looked at first');
    await tester.pumpWidget(panel());
    expect(find.text('One of these places is outside the downloaded maps'), findsOneWidget);
    expect(find.text('Download this area'), findsOneWidget);
    expect(find.byKey(const ValueKey('route-add-offroad')), findsNothing);
    await tester.ensureVisible(find.byKey(const ValueKey('route-download-area')));
    await tester.tap(find.byKey(const ValueKey('route-download-area')));
    expect(area, 1);
    // With nowhere to download from (no regions), no button.
    await tester.pumpWidget(panel(buttons: false));
    expect(find.byKey(const ValueKey('route-download-area')), findsNothing);
    // Off-road with no off-road data for the area.
    backend.onRoute = (to, mode, from) async => MapRoute.fromJson({'ok': false, 'route_id': 'x', 'mode': mode, 'errors': [{'code': 'not_set_up', 'message': 'no data'}]});
    await nav.setMode('offroad_foot');
    await tester.pumpWidget(panel());
    await tester.pump();
    expect(nav.outsideMaps, isFalse);
    expect(find.text('Off-road needs off-road data for this area'), findsOneWidget);
    expect(find.byKey(const ValueKey('route-download-area')), findsNothing);
    expect(find.text('Add off-road data'), findsOneWidget);
    expect(find.byKey(const ValueKey('offroad-instead-walk')), findsOneWidget, reason: 'the road modes are still offered');
    await tester.ensureVisible(find.byKey(const ValueKey('route-add-offroad')));
    await tester.tap(find.byKey(const ValueKey('route-add-offroad')));
    expect(offroad, 1);
    expect(area, 1);
    expect(tester.takeException(), isNull);
  });
}

Future<void> _startGuiding(TestNav nav, FakeBackend backend, Map<String, dynamic> route) async {
  backend.onRoute = (to, mode, from) async => MapRoute.fromJson(route);
  backend.onProgress = (r, lat, lon) async => MapProgress.fromJson(fakeProgressJson(route, 0.0));
  await nav.openDirections(hospital);
  await nav.start();
  // no fix has come from the position service yet
  nav.progress = null;
}
