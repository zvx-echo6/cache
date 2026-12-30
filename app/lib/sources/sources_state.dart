import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart' show DiagnosticRecorderGetter;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import '../app_fs.dart';

import '../browse/opds.dart';
import '../chat/system_prompt.dart';
import '../chat/tool.dart';
import '../files.dart';
import '../maps/layers/starter_defs.dart';
import '../search/core_config.dart';
import '../search/icu_data.dart';
import '../search/search_access.dart';
import '../search/server_index_progress.dart';
import '../platform/app_log.dart';
import '../platform/file_worker.dart';
import '../platform.dart' as plat;

export '../sharing/share_rules.dart' show kZimNotShared;

/// One ZIM file in the sources folder.
class ZimFile {
  ZimFile({required this.path, required this.size});

  final String path;
  final int size;

  String get fileName => path.split(RegExp(r'[\\/]')).last;
  String get name =>
      fileName.replaceFirst(RegExp(r'\.zim$', caseSensitive: false), '');

  /// The catalogue identity from the file name (Kiwix's naming), or null.
  ZimOrigin? get nameOrigin => ZimOrigin.fromFileName(fileName);
}

/// Embeds search queries for the libraries that have vectors (the app's search model, and any other model a library's
/// settings name). The core uses a query vector only on a library whose settings name that model.
abstract interface class LibraryEmbedding {
  /// The model id of the app's search model.
  String get defaultModel;

  /// True when [model] is on this phone.
  bool has(String model);

  /// The query vector of [text] made with [model], or null when that model is not here.
  Future<QueryVector?> vectorFor(String model, String text);
}

/// Where a ZIM stands: its index is made on the phone, slowly, in the background.
enum ZimPhase { waiting, indexing, ready, failed }

/// The sources the user added (today: ZIM files) and the search core that reads them. Owns the core,
/// starts the index job of every new ZIM, and answers the assistant's search and read calls.
class SourcesState extends ChangeNotifier implements SearchAccess {
  SourcesState({
    this.diagnostics,
    this.zimsDirOverride,
    this.indexesDirOverride,
    this.nativeFactory,
    this.coreExtras,
    bool indexAtStartup = true,
  }) : _indexMaintenanceAllowed = indexAtStartup;

  final DiagnosticRecorderGetter? diagnostics;

  /// Test hooks.
  final Directory? zimsDirOverride;
  final Directory? indexesDirOverride;
  final CsNativeFactory? nativeFactory;

  /// Test hook: the cs_open sections besides the sources. By default they are built from the app's folders ([buildCoreExtras]).
  final Map<String, dynamic>? coreExtras;

  /// Embeds the query for libraries searched by meaning (set at start to the app's search model); null searches by keywords.
  LibraryEmbedding? embedding;

  Directory? zimsDir;
  Directory? indexesDir;
  List<ZimFile> zims = [];

  /// In a browser: removes a ZIM on the device (its files and index). Set by the app at start; null on a phone.
  Future<void> Function(ZimFile z, {required bool groupDelete})? removeOnDevice;
  Future<bool> Function(ZimFile z)? holdGroupZim;

  /// In a browser: the size of each ZIM on the device, by file name (the core's status does not carry it).
  Map<String, int> _deviceSizes = const {};

  /// A browser: the sizes of the device's ZIM files, by file name, for the Library list.
  void setDeviceSizes(Map<String, int> sizes) {
    if (!plat.isWeb || mapEquals(_deviceSizes, sizes)) return;
    _deviceSizes = sizes;
    _scanServer();
    notifyListeners();
  }

  /// The libraries' source entries (set by the libraries' state, libraries_state.dart); they join the ZIMs in the list the
  /// core is given.
  List<SourceConfig> Function()? librarySources;

  SearchCore? _core;

  /// Why search cannot be used on this device, or null.
  String? unavailable;

  /// The last problem to show on the Sources screen (copy or index failure).
  String? error;

  /// 0..1 while a file is being copied in, else null.
  double? copyProgress;
  String? copyName;

  final Map<String, SourceStatus> _status = {};
  final Map<String, CoreJobHandle> _jobs = {};
  final Map<String, JobProgress> _progress = {};
  final Map<String, String> _failed = {};
  Timer? _poll;
  /// The refresh running, and whether another was asked for meanwhile (it runs right after, so a caller that waits on
  /// refresh always sees a list made after it asked: the libraries' state relies on that before it moves a library).
  Future<void>? _refreshing;
  bool _refreshAgain = false;
  String? _appliedSourcePlan;
  int _indexRevision = 0;
  int? _placesApplied;
  int? _placesRequested;
  Future<void>? _refreshingPlaces;

  bool get coreReady => _core != null;
  bool _opening = false;
  bool _indexMaintenanceAllowed;
  bool get coreOpening => _opening && !coreReady && unavailable == null;

  final Completer<SearchCore?> _coreOpened = Completer<SearchCore?>();
  final Completer<SearchCore> _everOpened = Completer<SearchCore>();
  Future<SearchCore?>? _retrying;

  /// The core once the latest start has finished (null when it could not open): the first start, or a [retryCore] that is
  /// running. The map's layer engine waits for it.
  Future<SearchCore?> whenCoreReady() {
    final core = _core;
    if (core != null) return Future.value(core);
    return _retrying ?? _coreOpened.future;
  }

  final Completer<Map<String, dynamic>?> _configBuilt = Completer<Map<String, dynamic>?>();

  /// The sections of the cs_open config besides the sources ([openedExtra]) once they are built, before the core opens its
  /// sources (the car's own places handle, car/car_places.dart, opens with some of them); null when they could not be built.
  Future<Map<String, dynamic>?> whenConfigReady() => _configBuilt.future;

  /// Completes when the core opens, at the first start or at a later [retryCore]; never when it does not open. What the app
  /// starts once the core is up waits on this, so a core opened by Try again starts it too.
  Future<SearchCore> whenCoreOpen() => _everOpened.future;

  /// Starts the core again when it could not open (Ask's Try again); a start already running is shared, and an open core is
  /// returned as it is. Null when it still could not open.
  Future<SearchCore?> retryCore() {
    final core = _core;
    if (core != null) return Future.value(core);
    if (!_coreOpened.isCompleted) return _coreOpened.future;
    return _retrying ??= () async {
      _opening = true;
      unavailable = null;
      notifyListeners();
      try {
        final opened = await _openCore();
        if (opened != null) {
          await _applyFix();
          unawaited(refresh());
        }
        return opened;
      } finally {
        _opening = false;
        _retrying = null;
      }
    }();
  }

  Map<String, dynamic> _extra = const {};

  /// The "layers" section of the core's config, which a layer download job takes along.
  Map<String, dynamic> get layersSection =>
      _mapConfig ?? ((_extra['layers'] as Map?) ?? const {}).cast<String, dynamic>();

  Map<String, dynamic>? _mapConfig;
  Future<Map<String, dynamic>>? _preparingLayers;

  Future<Map<String, dynamic>> _prepareLayers() => _preparingLayers ??= () async {
    try {
      if (coreExtras case {'layers': final Map layers}) {
        return _mapConfig = layers.cast<String, dynamic>();
      }
      final support = Directory(await appSupportPath());
      final definitions = Directory('${support.path}/layer-defs');
      await installStarterLayers(definitions);
      return _mapConfig = {...buildLayerConfig(support, definitions: definitions), 'online': false};
    } catch (_) {
      _preparingLayers = null;
      rethrow;
    }
  }();

  /// The map's worker opens only the shared layers. ZIM, ICU, Regions and notebook recovery run on the search worker.
  Future<SearchCore?> openMapLayers() async {
    if (plat.isWeb) return whenCoreReady();
    final layers = await _prepareLayers();
    return SearchCore.open(const [], extra: {'layers': layers},
        native: nativeFactory ?? _defaultNative, diagnostics: diagnostics);
  }

  /// The sections of the config beyond the sources, as they were when the core was opened (the map's search and routing
  /// look for `places` and `routing` here).
  Map<String, dynamic> get openedExtra => _extra;

  Future<void> init() async {
    _opening = true;
    notifyListeners();
    // In a browser the server owns the sources and their folders: nothing is scanned or created here, and the list comes from
    // the core's status.
    SearchCore? core;
    try {
      if (!plat.isWeb) {
        zimsDir = zimsDirOverride ?? await _defaultZimsDir();
        indexesDir = indexesDirOverride ?? Directory('${await appSupportPath()}/indexes');
        await zimsDir!.create(recursive: true);
        await indexesDir!.create(recursive: true);
        await _scanLocal();
      }
      notifyListeners();
      core = await _openCore();
    } catch (e, stack) {
      _noteOpenError(e, stack);
    } finally {
      _opening = false;
      if (!_coreOpened.isCompleted) _coreOpened.complete(core);
    }
    if (core == null) return;
    await _applyFix();
    await refresh();
  }

  /// One start of the core: null (with [unavailable] saying why) when it could not open.
  Future<SearchCore?> _openCore() async {
    final SearchCore core;
    final clock = Stopwatch()..start();
    try {
      // In a browser the server opens the core with its own config (open is answered there), so nothing is built here.
      final extra = _extra = coreExtras ?? (plat.isWeb ? await _webExtras() : await _defaultExtras());
      logInfo('Search startup: config ready ${clock.elapsedMilliseconds} ms');
      if (!_configBuilt.isCompleted) _configBuilt.complete(extra);
      final configs = plat.isWeb ? const <SourceConfig>[] : _configs();
      final plan = plat.isWeb ? null : await _sourcePlan(configs);
      final opening = Stopwatch()..start();
      core = await SearchCore.open(
        configs,
        extra: extra,
        native: nativeFactory ?? _defaultNative,
        diagnostics: diagnostics,
      );
      logInfo('Search startup: core open ${opening.elapsedMilliseconds} ms');
      _appliedSourcePlan = plan;
    } catch (e, stack) {
      _noteOpenError(e, stack);
      return null;
    }
    _core = core;
    // A browser shares one engine with every tab: each tool request carries this tab's own position and web search setting.
    if (plat.isWeb) core.requestContext = () => (location: requestLocation, web: webForRequest?.call());
    unavailable = null;
    if (!_everOpened.isCompleted) _everOpened.complete(core);
    notifyListeners();
    logInfo('Search core opened in ${clock.elapsedMilliseconds} ms (${_configs().length} sources)');
    unawaited(_logOpenTimings(core));
    return core;
  }

  void _noteOpenError(Object error, StackTrace stack) {
    logError('Search core startup failed', error: error, stack: stack);
    if (!_configBuilt.isCompleted) _configBuilt.complete(null);
    unavailable = error is CacheSearchException ? error.message : 'Search is not available on this device';
    if (!_closed) notifyListeners();
  }

  /// The core's own lines about how long its open took (the ZIM opens and the steps after them), into the log.
  Future<void> _logOpenTimings(SearchCore core) async {
    try {
      for (final line in await core.openTimings()) {
        logInfo(line);
      }
    } catch (_) {}
  }

  /// In a browser the server holds the folders, so the config sections come from it (`server.features`): the whole `extras` the
  /// server's engine was opened with, as the phone has them in [openedExtra] (`layers` for the map's layer engine, `routing` and
  /// `places` for map search, Directions and guidance, ...). The server leaves `routing` out when it has no road router, so
  /// the browser then shows what a phone without one shows. Without an answer the sections are empty, as they were.
  Future<Map<String, dynamic>> _webExtras() async {
    try {
      return webExtrasFrom(await HttpTransport(diagnostics: diagnostics).call('server.features', const {}));
    } catch (e) {
      logError('Server features', error: e);
      return const <String, dynamic>{};
    }
  }

  /// The `extras` of a `server.features` reply (see the helper's FeaturesOp): every section, empty when the reply has none.
  @visibleForTesting
  static Map<String, dynamic> webExtrasFrom(Object? features) {
    final extras = features is Map ? features['extras'] : null;
    return extras is Map ? extras.cast<String, dynamic>() : const <String, dynamic>{};
  }

  static CsNative _defaultNative() => FfiCsNative.open();

  Future<Map<String, dynamic>> _defaultExtras() async {
    final files = Directory(await appFilesPath());
    final support = Directory(await appSupportPath());
    final libraryDir = plat.isAndroid ? await inventoryFileWorker.run('/proc/self/maps', _findNativeLibraryDir) : null;
    // libzim reads its ICU data from the folder ICU_DATA names, so this comes before the first cs_open.
    final icu = Stopwatch()..start();
    try {
      await installIcuData(supportDir: support, libDir: libraryDir, detectLibrary: false);
    } catch (e) {
      logError('ICU data', error: e);
    }
    logInfo('Search startup: ICU ready ${icu.elapsedMilliseconds} ms');
    Map<String, dynamic>? layers;
    try {
      layers = await _prepareLayers();
    } catch (e) {
      logError('Map definitions', error: e);
    }
    // The core reads live source definitions from here; the weather part of the app keeps in it the ones that are switched on.
    try {
      await Directory('${files.path}/live-defs').create(recursive: true);
    } catch (e) {
      logError('Live sources', error: e);
    }
    final extras = buildCoreExtras(
      filesDir: files,
      supportDir: support,
      shim: shimPath(libraryDir),
    );
    if (layers == null) {
      extras.remove('layers');
    } else {
      extras['layers'] = layers;
    }
    return extras;
  }

  static String? _findNativeLibraryDir(String mapsFile) => nativeLibraryDir(mapsFile: mapsFile);

  /// The core, for the tools and the host that feed it (null until it is open).
  SearchCore? get core => _core;

  /// The phone's GPS fix for the tools that default to "where I am"; null forgets it.
  Future<bool> setLocation(
    double? lat,
    double? lon, {
    double accuracyM = -1,
    DateTime? at,
  }) async {
    _fix = lat == null || lon == null
        ? null
        : (lat, lon, accuracyM, at ?? DateTime.now());
    return _applyFix();
  }

  (double, double, double, DateTime)? _fix;

  /// This tab's web search setting for a tool request (`{provider, reference, online}`, or null when off); set by the app.
  Map<String, dynamic>? Function()? webForRequest;

  /// This tab's position as the tool requests carry it (the values [setLocation] sends the core), or null with none.
  Map<String, dynamic>? get requestLocation {
    final f = _fix;
    if (f == null) return null;
    return {'lat': f.$1, 'lon': f.$2, 'accuracyM': f.$3, 'fixedAt': isoWithOffset(f.$4)};
  }

  /// Sends the latest fix to the core; also done once the core is open, for a fix that came before it.
  Future<bool> _applyFix() async {
    final core = _core;
    if (core == null) return false;
    final f = _fix;
    try {
      if (f == null) {
        await core.clearLocation();
      } else {
        await core.setLocation(
          f.$1,
          f.$2,
          accuracyM: f.$3,
          fixedAt: isoWithOffset(f.$4),
        );
      }
      return true;
    } catch (_) {
      // Report unsuccessful synchronization without preventing ordinary chat.
      return false;
    }
  }

  Future<Directory> _defaultZimsDir() async {
    return Directory('${await appFilesPath()}/zims');
  }

  String _indexDir(ZimFile z) => '${indexesDir!.path}/${z.fileName}.idx';

  List<SourceConfig> _configs() => [
    for (final z in zims)
      SourceConfig.zim(path: z.path, indexDir: _indexDir(z)),
    ...?librarySources?.call(),
  ];

  /// The fields of the core's config that cs_set_sources takes again each time: the indexes folder (a snapshot there is attached
  /// to its source when the sources are set).
  Map<String, dynamic> get _setSourcesExtra => {if (_extra['indexes_dir'] != null) 'indexes_dir': _extra['indexes_dir']};

  Future<String> _sourcePlan(List<SourceConfig> configs) async {
    final revision = _indexRevision;
    final inventory = await Future.wait([
      for (final c in configs) FileStat.stat(c.path),
    ]);
    return jsonEncode([
      openConfigJson(configs, extra: _setSourcesExtra),
      revision,
      for (final stat in inventory) [stat.type.toString(), stat.size, stat.modified.microsecondsSinceEpoch, stat.changed.microsecondsSinceEpoch],
    ]);
  }

  Future<void> _applySources(SearchCore core) async {
    final configs = _configs();
    final plan = await _sourcePlan(configs);
    if (plan == _appliedSourcePlan) return;
    await core.setSources(configs, extra: _setSourcesExtra);
    _appliedSourcePlan = plan;
  }

  /// The device's syncable indexes folder (the core config's indexes_dir), or null without one: ZIM and library keyword indexes
  /// are built there, as snapshots that sync to every device with the same source.
  String? get syncIndexesDir => _extra['indexes_dir'] as String?;

  /// What the core last said about every source.
  Iterable<SourceStatus> get statuses => _status.values;

  /// What the core last said about the source at [path] (a ZIM file, or a library's shard folder), or null.
  SourceStatus? statusAt(String path) => _status[path];

  /// Reads the core's status again without changing the source list.
  Future<void> reloadStatus() async {
    final core = _core;
    if (core == null) return;
    try {
      await _readStatus(core);
    } catch (e) {
      error = _words(e);
    }
    notifyListeners();
  }

  /// Where unfinished downloads wait, on the same file system as the ZIMs so finishing is a rename.
  Directory get partialDir => Directory('${zimsDir!.path}/.partial');

  File _originFile(String zimPath) => File('$zimPath.origin.json');
  File _iconFile(String zimPath) => File('$zimPath.icon.png');

  /// The ZIM's own icon, kept as a cache file of its own (not `.icon.png`): that one is the person's choice or the catalogue's and
  /// travels to the person's other devices, while this one is read from the ZIM itself and each device makes it for itself.
  File _illustrationFile(String zimPath) => File('$zimPath.illustration.png');

  /// The ZIMs whose own icon was asked for in this run, so a ZIM without one is asked once, not at every redraw.
  final Set<String> _illustrationAsked = {};
  bool _closed = false;

  /// The icon to show for [z]: the one saved when the ZIM came from the catalogue (or that the person chose), else the ZIM's own
  /// (`Illustration_48x48@1`) once it has been read, else null (a letter). The ZIM's own is read lazily and the rows are told
  /// when it arrives, so this never waits.
  File? iconOf(ZimFile z) {
    if (plat.isWeb) return null;
    final f = _iconFile(z.path);
    if (f.existsSync()) return f;
    final own = _illustrationFile(z.path);
    if (own.existsSync()) return own;
    _readIllustration(z);
    return null;
  }

  /// True when a picture is saved for [z] (`.icon.png`: the person's choice or the catalogue's); that one shows over the ZIM's own.
  bool hasSavedIcon(ZimFile z) => !plat.isWeb && _iconFile(z.path).existsSync();

  /// Saves [png] as [z]'s icon (the catalogue's), replacing the old one in one step, and tells the rows.
  Future<void> saveIcon(ZimFile z, Uint8List png) async {
    await writeBytesAtomic(_iconFile(z.path), png);
    if (!_closed) notifyListeners();
  }

  /// The ZIM's own icon read through the core now (null when it has none or there
  /// is no core). The browser keeps these bytes in memory as its icon fallback.
  Future<Uint8List?> illustrationBytes(ZimFile z) async {
    final core = _core, id = idOf(z);
    if (core == null || id == null) return null;
    return core.zimIllustration(id);
  }

  /// Reads [z]'s own icon again and replaces the cached `.illustration.png`. False when the ZIM has none (the cache is kept as it was).
  /// Never touches `.icon.png`.
  Future<bool> refreshIllustration(ZimFile z) async {
    try {
      final png = await illustrationBytes(z);
      if (png == null || png.isEmpty) return false;
      await writeBytesAtomic(_illustrationFile(z.path), png);
      _illustrationAsked.add(z.path);
      if (!_closed) notifyListeners();
      return true;
    } catch (e) {
      logError('ZIM icon', error: e);
      return false;
    }
  }

  void _readIllustration(ZimFile z) {
    final core = _core, id = idOf(z);
    if (core == null || id == null || !_illustrationAsked.add(z.path)) return;
    unawaited(() async {
      try {
        final png = await core.zimIllustration(id);
        if (png == null || png.isEmpty) return;
        await writeBytesAtomic(_illustrationFile(z.path), png);
        if (!_closed) notifyListeners();
      } catch (e) {
        logError('ZIM icon', error: e);
      }
    }());
  }

  /// What this ZIM is in the catalogue's terms: the record saved at install, else the file name's.
  ZimOrigin? originOf(ZimFile z) {
    if (plat.isWeb) return z.nameOrigin;
    try {
      final f = _originFile(z.path);
      if (f.existsSync()) {
        return ZimOrigin.fromJson(
          (jsonDecode(f.readAsStringSync()) as Map).cast<String, dynamic>(),
        );
      }
    } catch (_) {}
    return z.nameOrigin;
  }

  /// The ZIM's own title from its metadata (the file name until the core has opened it).
  String titleOf(ZimFile z) {
    final t = _status[z.path]?.title;
    if (t != null && t.isNotEmpty) return t;
    final o = originOf(z);
    if (o != null && o.title.isNotEmpty) return o.title;
    return z.name;
  }

  /// The ZIM's UUID (the id its addresses use), or null until the core has opened it.
  String? idOf(ZimFile z) => _status[z.path]?.id;

  ZimFile? zimById(String id) {
    for (final z in zims) {
      if (idOf(z) == id) return z;
    }
    return null;
  }

  void _scanServer() {
    final found = <ZimFile>[];
    // The server's ZIMs, as the core lists them.
    for (final s in _status.values) {
      if (s.kind == 'zim') found.add(ZimFile(path: s.path, size: _deviceSizes[s.path.split(RegExp(r'[\\/]')).last] ?? 0));
    }
    found.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    zims = found;
  }

  Future<void> _scanLocal() async {
    final path = zimsDir?.path;
    if (path == null) return;
    final found = await inventoryFileWorker.run(path, _readZims);
    if (!_closed && zimsDir?.path == path) zims = found;
  }

  static List<ZimFile> _readZims(String path) => [
    for (final file in Directory(path).listSync().whereType<File>())
      if (file.path.toLowerCase().endsWith('.zim')) ZimFile(path: file.path, size: file.lengthSync()),
  ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

  ZimPhase phaseOf(ZimFile z) {
    if (_failed.containsKey(z.path)) return ZimPhase.failed;
    final s = _status[z.path];
    if (s == null) return ZimPhase.waiting;
    if (s.error != null) return ZimPhase.failed;
    if (s.searchable) return ZimPhase.ready;
    if (_jobs.containsKey(z.path) || s.building) return ZimPhase.indexing;
    return ZimPhase.waiting;
  }

  /// Indexing progress 0..1, or null if not known.
  double? indexFraction(ZimFile z) => _progress[z.path]?.fraction ?? _serverFraction[z.path];

  // ---- in a browser: the server indexes, this only watches

  /// The server's index jobs (server/helper/bin/index_driver.dart) are started and driven there, after it opens and after every
  /// rescan; a browser does not start index jobs. It reads the core's status again every 2 seconds while a ZIM or library is
  /// still waiting for its index, and asks the server how far each job is (`index.state`), so the Library moves from "Waiting to
  /// index" to the progress to ready by itself. A job the server could not finish is shown as "Can't be read".
  Timer? _serverWatch;
  bool _watchReading = false;
  final Map<String, double?> _serverFraction = {};

  bool get _serverWorkLeft => _status.values.any((s) {
        if (s.building || s.opening || s.updating) return true;
        return s.kind == 'zim' && s.error == null && !s.searchable && !_failed.containsKey(s.path);
      });

  /// In a browser: whether the server's index work is paused by the person (Catalog's Pause all) and whether there is any, as the
  /// server says (`index.pause`). The same Pause and Resume as the phone's, working on the server's work.
  bool serverIndexPaused = false;
  bool serverIndexBusy = false;
  bool _pauseReading = false;

  /// In a browser: the server's index work for the Library's overview line and queue sheet (fed by the watcher below).
  late final ServerIndexProgress serverIndex = ServerIndexProgress(
    setPaused: setServerIndexPaused,
    retryKey: (key) async {
      final core = _core;
      if (core == null) return;
      try {
        await core.indexRetry(key);
      } on CacheSearchException catch (e) {
        error = _words(e);
      }
      _watchServerIndexing();
      unawaited(_readServerIndexing());
      notifyListeners();
    },
    // the server's keys end in the source id ("seal:zim/<id>", "zim-epub/<id>") or are the ZIM's path
    titleOf: (key) {
      final last = key.substring(key.lastIndexOf('/') + 1);
      final z = zimById(last) ?? zims.where((o) => o.path == key || o.fileName == last).firstOrNull;
      return z == null ? null : titleOf(z);
    },
  );

  Future<void> _readServerPause() async {
    final core = _core;
    if (core == null || _pauseReading) return;
    _pauseReading = true;
    try {
      final r = await core.indexPause();
      serverIndex.setPausedState(r.paused);
      if (r.paused != serverIndexPaused || r.busy != serverIndexBusy) {
        serverIndexPaused = r.paused;
        serverIndexBusy = r.busy;
        // Work that began, or a Pause from another tab: the watcher must run to see it change again.
        _keepServerWatch();
        notifyListeners();
      }
    } on CacheSearchException {
      // A server older than index.pause: there is nothing to pause.
    } finally {
      _pauseReading = false;
    }
  }

  /// Pause all (true) or Resume (false) for the server's index work.
  Future<void> setServerIndexPaused(bool paused) async {
    final core = _core;
    if (core == null) return;
    try {
      final r = await core.indexPause(paused);
      serverIndexPaused = r.paused;
      serverIndexBusy = r.busy;
      serverIndex.setPausedState(r.paused);
    } on CacheSearchException catch (e) {
      error = _words(e);
    }
    _watchServerIndexing();
    notifyListeners();
  }

  void _watchServerIndexing() {
    if (!plat.isWeb) return;
    unawaited(_readServerPause());
    _keepServerWatch();
  }

  /// The 2-second watcher runs while a ZIM waits for its keyword index, and also while the server says it has index work or that
  /// the work is paused: seals, EPUBs, captions and PDFs go on long after the keyword indexes, and the Pause all / Resume button
  /// must follow them (each round reads `index.pause` again).
  void _keepServerWatch() {
    if (_closed || (!_serverWorkLeft && !serverIndexBusy && !serverIndexPaused && !serverIndex.busy)) {
      _serverWatch?.cancel();
      _serverWatch = null;
      return;
    }
    _serverWatch ??= Timer.periodic(const Duration(seconds: 2), (_) => unawaited(_readServerIndexing()));
  }

  Future<void> _readServerIndexing() async {
    final core = _core;
    if (core == null || _watchReading) return;
    _watchReading = true;
    try {
      await _readStatus(core);
      try {
        final all = await core.indexStateAll();
        final state = all.jobs;
        // the one watcher hands the server's queue to the Library's index line and sheet
        serverIndex.update(all.queue, hold: all.hold);
        _serverFraction
          ..clear()
          ..addEntries([for (final e in state.entries) if (e.value.error == null) MapEntry(e.key, e.value.fraction)]);
        // On a browser nothing else puts a ZIM in _failed: it mirrors what the server says.
        _failed
          ..clear()
          ..addEntries([for (final e in state.entries) if (e.value.error != null) MapEntry(e.key, e.value.error!)]);
      } on CacheSearchException {
        // A server older than index.state: only the status is read.
        serverIndex.update(null);
      }
      _scanServer();
    } catch (e) {
      error = _words(e);
    } finally {
      _watchReading = false;
      _watchServerIndexing();
      notifyListeners();
    }
  }

  /// Why a ZIM failed, in words for people.
  String? failureOf(ZimFile z) =>
      _failed[z.path] ?? _status[z.path]?.error?.message;

  /// Articles the ZIM's index holds, once ready.
  int docsOf(ZimFile z) => _status[z.path]?.docs ?? 0;

  /// The line for Home's Reading card.
  String get summary {
    if (unavailable != null) return 'Not available';
    if (zims.isEmpty) return 'No sources yet';
    final ready = zims.where((z) => phaseOf(z) == ZimPhase.ready).length;
    final indexing = zims
        .where((z) => phaseOf(z) == ZimPhase.indexing)
        .toList();
    if (indexing.isNotEmpty) {
      final f = indexFraction(indexing.first);
      return f == null
          ? 'Indexing…'
          : 'Indexing ${(f * 100).toStringAsFixed(0)}%';
    }
    return ready == 1 ? '1 source' : '$ready sources';
  }

  /// The core reads places on demand on open. Only recheck when the regions engine reports a changed inventory.
  Future<void> refreshRegionPlaces(int generation) async {
    if (_extra['places'] is! Map || _core == null) return;
    _placesRequested = generation;
    await (_refreshingPlaces ??= _applyPlaces().whenComplete(() => _refreshingPlaces = null));
  }

  Future<void> _applyPlaces() async {
    try {
      while (_placesRequested != _placesApplied) {
        final generation = _placesRequested;
        await _core!.refreshPlaces();
        _placesApplied = generation;
      }
    } catch (_) {
      // A core older than cs_places_refresh keeps the packs it opened with.
    }
  }

  /// Scans the folder again, hands the list to the core and starts the index job of every ZIM that has none.
  Future<void> refreshIndexes() {
    _indexRevision++;
    return refresh();
  }

  void startIndexMaintenance() {
    _indexMaintenanceAllowed = true;
    if (coreReady && !_closed) unawaited(refresh());
  }

  Future<void> refresh() {
    final running = _refreshing;
    if (running != null) {
      _refreshAgain = true;
      return running;
    }
    return _refreshing = () async {
      do {
        _refreshAgain = false;
        await _refreshOnce();
      } while (_refreshAgain);
    }().whenComplete(() => _refreshing = null);
  }

  Future<void> _refreshOnce() async {
    try {
      if (!plat.isWeb) await _scanLocal();
      if (_closed) return;
      final core = _core;
      if (core == null) return;
      if (plat.isWeb) {
        // The server keeps the source list and builds the indexes; only its status is read.
        await _readStatus(core);
        _scanServer();
        _watchServerIndexing();
        return;
      }
      await _applySources(core);
      await _readStatus(core);
      if (!_indexMaintenanceAllowed) return;
      await _dropOrphanIndexes();
      if (_closed) return;
      for (final z in zims) {
        final s = _status[z.path];
        if (s == null ||
            s.error != null ||
            s.searchable ||
            s.building ||
            _jobs.containsKey(z.path) ||
            _failed.containsKey(z.path)) {
          continue;
        }
        await _startIndex(core, z);
      }
    } catch (e) {
      error = _words(e);
    } finally {
      // a refresh that was under way when the state was disposed ends quietly
      if (!_closed) notifyListeners();
    }
  }

  /// Deletes the search index of every ZIM that is no longer in the folder (deleted by hand, or by the sync), except one
  /// a job is still building. Run after the core is given the new list, so it no longer has those indexes open.
  Future<void> _dropOrphanIndexes() async {
    final dir = indexesDir;
    if (dir == null || !await dir.exists()) return;
    String base(String path) => path.split(RegExp(r'[\\/]')).last;
    // Tidying only: a folder that cannot be read or removed does not stop the indexing of new ZIMs.
    try {
      final folders = await inventoryFileWorker.run(dir.path, _indexFolders);
      final keep = {
        for (final z in zims) '${z.fileName}.idx',
        for (final s in _status.values) if (s.building) '${base(s.path)}.idx',
      };
      for (final path in folders) {
        if (_closed) return;
        final name = base(path);
        if (keep.contains(name) || _jobs.keys.any((source) => '${base(source)}.idx' == name)) continue;
        try {
          await Directory(path).delete(recursive: true);
        } catch (e) {
          logError('Could not remove an index', error: e, detail: name);
        }
      }
    } catch (e) {
      logError('Could not read the indexes folder', error: e);
    }
  }

  static List<String> _indexFolders(String path) => [
    for (final directory in Directory(path).listSync().whereType<Directory>())
      if (directory.path.endsWith('.idx')) directory.path,
  ];

  final Set<String> _loggedStatus = {};

  /// Snapshots the core found unusable and removed on this device: sync never fetches them again (indexes_share.dart).
  List<RejectedSnapshot> rejected = const [];

  Future<void> _readStatus(SearchCore core) async {
    _status
      ..clear()
      ..addEntries([for (final s in await core.status()) MapEntry(s.path, s)]);
    try {
      rejected = await core.rejectedSnapshots();
    } catch (_) {
      rejected = const [];
    }
    // One line per change, for logcat: where each source's keyword search comes from (the ZIM's own Xapian index through libzim).
    for (final s in _status.values) {
      final problem = s.error;
      final line = 'cache source ${s.title}: indexed=${s.indexed} keyword_source=${s.keywordSource} docs=${s.docs}${problem == null ? '' : ' error=${problem.code}'}';
      if (_loggedStatus.add(line)) {
        logInfo(line);
        if (problem != null) logError('Source opening failed (${problem.code})', error: problem, detail: s.path);
      }
    }
  }

  Future<void> _startIndex(SearchCore core, ZimFile z) async {
    try {
      // Into the indexes folder when there is one (a snapshot that syncs), else beside the other ZIM indexes.
      final shared = syncIndexesDir;
      _jobs[z.path] = await core.startJob('index_zim', {
        'zim_path': z.path,
        if (shared != null) 'indexes_dir': shared else 'index_dir': _indexDir(z),
        'heap_mb': 200,
      });
      _poll ??= Timer.periodic(const Duration(seconds: 1), (_) => _pollJobs());
    } on CacheSearchException catch (e) {
      if (e.code != 'busy') _failed[z.path] = e.message;
    }
  }

  bool _polling = false;

  Future<void> _pollJobs() async {
    if (_polling) return;
    _polling = true;
    try {
      var finished = false;
      for (final entry in _jobs.entries.toList()) {
        final p = await entry.value.progress();
        _progress[entry.key] = p;
        if (!p.isFinished) continue;
        finished = true;
        await entry.value.free();
        _jobs.remove(entry.key);
        _progress.remove(entry.key);
        if (p.state == JobState.failed) {
          _failed[entry.key] = p.errorMessage ?? 'Indexing failed';
        }
      }
      if (_jobs.isEmpty) {
        _poll?.cancel();
        _poll = null;
      }
      final core = _core;
      if (finished && core != null) {
        // A source whose index was being built is picked up again when the list is set again.
        await refreshIndexes();
      }
    } catch (e) {
      error = _words(e);
    } finally {
      _polling = false;
      notifyListeners();
    }
  }

  /// Lets the user pick a .zim file and copies it into the sources folder (like a model), then indexes it.
  Future<void> pickAndAddZim() async {
    final picked = await FilePicker.pickFile();
    if (picked == null || picked.path == null) return;
    try {
      await addZim(File(picked.path!), name: picked.name);
    } finally {
      // The picker's own copy of the file is not needed any more, whether the copy worked or not.
      try {
        await FilePicker.clearTemporaryFiles();
      } catch (_) {}
    }
  }

  Future<void> addZim(File src, {String? name}) async {
    final fileName = name ?? src.path.split(RegExp(r'[\\/]')).last;
    if (!fileName.toLowerCase().endsWith('.zim')) {
      error = 'That is not a .zim file.';
      notifyListeners();
      return;
    }
    error = null;
    final dest = File('${zimsDir!.path}/$fileName');
    // Copied under a hidden name and renamed into place once whole: a copy cut off half way is never indexed as the ZIM,
    // nor sent to the other devices.
    final tmp = File('${partialDir.path}/.$fileName.import.part');
    copyName = fileName;
    copyProgress = 0;
    notifyListeners();
    try {
      await partialDir.create(recursive: true);
      final total = await src.length();
      final raf = await tmp.open(mode: FileMode.write);
      try {
        var done = 0;
        var lastReport = 0.0;
        await for (final chunk in src.openRead()) {
          await raf.writeFrom(chunk);
          done += chunk.length;
          final p = total == 0 ? 1.0 : done / total;
          if (p - lastReport >= 0.005) {
            lastReport = p;
            copyProgress = p;
            notifyListeners();
          }
        }
        // On the disk before the rename, so the real name never holds less than the whole file.
        await raf.flush();
      } finally {
        await raf.close();
      }
      await renameOver(tmp, dest.path);
    } catch (e) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      error = 'Could not copy the file: $e';
      copyProgress = null;
      copyName = null;
      notifyListeners();
      return;
    }
    copyProgress = null;
    copyName = null;
    _failed.remove(dest.path);
    await refresh();
  }

  /// Moves a finished download into the sources folder, records where it came from, and indexes it.
  /// [entry] is the catalogue entry it came from; [icon] the entry's icon bytes if they were fetched.
  Future<ZimFile> installDownloaded(
    File finished, {
    CatalogEntry? entry,
    Uint8List? icon,
    String? fileName,
  }) async {
    final name =
        fileName ??
        finished.path
            .split(RegExp(r'[\\/]'))
            .last
            .replaceFirst(RegExp(r'\.part$'), '');
    final dest = File('${zimsDir!.path}/$name');
    // First next to its place under a hidden name, then renamed over any earlier file of that name: the real name holds
    // the old file or the whole new one, never part of a copy.
    final tmp = File('${zimsDir!.path}/.$name.install.part');
    try {
      await finished.rename(tmp.path);
    } on FileSystemException {
      // Another file system: copy, then drop the original.
      try {
        await finished.copy(tmp.path);
      } catch (_) {
        try {
          if (tmp.existsSync()) tmp.deleteSync();
        } catch (_) {}
        rethrow;
      }
      finished.deleteSync();
    }
    try {
      await renameOver(tmp, dest.path);
    } catch (_) {
      // Back where it was when that is possible, so trying again does not download it again.
      try {
        await tmp.rename(finished.path);
      } catch (_) {
        try {
          if (tmp.existsSync()) tmp.deleteSync();
        } catch (_) {}
      }
      rethrow;
    }
    if (entry != null) {
      await writeStringAtomic(
        _originFile(dest.path),
        jsonEncode(ZimOrigin.fromEntry(entry).toJson()),
      );
      if (icon != null && icon.isNotEmpty) {
        await writeBytesAtomic(_iconFile(dest.path), icon);
      }
    }
    _failed.remove(dest.path);
    // A new edition may carry a new picture: the old cached one goes and the ZIM is asked again.
    _illustrationAsked.remove(dest.path);
    try {
      final own = _illustrationFile(dest.path);
      if (own.existsSync()) own.deleteSync();
    } catch (_) {}
    await refresh();
    return zims.firstWhere(
      (z) => z.path == dest.path,
      orElse: () => ZimFile(path: dest.path, size: dest.lengthSync()),
    );
  }

  /// True when the ZIM at [path] can be searched.
  bool isReadyPath(String path) {
    final s = _status[path];
    return s != null && s.searchable;
  }

  /// Raw bytes of an entry (the reader serves them to its page).
  Future<ZimBytes> zimGet(String address) async =>
      (_core ?? (throw StateError(unavailable ?? 'Search is not ready yet')))
          .zimGet(address);

  Future<String> zimMainPage(String zimId) async =>
      (_core ?? (throw StateError(unavailable ?? 'Search is not ready yet')))
          .zimMainPage(zimId);

  Future<List<Suggestion>> suggest(
    String prefix, {
    int k = 10,
    List<String>? zimIds,
  }) async =>
      (_core ?? (throw StateError(unavailable ?? 'Search is not ready yet')))
          .suggest(prefix, k: k, sources: zimIds);

  /// Full-text search, optionally limited to some ZIMs. Libraries with vectors are also searched by meaning when their
  /// model is on the phone.
  Future<SearchResponse> searchIn(
    String query, {
    List<String>? zimIds,
    int k = 20,
    int offset = 0,
    Duration? meaningLimit,
  }) async {
    final core = _core ?? (throw StateError(unavailable ?? 'Search is not ready yet'));
    final vector = await _checked(core, query, await _queryVector(query, zimIds), zimIds);
    return core.search(query, k: k, offset: offset, sources: zimIds, queryVector: vector, meaningLimit: meaningLimit);
  }

  /// The embedding models the searchable sources in [ids] (every source when null) name, the search model first.
  List<String> _modelsIn(List<String>? ids) {
    final want = ids?.map((i) => i.toLowerCase()).toSet();
    final out = <String>[];
    for (final s in _status.values) {
      final m = s.embeddingModel;
      if (m == null || m.isEmpty || !s.searchable || out.contains(m)) continue;
      if (want != null && !want.contains(s.id!.toLowerCase())) continue;
      out.add(m);
    }
    final first = embedding?.defaultModel;
    if (first != null && out.remove(first)) out.insert(0, first);
    return out;
  }

  /// The query vector for a search of [ids]: made with the first model those libraries name that is on the phone (the
  /// search model first). One search carries one vector, so a library naming yet another model is searched by keywords.
  /// Null when no library there has vectors or no model is here; an embedding that fails also leaves keywords.
  Future<QueryVector?> _queryVector(String query, List<String>? ids) async {
    final e = embedding;
    if (e == null) return null;
    for (final m in _modelsIn(ids)) {
      if (!e.has(m)) continue;
      try {
        return await e.vectorFor(m, query);
      } catch (err) {
        logError('Query embedding', error: err, detail: m);
        return null;
      }
    }
    return null;
  }

  /// How long the check of the keyword-only hits may take; past it no result position is reserved for them.
  static const Duration kKeywordCheckLimit = Duration(seconds: 2);

  /// [vector] with the cosine of the query to each keyword-only candidate (the core's `keywordOnly` search), each embedded
  /// with the query's model: only a candidate close enough in meaning takes one of the reserved result positions. [vector]
  /// as it is (no reserved position) when the check fails or takes longer than [kKeywordCheckLimit]; a search never fails
  /// for it.
  Future<QueryVector?> _checked(SearchCore core, String query, QueryVector? vector, List<String>? ids) async {
    final e = embedding;
    if (vector == null || e == null) return vector;
    try {
      final clock = Stopwatch()..start();
      Duration left() {
        final d = kKeywordCheckLimit - clock.elapsed;
        return d > Duration.zero ? d : Duration.zero;
      }

      final probe = await core.search(query, sources: ids, queryVector: vector, keywordOnly: true).timeout(left());
      final cosines = <String, double>{};
      for (final c in probe.reserveCandidates) {
        if (left() == Duration.zero) return vector;
        final v = await e.vectorFor(vector.model, c.text).timeout(left());
        if (v == null) return vector;
        cosines[c.address] = _cosine(vector.vector, v.vector);
      }
      if (cosines.isEmpty) return vector;
      logInfo('Search timing: keyword check ${cosines.length} candidates ${clock.elapsedMilliseconds} ms');
      return QueryVector(vector.model, vector.vector, keywordCosines: cosines);
    } catch (err) {
      logError('Keyword candidate check', error: err);
      return vector;
    }
  }

  static double _cosine(List<double> a, List<double> b) {
    if (a.length != b.length) return 0;
    var dot = 0.0, aa = 0.0, bb = 0.0;
    for (var i = 0; i < a.length; i++) {
      dot += a[i] * b[i];
      aa += a[i] * a[i];
      bb += b[i] * b[i];
    }
    return aa > 0 && bb > 0 ? dot / math.sqrt(aa * bb) : 0;
  }

  /// The query vector of the assistant's `search` tool, which searches every library (null: keywords only).
  Future<QueryVector?> toolQueryVector(String query) async {
    final vector = await _queryVector(query, null);
    final core = _core;
    return core == null ? vector : _checked(core, query, vector, null);
  }

  /// The model a library in [ids] (every source when null) needs for meaning search and that is not on this phone, or
  /// null when nothing is missing. The search model is named first.
  String? missingModel({List<String>? ids}) {
    for (final m in _modelsIn(ids)) {
      if (embedding == null || !embedding!.has(m)) return m;
    }
    return null;
  }

  /// Removes a ZIM and its index from the phone.
  Future<void> remove(ZimFile z, {bool groupDelete = true}) async {
    final onDevice = removeOnDevice;
    if (onDevice != null) {
      try {
        await onDevice(z, groupDelete: groupDelete);
      } catch (e) {
        error = 'Could not remove the file.';
      }
      await refresh();
      return;
    }
    final job = _jobs.remove(z.path);
    if (job != null) {
      try {
        await job.cancel();
        // The job stops at its next checkpoint; it is freed once it says so.
        for (var i = 0; i < 50; i++) {
          if ((await job.progress()).isFinished) break;
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        await job.free();
      } catch (_) {}
    }
    _progress.remove(z.path);
    _failed.remove(z.path);
    try {
      final held = groupDelete && (await holdGroupZim?.call(z) ?? false);
      final f = File(z.path);
      _illustrationAsked.remove(z.path);
      if (!held) {
        for (final file in [f, _originFile(z.path), _iconFile(z.path), _illustrationFile(z.path)]) {
          if (file.existsSync()) file.deleteSync();
        }
      }
      final idx = Directory(_indexDir(z));
      if (idx.existsSync()) idx.deleteSync(recursive: true);
    } catch (e) {
      error = 'Could not remove the file: $e';
    }
    await refresh();
  }

  String _words(Object e) => e is CacheSearchException
      ? e.message
      : e.toString().replaceFirst('Bad state: ', '');

  @override
  Future<List<SourceResult>> search(String query, {int k = 5}) async {
    final core =
        _core ?? (throw StateError(unavailable ?? 'Search is not ready yet'));
    final ready = [
      for (final s in _status.values)
        if (s.searchable) s.id!,
    ];
    if (ready.isEmpty) {
      throw StateError(
        zims.isEmpty && (librarySources?.call().isEmpty ?? true)
            ? 'No sources have been added to this phone yet'
            : 'The sources are still being indexed',
      );
    }
    final r = await core.search(query, k: k, queryVector: await _checked(core, query, await _queryVector(query, null), null));
    return [
      for (final h in r.results)
        SourceResult(title: h.title, snippet: h.snippet, address: h.address),
    ];
  }

  @override
  Future<ReadPage> read(String address, {int maxChars = 6000}) async {
    final core =
        _core ?? (throw StateError(unavailable ?? 'Search is not ready yet'));
    final r = await core.read(address, maxChars: maxChars);
    return ReadPage(title: r.title, text: r.text, truncated: r.truncated, page: r.page, pageLabel: r.pageLabel);
  }

  @override
  Future<ReadDocument> readDocument(String address) async {
    final core =
        _core ?? (throw StateError(unavailable ?? 'Search is not ready yet'));
    final d = await core.readDocument(address);
    return ReadDocument(
      title: d.title,
      atPage: d.atPage,
      moreBefore: d.moreBefore,
      moreAfter: d.moreAfter,
      pages: [for (final p in d.pages) DocumentPageText(text: p.text, pageLabel: p.pageLabel, addresses: p.addresses)],
    );
  }

  /// Makes the numbering of a new chat in the core, or null when there is no core (then the loop counts itself).
  Future<CoreConversation> newConversation() async =>
      (_core ?? (throw StateError(unavailable ?? 'Search is not ready yet')))
          .newConversation();

  @override
  void dispose() {
    _closed = true;
    _poll?.cancel();
    _serverWatch?.cancel();
    _core?.close();
    super.dispose();
  }
}
