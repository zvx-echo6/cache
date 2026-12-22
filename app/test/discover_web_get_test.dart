import 'dart:convert';
import 'dart:io';

import 'package:cache/app_fs.dart';
import 'package:cache/browse/browse_state.dart';
import 'package:cache/browse/web/device_library.dart';
import 'package:cache/discover/discover_device.dart';
import 'package:cache/discover/discover_state.dart';
import 'package:cache/discover/recipe.dart';
import 'package:cache/layout/layout_state.dart';
import 'package:cache/regions/region_catalogue.dart';
import 'package:cache/regions/regions_state.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache/weather/weather_state.dart';
import 'package:flutter_test/flutter_test.dart';

import 'browse/fakes.dart';
import 'browse/web_fakes.dart';

// Objects the library items never touch.
class _Settings extends Fake implements AppSettings {}

class _Weather extends Fake implements WeatherState {}

class _Layout extends Fake implements LayoutState {}

const _county = RegionRecord(id: 'valley', name: 'Valley', kind: 'county');
class _Catalogue extends Fake implements RegionCatalogue {
  @override
  Future<void> readShardAt(double lat, double lon) async {}

  @override
  RegionRecord? regionAt(double lat, double lon, {Set<String> kinds = const {}}) => _county;

  @override
  List<RegionRecord> regionsAt(double lat, double lon, {Set<String> kinds = const {}, int limit = 8}) => [_county];
}

class _Regions extends Fake implements RegionsState {
  @override
  final catalogue = _Catalogue();

  @override
  Future<RegionRecord?> recordOf(String id) async => id == _county.id ? _county : null;

  @override
  RegionOffer offer(RegionRecord r) => const RegionOffer(RegionOfferKind.download, map: true);

  var attempts = 0;

  @override
  Future<void> download(RegionRecord r, {required bool routing, required bool map, bool places = false, bool offroad = false,
      bool mapDeferred = false, bool anyway = false}) async {
    attempts++;
    if (attempts == 1) throw StateError('offline');
  }
}

void main() {
  late Directory tmp;
  late FakeDeviceApi api;
  late DeviceLibrary lib;
  late BrowseState browse;
  late AppDiscoverDevice dev;
  const item = RecipeItem(kind: ItemKind.library, name: 'wikivoyage_en_europe', flavour: 'maxi', approxBytes: 260 << 20);

  Future<String> recorded(Uri u) async {
    if (u.path.endsWith('/categories')) return fixture('kiwix_categories.xml');
    if (u.path.endsWith('/languages')) return fixture('kiwix_languages.xml');
    return fixture('kiwix_entries_wikivoyage.xml');
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('discover-web-get');
    api = FakeDeviceApi();
    lib = DeviceLibrary(api: api, fs: MemoryAppFs(), uploader: FakeUploader(), leaveWarning: (_) {});
    browse = BrowseState(
      sources: FakeSources(Directory('${tmp.path}/zims')..createSync()),
      catalog: catalogWith(recorded),
      settingsDirOverride: Directory('${tmp.path}/s')..createSync(),
      phoneLanguage: 'en',
      device: lib,
    );
    dev = AppDiscoverDevice(browse: browse, settings: _Settings(), weather: _Weather(), layout: _Layout());
  });
  tearDown(() {
    browse.dispose();
    lib.dispose();
    tmp.deleteSync(recursive: true);
  });

  test('a server update skips a malformed origin and respects an existing paused job for the chosen edition', () async {
    final src = browse.sources;
    for (final flavour in ['maxi', 'nopic']) {
      final name = 'wikivoyage_en_europe_${flavour}_2026-03.zim';
      File('${src.zimsDir!.path}/$name').writeAsBytesSync([0]);
      await lib.fs.writeStringAtomic(AppRoot.docs, 'zims/$name.origin.json', flavour == 'maxi' ? '{' : jsonEncode({
        'name': 'wikivoyage_en_europe', 'flavour': flavour, 'release': '2026-03', 'catalogId': 'chosen-$flavour',
      }));
    }
    await src.refresh();
    await browse.init();
    final entries = (await browse.catalog.entries()).entries;
    final next = entries.firstWhere((e) => e.flavour == 'nopic');
    api.jobList = [job('paused', 'paused', url: next.downloadUrl.toString(), name: next.fileName)];
    await browse.maintainInstalled();
    expect(api.downloads, isEmpty);
    expect(api.resumed, isEmpty);
    api.jobList = [];
    await browse.maintainInstalled();
    expect(api.downloads.map((req) => req['name']), [next.fileName]);
    expect(src.zims, hasLength(2), reason: 'both installed copies remain while the server transfers');
  });

  test('an activity region that throws saves the original region and can be retried before a local record exists', () async {
    final regions = _Regions();
    final port = AppDiscoverDevice(browse: browse, settings: _Settings(), weather: _Weather(), layout: _Layout(), regions: regions)
      ..place = const DiscoverPlace(lat: 10, lon: 20);
    const map = RecipeItem(kind: ItemKind.mapRegion);
    final failed = await port.add(map, null);
    expect(failed['failed'], isNotNull);
    expect(failed['region'], 'valley');
    port.place = null;
    final retried = await port.add(map, failed);
    expect(retried['region'], 'valley');
    expect(retried.containsKey('failed'), isFalse);
    expect(regions.attempts, 2);
  });

  test('in a browser, a library the server is downloading is not "Get": it is under way (Adding...), and Get again starts nothing', () async {
    expect(await dev.isPresent(item), isFalse);
    await dev.getOwn(item);
    expect(api.downloads, hasLength(1));
    // The server's job is running (as the Library pane shows it): the card is past Get.
    api.jobList = [for (final j in api.jobList) job(j.id, 'running', url: j.url, name: j.name, bytes: 10 << 20, total: 260 << 20)];
    await lib.refresh();
    expect(await dev.isPresent(item), isTrue, reason: 'the card must leave Get while the server downloads');
    expect(dev.progressOf(item).active, isTrue, reason: 'and say it is being added, not Added');
    // Pressing Get again does not start a second download.
    await dev.getOwn(item);
    expect(api.downloads, hasLength(1));
  });
}
