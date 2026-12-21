import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/net/fetch.dart' show FetchException, FetchFailure;
import 'package:cache/weather/catalogue_store.dart';
import 'package:cache/weather/live_core.dart';
import 'package:cache_search/cache_search.dart';

/// A tiny definition. The app reads only its words; the core (a fake here) is what parses the rest.
String miniDefinition(String id, {String? title, String provider = 'Provider', int refresh = 15, String? keyAlias, String description = 'what it gives'}) =>
    jsonEncode({
      'format': 2,
      'id': id,
      'title': title ?? id,
      'provider': provider,
      'description': kRealSourceText[id]?.description ?? description,
      // The app shows the definition's own credit first (connector.dart), so it carries the same real text as the catalogue entry.
      'attribution': kRealSourceText[id]?.attribution ?? 'Data by $provider',
      'refresh_minutes': refresh,
      if (keyAlias != null) 'api_key': {'alias': keyAlias, 'required': true},
      'request': {'url': 'https://example.org/$id?lat={lat}&lon={lon}'},
      'items': [],
    });

/// The words the published catalogue (github.com/zvx-echo6/cache-packs, connectors/catalogue.json) gives these sources: description,
/// credit and licence, as shipped, so the pictures and tests show real text, not filler. A source not listed gets filler text.
const Map<String, ({String description, String attribution, String license})> kRealSourceText = {
  'nws-alerts-point': (
    description: 'active emergency alerts and weather warnings for the place (National Weather Service, US)',
    attribution: 'Alerts from the US National Weather Service (weather.gov)',
    license: 'US Government work, public domain',
  ),
  'avalanche-forecast-zones': (
    description: 'current avalanche danger rating (1 low to 5 extreme) and travel advice for the forecast zones that contain the place or lie within 50 miles of it (default), nearest first, with the forecast\'s valid period and a link to the full forecast (US)',
    attribution: 'Avalanche forecasts from the regional avalanche centers via avalanche.org; read the full forecast at the link before travelling in avalanche terrain',
    license: 'Forecast data of the regional avalanche centers; see each center for terms',
  ),
  'usgs-quakes-near': (
    description: 'recent earthquakes of magnitude 2 or more near the place (300 km by default), newest first, with distance and direction (USGS)',
    attribution: 'Earthquake data from the US Geological Survey (earthquake.usgs.gov), public domain',
    license: 'US Government work, public domain',
  ),
  'firms-viirs-near': (
    description: 'VIIRS satellite hotspots (possible fires) detected in the last day within 100 km of the place (default), nearest first, with time, confidence and fire power; needs a free NASA FIRMS map key',
    attribution: 'Active fire data from NASA LANCE / FIRMS (firms.modaps.eosdis.nasa.gov), VIIRS; a detection is a hot spot seen from orbit, not a confirmed fire',
    license: 'NASA open data; the FIRMS API needs a free MAP_KEY',
  ),
  'wfigs-incidents-near': (
    description: 'current wildfire incidents within 150 miles of the place (default), largest first, with size, containment, county, discovery time and distance (US, NIFC WFIGS)',
    attribution: 'Wildfire incidents from the National Interagency Fire Center WFIGS (data-nifc.opendata.arcgis.com), public domain',
    license: 'Public domain (NIFC open data)',
  ),
  'wfigs-perimeters-near': (
    description: 'current wildfire perimeters within 150 miles of the place (default), nearest edge first, with distance and direction from the place to the fire edge (US, NIFC WFIGS)',
    attribution: 'Wildfire perimeters from the National Interagency Fire Center WFIGS (data-nifc.opendata.arcgis.com), public domain',
    license: 'Public domain (NIFC open data)',
  ),
  'nwps-gauges-near': (
    description: 'NWS river forecast gauges within 40 miles of the place (default), nearest first: the latest observed stage and flow (kcfs = thousand cubic feet per second), the next forecast and the flood category (US, NOAA NWPS)',
    attribution: 'River gauge data and forecasts from the NOAA National Water Prediction Service (water.noaa.gov), public domain',
    license: 'US Government work, public domain',
  ),
  'idaho511-events': (
    description: 'Idaho road events from 511 within 75 miles of the place (default): closures, crashes, incidents and roadwork, full closures first then nearest; needs a free 511 developer key',
    attribution: 'Road event data from Idaho 511 (511.idaho.gov), Idaho Transportation Department; use is subject to the 511 developer terms',
    license: 'Idaho 511 developer terms (free key)',
  ),
  'idaho511-winter-roads': (
    description: 'statewide Idaho winter road conditions from 511 (dry, wet, snow, ice, closed) by road section; the same list for every place; needs a free 511 developer key',
    attribution: 'Road condition data from Idaho 511 (511.idaho.gov), Idaho Transportation Department; use is subject to the 511 developer terms',
    license: 'Idaho 511 developer terms (free key)',
  ),
  'swpc-kp': (
    description: 'planetary Kp index (geomagnetic activity, 0 quiet to 9 extreme storm), newest first, 3-hourly; not tied to a place',
    attribution: 'Space weather data from NOAA Space Weather Prediction Center (swpc.noaa.gov), US Government work',
    license: 'US Government work, public domain',
  ),
  'openmeteo-forecast': (
    description: 'weather forecast for the place: current conditions and a 16-day outlook with highs, lows, rain chance, rain and snow amounts, wind (Open-Meteo, worldwide)',
    attribution: 'Weather data by Open-Meteo.com (CC BY 4.0)',
    license: 'CC BY 4.0 (free API: non-commercial use)',
  ),
};

Map<String, dynamic> entry(
  String id,
  String category,
  String title, {
  String provider = 'Provider',
  String coverage = 'US',
  String? keyAlias,
  String? docs,
  String? path,
  int refresh = 15,
  bool? featured,
}) => {
  'id': id,
  'title': title,
  'description': kRealSourceText[id]?.description ?? 'what $title gives',
  'category': category,
  'provider': provider,
  'coverage': coverage,
  'needs_key': keyAlias != null,
  'key_alias': ?keyAlias,
  'default_on': keyAlias == null,
  'path': path ?? '$category/$id.json',
  'attribution': kRealSourceText[id]?.attribution ?? 'Data by $provider',
  'license': kRealSourceText[id]?.license ?? 'Public domain',
  'refresh': refresh,
  'docs': ?docs,
  'featured': ?featured,
};

/// The files of a catalogue, by path relative to its base address: catalogue.json and one definition per connector.
Map<String, String> buildCatalogue({
  String id = 'cache-connectors',
  String title = 'Cache connectors',
  String base = 'https://data.cached.info/connectors/',
  int format = 1,
  required List<Map<String, dynamic>> connectors,
  Map<String, String> definitions = const {},
  String updated = '2026-10-26',
}) {
  final files = <String, String>{
    'catalogue.json': jsonEncode({
      'format': format,
      'id': id,
      'title': title,
      'maintainer': 'Cache project',
      'homepage': 'https://github.com/zvx-echo6/cache-packs/tree/main/connectors',
      'base_url': base,
      'updated': updated,
      'connectors': connectors,
    }),
  };
  for (final c in connectors) {
    final p = c['path'] as String;
    if (p.startsWith('https://') || p.startsWith('http://')) continue;
    files[p] = definitions[c['id']] ??
        miniDefinition(c['id'] as String, title: c['title'] as String, provider: c['provider'] as String, keyAlias: c['key_alias'] as String?, refresh: (c['refresh'] as int?) ?? 15);
  }
  return files;
}

/// The catalogue of the main tests: the sources the Weather and alerts page switches between, one that needs a key, and others.
Map<String, String> standardCatalogue() => buildCatalogue(connectors: [
  entry('nws-alerts-point', 'alerts', 'Weather alerts (NWS, by point)', provider: 'NWS'),
  entry('openmeteo-forecast', 'weather', 'Weather forecast (Open-Meteo)', provider: 'Open-Meteo', coverage: 'worldwide', refresh: 180),
  entry('wfigs-incidents-near', 'fire', 'Wildfires near the place (WFIGS)', provider: 'NIFC WFIGS', refresh: 30),
  entry('wfigs-perimeters-near', 'fire', 'Wildfire perimeters near the place (WFIGS)', provider: 'NIFC WFIGS', refresh: 30),
  entry('usgs-quakes-near', 'earthquakes', 'Earthquakes near the place (USGS)', provider: 'USGS', coverage: 'worldwide'),
  entry('nwps-gauges-near', 'hydrology', 'River gauges near the place (NWPS)', provider: 'NOAA NWPS', refresh: 30),
  entry('avalanche-forecast-zones', 'avalanche', 'Avalanche danger near the place (avalanche.org)', provider: 'avalanche.org', refresh: 60),
  entry('swpc-kp', 'space-weather', 'Space weather: Kp index', provider: 'NOAA SWPC', coverage: 'worldwide', featured: false),
  entry('firms-viirs-near', 'fire', 'Satellite fire detections near the place (NASA FIRMS)', provider: 'NASA FIRMS', coverage: 'worldwide', keyAlias: 'firms', docs: 'https://firms.modaps.eosdis.nasa.gov/api/area/', featured: true, refresh: 30),
  entry('idaho511-events', 'roads', 'Road conditions (Idaho 511)', provider: 'Idaho 511', coverage: 'Idaho', keyAlias: 'idaho511', docs: 'https://511.idaho.gov/developers'),
  entry('idaho511-winter-roads', 'roads', 'Winter road conditions (Idaho 511)', provider: 'Idaho 511', coverage: 'Idaho', keyAlias: 'idaho511'),
]);

/// The built-in definitions (what the app ships): weather and alerts.
List<String> builtInDefinitions() => [
  miniDefinition('alerts', title: 'Emergency alerts', provider: 'NWS', refresh: 15),
  miniDefinition('weather', title: 'Weather forecast', provider: 'Open-Meteo', refresh: 180),
];

/// A web server in memory: addresses to files, a list of what was asked, and a connection that can be down.
class FakeWeb {
  final Map<String, List<int>> files = {};
  final List<Uri> requested = [];
  bool offline = false;

  /// While set, Try it's fetch waits for it: a host that does not answer.
  Completer<void>? hold;

  /// Serves [catalogue] (see [buildCatalogue]) under [base].
  void serve(String base, Map<String, String> catalogue) {
    for (final e in catalogue.entries) {
      files['$base${e.key}'] = utf8.encode(e.value);
    }
  }

  Future<List<int>> fetch(Uri u) async {
    requested.add(u);
    if (offline) throw const NetworkProblem("Couldn't reach the server.");
    final b = files[u.toString()];
    if (b == null) throw NetworkProblem('${u.host} answered with an error (HTTP 404).');
    return b;
  }

  /// The same server as Try it of Add your own source reads it (net/fetch.dart's failures).
  Future<List<int>> tryFetch(Uri u, Duration timeout) async {
    requested.add(u);
    if (hold != null) await hold!.future;
    if (offline) throw FetchException(FetchFailure.unreachable, u.host);
    final b = files[u.toString()];
    if (b == null) throw FetchException(FetchFailure.status, u.host, status: 404);
    return b;
  }
}

/// The search core's live part, in memory. It registers whatever definition files are in the folder (as the real core does), refuses
/// the ids in [invalid], and records every call. [keys] is what the core holds: the app never reads a key back from it, and a
/// fetch of a source that needs a key uses it when the request has none (as the core's cs_live_fetch does).
class FakeLiveCore implements LiveCore {
  FakeLiveCore(this.liveDir);

  final Directory liveDir;
  final List<Map<String, dynamic>?> policies = [];
  final Map<String, String?> keys = {};
  final List<Map<String, dynamic>> fetches = [];
  final List<Map<String, dynamic>> previews = [];
  final List<String> checked = [];
  final Set<String> invalid = {};
  final Map<String, CacheSearchException> fetchErrors = {};
  final Map<String, Map<String, dynamic>> stored = {};

  /// What is stored for one place alone, by "source place-key" (a saved place's key; "at:42.54,-113.79" for where the phone
  /// is). A place without an entry here gets what [stored] has for the source.
  final Map<String, Map<String, dynamic>> storedAt = {};
  CacheSearchException? previewError;
  Map<String, dynamic> previewResult = {'valid': true, 'item_count': 1};
  List<SavedPlaceRecord> saved = [];
  final List<String> deleted = [];
  bool fetchedNew = true;

  /// While set, cs_live_get waits for it: the core busy with something else (it answers one call at a time).
  Completer<void>? busy;
  Future<Map<String, dynamic>> Function(Map<String, dynamic>)? getOverride;

  /// While set, a download waits for it (a slow provider): a test looks at the page meanwhile.
  Completer<void>? fetchGate;
  Future<void> Function(Map<String, dynamic>)? beforeFetch;

  @override
  Future<void> deleteSavedPlace(String key) async {
    deleted.add(key);
    saved = [for (final p in saved) if (p.key != key) p];
  }

  @override
  Future<Map<String, dynamic>> sources() async {
    final out = <Map<String, dynamic>>[];
    if (liveDir.existsSync()) {
      for (final f in liveDir.listSync().whereType<File>().where((f) => f.path.endsWith('.json'))) {
        final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        out.add({'id': j['id'], 'title': j['title'], 'provider': j['provider'], 'refresh_minutes': j['refresh_minutes']});
      }
    }
    return {'sources': out, 'errors': []};
  }

  @override
  Future<Map<String, dynamic>> fetch(Map<String, dynamic> request) async {
    fetches.add(request);
    await fetchGate?.future;
    await beforeFetch?.call(request);
    final e = fetchErrors[request['source']];
    if (e != null) throw e;
    // As the core does: a source whose definition needs a key is fetched with the key in the request, else with the one the core
    // was handed (setKey); with neither it answers key_missing.
    final id = '${request['source']}';
    if (_needsKey(id) && '${request['api_key'] ?? ''}'.isEmpty && (keys[id] ?? '').isEmpty) {
      throw CacheSearchException('key_missing', '$id needs the API key');
    }
    return {'fetched': fetchedNew};
  }

  /// Whether the definition of [id] in the folder says it needs a key.
  bool _needsKey(String id) {
    try {
      final f = File('${liveDir.path}/$id.json');
      if (!f.existsSync()) return false;
      final k = (jsonDecode(f.readAsStringSync()) as Map)['api_key'];
      return k is Map && k['required'] != false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<Map<String, dynamic>> get(Map<String, dynamic> request) async {
    final override = getOverride;
    if (override != null) return override(request);
    await busy?.future;
    final place = request['place'];
    final s = (place is Map ? storedAt['${request['source']} ${place['key']}'] : null) ?? stored['${request['source']}'];
    if (s == null) throw const CacheSearchException('not_found', 'nothing downloaded');
    return s;
  }

  @override
  Future<void> setFetchPolicy(Map<String, dynamic>? policy) async => policies.add(policy);

  @override
  Future<void> setKey(String sourceId, String? key) async => keys[sourceId] = key;

  @override
  Future<void> check(String definitionText) async {
    checked.add(definitionText);
    final Object? j;
    try {
      j = jsonDecode(definitionText);
    } catch (_) {
      throw const CacheSearchException('bad_json', 'definition: not JSON');
    }
    if (j is Map && invalid.contains(j['id'])) {
      throw const CacheSearchException('bad_json', 'items[0].label: missing the field "path"');
    }
  }

  @override
  Future<Map<String, dynamic>> preview(Map<String, dynamic> request) async {
    previews.add(request);
    final e = previewError;
    if (e != null) throw e;
    return previewResult;
  }

  @override
  Future<List<SavedPlaceRecord>> savedPlaces() async => saved;

  /// Everything the core was told or asked, as text: for the test that no key shows up in anything.
  String everythingSeen() => [policies, fetches, checked, ...previews.map((p) => {...p, 'api_key': null})].map((e) => jsonEncode(e)).join('\n');
}
