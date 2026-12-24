import 'package:cache/regions/region_catalogue.dart';
import 'package:cache/regions/regions_state.dart';
import 'package:cache/maps/geo.dart';
import 'package:cache/screens/settings/maps_page.dart';
import 'package:cache/regions/ui/regions_screen.dart';
import 'package:cache/settings/hub.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_rig.dart';

class _Regions extends RegionsState {
  _Regions(SettingsRig rig, {required this.ready, this.rows = const [], this.initializeOnInit = false})
      : super(
          policy: rig.policy,
          supportDir: () async => rig.dir,
          catalogue: RegionCatalogue(dir: () async => rig.dir),
          maps: rig.maps,
        );

  bool ready;
  final bool initializeOnInit;
  int initCalls = 0;
  final List<LocalRegion> rows;

  @override
  bool get initialized => ready;

  @override
  List<LocalRegion> get local => rows;

  @override
  int? totalBytesOf(LocalRegion region) => region.bytes;

  @override
  Future<void> init() async {
    initCalls++;
    if (initializeOnInit && !ready) {
      ready = true;
      notifyListeners();
    }
  }
}

void _attach(SettingsRig rig, _Regions regions) {
  rig.hub = SettingsHub(
    settings: rig.settings,
    policy: rig.policy,
    webSearch: rig.webSearch,
    storage: rig.storage,
    weather: rig.weather,
    sharing: rig.sharing,
    regions: regions,
  );
}

Future<void> _show(WidgetTester tester, SettingsRig rig) async {
  await rig.show(tester, MapsPage(deps: rig.deps), theme: CacheThemeId.light);
}

void main() {
  testWidgets('Maps settings reports that the region inventory is still loading', (tester) async {
    final rig = await SettingsRig.create(tester);
    final regions = _Regions(rig, ready: false);
    _attach(rig, regions);
    await _show(tester, rig);

    expect(find.byKey(const ValueKey('regions-loading')), findsOneWidget);
    expect(find.text('Download a region'), findsNothing);

    regions.ready = true;
    regions.notifyListeners();
    await tester.pump();
    expect(find.byKey(const ValueKey('regions-loading')), findsNothing);
    expect(find.text('Download a region'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    regions.dispose();
    await rig.dispose(tester);
  });

  testWidgets('Maps settings starts a never-initialized region inventory when opened', (tester) async {
    final rig = await SettingsRig.create(tester);
    final regions = _Regions(rig, ready: false, initializeOnInit: true);
    _attach(rig, regions);
    expect(regions.initialized, isFalse);

    await _show(tester, rig);
    await tester.pump();

    expect(regions.initCalls, 1);
    expect(regions.initialized, isTrue);
    expect(find.byKey(const ValueKey('regions-loading')), findsNothing);
    expect(find.text('Download a region'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    regions.dispose();
    await rig.dispose(tester);
  });

  testWidgets('Maps settings does not offer an empty region list before the map engine has read the downloaded areas', (tester) async {
    final rig = await SettingsRig.create(tester);
    rig.engine.inventoryPending = true;
    final regions = _Regions(rig, ready: true);
    _attach(rig, regions);
    await _show(tester, rig);

    expect(find.byKey(const ValueKey('regions-loading')), findsOneWidget);
    expect(find.text('Download a region'), findsNothing);

    final hill = rig.maps.catalogueLayers.firstWhere((layer) => layer.id == 'hillshade');
    await rig.engine.download(hill.id, const GeoBounds(south: 42.5, west: -113.8, north: 42.6, east: -113.66), label: 'Home');
    rig.engine.finishInventory();
    await tester.pump();
    expect(find.byKey(const ValueKey('regions-loading')), findsNothing);
    expect(find.byKey(const ValueKey('area-a0')), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    regions.dispose();
    await rig.dispose(tester);
  });

  testWidgets('Maps settings stops saying Checking when the area inventory read fails', (tester) async {
    final rig = await SettingsRig.create(tester);
    rig.engine.inventoryPending = true;
    final regions = _Regions(rig, ready: true);
    _attach(rig, regions);
    await _show(tester, rig);
    expect(find.byKey(const ValueKey('regions-loading')), findsOneWidget);

    rig.engine.failInventory();
    await tester.pump();
    expect(find.byKey(const ValueKey('regions-loading')), findsNothing);
    expect(find.text('Download a region'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    regions.dispose();
    await rig.dispose(tester);
  });

  testWidgets('Maps settings lists the loaded regions', (tester) async {
    final rig = await SettingsRig.create(tester);
    final regions = _Regions(
      rig,
      ready: true,
      rows: [LocalRegion(id: 'us-id', name: 'Idaho')],
    );
    _attach(rig, regions);
    await _show(tester, rig);

    expect(find.byKey(const ValueKey('local-us-id')), findsOneWidget);
    expect(find.text('Download another region'), findsOneWidget);
    expect(find.text('Download a region'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    regions.dispose();
    await rig.dispose(tester);
  });

  testWidgets('Maps settings with a loaded empty inventory offers a region download', (tester) async {
    final rig = await SettingsRig.create(tester);
    final regions = _Regions(rig, ready: true);
    _attach(rig, regions);
    await _show(tester, rig);

    expect(find.byKey(const ValueKey('regions-loading')), findsNothing);
    expect(find.text('Download a region'), findsOneWidget);
    expect(find.text('Nothing downloaded'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    regions.dispose();
    await rig.dispose(tester);
  });

  testWidgets('Maps settings shows installed map areas when the region inventory has not adopted them', (tester) async {
    final rig = await SettingsRig.create(tester);
    final regions = _Regions(rig, ready: true);
    _attach(rig, regions);
    final hill = rig.maps.catalogueLayers.firstWhere((layer) => layer.id == 'hillshade');
    await rig.engine.download(hill.id, const GeoBounds(south: 42.5, west: -113.8, north: 42.6, east: -113.66), label: 'Home');
    await tester.pump();
    await _show(tester, rig);

    expect(find.byKey(const ValueKey('area-a0')), findsOneWidget);
    expect(find.text('Home'), findsOneWidget, reason: 'the map tiles exist in the layer engine although no region references them');
    expect(find.text('Nothing downloaded'), findsNothing);
    expect(find.byKey(const ValueKey('regions-row')), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    regions.dispose();
    await rig.dispose(tester);
  });

  testWidgets('Regions > Local lists installed map areas while region adoption is incomplete', (tester) async {
    final rig = await SettingsRig.create(tester);
    final regions = _Regions(rig, ready: true);
    final hill = rig.maps.catalogueLayers.firstWhere((layer) => layer.id == 'hillshade');
    await rig.engine.download(hill.id, const GeoBounds(south: 42.5, west: -113.8, north: 42.6, east: -113.66), label: 'Home');
    await tester.pump();
    await rig.show(tester, RegionsScreen(regions: regions, initialTab: 1), theme: CacheThemeId.light);

    expect(find.byKey(const ValueKey('area-a0')), findsOneWidget);
    expect(find.text('Nothing downloaded yet'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    regions.dispose();
    await rig.dispose(tester);
  });

  testWidgets('Regions > Updates lists installed map areas while region adoption is incomplete', (tester) async {
    final rig = await SettingsRig.create(tester);
    final regions = _Regions(rig, ready: true);
    final hill = rig.maps.catalogueLayers.firstWhere((layer) => layer.id == 'hillshade');
    await rig.engine.download(hill.id, const GeoBounds(south: 42.5, west: -113.8, north: 42.6, east: -113.66), label: 'Home');
    await tester.pump();
    await rig.show(tester, RegionsScreen(regions: regions, initialTab: 2), theme: CacheThemeId.light);

    expect(find.byKey(const ValueKey('area-a0')), findsOneWidget);
    expect(find.text('No region maps downloaded'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    regions.dispose();
    await rig.dispose(tester);
  });
}
