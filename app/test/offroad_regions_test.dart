import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'browse/zim_download_test.dart' show FakeKiwix;

import 'package:cache/browse/zim_download.dart';
import 'package:cache/maps/geo.dart';
import 'package:cache/regions/directions_elevation.dart';
import 'package:cache/regions/offroad_catalogue.dart';
import 'package:cache/regions/region_catalogue.dart';
import 'package:cache/regions/regions_state.dart';
import 'package:cache/regions/problem_words.dart';
import 'package:cache/regions/ui/region_actions.dart';
import 'package:cache/regions/ui/region_page.dart';
import 'package:cache/regions/ui/regions_list_sheet.dart';
import 'package:cache/regions/ui/regions_screen.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache_search/diagnostics.dart';
import '../../packages/cache_search/test/component_recording_fixture.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/regions_fake.dart';
import 'support/settings_rig.dart';
import 'support/weather_fakes.dart';

const _county = 'us-id-twin-falls-county';

Map<String, dynamic> _pack(String id, String name, List<double> bbox, int bytes) => {
      'id': id,
      'name': name,
      'country': 'US',
      'bbox': bbox,
      'build': 'offroad-2026-10',
      'land_access': 'us',
      'bytes': bytes + 100,
      'files': {
        'offroad.sqlite': {
          'path': 'offroad-2026-10/$id/offroad.sqlite',
          'url': '${kOffroadBaseUrl}offroad-2026-10/$id/offroad.sqlite',
          'bytes': bytes,
          'sha256': 'AB' * 32,
        },
      },
    };

String _catalogue(List<Map<String, dynamic>> packs) => jsonEncode({
      'format': 1,
      'component': 'offroad',
      'base_url': kOffroadBaseUrl,
      'elevation': {'minzoom': 12, 'maxzoom': 12},
      'regions': packs,
    });

final _idaho = _pack('idaho', 'Idaho', [-118.0, 41.5, -110.3, 49.5], 300 << 20);
final _utah = _pack('utah', 'Utah', [-114.8, 36.5, -108.3, 42.5], 200 << 20);
/// A pack nowhere near Idaho: no pack covers (or even meets) Twin Falls County.
final _maine = _pack('maine', 'Maine', [-71.2, 43.0, -66.9, 47.5], 150 << 20);
final _nevada = _pack('nevada', 'Nevada', [-120.7, 34.5, -113.3, 42.5], 250 << 20);

/// The download of a pack: the bytes written to the hidden file, its URL and checksum noted.
class _Packs extends ZimDownloader {
  _Packs({this.failure});
  final DownloadException? failure;
  final List<(Uri, String?)> fetched = [];
  Completer<void>? release;

  @override
  Future<DownloadResult> download({
    required Uri url,
    required File part,
    Uri? sha256Url,
    Uri? md5Url,
    String? expectedSha256,
    void Function(int done, int total)? onProgress,
    void Function()? onVerifying,
    CancelToken? cancel,
  }) async {
    fetched.add((url, expectedSha256));
    await release?.future;
    if (failure != null) throw failure!;
    await part.writeAsBytes(utf8.encode('pack'));
    return DownloadResult(file: part, bytes: 4, verified: true, checksumKind: 'sha256');
  }
}

/// Lets timers and file work run until [done] (at most [turns] turns of 40 ms, then the test's own expects say what is missing).
Future<void> _settleUntil(WidgetTester tester, bool Function() done, {int turns = 300}) async {
  for (var i = 0; i < turns && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await tester.pump(const Duration(milliseconds: 50));
  }
  // one more turn, so what arrived with the last change is drawn
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
  await tester.pump(const Duration(milliseconds: 50));
}

// This one fixture exercises the owned default client against its local server.
// Keep Flutter's global HTTP override untouched for every other widget test.
class _LocalFixtureHttp extends HttpOverrides {}

void main() {
  testWidgets('a published off-road update replaces only the selected pack after its verified copy is ready', (tester) async {
    final s = await SettingsRig.create(tester);
    final core = FakeRegions(tileDir: '${s.dir.path}/regions/tiles/test');
    Directory(core.tileDir).createSync(recursive: true);
    var now = DateTime.now();
    final index = FakeWeb()..files['${kOffroadBaseUrl}current.json'] = utf8.encode(_catalogue([_idaho]));
    final catalogue = RegionCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: regionWeb().fetch);
    final downloads = _Packs();
    final regions = RegionsState(
      policy: s.policy, supportDir: () async => s.dir, catalogue: catalogue, maps: s.maps, opener: (_) async => core,
      offroadCatalogue: OffroadCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: index.fetch, now: () => now),
      packDownloader: downloads,
    );
    try {
      await tester.runAsync(() async {
        await s.engine.saveDefinition(File('../packages/cache_search/layers/mapterhorn.json').readAsStringSync());
        await regions.init();
        final county = (await catalogue.shard('us'))[_county]!;
        await regions.download(county, routing: false, map: false, offroad: true);
      });
      final folder = '${s.dir.path}/regions/offroad';
      final original = File('$folder/offroad-2026-10/idaho/offroad.sqlite');
      final replacement = File('$folder/offroad-2026-11/idaho/offroad.sqlite');
      await _settleUntil(tester, original.existsSync);
      expect(original.existsSync(), isTrue);
      final revision = {
        ..._idaho, 'build': 'offroad-2026-11', 'files': {'offroad.sqlite': {
          'url': '${kOffroadBaseUrl}offroad-2026-11/idaho/offroad.sqlite', 'bytes': 400, 'sha256': 'cd' * 32,
        }},
      };
      index.files['${kOffroadBaseUrl}current.json'] = utf8.encode(_catalogue([revision, _utah]));
      downloads.release = Completer<void>();
      now = now.add(const Duration(days: 2));
      await tester.runAsync(regions.resumeInstalledChecks);
      await _settleUntil(tester, () => downloads.fetched.any((r) => r.$1.path.contains('2026-11')));
      expect(downloads.fetched.last.$2, 'cd' * 32);
      expect(original.existsSync(), isTrue);
      expect(replacement.existsSync(), isFalse);
      downloads.release!.complete();
      await _settleUntil(tester, () => replacement.existsSync() && !original.existsSync());
      expect(replacement.existsSync(), isTrue);
      expect(original.existsSync(), isFalse);
      expect(downloads.fetched.any((r) => r.$1.path.contains('/utah/')), isFalse);
      final saved = jsonDecode(File('${s.dir.path}/$kRegionsAppFile').readAsStringSync()) as Map;
      expect(saved['regions'][_county]['offroad'].single['path'], 'offroad-2026-11/idaho/offroad.sqlite');
    } finally {
      final release = downloads.release;
      if (release != null && !release.isCompleted) release.complete();
      regions.dispose();
      await s.dispose(tester);
    }
  });

  testWidgets('region default downloader retains operation recording across a stop/restart', (tester) async {
    final first = componentRecording(), second = componentRecording(generation: 2);
    var current = first;
    Future<DiagnosticSnapshot>? stopped;
    var switched = false;
    final body = Uint8List.fromList(List.generate(4096, (i) => i % 251));
    final fake = FakeKiwix(body); await tester.runAsync(fake.start);
    final s = await SettingsRig.create(tester);
    final core = FakeRegions(tileDir: '${s.dir.path}/regions/tiles/2026-10');
    Directory(core.tileDir).createSync(recursive: true);
    final pack = {..._idaho, 'bytes': body.length + 100, 'files': {'offroad.sqlite': {
      'path': 'offroad-2026-10/idaho/offroad.sqlite', 'url': fake.url.toString(),
      'bytes': body.length, 'sha256': sha256.convert(body).toString()}}};
    final offroadWeb = FakeWeb()..files['${kOffroadBaseUrl}current.json'] = utf8.encode(_catalogue([pack]));
    final catalogue = RegionCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: regionWeb().fetch);
    final regions = RegionsState(policy: s.policy, supportDir: () async => s.dir, catalogue: catalogue,
      maps: s.maps, opener: (_) async => core,
      offroadCatalogue: OffroadCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: offroadWeb.fetch),
      diagnostics: () => current);
    regions.addListener(() {
      if (!switched && first.snapshot().records.any((e) => e.kind == DiagnosticRecordKind.spanStart &&
          e.suboperation == DiagnosticSuboperation.regionPackFetch)) {
        switched = true;
        stopped = first.stop(drainBudget: const Duration(seconds: 1));
        current = second;
      }
    });
    await tester.runAsync(() => HttpOverrides.runWithHttpOverrides(() async {
      await s.engine.saveDefinition(File('../packages/cache_search/layers/mapterhorn.json').readAsStringSync());
      await regions.init();
      final county = (await catalogue.shard('us'))[_county]!;
      await catalogue.geometry(county);
      await regions.download(county, routing: true, map: false, offroad: true, anyway: true);
    }, _LocalFixtureHttp()));
    final file = File('${s.dir.path}/regions/offroad/offroad-2026-10/idaho/offroad.sqlite');
    await _settleUntil(tester, file.existsSync);
    await tester.runAsync(() async { await stopped; });
    expect(switched, true);
    expect(file.readAsBytesSync(), body);
    expect(second.snapshot().records.where((e) => e.operation == DiagnosticOperation.download ||
      e.operation == DiagnosticOperation.verify || e.operation == DiagnosticOperation.publish ||
      e.suboperation == DiagnosticSuboperation.regionPackRemoteFetch), isEmpty);
    await tester.pumpWidget(const SizedBox()); regions.dispose(); await s.dispose(tester); await tester.runAsync(fake.stop);
    await tester.runAsync(() => second.stop(drainBudget: const Duration(seconds: 1)));
  });

  testWidgets('diagnostic region pack publication follows accepted verification and never a failed checksum', (tester) async {
    for (final enabled in [false, true]) {
      for (final mismatch in [false, true]) {
        final recording = componentRecording();
        final s = await SettingsRig.create(tester);
        final core = FakeRegions(tileDir: '${s.dir.path}/regions/tiles/2026-10');
        Directory(core.tileDir).createSync(recursive: true);
        final offroadWeb = FakeWeb()..files['${kOffroadBaseUrl}current.json'] = utf8.encode(_catalogue([_idaho]));
        final catalogue = RegionCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: regionWeb().fetch);
        final packs = _Packs(failure: mismatch ? const DownloadException('private-path/message', code: 'checksum') : null);
        final regions = RegionsState(policy: s.policy, supportDir: () async => s.dir, catalogue: catalogue,
          maps: s.maps, opener: (_) async => core,
          offroadCatalogue: OffroadCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: offroadWeb.fetch),
          packDownloader: packs, diagnostics: enabled ? () => recording : null);
        await tester.runAsync(() async {
          await s.engine.saveDefinition(File('../packages/cache_search/layers/mapterhorn.json').readAsStringSync());
          await regions.init();
          final county = (await catalogue.shard('us'))[_county]!;
          await catalogue.geometry(county);
          await regions.download(county, routing: true, map: false, offroad: true, anyway: true);
        });
        await _settleUntil(tester, () => packs.fetched.isNotEmpty &&
          (mismatch || File('${s.dir.path}/regions/offroad/offroad-2026-10/idaho/offroad.sqlite').existsSync()) &&
          (!enabled || componentEnds(recording).any((e) => e.suboperation == DiagnosticSuboperation.regionPackFetch)));
        final file = File('${s.dir.path}/regions/offroad/offroad-2026-10/idaho/offroad.sqlite');
        expect(file.existsSync(), !mismatch);
        if (enabled) {
          final publications = componentEnds(recording).where((e) => e.suboperation == DiagnosticSuboperation.regionPackPublish);
          expect(publications.length, mismatch ? 0 : 1);
          if (mismatch) {
            expect(componentEnds(recording).singleWhere((e) => e.suboperation == DiagnosticSuboperation.regionPackFetch).reason, DiagnosticReason.verification);
          } else {
            expect(publications.single.outcome, DiagnosticOutcome.succeeded);
          }
        }
        expect(componentExport(recording), isNot(contains('private-path')));
        await tester.pumpWidget(const SizedBox()); regions.dispose(); await s.dispose(tester);
        await recording.stop(drainBudget: const Duration(seconds: 1));
      }
    }
  });

  group('the catalogue and the packs a region needs', () {
    final packs = parseOffroadCatalogue(_catalogue([_idaho, _utah, _nevada, {'id': 'broken'}]));

    test('entries that cannot be read are left out', () {
      expect(packs.map((p) => p.id), ['idaho', 'utah', 'nevada']);
      expect(packs.first.sha256, 'ab' * 32);
      expect(packs.first.relativePath(), 'offroad-2026-10/idaho/offroad.sqlite');
      expect(() => parseOffroadCatalogue('{"component":"routing"}'), throwsFormatException);
    });

    test('a box alone (no state known): the pack that holds it; across a border, every pack it meets; none near, none', () {
      List<String> ids(GeoBounds b) => [for (final p in packsCovering(packs, b)) p.id];
      // Twin Falls County: Idaho's box holds all of it; Utah's and Nevada's reach only its south (they end at 42.5)
      expect(ids(const GeoBounds(south: 41.99, west: -115.04, north: 42.92, east: -114.0)), ['idaho']);
      // Utah's and Nevada's boxes both hold this box in western Utah: it lies deeper in Utah's (Nevada's edge is 0.2 degrees off)
      expect(ids(const GeoBounds(south: 40.0, west: -114.0, north: 41.0, east: -113.5)), ['utah']);
      // the Pacific Northwest: no pack holds it, so the packs it meets
      expect(ids(const GeoBounds(south: 42.0, west: -125.0, north: 49.0, east: -111.0)), ['idaho', 'utah', 'nevada']);
      expect(ids(const GeoBounds(south: 25.0, west: -82.0, north: 31.0, east: -80.0)), isEmpty);
    });

    test('a county on a state line gets its own state\'s pack, not the neighbour whose box also holds it', () {
      // The published boxes of two neighbouring states. Each is the state plus about 50 km, so Oregon's reaches into Idaho.
      final line = parseOffroadCatalogue(_catalogue([
        _pack('idaho', 'Idaho', [-118.0, 41.5, -110.3, 49.5], 300 << 20),
        _pack('oregon', 'Oregon', [-125.3, 41.5, -115.8, 46.8], 250 << 20),
      ]));
      // An Idaho county by the Oregon line. Both boxes hold all of it and Oregon's is the smaller box, so the smallest box that
      // held a region gave it Oregon's pack (the region list was sized by the same rule and still names Oregon's for it).
      const county = GeoBounds(south: 43.11, west: -116.51, north: 43.81, east: -115.97);
      const idaho = RegionRecord(id: 'us-id', name: 'Idaho', kind: 'region', country: 'US');
      const oregon = RegionRecord(id: 'us-or', name: 'Oregon', kind: 'region', country: 'US');
      List<String> ids(GeoBounds b, [List<RegionRecord> states = const []]) => [for (final p in packsCovering(line, b, states: states)) p.id];
      expect(ids(county, [idaho]), ['idaho'], reason: 'the state the region list says it is in');
      expect(ids(county), ['idaho'], reason: 'with no state known, the box it lies deepest in');
      // a county on the Oregon side of the line, in both boxes too, gets Oregon's
      const across = GeoBounds(south: 43.6, west: -117.6, north: 44.3, east: -117.0);
      expect(ids(across, [oregon]), ['oregon']);
      expect(ids(across), ['oregon']);
      // a metro area across the line is in both states: one pack each
      expect(ids(const GeoBounds(south: 43.6, west: -117.3, north: 44.2, east: -116.6), [idaho, oregon]), ['idaho', 'oregon']);
      // a state with no pack of its own: by the boxes
      const other = RegionRecord(id: 'us-xx', name: 'Elsewhere', kind: 'region', country: 'US');
      expect(ids(county, [other]), ['idaho']);
      // a state of the same name in another country is not this pack's
      const abroad = RegionRecord(id: 'xx-id', name: 'Idaho', kind: 'region', country: 'XX');
      expect(ids(across, [abroad]), ['oregon']);
    });

    test('the region list says which state a region is in', () {
      final us = RegionShard.parse('us', File('test/fixtures/regions_us.json').readAsStringSync()).records;
      List<String> states(String id) => [for (final r in statesIn(us, id)) r.id];
      expect(states('us-id'), ['us-id'], reason: 'a state is its own');
      expect(states('us-id-twin-falls-county'), ['us-id'], reason: 'a county, through its parents');
      expect(states('us-id-twin-falls'), ['us-id'], reason: 'a city, through its county');
      expect(states('us-metro-twin-falls-id'), ['us-id']);
      expect(states('us-id-magic-valley'), ['us-id']);
      // a region larger than a state is in none: its packs go by their boxes, as they did
      expect(states('us-pacific-northwest'), isEmpty);
      expect(states('us-intermountain-west'), isEmpty);
      expect(states('us'), isEmpty);
      expect(states('nowhere'), isEmpty);
    });
  });

  testWidgets('a region near a state line is planned with its own state\'s pack, not the smaller neighbouring box that also holds it', (tester) async {
    final s = await SettingsRig.create(tester);
    final core = FakeRegions(tileDir: '${s.dir.path}/regions/tiles/2026-10');
    Directory(core.tileDir).createSync(recursive: true);
    // A neighbouring state's pack whose box (the state plus its margin) also holds Twin Falls County and is smaller than Idaho's:
    // what Oregon's published box is to the Idaho counties on its line.
    final neighbour = _pack('utah', 'Utah', [-115.2, 36.5, -108.3, 43.0], 200 << 20);
    final offroadWeb = FakeWeb()..files['${kOffroadBaseUrl}current.json'] = utf8.encode(_catalogue([_idaho, neighbour]));
    final catalogue = RegionCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: regionWeb().fetch);
    final regions = RegionsState(
      policy: s.policy,
      supportDir: () async => s.dir,
      catalogue: catalogue,
      maps: s.maps,
      opener: (_) async => core,
      offroadCatalogue: OffroadCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: offroadWeb.fetch),
      packDownloader: _Packs(),
    );
    late RegionRecord county;
    await tester.runAsync(() async {
      await s.engine.saveDefinition(File('../packages/cache_search/layers/mapterhorn.json').readAsStringSync());
      await regions.init();
      county = (await catalogue.shard('us'))[_county]!;
      await catalogue.geometry(county);
    });
    // The case is the one that went wrong: both boxes hold the county, and the neighbour's is the smaller.
    final both = parseOffroadCatalogue(_catalogue([_idaho, neighbour]));
    final b = county.bounds!;
    expect(both.every((p) => p.bbox[0] <= b.west && p.bbox[1] <= b.south && p.bbox[2] >= b.east && p.bbox[3] >= b.north), isTrue);
    double area(OffroadPack p) => (p.bbox[2] - p.bbox[0]) * (p.bbox[3] - p.bbox[1]);
    expect(area(both.last), lessThan(area(both.first)), reason: 'the smallest box that holds it is the neighbour\'s: what was picked');
    final states = (await tester.runAsync(() => regions.statesOf(county)))!;
    expect(states.map((r) => r.id), ['us-id'], reason: 'the region list says the county is in Idaho');
    final plan = (await tester.runAsync(() => regions.plan(county)))!;
    expect(plan.offroad!.packs.map((p) => p.pack.id), ['idaho']);
    await tester.pumpWidget(const SizedBox());
    regions.dispose();
    await s.dispose(tester);
  });

  testWidgets('two partly overlapping Off-road packs charge once for shared z12 terrain', (tester) async {
    final s = await SettingsRig.create(tester);
    final web = FakeWeb()..files['${kOffroadBaseUrl}current.json'] = utf8.encode(_catalogue([
      _pack('west', 'West', [-115.0, 42.0, -114.3, 43.0], 1000),
      _pack('east', 'East', [-114.6, 42.0, -114.0, 43.0], 2000),
    ]));
    final catalogue = RegionCatalogue(dir: () async => s.dir, fetch: regionWeb().fetch);
    final regions = RegionsState(policy: s.policy, supportDir: () async => s.dir, catalogue: catalogue, maps: s.maps,
      opener: (_) async => FakeRegions(tileDir: s.dir.path),
      offroadCatalogue: OffroadCatalogue(dir: () async => s.dir, fetch: web.fetch));
    try {
      await tester.runAsync(() async {
        await s.engine.saveDefinition(File('../packages/cache_search/layers/mapterhorn.json').readAsStringSync());
        await regions.init();
        final record = RegionRecord.drawn(const GeoBounds(west: -114.8, south: 42.4, east: -114.1, north: 42.7));
        final plan = await regions.plan(record);
        expect(plan.offroad!.packs, hasLength(2));
        final terrain = await s.engine.estimate('elevation', record.bounds!, zoom: 12);
        expect(plan.offroad!.downloadBytes, 3000 + terrain.bytes);
      });
    } finally {
      regions.dispose();
      await s.dispose(tester);
    }
  });

  for (final (twoPacks, restart, earlyFailure, legacy, name) in [
    (false, false, false, false, 'needs its missing terrain area'),
    (true, false, false, false, 'packs need each terrain area'),
    (false, true, false, false, 'recovers terrain written before its owner ID was saved'),
    (true, false, true, false, 'Review 6: retains later packs when the first terrain start fails'),
    (true, true, false, true, 'Review 6: stays Ready on an offline cold start with legacy pack records'),
  ]) {
    testWidgets('installed Off-road $name', (tester) async {
      final s = await SettingsRig.create(tester);
      final web = FakeWeb()..files['${kOffroadBaseUrl}current.json'] = utf8.encode(_catalogue(twoPacks ? [
        _pack('west', 'West', [-115.0, 42.0, -114.3, 43.0], 1000),
        _pack('east', 'East', [-114.6, 42.0, -114.0, 43.0], 2000),
      ] : [_idaho]));
      final catalogue = RegionCatalogue(dir: () async => s.dir, fetch: regionWeb().fetch);
      final packs = _Packs();
      var allowCatalogueFetch = true;
      var catalogueFetches = 0;
      RegionsState open() => RegionsState(policy: s.policy, supportDir: () async => s.dir, catalogue: catalogue, maps: s.maps,
        opener: (_) async => FakeRegions(tileDir: s.dir.path), packDownloader: packs,
        offroadCatalogue: OffroadCatalogue(dir: () async => s.dir, fetch: (uri) {
          catalogueFetches++;
          if (!allowCatalogueFetch) throw StateError('Offline');
          return web.fetch(uri);
        }));
      var regions = open();
      final record = RegionRecord.drawn(const GeoBounds(west: -114.8, south: 42.4, east: -114.1, north: 42.7));
      try {
        await tester.runAsync(() async {
          await s.engine.saveDefinition(File('../packages/cache_search/layers/mapterhorn.json').readAsStringSync());
          await regions.init();
          if (earlyFailure) {
            s.engine.beforeDownload = (_) async => throw StateError('First terrain job failed before admission');
            await expectLater(regions.download(record, routing: false, map: false, offroad: true), throwsStateError);
            s.engine.beforeDownload = null;
            regions.dispose();
            regions = open();
            await regions.init();
            await regions.carryOn(record.id);
          } else {
            await regions.download(record, routing: false, map: false, offroad: true);
          }
          s.engine.finishAll();
        });
        await _settleUntil(tester, () => regions.regionOf(record.id)!.offroad.every((p) => p.done));
        await tester.runAsync(() async {
          final before = regions.regionOf(record.id)!;
          expect(before.parts.single.ready, isTrue);
          expect(before.terrain, hasLength(twoPacks ? 2 : 1));
          final lost = before.terrain.first;
          if (restart) {
            final file = File('${s.dir.path}/$kRegionsAppFile');
            final saved = jsonDecode(await file.readAsString()) as Map;
            final kept = saved['regions'][record.id] as Map;
            if (legacy) {
              for (final pack in kept['offroad'] as List) {
                (pack as Map).remove('terrainBounds');
              }
              allowCatalogueFetch = false;
              await File('${s.dir.path}/offroad-current.json').setLastModified(DateTime.now().subtract(const Duration(days: 2)));
            } else {
              kept['terrain'] = [];
              (kept['offroad'] as List).single['terrainBounds'] = lost.bounds.toJson();
            }
            regions.dispose();
            await file.writeAsString(jsonEncode(saved));
            s.probe.change(ConnectionKind.mobile);
            regions = open();
            await regions.init();
            final restored = regions.regionOf(record.id)!;
            expect(restored.areas, isEmpty);
            expect(restored.terrain.map((a) => a.id), unorderedEquals(legacy ? before.terrain.map((a) => a.id) : [lost.id]));
            expect(restored.parts.single.ready, isTrue);
            expect(catalogueFetches, 1);
            if (legacy) {
              final migrated = jsonDecode(await file.readAsString()) as Map;
              final selections = migrated['regions'][record.id]['offroad'] as List;
              expect(selections.map((p) => p['terrainBounds']), everyElement(isA<Map>()));
            }
            return;
          }
          // The core drops a job that failed before it wrote a durable area row.
          await s.engine.delete(lost.id);
          expect(regions.regionOf(record.id)!.parts.single.state, PartState.stopped);
          await regions.carryOn(record.id);
          s.engine.finishAll();
          final after = regions.regionOf(record.id)!;
          expect(after.parts.single.ready, isTrue);
          expect(after.terrain.singleWhere((a) => a.bounds == lost.bounds).id, isNot(lost.id));
          if (twoPacks) expect(after.terrain.map((a) => a.id), contains(before.terrain.last.id));
          expect(packs.fetched, hasLength(twoPacks ? 2 : 1), reason: 'keep the installed pack files');
        });
      } finally {
        regions.dispose();
        await s.dispose(tester);
      }
    });
  }

  testWidgets('a region download includes its off-road pack (checked) and terrain heights; the row is there only when a pack covers it', (tester) async {
    final s = await SettingsRig.create(tester);
    final core = FakeRegions(tileDir: '${s.dir.path}/regions/tiles/2026-10');
    Directory(core.tileDir).createSync(recursive: true);
    final web = regionWeb();
    final offroadWeb = FakeWeb()..files['${kOffroadBaseUrl}current.json'] = utf8.encode(_catalogue([_idaho, _utah]));
    final catalogue = RegionCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: web.fetch);
    final packs = _Packs();
    final regions = RegionsState(
      policy: s.policy,
      supportDir: () async => s.dir,
      catalogue: catalogue,
      maps: s.maps,
      opener: (_) async => core,
      offroadCatalogue: OffroadCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: offroadWeb.fetch),
      packDownloader: packs,
    );
    late RegionRecord county;
    await tester.runAsync(() async {
      await s.engine.saveDefinition(File('../packages/cache_search/layers/mapterhorn.json').readAsStringSync());
      await regions.init();
      final us = await catalogue.shard('us');
      county = us[_county]!;
      await catalogue.geometry(county);
    });
    final idaho = parseOffroadCatalogue(_catalogue([_idaho])).single;
    // The terrain heights are the region's own (where the pack covers it), not the whole state's.
    final countyBox = terrainBox(county.bounds!, idaho.bounds);
    final terrain = (await tester.runAsync(() => s.engine.estimate(kOffroadElevationLayer, countyBox, zoom: 12)))!;
    final wholeState = (await tester.runAsync(() => s.engine.estimate(kOffroadElevationLayer, idaho.bounds, zoom: 12)))!;
    expect(terrain.bytes, lessThan(wholeState.bytes));
    final plan = (await tester.runAsync(() => regions.plan(county)))!;
    expect(plan.offroad!.packs.map((p) => p.pack.id), ['idaho']);
    expect(plan.offroad!.packsOnPhone, isFalse);
    expect(plan.offroad!.downloadBytes, (300 << 20) + terrain.bytes, reason: 'the pack and the county\'s z12 terrain heights');

    await s.show(tester, RegionsScreen(regions: regions));
    await tester.runAsync(() async {
      await tester.enterText(find.byKey(const ValueKey('region-search')), 'twin falls county');
    });
    // The search and the pop-up's plan run outside the test's clock: wait for what they show, not a fixed number of turns (a
    // busy runner took longer than 6, Tests 41547954797).
    await _settleUntil(tester, () => find.byKey(const ValueKey('hit-$_county')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(const ValueKey('hit-$_county')));
    await _settleUntil(tester, () => find.text('Download Twin Falls County?').evaluate().isNotEmpty && find.textContaining('off-road').evaluate().isNotEmpty);
    // One pop-up: the parts, with off-road among them, and the size from the core's plan.
    expect(find.text('Download Twin Falls County?'), findsOneWidget);
    expect(find.textContaining('off-road'), findsOneWidget);
    final offer = regions.offer(county);
    expect(offer.offroad, isTrue);
    expect(offer.bytes, isNotNull);
    await _settleUntil(tester, () => find.textContaining('Takes ', findRichText: true).evaluate().isNotEmpty);
    expect(find.textContaining('Takes ', findRichText: true), findsOneWidget, reason: 'the core\'s plan: on the device, and what is fetched');
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Cancel')));
    await tester.pump();

    await tester.runAsync(() async {
      await regions.download(county, routing: true, map: false, offroad: true, anyway: true);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    // the pack: the published address and checksum, renamed into the folder the router reads once complete
    expect(packs.fetched.single, (Uri.parse('${kOffroadBaseUrl}offroad-2026-10/idaho/offroad.sqlite'), 'ab' * 32));
    final file = File('${s.dir.path}/regions/offroad/offroad-2026-10/idaho/offroad.sqlite');
    expect(file.existsSync(), isTrue);
    expect(File('${file.parent.path}/.offroad.sqlite.part').existsSync(), isFalse);
    // the terrain heights: z12 only, over the county
    final area = s.engine.areasOf(kOffroadElevationLayer).singleWhere((a) => !DirectionsElevation.owns(a));
    expect((area.label, area.minZoom, area.maxZoom), ('Off-road terrain for Twin Falls County', 12, 12));
    expect([area.bounds.west, area.bounds.south, area.bounds.east, area.bounds.north], [countyBox.west, countyBox.south, countyBox.east, countyBox.north]);
    final l = regions.regionOf(_county)!;
    expect(l.hasOffroad, isTrue);
    expect(partsWords(l), 'Directions and off-road');

    // a second region in the same pack shares the pack and the terrain heights
    final idahoState = (await tester.runAsync(() async {
      final us = await catalogue.shard('us');
      await catalogue.geometry(us['us-id']!);
      return us['us-id']!;
    }))!;
    // a second region in the pack: the pack adds nothing ("Already on this phone"), only its own terrain heights are new
    final second = (await tester.runAsync(() => regions.plan(idahoState)))!;
    expect(second.offroad!.packsOnPhone, isTrue);
    expect(second.offroad!.downloadBytes, second.offroad!.packs.single.elevation.bytes, reason: 'no pack bytes');
    // the catalogue's off-road size for it leaves the pack out, and the download pop-up says so
    final cost = regions.costOf(idahoState);
    expect(cost.offroadShared, isTrue);
    expect(cost.offroad, idahoState.sizes!.offroadTerrain, reason: 'only its terrain heights');
    await tester.pumpWidget(const SizedBox()); // a fresh app: the pop-up opened above is not under this one
    await s.show(tester, Scaffold(body: Builder(builder: (c) => TextButton(onPressed: () => openRegionOffer(c, regions, idahoState), child: const Text('open')))));
    await tester.tap(find.text('open'));
    await _settleUntil(tester, () => find.descendant(of: find.byType(AlertDialog), matching: find.textContaining('already on this device')).evaluate().isNotEmpty);
    expect(find.descendant(of: find.byType(AlertDialog), matching: find.textContaining('already on this device')), findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Cancel')));
    await tester.pump();
    await tester.runAsync(() => regions.download(idahoState, routing: false, map: false, offroad: true, anyway: true));
    expect(packs.fetched, hasLength(1), reason: 'the pack is downloaded once');
    expect(s.engine.areasOf(kOffroadElevationLayer).where((a) => !DirectionsElevation.owns(a)), hasLength(2), reason: 'each region keeps its own off-road terrain');
    // Storage > Regions lists the pack once, with the regions that use it
    expect(regions.offroadPacks.map((p) => p.name), ['Idaho']);
    expect(regions.offroadPacks.single.usedBy, unorderedEquals(['Twin Falls County', 'Idaho']));
    await tester.pumpWidget(const SizedBox());
    await s.show(tester, Scaffold(body: LocalTab(regions: regions)));
    await tester.pump();
    expect(find.text('OFF-ROAD DATA'), findsOneWidget, reason: 'the group, under the regions');
    expect(find.descendant(of: find.byKey(const ValueKey('offroad-pack-Idaho')), matching: find.textContaining('used by ', findRichText: true)), findsOneWidget);
    // Link audit: the pack's row opens the regions that use it. Two use it: they are listed as the Local tab lists them, and a
    // row opens its region's page.
    expect(regions.offroadPacks.single.usedByIds, unorderedEquals([_county, 'us-id']));
    await tester.tap(find.byKey(const ValueKey('offroad-pack-Idaho')));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final sheet = find.byType(BottomSheet);
    expect(sheet, findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.byKey(const ValueKey('local-us-id'))), findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.byKey(const ValueKey('local-$_county'))), findsOneWidget);
    await tester.tap(find.descendant(of: sheet, matching: find.byKey(const ValueKey('local-us-id'))));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(RegionPage), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    // removing one keeps what the other uses; removing both removes the pack
    await tester.runAsync(() => regions.remove(_county));
    expect(file.existsSync(), isTrue, reason: 'Idaho still uses the pack');
    expect(regions.offroadPacks.single.usedBy, ['Idaho']);
    await tester.runAsync(() => regions.remove('us-id'));
    expect(file.existsSync(), isFalse);

    // no pack covers the region: no off-road part, and no problem to show
    offroadWeb.files['${kOffroadBaseUrl}current.json'] = utf8.encode(_catalogue([_utah]));
    final none = RegionsState(
      policy: s.policy,
      supportDir: () async => s.dir,
      catalogue: catalogue,
      maps: s.maps,
      opener: (_) async => core,
      offroadCatalogue: OffroadCatalogue(dir: () async => Directory('${s.dir.path}/other-catalogue'), fetch: offroadWeb.fetch),
      packDownloader: packs,
    );
    final p = (await tester.runAsync(() => none.plan(const RegionRecord(id: 'far', name: 'Far away', kind: 'county', bbox: [-80.0, 25.0, -79.0, 26.0]))))!;
    expect((p.offroad, p.offroadProblem), (null, null));
    none.dispose();

    await tester.pumpWidget(const SizedBox());
    regions.dispose();
    await s.dispose(tester);
  });

  testWidgets('a new region download while paused says so with the region\'s name, and Resume unpauses and starts it (web-region-progress)', (tester) async {
    final s = await SettingsRig.create(tester);
    final core = FakeRegions(tileDir: '${s.dir.path}/regions/tiles/2026-10');
    Directory(core.tileDir).createSync(recursive: true);
    final offroadWeb = FakeWeb()..files['${kOffroadBaseUrl}current.json'] = utf8.encode(_catalogue([_idaho]));
    final catalogue = RegionCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: regionWeb().fetch);
    final packs = _Packs();
    final regions = RegionsState(
      policy: s.policy,
      supportDir: () async => s.dir,
      catalogue: catalogue,
      maps: s.maps,
      opener: (_) async => core,
      offroadCatalogue: OffroadCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: offroadWeb.fetch),
      packDownloader: packs,
    );
    late RegionRecord county;
    await tester.runAsync(() async {
      await s.engine.saveDefinition(File('../packages/cache_search/layers/mapterhorn.json').readAsStringSync());
      await regions.init();
      county = (await catalogue.shard('us'))[_county]!;
      await catalogue.geometry(county);
    });
    Object? error;
    await tester.runAsync(() async {
      await regions.pauseAll();
      try {
        await regions.download(county, routing: true, map: false, offroad: true, anyway: true);
      } catch (e) {
        error = e;
      }
    });
    expect(error, isA<DownloadsPaused>(), reason: 'before: a StateError with the off-road words');
    expect(downloadProblemWords(error!, what: 'download ${county.name}'), 'Downloads are paused. Tap Resume to start ${county.name}.');
    expect(packs.fetched, isEmpty, reason: 'nothing of the off-road data runs while paused');
    expect(regions.held, isTrue);
    // Resume on that message: the pause is cleared and the download starts
    await tester.runAsync(() async {
      await regions.resumeAndStart(county);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    expect(regions.held, isFalse);
    expect(packs.fetched, hasLength(1), reason: 'the off-road pack that waited has started');
    expect(regions.regionOf(_county)?.hasOffroad, isTrue);
    await tester.pumpWidget(const SizedBox());
    regions.dispose();
    await s.dispose(tester);
  });

  testWidgets('Add off-road never ends in silence: a size estimate that fails says why, and starts nothing (web-offroad-stuck)', (tester) async {
    final s = await SettingsRig.create(tester);
    final core = FakeRegions(tileDir: '${s.dir.path}/regions/tiles/2026-10');
    Directory(core.tileDir).createSync(recursive: true);
    final offroadWeb = FakeWeb()..files['${kOffroadBaseUrl}current.json'] = utf8.encode(_catalogue([_idaho]));
    final catalogue = RegionCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: regionWeb().fetch);
    final packs = _Packs();
    final regions = RegionsState(
      policy: s.policy,
      supportDir: () async => s.dir,
      catalogue: catalogue,
      maps: s.maps,
      opener: (_) async => core,
      offroadCatalogue: OffroadCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: offroadWeb.fetch),
      packDownloader: packs,
    );
    late RegionRecord county;
    await tester.runAsync(() async {
      // The elevation layer's size cannot be worked out (the estimate says it cannot be downloaded).
      final def = (jsonDecode(File('../packages/cache_search/layers/mapterhorn.json').readAsStringSync()) as Map<String, dynamic>)..['fake_unavailable'] = true;
      await s.engine.saveDefinition(jsonEncode(def));
      await regions.init();
      county = (await catalogue.shard('us'))[_county]!;
      await catalogue.geometry(county);
    });
    Object? error;
    await tester.runAsync(() async {
      try {
        await regions.addParts(county, offroad: true, anyway: true);
      } catch (e) {
        error = e;
      }
    });
    expect(error, isA<StateError>(), reason: 'before: download() returned as if it had worked, no message, no job');
    expect(downloadProblemWords(error!, what: 'add off-road to County'), contains('terrain'));
    expect(packs.fetched, isEmpty);
    expect(regions.regionOf(_county)?.hasOffroad ?? false, isFalse);

    // Paused: the same request says so, and no pack is asked for.
    await tester.runAsync(() async {
      await regions.pauseAll();
      error = null;
      try {
        await regions.addParts(county, offroad: true, anyway: true);
      } catch (e) {
        error = e;
      }
    });
    expect(error, isA<StateError>());
    expect(downloadProblemWords(error!, what: 'add off-road to County'), contains('paused'));
    await tester.pumpWidget(const SizedBox());
    regions.dispose();
    await s.dispose(tester);
  });

  Future<(RegionsState, RegionRecord, _Packs, FakeRegions)> boot(WidgetTester tester, SettingsRig s, List<Map<String, dynamic>> packs) async {
    final core = FakeRegions(tileDir: '${s.dir.path}/regions/tiles/2026-10');
    Directory(core.tileDir).createSync(recursive: true);
    final offroadWeb = FakeWeb()..files['${kOffroadBaseUrl}current.json'] = utf8.encode(_catalogue(packs));
    final catalogue = RegionCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: regionWeb().fetch);
    final pk = _Packs();
    final regions = RegionsState(
      policy: s.policy,
      supportDir: () async => s.dir,
      catalogue: catalogue,
      maps: s.maps,
      opener: (_) async => core,
      offroadCatalogue: OffroadCatalogue(dir: () async => Directory('${s.dir.path}/region-catalogue'), fetch: offroadWeb.fetch),
      packDownloader: pk,
    );
    late RegionRecord county;
    await tester.runAsync(() async {
      await regions.init();
      county = (await catalogue.shard('us'))[_county]!;
      await catalogue.geometry(county);
      await regions.download(county, routing: true, map: false, anyway: true);
      core.finish(_county);
      await regions.refresh();
    });
    return (regions, county, pk, core);
  }

  testWidgets('region page: no pack over the region greys the Off-road row with the owner\'s line, and a tap does nothing', (tester) async {
    final s = await SettingsRig.create(tester);
    // Maine's pack is nowhere near Twin Falls County (Utah's and Nevada's reach its south edge, so they would count as meeting it).
    final (regions, _, packs, _) = await boot(tester, s, [_maine]);
    await s.show(tester, RegionPage(regions: regions, id: _county));
    await _settleUntil(tester, () => find.text('No off-road data is published for this area.').evaluate().isNotEmpty);
    expect(find.text('No off-road data is published for this area.'), findsOneWidget, reason: 'before: the row offered Add and did nothing');
    final button = tester.widget<OutlinedButton>(find.descendant(of: find.byKey(const ValueKey('add-offroad-disabled')), matching: find.byType(OutlinedButton)));
    expect(button.onPressed, isNull, reason: 'greyed, not tappable');
    await tester.tap(find.byKey(const ValueKey('add-offroad-disabled')), warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(AlertDialog), findsNothing);
    expect(packs.fetched, isEmpty);
    await tester.pumpWidget(const SizedBox());
    regions.dispose();
    await s.dispose(tester);
  });

  testWidgets('region page: a pack over the region keeps the normal Add off-road offer', (tester) async {
    final s = await SettingsRig.create(tester);
    final (regions, _, _, _) = await boot(tester, s, [_idaho]);
    await s.show(tester, RegionPage(regions: regions, id: _county));
    await _settleUntil(tester, () => regions.offroadCovered(_county) != null);
    await tester.pump(const Duration(milliseconds: 300));
    expect(regions.offroadCovered(_county), isTrue);
    expect(find.text('No off-road data is published for this area.'), findsNothing);
    final add = find.byKey(const ValueKey('add-offroad'));
    expect(add, findsOneWidget);
    await tester.ensureVisible(add);
    await tester.tap(add);
    await _settleUntil(tester, () => find.byType(AlertDialog).evaluate().isNotEmpty);
    expect(find.byType(AlertDialog), findsOneWidget, reason: 'the offer opens as before');
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Cancel')));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    regions.dispose();
    await s.dispose(tester);
  });

  testWidgets('Regions sheet: Add off-road where no pack covers the region is greyed with the line and the row does not open the offer; with a pack it opens', (tester) async {
    for (final covered in [false, true]) {
      final s = await SettingsRig.create(tester);
      final (regions, _, _, _) = await boot(tester, s, covered ? [_idaho] : [_maine]);
      await s.show(tester, Builder(builder: (c) => TextButton(onPressed: () => showRegionsSheet(c, regions, lat: 42.55, lon: -114.4), child: const Text('open'))));
      await tester.tap(find.text('open'));
      await _settleUntil(tester, () => find.byKey(const ValueKey('region-download-$_county')).evaluate().isNotEmpty);
      await _settleUntil(tester, () => regions.offroadCovered(_county) != null);
      await tester.pump(const Duration(milliseconds: 300));
      final button = tester.widget<IconButton>(find.byKey(const ValueKey('region-download-$_county')));
      if (!covered) {
        expect(button.onPressed, isNull, reason: 'greyed: no pack covers the region');
        expect(find.text('No off-road data is published for this area.'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('region-$_county')), warnIfMissed: false);
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(AlertDialog), findsNothing, reason: 'the row does not open the offer');
      } else {
        expect(button.onPressed, isNotNull);
        expect(find.text('No off-road data is published for this area.'), findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
      regions.dispose();
      await s.dispose(tester);
    }
  });

  testWidgets('the region menu: Add off-road is greyed with the line as its subtitle where no pack covers the region', (tester) async {
    for (final covered in [false, true]) {
      final s = await SettingsRig.create(tester);
      final (regions, _, _, _) = await boot(tester, s, covered ? [_idaho] : [_maine]);
      final l = regions.regionOf(_county)!;
      await s.show(tester, Scaffold(body: Builder(builder: (c) => TextButton(onPressed: () => showRegionActions(c, regions, l), child: const Text('menu')))));
      await tester.tap(find.text('menu'));
      await _settleUntil(tester, () => regions.offroadCovered(_county) != null);
      await tester.pump(const Duration(milliseconds: 400));
      final tile = tester.widget<ListTile>(find.byKey(const ValueKey('region-action-addOffroad')));
      if (!covered) {
        expect(tile.enabled, isFalse, reason: 'before: the menu offered it and the tap did nothing');
        expect(find.descendant(of: find.byKey(const ValueKey('region-action-addOffroad')), matching: find.text('No off-road data is published for this area.')), findsOneWidget);
      } else {
        expect(tile.enabled, isTrue);
        expect(find.text('No off-road data is published for this area.'), findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
      regions.dispose();
      await s.dispose(tester);
    }
  });

  testWidgets('Regions > Downloads tab: a region on the phone that only lacks off-road, with no pack over it, is greyed with the line and its row opens nothing', (tester) async {
    for (final covered in [false, true]) {
      final s = await SettingsRig.create(tester);
      final (regions, _, _, _) = await boot(tester, s, covered ? [_idaho] : [_maine]);
      await s.show(tester, RegionsScreen(regions: regions));
      await tester.runAsync(() async {
        await tester.enterText(find.byKey(const ValueKey('region-search')), 'twin falls county');
      });
      await _settleUntil(tester, () => find.byKey(const ValueKey('hit-$_county')).evaluate().isNotEmpty);
      await _settleUntil(tester, () => regions.offroadCovered(_county) != null);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const ValueKey('hit-$_county')), warnIfMissed: false);
      await _settleUntil(tester, () => find.byType(AlertDialog).evaluate().isNotEmpty, turns: 12);
      if (!covered) {
        expect(find.textContaining('No off-road data is published for this area.', findRichText: true), findsOneWidget, reason: 'before: the row offered Add off-road');
        expect(find.byType(AlertDialog), findsNothing, reason: 'the greyed row has no tap');
      } else {
        expect(find.textContaining('No off-road data is published for this area.', findRichText: true), findsNothing);
        expect(find.byType(AlertDialog), findsOneWidget, reason: 'a pack covers it: the normal offer');
        await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Cancel')));
        await tester.pump();
      }
      await tester.pumpWidget(const SizedBox());
      regions.dispose();
      await s.dispose(tester);
    }
  });

  testWidgets('an offer that is asked for anyway where no pack covers the region says why, instead of opening nothing', (tester) async {
    final s = await SettingsRig.create(tester);
    final (regions, county, packs, _) = await boot(tester, s, [_maine]);
    await s.show(tester, Scaffold(body: Builder(builder: (c) => TextButton(onPressed: () => openRegionOffer(c, regions, county), child: const Text('offer')))));
    await tester.tap(find.text('offer'));
    await _settleUntil(tester, () => find.text('No off-road data is published for this area.').evaluate().isNotEmpty);
    expect(find.text('No off-road data is published for this area.'), findsOneWidget, reason: 'before: nothing at all');
    expect(find.byType(AlertDialog), findsNothing);
    expect(packs.fetched, isEmpty);
    await tester.pumpWidget(const SizedBox());
    regions.dispose();
    await s.dispose(tester);
  });
}
