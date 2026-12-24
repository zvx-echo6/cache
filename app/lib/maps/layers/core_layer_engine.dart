import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache_search/cache_search.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:http/http.dart' as http;

import '../../app_fs.dart';
import '../../platform.dart' as plat;
import '../../settings/data_policy.dart';
import '../geo.dart';
import 'layer_def.dart';
import 'layer_engine.dart';
import 'tile_math.dart';
import '../../platform/app_log.dart';

/// The layer engine in the Rust core (cs_layers_*, see packages/cache_search/DESIGN-LAYERS.md): the catalogue and
/// the starter definitions, the tile server on 127.0.0.1 the map reads from, area downloads into one merged tile
/// store per layer, and the contours the core makes on the phone.
class CoreLayerEngine extends LayerEngine {
  CoreLayerEngine({
    required this.openCore,
    required this.layersConfig,
    Future<bool> Function()? connected,
    this.pollEvery = const Duration(milliseconds: 600),
    this.maxDownloadBytes = 800 * 1024 * 1024,
    this.policy,
    this.openPlanner,
    this.ownsCore = false,
    bool? reattachJobs,
    this.estimateFor = const Duration(minutes: 10),
    this.reloadTimeout = const Duration(seconds: 20),
    bool Function()? inBackground,
    @visibleForTesting this.areaIdMilliseconds,
  })  : _connected = connected ?? _platformConnected,
        reattachJobs = reattachJobs ?? plat.isWeb,
        _inBackground = inBackground ?? _appInBackground;

  /// In a browser the downloads are the server's and go on with no tab open: the core's job number is kept with the unfinished
  /// download, and a page loaded again takes the running job back (so Pause and the progress reach it). A phone's jobs end with
  /// the app, so there it is off.
  final bool reattachJobs;

  /// The layer calls' handle (null when it could not open).
  final Future<SearchCore?> Function() openCore;
  final bool ownsCore;

  /// The "layers" section of the core's config, which a download job takes along.
  final Map<String, dynamic> Function() layersConfig;
  Future<void> Function(DownloadedArea area)? beforeAreaDelete;

  @override
  Future<void> refreshInstalled() async {
    if (_core == null || _disposed) return;
    await _reloadCatalogue();
    _dropPlanner();
    _generation++;
    notifyListeners();
  }

  @override
  Future<void> deleteConfirmed(DownloadedArea area) async {
    await beforeAreaDelete?.call(area);
    await delete(area.id);
  }

  final Future<bool> Function() _connected;
  final Duration pollEvery;

  /// Whether the app is out of the front now (Home, Recents, another app). A download that ends with no connection then is the
  /// phone cutting a background app off the network, not a lost connection: it is shown Paused and Resume carries it on.
  final bool Function() _inBackground;
  @visibleForTesting
  final int Function()? areaIdMilliseconds;
  int _lastAreaIdMilliseconds = 0;

  static bool _appInBackground() {
    try {
      final s = WidgetsBinding.instance.lifecycleState;
      return s == AppLifecycleState.hidden || s == AppLifecycleState.paused;
    } catch (_) {
      return false;
    }
  }

  /// How long a look waits for the core's list after a download ended. In a browser every call goes through the server's one engine
  /// a call at a time, so the list can queue behind a long one (a size estimate); the finished download is shown done before the
  /// list is read, and a list that does not answer in this time is read again on the next look instead of holding every look off.
  final Duration reloadTimeout;

  /// The mobile data rule for downloads and catalogue updates; null: no rule.
  final DataPolicy? policy;

  /// A download bigger than this is not offered; the estimate steps down to less detail until it fits.
  final int maxDownloadBytes;

  /// Opens a second core for size estimates only, with [layersConfig] as its one section (no sources). A plan reads the layer's
  /// source over the network (a PMTiles directory, sample tiles) and can take minutes for a state, and the main core answers one
  /// call at a time: the Regions sheet's estimates held up the map's start, the Library's status and every page and picture of
  /// the reader behind them. The second core plans on its own worker, so nothing waits for them. Null: the main core plans.
  final Future<SearchCore?> Function(Map<String, dynamic> layersConfig)? openPlanner;

  /// How long an estimate is kept: the same layer, box and zooms are asked again for every region of a state (each region's
  /// off-road part is its state's pack), and every time the Regions sheet opens.
  final Duration estimateFor;

  SearchCore? _core;
  Future<SearchCore?>? _planner;
  final Map<Future<SearchCore?>, int> _planning = {};
  final Map<String, ({DateTime at, Future<AreaEstimate> estimate})> _estimates = {};
  int _port = 0;
  bool _ready = false;
  bool _online = true;
  int _generation = 0;
  StreamSubscription<ConnectionKind>? _connection;
  String? _problem;
  bool _blocked = false;
  DateTime _lastProbe = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastRefresh = DateTime.fromMillisecondsSinceEpoch(0);

  List<LayerDef> _layers = [];
  final Map<String, Map<String, dynamic>> _entries = {};
  final Map<String, DownloadedArea> _areas = {};
  final Map<String, String> _areaLayer = {};
  final Map<String, _Run> _running = {};
  Timer? _poll;
  bool _disposed = false;
  double _cacheBytes = 0;
  bool _inventoryReady = false;
  Future<void>? _inventoryLoad;

  @override
  bool get inventoryReady => _inventoryReady;

  bool _inventoryFailed = false;

  @override
  bool get inventoryFailed => _inventoryFailed;

  @override
  Future<void> loadInventory() async {
    if (_disposed || _inventoryReady || _core == null) return;
    await (_inventoryLoad ??= _loadInventory().whenComplete(() => _inventoryLoad = null));
  }

  Future<void> _loadInventory() async {
    final clock = Stopwatch()..start();
    try {
      await _loadSaved();
      await _reload();
      if (reattachJobs) await _reattach(_core!);
    } catch (_) {
      // Pages waiting for the list stop waiting; the next loadInventory tries again.
      _inventoryFailed = true;
      if (!_disposed) notifyListeners();
      rethrow;
    }
    _inventoryFailed = false;
    _inventoryReady = true;
    logInfo('Maps inventory: ${clock.elapsedMilliseconds} ms (${_areas.length} area rows, ${_entries.values.map((e) => e['download_layer']).toSet().length} stores)');
    notifyListeners();
  }

  @override
  Future<Duration?> firstBaseTileAge() async {
    if (_port == 0 || plat.isWeb) return null;
    final client = http.Client();
    try {
      final reply = await client.get(Uri.parse('$_tileBase/health')).timeout(const Duration(seconds: 1));
      final age = (jsonDecode(reply.body) as Map)['first_base_tile_age_us'];
      return age is int ? Duration(microseconds: age) : null;
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  static Future<bool> _platformConnected() async {
    try {
      final r = await Connectivity().checkConnectivity();
      return r.any((c) => c != ConnectivityResult.none);
    } catch (_) {
      return true;
    }
  }

  @override
  String? get problem => _problem;
  @override
  bool get ready => _ready;
  @override
  bool get blockedByPermission => _blocked;
  @override
  List<LayerDef> get layers => List.unmodifiable(_layers);

  @override
  String? latestVersion(String id) => _entries[id]?['latest_version'] as String? ?? super.latestVersion(id);

  @override
  String? installedVersion(DownloadedArea area) {
    final installed = _entries[area.layerId]?['installed'];
    if (installed is! Map) return null;
    for (final item in installed['areas'] as List? ?? const []) {
      if (item is Map && item['id'] == area.id) return item['version'] as String?;
    }
    return null;
  }
  @override
  bool get online => _online;

  @override
  int get sourcesGeneration => _generation;

  @override
  int get port => _port;

  Future<void>? _rechecking;

  @override
  Future<void> recheckServer() => _rechecking ??= _recheckServer().whenComplete(() {
        _rechecking = null;
      });

  Future<void> _recheckServer() async {
    final core = _core;
    if (core == null || !_ready || _disposed) return;
    try {
      final s = await core.layers('server', jsonEncode({'online': _online}));
      final port = (s['port'] as num).toInt();
      if (port == _port || _disposed) return;
      logInfo('Map tile server: listening again on a new port');
      _port = port;
      notifyListeners();
    } catch (e) {
      logError('Map tile server check', error: e);
    }
  }

  Future<void>? _starting;

  @override
  Future<void> start() => _starting ??= _startEngine().whenComplete(() => _starting = null);

  Future<void> _startEngine() async {
    if (_ready || _disposed) return;
    _problem = null;
    _blocked = false;
    try {
      final core = _core ?? await openCore();
      if (_disposed) {
        if (ownsCore) await core?.close();
        return;
      }
      _core = core;
      if (core == null) {
        _problem = 'Layers are not available on this device';
        notifyListeners();
        return;
      }
      _online = await _connected();
      if (_disposed) return;
      final s = await core.layers('server', jsonEncode({'online': _online, 'definitions': true}));
      _port = (s['port'] as num).toInt();
      // The connection coming back is heard at once, not only when the map next moves: the map then loads its sources again.
      try {
        _connection ??= policy?.probe.changes.listen((_) => unawaited(refreshOnline(force: true)));
      } catch (_) {}
      final defs = s['layers'];
      if (defs is List) {
        _readDefinitions(defs);
      } else {
        // Older cores only supply definitions as part of the inventory.
        await loadInventory();
      }
      _ready = true;
      notifyListeners();
      unawaited(refreshCatalogue());
    } catch (e, st) {
      logError('Map layers could not start', error: e, stack: st);
      final m = e.toString().toLowerCase();
      _blocked = m.contains('operation not permitted') || m.contains('permission denied') || m.contains('os error 1)');
      _problem = 'Layers are not available on this device';
      notifyListeners();
    }
  }

  /// Calls that were already waiting on the core when the engine was disposed end here, not in a listener that is gone.
  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    _connection?.cancel();
    _dropPlanner();
    if (ownsCore) unawaited(_core?.close());
    // Nothing will look at the running downloads again, so nobody may wait for them (a cancel in progress returns).
    for (final r in _running.values) {
      if (!r.done.isCompleted) r.done.complete();
    }
    super.dispose();
  }

  // ---- catalogue ----------------------------------------------------------------------------------------

  /// Reads the catalogue and what is installed from the core.
  Future<void> _reload() async {
    final j = await _core!.layers('list');
    _readDefinitions(j['layers'] as List? ?? const []);
    final vc = j['viewed_cache'];
    _cacheBytes = vc is Map ? ((vc['bytes'] as num?) ?? 0).toDouble() : 0;
    _readAreas();
  }

  void _readDefinitions(List<dynamic> rows) {
    _entries.clear();
    final defs = <LayerDef>[];
    for (final e in rows) {
      final entry = (e as Map).cast<String, dynamic>();
      try {
        final def = LayerDef.fromJson((entry['definition'] as Map).cast<String, dynamic>());
        _entries[def.id] = entry;
        defs.add(def);
      } catch (_) {
        // One definition the app cannot read does not take the others down.
      }
    }
    _layers = _ordered(_withDerivedZooms(defs));
  }

  Future<void> _reloadCatalogue() async {
    await _inventoryLoad;
    if (_inventoryReady) {
      await _reload();
      return;
    }
    final reply = await _core!.layers('server', '{"definitions":true}');
    final defs = reply['layers'];
    // Inventory may have been requested while the server reply was in flight.
    if (defs is List && !_inventoryReady) _readDefinitions(defs);
  }

  /// Hillshade and contours have no source of their own: they take their zooms and tile size from the elevation layer
  /// they are made from (contours are served from zoom 3 to 15, see DESIGN-LAYERS.md).
  List<LayerDef> _withDerivedZooms(List<LayerDef> defs) {
    final byId = {for (final d in defs) d.id: d};
    return [
      for (final d in defs)
        if (d.kind == LayerKind.hillshade || d.kind == LayerKind.contours)
          d.derivedFrom(byId[d.raw['derived_from']], minZoom: d.kind == LayerKind.contours ? 3 : null, maxZoom: d.kind == LayerKind.contours ? 15 : null)
        else
          d,
    ];
  }

  /// Drawing order, bottom first: the base map, pictures, shading, other vector layers, contours.
  List<LayerDef> _ordered(List<LayerDef> defs) {
    int rank(LayerDef d) => switch (d.kind) {
          LayerKind.basemap => 0,
          LayerKind.elevation => 1,
          LayerKind.raster => 2,
          LayerKind.hillshade => 3,
          LayerKind.vector => 4,
          LayerKind.contours => 5,
        };
    final indexed = [for (var i = 0; i < defs.length; i++) (i, defs[i])];
    indexed.sort((a, b) {
      final r = rank(a.$2).compareTo(rank(b.$2));
      return r != 0 ? r : a.$1.compareTo(b.$1);
    });
    return [for (final e in indexed) e.$2];
  }

  /// Fetches the published catalogue and each layer's latest version (needs a connection); the last copy stays in use
  /// offline.
  @override
  Future<void> refreshCatalogue() async {
    final core = _core;
    if (core == null || !_online) return;
    if (DateTime.now().difference(_lastRefresh) < const Duration(seconds: 20)) return;
    _lastRefresh = DateTime.now();
    try {
      await core.layers('refresh');
      _dropPlanner();
      await _reloadCatalogue();
      notifyListeners();
    } catch (e) {
      logError('Layer catalog refresh', error: e);
    }
  }

  @override
  Future<void> saveDefinition(String json) async {
    LayerDef.parse(json); // FormatException for what is not a definition
    try {
      await _core!.layers('save', json);
    } on CacheSearchException catch (e) {
      throw FormatException(e.message);
    }
    _dropPlanner();
    await _reloadCatalogue();
    notifyListeners();
  }

  @override
  bool canRemove(String id) => _entries[id]?['origin'] == 'user';

  @override
  Future<void> removeDefinition(String id) async {
    await _core!.layers('remove', id);
    _dropPlanner();
    await _reloadCatalogue();
    notifyListeners();
  }

  // ---- addresses ----------------------------------------------------------------------------------------

  // Where the tile server is reached. On a phone it is the core's own server on 127.0.0.1. In a browser that port belongs to the
  // machine running Cache Server, so tiles come through the server's /api/tiles route (same origin, so the sign-in cookie goes
  // along); the address is absolute because MapLibre's workers cannot resolve a relative one.
  String get _tileBase => plat.isWeb ? '${Uri.base.origin}/api/tiles' : 'http://127.0.0.1:$_port';

  // After the connection came back the addresses carry its count (the tile server ignores the query), so they are new sources to
  // MapLibre and it asks again for the tiles it had no answer for.
  String get _again => _generation == 0 ? '' : '?g=$_generation';

  @override
  String tilesUrl(String id) => '$_tileBase/layers/$id/{z}/{x}/{y}$_again';

  @override
  String tileJsonUrl(String id) => 'http://127.0.0.1:$_port/layers/$id/tilejson.json$_again';

  // ---- connection ---------------------------------------------------------------------------------------

  @override
  Future<void> refreshOnline({bool force = false}) async {
    if (!force && DateTime.now().difference(_lastProbe) < const Duration(seconds: 3)) return;
    _lastProbe = DateTime.now();
    final now = await _connected();
    if (now == _online) return;
    _online = now;
    if (now) _generation++;
    // The engine uses the network only when told it may.
    try {
      final s = await _core?.layers('server', jsonEncode({'online': now}));
      // The same call starts the tile server again if it lost its socket (a new port, in the style key).
      final p = (s?['port'] as num?)?.toInt();
      if (p != null && p != 0) _port = p;
    } catch (_) {}
    notifyListeners();
    if (now) unawaited(refreshCatalogue());
  }

  @override
  Future<bool> hasTiles(String layerId, GeoBounds view, int zoom) async {
    final def = layer(layerId);
    if (def == null || _port == 0) return false;
    final z = zoom.clamp(def.minZoom, def.maxZoom);
    final x = TileMath.tileX(view.centerLon, z);
    final y = TileMath.tileY(view.centerLat, z);
    if (plat.isWeb) {
      try {
        final res = await http.get(Uri.parse('$_tileBase/layers/$layerId/$z/$x/$y')).timeout(const Duration(seconds: 8));
        return res.statusCode == 200 || res.statusCode == 204;
      } catch (_) {
        return false;
      }
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final req = await client.getUrl(Uri.parse('http://127.0.0.1:$_port/layers/$layerId/$z/$x/$y'));
      final res = await req.close().timeout(const Duration(seconds: 8));
      await res.drain<void>();
      return res.statusCode == 200 || res.statusCode == 204;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  // ---- areas --------------------------------------------------------------------------------------------

  void _readAreas() {
    final seen = <String>{};
    for (final entry in _entries.entries) {
      final id = entry.key;
      final e = entry.value;
      final downloadLayer = (e['download_layer'] as String?) ?? id;
      final installed = e['installed'];
      if (installed is! Map) continue;
      for (final a in (installed['areas'] as List? ?? const [])) {
        final m = (a as Map).cast<String, dynamic>();
        final aid = m['id'] as String;
        final existing = _areas[_key(id, aid)];
        final run = _running[aid];
        final bbox = [for (final v in (m['bbox'] as List? ?? const [-180, -85, 180, 85])) (v as num).toDouble()];
        final area = existing ?? DownloadedArea(
          id: aid,
          layerId: id,
          bounds: GeoBounds(south: bbox[1], west: bbox[0], north: bbox[3], east: bbox[2]),
          label: (m['name'] as String?)?.isNotEmpty == true ? m['name'] as String : aid,
          minZoom: (m['minzoom'] as num?)?.toInt() ?? 0,
          maxZoom: (m['maxzoom'] as num?)?.toInt() ?? 0,
          tileRing: m['tile_ring'] == true,
          totalTiles: (m['tiles_requested'] as num?)?.toInt() ?? 0,
        );
        area
          ..bytes = (m['bytes'] as num?)?.toInt() ?? area.bytes
          ..fetchedAt = _date(m['created']) ?? area.fetchedAt
          ..sharedFrom = m['shared_from'] as String?;
        if (run == null || !run.update) {
          area
            ..doneTiles = (m['tiles_present'] as num?)?.toInt() ?? area.totalTiles
            ..phase = AreaPhase.done
            ..error = run == null ? null : area.error;
        }
        _areas[_key(id, aid)] = area;
        _areaLayer[aid] = downloadLayer;
        seen.add(_key(id, aid));
        _logArea('in the done list', id, area);
      }
      for (final p in (installed['partial'] as List? ?? const [])) {
        final m = (p as Map).cast<String, dynamic>();
        final aid = m['area'] as String;
        if (_running.containsKey(aid)) continue;
        final saved = _saved[aid];
        final area = _areas[_key(id, aid)] ??
            DownloadedArea(
              id: aid,
              layerId: id,
              bounds: saved?.bounds ?? const GeoBounds(south: -85, west: -180, north: 85, east: 180),
              label: (m['name'] as String?)?.isNotEmpty == true ? m['name'] as String : aid,
              minZoom: saved?.minZoom ?? 0,
              maxZoom: saved?.maxZoom ?? 0,
              tileRing: saved?.tileRing ?? (m['tile_ring'] == true),
              totalTiles: (m['tiles_total'] as num?)?.toInt() ?? 0,
            );
        area
          ..phase = AreaPhase.failed
          ..interrupted = area.error == null || area.interrupted
          ..error = area.error ?? 'Stopped before it finished. Tap Update to continue.';
        _areas[_key(id, aid)] = area;
        _areaLayer[aid] = downloadLayer;
        seen.add(_key(id, aid));
        _logArea('in the unfinished list', id, area);
      }
    }
    for (final e in _areas.entries) {
      if (!seen.contains(e.key) && !_running.containsKey(e.value.id)) _logArea('not listed by the core, dropped', e.value.layerId, e.value);
    }
    // Areas that were deleted, or belong to a layer that is gone, drop out unless a download is still running.
    _areas.removeWhere((k, a) => !seen.contains(k) && !_running.containsKey(a.id));
    for (final r in _running.values) {
      _areas.putIfAbsent(_key(r.area.layerId, r.area.id), () => r.area);
    }
  }

  String _key(String layer, String area) => '$layer/$area';

  final Map<String, String> _areaLogged = {};

  /// One line when an area's state under a layer entry changes (which list the core put it in, its phase, bytes and tiles, and whether
  /// a job of ours is still on it): the log of why a page can keep showing a download as running after its job ended. No addresses.
  void _logArea(String where, String layer, DownloadedArea a) {
    final text = '$where: ${a.phase.name}, ${a.bytes} B, ${a.doneTiles}/${a.totalTiles} tiles, job ${_running.containsKey(a.id) ? 'running' : 'none'}';
    if (_areaLogged[_key(layer, a.id)] == text) return;
    _areaLogged[_key(layer, a.id)] = text;
    logInfo('Layer area ${a.id} under $layer $text');
  }

  /// Reconnect to downloads already transferring on the server and clear any startup gate the previous page left closed.
  Future<void> _reattach(SearchCore core) async {
    // One download is listed under each layer that shares the store (hillshade, contours and elevation): one job, every listing.
    var changed = false;
    for (final entry in _saved.entries.toList()) {
      final id = entry.key;
      final saved = entry.value;
      final jobId = saved.job;
      if (jobId == null || _running.containsKey(id)) continue;
      final listed = [for (final a in _areas.values) if (a.id == id && a.phase == AreaPhase.failed) a];
      try {
        final job = core.attachJob(jobId);
        final p = await job.progress();
        if (!p.isFinished && p.paused != true) {
          if (listed.isEmpty) continue;
          for (final a in listed) {
            a
              ..phase = AreaPhase.running
              ..error = null
              ..interrupted = false
              ..paused = false;
          }
          _running[id] = _Run(listed.first, job, false, totalFromJob: saved.outline != null);
          _poll ??= Timer.periodic(pollEvery, (_) => _tick());
          continue;
        }
        if (!p.isFinished) await job.cancel();
        await job.free();
      } catch (_) {}
      if (listed.isEmpty) _saved.remove(id);
      saved.job = null;
      changed = true;
    }
    if (changed) await _storeSaved();
  }

  /// What was asked for, kept to carry on a download that stopped (the core's list does not hold the shape of an
  /// unfinished one). Kept in a file beside the tiles too: on iPhone the system stops a download that runs while Cache is in the
  /// background, and Update must carry it on after Cache starts again.
  final Map<String, _Saved> _saved = {};

  File? get _savedFile {
    final dir = layersConfig()['dir'];
    return dir is String && dir.isNotEmpty ? File('$dir/unfinished-downloads.json') : null;
  }

  // In a browser the layers folder is on the server, under its support root: the file is reached through AppFs.
  late final AppFs _fs = createAppFs();

  /// The layers folder relative to the support root (web only); null when the config has none or it is not under that root.
  Future<String?> _webLayersDir() async {
    final dir = layersConfig()['dir'];
    if (dir is! String || dir.isEmpty) return null;
    final root = await _fs.rootPath(AppRoot.support);
    final prefix = root.endsWith('/') ? root : '$root/';
    return dir.startsWith(prefix) ? dir.substring(prefix.length) : null;
  }

  Future<void> _loadSaved() async {
    try {
      final String text;
      if (plat.isWeb) {
        final rel = await _webLayersDir();
        final t = rel == null ? null : await _fs.readString(AppRoot.support, '$rel/unfinished-downloads.json');
        if (t == null) return;
        text = t;
      } else {
        final f = _savedFile;
        if (f == null || !await f.exists()) return;
        text = await f.readAsString();
      }
      final j = jsonDecode(text);
      if (j is! Map) return;
      for (final e in j.entries) {
        final s = _Saved.fromJson(e.value);
        if (s != null) _saved.putIfAbsent(e.key as String, () => s);
      }
    } catch (e) {
      logError('Unfinished map downloads', error: e);
    }
  }

  Future<void> _storeSaved() async {
    if (plat.isWeb) {
      try {
        final rel = await _webLayersDir();
        if (rel == null) return;
        await _fs.mkdir(AppRoot.support, rel);
        await _fs.writeStringAtomic(AppRoot.support, '$rel/unfinished-downloads.json', jsonEncode({for (final e in _saved.entries) e.key: e.value.toJson()}));
      } catch (e) {
        logError('Unfinished map downloads', error: e);
      }
      return;
    }
    final f = _savedFile;
    if (f == null) return;
    try {
      await f.parent.create(recursive: true);
      await f.writeAsString(jsonEncode({for (final e in _saved.entries) e.key: e.value.toJson()}));
    } catch (e) {
      logError('Unfinished map downloads', error: e);
    }
  }

  static DateTime? _date(Object? v) {
    if (v is String) return DateTime.tryParse(v);
    if (v is num) return DateTime.fromMillisecondsSinceEpoch(v.toInt() * 1000);
    return null;
  }

  @override
  List<DownloadedArea> areasOf(String layerId) => [for (final a in _areas.values) if (a.layerId == layerId) a];

  @override
  bool hasInstalledArea(DownloadedArea area) {
    final installed = _entries[area.layerId]?['installed'] as Map?;
    return (installed?['areas'] as List?)?.any((row) => row is Map && row['id'] == area.id) ?? false;
  }

  @override
  String downloadLayerOf(String layerId) => (_entries[layerId]?['download_layer'] as String?) ?? super.downloadLayerOf(layerId);

  @override
  int storageOf(String layerId) => ((_entries[layerId]?['installed'] as Map?)?['bytes'] as num?)?.toInt() ?? 0;

  @override
  int get storageTotal {
    final seen = <String>{};
    var total = 0;
    for (final e in _entries.entries) {
      if (seen.add((e.value['download_layer'] as String?) ?? e.key)) total += storageOf(e.key);
    }
    return total + _cacheBytes.toInt();
  }

  // ---- estimates ----------------------------------------------------------------------------------------

  /// Runs [plan] on the core that plans: the second core once it is open, else (offline, none given, or it could not open) the
  /// main one.
  Future<T> _onPlanner<T>(Future<T> Function(SearchCore core) plan) async {
    final open = openPlanner;
    if (open == null || !_online) return plan(_core!);
    final pf = _planner ??= open({...layersConfig(), 'online': true}).catchError((Object e) {
      logError('Layer size planner', error: e);
      return null;
    });
    _planning[pf] = (_planning[pf] ?? 0) + 1;
    try {
      return await plan(await pf ?? _core!);
    } finally {
      final left = _planning[pf]! - 1;
      if (left > 0) {
        _planning[pf] = left;
      } else {
        _planning.remove(pf);
        // One dropped while this estimate ran is closed once nothing plans on it.
        if (!identical(pf, _planner)) _closePlanner(pf);
      }
    }
  }

  /// The definitions or the downloaded tiles changed: the second core is opened again with them, and no estimate is kept. The old
  /// one is closed when the estimates running on it have ended.
  void _dropPlanner() {
    _estimates.clear();
    final p = _planner;
    _planner = null;
    if (p != null && !_planning.containsKey(p)) _closePlanner(p);
  }

  static void _closePlanner(Future<SearchCore?> p) => p.then((c) => c?.close()).catchError((_) {});

  @override
  Future<AreaEstimate> estimate(String layerId, GeoBounds area, {int? zoom, bool tileRing = false, List<List<List<double>>>? outline, GeoBounds? within}) {
    final key = '$layerId ${area.west} ${area.south} ${area.east} ${area.north} $zoom $tileRing $_online'
        ' ${within?.west} ${within?.south} ${within?.east} ${within?.north} ${outline == null ? '' : jsonEncode(outline).hashCode}';
    final kept = _estimates[key];
    if (kept != null && DateTime.now().difference(kept.at) < estimateFor) return kept.estimate;
    final f = _estimate(layerId, area, zoom: zoom, tileRing: tileRing, outline: outline, within: within);
    _estimates[key] = (at: DateTime.now(), estimate: f);
    // A failure (no connection, the source did not answer) is not kept: the next ask tries again.
    void forget() {
      if (identical(_estimates[key]?.estimate, f)) _estimates.remove(key);
    }
    f.then((e) {
      if (!e.allowed && e.tiles == 0) forget();
    }, onError: (Object _) => forget());
    return f;
  }

  Future<AreaEstimate> _estimate(String layerId, GeoBounds area, {int? zoom, required bool tileRing, List<List<List<double>>>? outline, GeoBounds? within}) async {
    final def = layer(layerId) ?? (throw StateError('Unknown layer'));
    final entry = _entries[layerId];
    if (def.onlineOnly || entry?['downloadable'] == false) {
      return const AreaEstimate(tiles: 0, bytes: 0, maxZoom: 0, allowed: false, problem: "This layer's terms do not allow keeping it offline.");
    }
    final bbox = [area.west, area.south, area.east, area.north];
    return _onPlanner((core) => zoom != null || tileRing || within != null
        ? _estimateFixed(core, layerId, bbox, zoom ?? def.minZoom, zoom ?? def.maxZoom, outline, tileRing: tileRing, within: within)
        : _stepDown(core, def, layerId, bbox, outline));
  }

  /// The most detail that fits: the layer's top zoom first, then one less at a time, at most five steps down.
  Future<AreaEstimate> _stepDown(SearchCore core, LayerDef def, String layerId, List<double> bbox, List<List<List<double>>>? outline) async {
    final top = def.maxZoom;
    final floor = (top - 5).clamp(def.minZoom, top);
    Map<String, dynamic>? last;
    String? problem;
    for (var z = top; z >= floor; z--) {
      final Map<String, dynamic> plan;
      try {
        plan = await core.layers('plan', jsonEncode({'layer': layerId, 'bbox': bbox, 'minzoom': def.minZoom, 'maxzoom': z, 'polygon': ?outline}));
      } on CacheSearchException catch (e) {
        if (e.code == 'offline') {
          return AreaEstimate(tiles: 0, bytes: 0, maxZoom: z, allowed: false, problem: 'The size is worked out from the source, which needs a connection.');
        }
        return AreaEstimate(tiles: 0, bytes: 0, maxZoom: z, allowed: false, problem: e.message);
      }
      last = plan;
      final bytes = (plan['estimated_bytes'] as num?)?.toInt() ?? 0;
      final problems = [for (final p in (plan['problems'] as List? ?? const [])) (p as Map).cast<String, dynamic>()];
      if (problems.any((p) => p['code'] == 'no_space')) {
        problem = 'There is not enough free space on this device for this download.';
        break;
      }
      final ok = plan['ok_to_start'] == true && bytes <= maxDownloadBytes;
      if (ok) return _estimateOf(plan, z, true, null);
      problem = problems.isNotEmpty ? (problems.first['message'] as String?) : 'This area is too big for one download.';
    }
    return _estimateOf(last ?? const {}, floor, false,
        problem ?? 'This area is too big for one download. Zoom in or draw a smaller area.');
  }

  /// Terrain packages keep their requested detail. The core still checks its source limits and available space.
  Future<AreaEstimate> _estimateFixed(SearchCore core, String layerId, List<double> bbox, int minZoom, int maxZoom,
      List<List<List<double>>>? outline, {required bool tileRing, GeoBounds? within}) async {
    return _estimateRequest(core, {
      'layer': layerId, 'bbox': bbox, 'minzoom': minZoom, 'maxzoom': maxZoom, 'polygon': ?outline,
      if (tileRing) 'tile_ring': true,
      if (within != null) 'within': [within.west, within.south, within.east, within.north],
    }, maxZoom);
  }

  @override
  Future<AreaEstimate> estimateTerrain(List<TerrainSelection> selections) async {
    final first = selections.first;
    if (selections.length == 1) {
      return estimate(first.layer, first.bounds, zoom: first.zoom, tileRing: first.tileRing, outline: first.outline);
    }
    final def = layer(first.layer) ?? (throw StateError('Unknown terrain layer'));
    Map<String, Object> area(TerrainSelection s) {
      final b = s.bounds;
      return {
        'layer': first.layer,
        'bbox': [b.west, b.south, b.east, b.north],
        'minzoom': s.zoom ?? def.minZoom, 'maxzoom': s.zoom ?? def.maxZoom,
        'polygon': ?s.outline,
        if (s.tileRing) 'tile_ring': true,
      };
    }
    return _onPlanner((core) => _estimateRequest(core, {
      ...area(first), 'union': [for (final s in selections.skip(1)) area(s)],
    }, def.maxZoom));
  }

  Future<AreaEstimate> _estimateRequest(SearchCore core, Map<String, Object> request, int maxZoom) async {
    final Map<String, dynamic> plan;
    try {
      plan = await core.layers('plan', jsonEncode(request));
    } on CacheSearchException catch (e) {
      final problem = e.code == 'offline' ? 'The size is worked out from the source, which needs a connection.' : e.message;
      return AreaEstimate(tiles: 0, bytes: 0, maxZoom: maxZoom, allowed: false, problem: problem);
    }
    final problems = [for (final p in (plan['problems'] as List? ?? const [])) (p as Map).cast<String, dynamic>()];
    if (problems.any((p) => p['code'] == 'no_space')) {
      return _estimateOf(plan, maxZoom, false, 'There is not enough free space on this device for this download.');
    }
    final ok = plan['ok_to_start'] == true;
    return _estimateOf(plan, (plan['maxzoom'] as num?)?.toInt() ?? maxZoom, ok,
        ok ? null : (problems.isNotEmpty ? problems.first['message'] as String? : null) ?? 'This area is too big for one download.');
  }

  AreaEstimate _estimateOf(Map<String, dynamic> plan, int zoom, bool allowed, String? problem) => AreaEstimate(
        tiles: (plan['tiles_to_download'] as num?)?.toInt() ?? 0,
        bytes: (plan['estimated_bytes'] as num?)?.toInt() ?? 0,
        maxZoom: zoom,
        allowed: allowed,
        problem: problem,
        tilesAlready: (plan['tiles_already'] as num?)?.toInt() ?? 0,
        bytesAlready: (plan['already_bytes'] as num?)?.toInt() ?? 0,
        requiredFreeBytes: (plan['required_free_bytes'] as num?)?.toInt(),
      );

  String _newAreaId() {
    var milliseconds = areaIdMilliseconds?.call() ?? DateTime.now().millisecondsSinceEpoch;
    if (milliseconds <= _lastAreaIdMilliseconds) milliseconds = _lastAreaIdMilliseconds + 1;
    var id = 'a$milliseconds';
    while (_saved.containsKey(id) || _running.containsKey(id) || _areaLayer.containsKey(id) || _areas.values.any((area) => area.id == id)) {
      id = 'a${++milliseconds}';
    }
    _lastAreaIdMilliseconds = milliseconds;
    return id;
  }

  @override
  Future<DownloadedArea> download(String layerId, GeoBounds area, {required String label, bool anyway = false, int? zoom, bool tileRing = false, ({double lat, double lon})? near, List<List<List<double>>>? outline, bool Function(String areaId)? allowTransfer}) async {
    await policy?.checkDownload(anyway: anyway);
    await loadInventory();
    final def = layer(layerId) ?? (throw StateError('Unknown layer'));
    final est = await estimate(layerId, area, zoom: zoom, tileRing: tileRing, outline: outline);
    if (!est.allowed) throw StateError(est.problem ?? 'This area cannot be downloaded');
    final id = _newAreaId();
    final minZoom = zoom ?? def.minZoom;
    final a = DownloadedArea(
      id: id,
      layerId: layerId,
      bounds: area,
      label: label,
      minZoom: minZoom,
      maxZoom: est.maxZoom,
      tileRing: tileRing,
      totalTiles: est.tiles,
    );
    _saved[id] = _Saved(area, minZoom, est.maxZoom, outline: outline, tileRing: tileRing);
    await _storeSaved();
    await _start(a, {
      'layer': layerId,
      'area': id,
      'name': label,
      'bbox': [area.west, area.south, area.east, area.north],
      // The core downloads only the tiles the outline touches (its box is the outline's own).
      'polygon': ?outline,
      'minzoom': minZoom,
      'maxzoom': est.maxZoom,
      if (tileRing) 'tile_ring': true,
      if (near != null) 'near': [near.lat, near.lon],
    }, update: false, totalFromJob: outline != null || tileRing, anyway: anyway, allowTransfer: allowTransfer);
    return a;
  }

  /// [totalFromJob]: the tiles to fetch are the job's count, not the estimate's (which is of the box, and an outline has fewer).
  Future<void> _start(DownloadedArea a, Map<String, dynamic> request, {required bool update, bool totalFromJob = false,
      bool anyway = false, bool Function(String areaId)? allowTransfer, bool keepOnBlocked = false}) async {
    final core = _core!;
    _estimates.clear();
    final gated = allowTransfer != null || (a.tileRing && policy != null);
    final job = await core.startJob('layer_download', {'layers': layersConfig(), ...request, if (gated) 'start_paused': true});
    a
      ..phase = AreaPhase.running
      ..error = null
      ..interrupted = false
      ..paused = false
      ..doneTiles = update ? 0 : a.doneTiles;
    _areaLayer[a.id] = (_entries[a.layerId]?['download_layer'] as String?) ?? a.layerId;
    final kept = _saved[a.id];
    if (reattachJobs && kept != null && !update) {
      kept.job = job.id;
      await _storeSaved();
    }
    final run = _running[a.id] = _Run(a, job, update, totalFromJob: totalFromJob);
    _areas[_key(a.layerId, a.id)] = a;
    _poll ??= Timer.periodic(pollEvery, (_) => _tick());
    notifyListeners();
    if (gated) {
      try {
        await policy?.checkDownload(anyway: anyway);
        if (!identical(_running[a.id], run) || _pausing.contains(a.id) || allowTransfer?.call(a.id) == false) {
          throw const CacheSearchException('cancelled', 'Download paused before it started.');
        }
        final pace = await job.set({'paused': false});
        if (pace?['paused'] != false) throw StateError('Could not start the terrain transfer.');
      } catch (_) {
        if (identical(_running[a.id], run)) {
          if (keepOnBlocked && !update) _pausing.add(a.id);
          await job.cancel();
          await run.done.future;
        }
        rethrow;
      }
    }
  }

  /// One look at every running download. The timer fires every [pollEvery] whether or not the last look has finished, and a look
  /// awaits the core several times, so two looks used to overlap: both saw the same finished job, both freed it, and a reload in
  /// one put back (as an unfinished download) the area the other had just deleted. One look at a time now: a look that finds
  /// another still running skips, and the next timer tick comes back to it.
  Future<void> _tick() async {
    if (_disposed) return;
    if (_ticking) {
      // Says why a page can show a download as running long after the server finished it: a look that never returns holds every
      // later one off (logged once a minute).
      final since = _tickStarted;
      if (since != null && DateTime.now().difference(since) > const Duration(seconds: 30) && DateTime.now().difference(_stuckLogged) > const Duration(minutes: 1)) {
        _stuckLogged = DateTime.now();
        logInfo('Layer downloads: the last look at ${_running.length} running download(s) has not finished for ${DateTime.now().difference(since).inSeconds} s');
      }
      return;
    }
    _ticking = true;
    _tickStarted = DateTime.now();
    try {
      await _look();
    } catch (e, st) {
      // A look that fails must not end the looking: the job is already out of the running list, so nothing else would read the
      // list again and the page would stay as it was.
      _reloadPending = true;
      logError('Layer downloads: a look at the running downloads failed at "$_step": ${said(e)}', error: e, stack: st);
    } finally {
      _ticking = false;
    }
  }

  DateTime? _tickStarted;
  DateTime _stuckLogged = DateTime.fromMillisecondsSinceEpoch(0);
  final Map<String, String> _lastProgressError = {};

  bool _ticking = false;

  /// Where the look is, for the line that says why one failed.
  String _step = '';

  /// Test seam: called as the look enters each step; a test throws from it to see what a look does when a step fails.
  @visibleForTesting
  void Function(String step)? stepHook;

  void _enter(String step) {
    _step = step;
    stepHook?.call(step);
  }

  /// What a thrown object is, in words safe for every log level (no file names, no addresses): its type, and for an object from
  /// the browser (a raw JS error or event, which Dart only names "JSObject") its `name` (DOMException, QuotaExceededError...).
  @visibleForTesting
  static String said(Object e) {
    String? name;
    try {
      final n = (e as dynamic).name;
      if (n is String && n.isNotEmpty && n.length <= 40) name = n;
    } catch (_) {}
    if (name != null) return '${e.runtimeType} ($name)';
    // A JS error object Dart reads only as "JSObject": its text starts with its name ("ReferenceError: x is not defined").
    final js = RegExp(r'^([A-Z][A-Za-z]*(?:Error|Exception))\b').firstMatch('$e')?.group(1);
    return js ?? '${e.runtimeType}';
  }

  /// The list could not be read in time after a download ended: the next look reads it again.
  bool _reloadPending = false;
  Future<void>? _reloadInFlight;

  Future<void> _look() async {
    final st = _LookState();
    for (final r in List.of(_running.values)) {
      if (_disposed) return;
      if (!await _lookAt(r, st)) return;
    }
    if (st.reload || _reloadPending) {
      // Tiles were added or removed: the second core reads the stores afresh.
      _enter('reload');
      _dropPlanner();
      try {
        // A read that did not answer in time is still on its way: it is waited for again, not asked a second time (that would
        // queue one more call behind a call that is already holding the others up).
        final inFlight = _reloadInFlight ??= _reload().whenComplete(() {
          _reloadInFlight = null;
        }).then((_) {
          if (_reloadPending) {
            _reloadPending = false;
            notifyListeners();
          }
        });
        await inFlight.timeout(reloadTimeout);
        _reloadPending = false;
      } on TimeoutException {
        _reloadPending = true;
        logInfo('Layer downloads: the list was not answered in ${reloadTimeout.inSeconds} s; it is read again at the next look');
      } catch (e) {
        _reloadPending = true;
        logError('Layer downloads: the list could not be read after a download ended (${said(e)})', error: e);
      }
    }
    if (_disposed) return;
    _enter('settled');
    for (final r in st.settled) {
      for (final x in _areas.values.where((x) => x.id == r.area.id)) {
        logInfo('Layer area ${x.id} after its job ended, listed under ${x.layerId}: ${x.phase.name}, ${x.bytes} B');
      }
      if (!_areas.values.any((x) => x.id == r.area.id)) logInfo('Layer area ${r.area.id} after its job ended: not listed under any layer');
    }
    if (_running.isEmpty && !_reloadPending) {
      _poll?.cancel();
      _poll = null;
    }
    if (st.changed) notifyListeners();
    // A cancel is waiting for exactly this: the job ended, its leftovers are deleted and the lists are read again.
    for (final r in st.settled) {
      if (!r.done.isCompleted) r.done.complete();
    }
  }

  /// One running download's look: its progress, and when its job ended what follows. What the look as a whole needs afterwards is kept
  /// on [st], not in locals of the look: a loop with try/catch and `continue` over locals that outlive it ran into a dart2js
  /// scope error in the browser ("changed0 is not defined"). Returns false when the engine was disposed meanwhile.
  Future<bool> _lookAt(_Run r, _LookState st) async {
    JobProgress p;
    try {
      _enter('progress');
      p = await r.job.progress().timeout(reloadTimeout);
    } catch (e) {
      if (e is! CacheSearchException || e.code != 'not_found') {
        // Log changes so a stalled row does not repeat the same error at every poll.
        final message = e.toString();
        if (_lastProgressError[r.area.id] != message) {
          _lastProgressError[r.area.id] = message;
          logError('Layer download ${r.area.id} (${r.area.layerId}): its progress could not be read (${said(e)})', error: e);
        }
        return true;
      }
      // Another tab can free a completed job. Inventory determines what is stored.
      if (_disposed) return false;
      final id = r.area.id;
      _lastProgressError.remove(id);
      _pausing.remove(id);
      _running.remove(id);
      st.settled.add(r);
      st.reload = st.changed = true;
      return true;
    }
    _lastProgressError.remove(r.area.id);
    if (_disposed) return false;
    final a = r.area;
    if (p.total > 0) {
      if (!r.update) {
        a
          ..totalTiles = a.totalTiles == 0 || r.totalFromJob ? p.total : a.totalTiles
          ..doneTiles = p.done;
      } else {
        a
          ..totalTiles = p.total
          ..doneTiles = p.done;
      }
    }
    if (p.bytes != null && !r.update) a.bytes = p.bytes!;
    st.changed = true;
    if (!p.isFinished) return true;
    logInfo('Layer download ${a.id} (${a.layerId}) ended: ${p.state.name}, ${p.done} of ${p.total} tiles${p.errorCode != null ? ', ${p.errorCode}' : ''}');
    _running.remove(a.id);
    st.settled.add(r);
    _enter('done');
    if (p.state == JobState.done && !r.update) {
      // Shown done now, from what the job said, before anything else is awaited: every call to the core can queue behind a long
      // one (in a browser, the server's one engine answers a call at a time), and a page must not keep showing 88% meanwhile.
      for (final x in _areas.values.where((x) => x.id == a.id)) {
        x
          ..phase = AreaPhase.done
          ..error = null
          ..doneTiles = p.total > 0 ? p.total : x.doneTiles;
        if (p.bytes != null) x.bytes = p.bytes!;
      }
      notifyListeners();
    }
    try {
      _enter('free');
      await r.job.free().timeout(reloadTimeout);
    } catch (_) {}
    if (_disposed) return false;
    // The phone cuts a background app off the network (Android within seconds of leaving): that is a pause, not a lost connection.
    final wasPausing = _pausing.remove(a.id);
    final cutOff = p.state == JobState.failed && (p.errorCode == 'offline' || p.errorCode == 'fetch_failed') && !r.update && _inBackground();
    final pausedNow = cutOff || (wasPausing && p.state == JobState.cancelled && !r.update);
    if (pausedNow) {
      // Paused: what it fetched stays, and so does the shape it was asked for, so Resume carries it on.
      for (final x in _areas.values.where((x) => x.id == a.id)) {
        x
          ..phase = AreaPhase.failed
          ..error = null
          ..paused = true;
      }
      st.reload = true;
      return true;
    }
    if (p.state == JobState.done || (p.state == JobState.cancelled && !r.update)) {
      // Finished, or a first download cancelled: nothing is left to carry on.
      if (_saved.remove(a.id) != null) {
        try {
          _enter('saved');
          await _storeSaved().timeout(reloadTimeout);
        } catch (_) {}
      }
    }
    if (p.state == JobState.done) {
      a.error = null;
    } else if (p.state == JobState.cancelled) {
      if (!r.update) {
        // A first download that is cancelled leaves nothing behind.
        try {
          await _deleteArea(_areaLayer[a.id] ?? a.layerId, a.id).timeout(reloadTimeout);
        } catch (_) {}
        if (_disposed) return false;
        _areas.remove(_key(a.layerId, a.id));
      }
    } else {
      a.error = words(p.errorCode, p.errorMessage);
      if (r.update) a.phase = AreaPhase.done;
    }
    st.reload = true;
    return true;
  }

  @visibleForTesting
  static String words(String? code, String? message) => switch (code) {
        'no_space' => 'There is not enough free space on this device.',
        'limit_exceeded' => "This area is too big for the layer's source.",
        'offline' || 'fetch_failed' => 'No connection. Connect and tap Update to continue.',
        // A message that holds an address (an HTTP failure) is for the log, not the row.
        _ => message == null || message.isEmpty || message.contains('://') ? 'The download stopped. Tap Update to continue.' : 'The download stopped: $message',
      };

  /// Stops a download and returns when it has ended: the core has stopped the job, a first download's partial files are deleted
  /// and the areas are listed again, so nothing of it is left to appear later.
  @override
  Future<void> cancel(String areaId) async {
    await _startingUpdates[areaId];
    final r = _running[areaId];
    if (r == null) return;
    await r.job.cancel();
    await r.done.future;
  }

  final Set<String> _pausing = {};

  @override
  Future<void> pause(String areaId) async {
    await _startingUpdates[areaId];
    final r = _running[areaId];
    if (r == null || r.update) return cancel(areaId);
    _pausing.add(areaId);
    await r.job.cancel();
    await r.done.future;
  }

  @override
  Future<void> delete(String areaId) async {
    await loadInventory();
    await _startingUpdates[areaId];
    final r = _running[areaId];
    if (r != null) {
      await r.job.cancel();
      await r.done.future;
    }
    final layer = _areaLayer[areaId] ?? _areas.values.where((a) => a.id == areaId).firstOrNull?.layerId;
    if (layer == null) return;
    await _deleteArea(layer, areaId);
    if (_saved.remove(areaId) != null) await _storeSaved();
    _dropPlanner();
    _areas.removeWhere((k, a) => a.id == areaId);
    await _reload();
    notifyListeners();
  }

  Future<void> _deleteArea(String layerId, String areaId) async {
    if (layer(downloadLayerOf(layerId))?.raw['kind'] == 'elevation') {
      await _core!.deleteTerrainArea(layersConfig(), layerId, areaId);
    } else {
      await _core!.layers('delete', jsonEncode({'layer': layerId, 'area': areaId}));
    }
  }

  @override
  Future<int?> updateSpace(DownloadedArea area) => _onPlanner((core) async {
    final plan = await core.layers('plan', jsonEncode({'layer': area.layerId, 'area': area.id, 'update': area.phase != AreaPhase.failed}));
    final bytes = plan['estimated_bytes'];
    if (plan['ok_to_start'] != true || bytes is! int) return null;
    return (plan['required_free_bytes'] as num?)?.toInt() ?? bytes + bytes ~/ 10 + (8 << 20);
  });

  final _startingUpdates = <String, Future<void>>{};

  @override
  Future<void> update(String areaId, {bool anyway = false, bool Function(String areaId)? allowTransfer}) =>
      _startingUpdates[areaId] ??= _update(areaId, anyway: anyway, allowTransfer: allowTransfer).whenComplete(() { _startingUpdates.remove(areaId); });

  Future<void> _update(String areaId, {required bool anyway, bool Function(String areaId)? allowTransfer}) async {
    await loadInventory();
    await policy?.checkDownload(anyway: anyway);
    final a = _areas.values.where((x) => x.id == areaId).firstOrNull;
    if (a == null || _running.containsKey(areaId)) return;
    final partial = a.phase == AreaPhase.failed;
    final saved = _saved[areaId];
    // An unfinished download carries on with the shape it was asked for; one with no shape kept here (from before the shape was
    // kept, or an older build) carries on with the shape the core stored for it when it started. An update names only the area:
    // the core reads its shape.
    await _start(
      a,
      partial
          ? {
              'layer': a.layerId,
              'area': areaId,
              'name': a.label,
              if (saved != null) ...{
                'bbox': [saved.bounds.west, saved.bounds.south, saved.bounds.east, saved.bounds.north],
                if (saved.outline != null) 'polygon': saved.outline,
                'minzoom': saved.minZoom,
                'maxzoom': saved.maxZoom,
                if (saved.tileRing) 'tile_ring': true,
              },
            }
          : {'layer': a.layerId, 'area': areaId, 'update': true},
      update: !partial,
      anyway: anyway,
      allowTransfer: allowTransfer,
      keepOnBlocked: true,
    );
  }
}

/// What a look at the running downloads gathers as it goes (kept off the look's locals, see [CoreLayerEngine._lookAt]).
class _LookState {
  bool changed = false;
  bool reload = false;
  final List<_Run> settled = [];
}

class _Run {
  _Run(this.area, this.job, this.update, {this.totalFromJob = false});

  /// The job's count of tiles to fetch is the total (see `_start`).
  final bool totalFromJob;

  /// Completes when the download has ended and been cleaned up (or the engine is disposed).
  final Completer<void> done = Completer<void>();
  final DownloadedArea area;
  final CoreJobHandle job;
  final bool update;
}

class _Saved {
  _Saved(this.bounds, this.minZoom, this.maxZoom, {this.outline, this.job, this.tileRing = false});

  /// The core's number for the download's job, kept in a browser so a reloaded page finds the running job again.
  int? job;
  final GeoBounds bounds;
  final int minZoom;
  final int maxZoom;
  final bool tileRing;

  /// The outline it was asked for, when not just the box: an unfinished download carries on with the same shape.
  final List<List<List<double>>>? outline;

  Map<String, dynamic> toJson() => {
        'bbox': [bounds.west, bounds.south, bounds.east, bounds.north],
        'minzoom': minZoom,
        'maxzoom': maxZoom,
        if (tileRing) 'tile_ring': true,
        if (outline != null) 'polygon': outline,
        if (job != null) 'job': job,
      };

  static _Saved? fromJson(Object? j) {
    if (j is! Map) return null;
    final b = j['bbox'], lo = j['minzoom'], hi = j['maxzoom'];
    if (b is! List || b.length != 4 || b.any((v) => v is! num) || lo is! int || hi is! int) return null;
    final v = [for (final x in b) (x as num).toDouble()];
    return _Saved(GeoBounds(south: v[1], west: v[0], north: v[3], east: v[2]), lo, hi,
        outline: _rings(j['polygon']), job: j['job'] is int ? j['job'] as int : null, tileRing: j['tile_ring'] == true);
  }

  static List<List<List<double>>>? _rings(Object? p) {
    if (p is! List) return null;
    final out = <List<List<double>>>[];
    for (final ring in p) {
      if (ring is! List) return null;
      final pts = <List<double>>[];
      for (final q in ring) {
        if (q is! List || q.length < 2 || q[0] is! num || q[1] is! num) return null;
        pts.add([(q[0] as num).toDouble(), (q[1] as num).toDouble()]);
      }
      out.add(pts);
    }
    return out.isEmpty ? null : out;
  }
}
