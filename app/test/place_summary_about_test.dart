import 'dart:io';

import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/ui/place_card.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/theme.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/material.dart';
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


const _s1 = 'Shoshone Falls is a waterfall on the Snake River in Idaho, near Twin Falls, and is known as the Niagara of the West.';
const _s2 = ' The falls are 212 feet high, taller than Niagara Falls, and are a popular place to visit in spring runoff.';
const _s3 = ' A park surrounds the overlook and has a boat ramp, picnic tables and trails along the canyon rim.';

MapPlace _place({String? about, String? summary}) => MapPlace(
      id: 'place:osm:w1', type: 'place', name: 'Shoshone Falls', kind: 'Waterfall', address: 'Twin Falls, ID', lat: 42.6, lon: -114.4, matched: 'name',
      summary: summary, about: about,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late LocationService location;
  late NavState nav;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('place-summary');
    location = LocationService(source: _NoSource(), settingsDirOverride: dir);
    await location.init();
    location.publish(fixAt(42.5, -113.8));
    nav = NavState(backend: FakeBackend(), location: location, speaker: FakeSpeaker(), positionSource: FakeNavPosition(), fmt: const Fmt(UnitSystem.imperial));
  });
  tearDown(() {
    nav.dispose();
    location.dispose();
    dir.deleteSync(recursive: true);
  });

  Future<void> show(WidgetTester tester, MapPlace p) async {
    tester.view.physicalSize = const Size(412, 915) * 2.625;
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.light),
      home: Scaffold(body: Align(alignment: Alignment.bottomCenter, child: PlaceCard(nav: nav, place: p, fmt: const Fmt(UnitSystem.imperial), onClose: () {}))),
    ));
  }

  Text summaryText(WidgetTester tester) => tester.widget<Text>(find.byKey(const ValueKey('place-card-summary')));
  final toggle = find.byKey(const ValueKey('place-card-summary-toggle'));

  testWidgets('the model cut is shown instead of the summary, clamped to three lines with More', (tester) async {
    const about = _s1 + _s2 + _s3;
    await show(tester, _place(about: about, summary: '$about A much longer rest of the article that the card does not show.'));
    expect(summaryText(tester).data, about);
    expect(summaryText(tester).maxLines, 3);
    expect(find.text('More'), findsOneWidget);
    expect(find.text('Less'), findsNothing);
  });

  testWidgets('More opens the rest of the cut and Less closes it again', (tester) async {
    const about = _s1 + _s2 + _s3;
    await show(tester, _place(about: about, summary: about));
    final shut = tester.getSize(find.byKey(const ValueKey('place-card-summary'))).height;
    await tester.tap(toggle);
    await tester.pump();
    expect(summaryText(tester).maxLines, isNull);
    expect(summaryText(tester).data, about, reason: 'the whole cut, not a second text');
    expect(find.text('Less'), findsOneWidget);
    expect(find.text('More'), findsNothing);
    expect(tester.getSize(find.byKey(const ValueKey('place-card-summary'))).height, greaterThan(shut));
    await tester.tap(toggle);
    await tester.pump();
    expect(summaryText(tester).maxLines, 3);
    expect(find.text('More'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a cut that fits in three lines has no More', (tester) async {
    await show(tester, _place(about: 'A waterfall on the Snake River.', summary: 'A waterfall on the Snake River. $_s2 $_s3'));
    expect(summaryText(tester).data, 'A waterfall on the Snake River.');
    expect(toggle, findsNothing);
  });

  testWidgets('without an about, or with an empty one, the card shows the summary as before', (tester) async {
    for (final about in <String?>[null, '', '  ']) {
      await show(tester, _place(about: about, summary: _s1 + _s2 + _s3));
      final t = summaryText(tester);
      expect((t.data, t.maxLines, t.overflow), (aboutSummary(_s1 + _s2 + _s3), 3, TextOverflow.ellipsis), reason: 'about: "$about"');
      expect(toggle, findsNothing);
    }
  });

  test('MapPlace reads about from the search result', () {
    final p = MapPlace.fromJson({'id': 'place:osm:w1', 'name': 'x', 'summary': 'Long.', 'about': 'Cut.'});
    expect((p.summary, p.about), ('Long.', 'Cut.'));
    expect(MapPlace.fromJson({'id': 'place:osm:w1'}).about, isNull);
  });
}
