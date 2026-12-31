import 'package:cache_search/diagnostics.dart' show DiagnosticRecorder, DiagnosticPlatform;
import 'package:cache_search/temporary_cleanup.dart';
import 'platform/app_recording.dart';
import 'platform/diagnostic_controller.dart' show DiagnosticNativeEndpoint;
import 'version.dart' show kAppBuild;
import 'browse/zim_download.dart' show ZimDownloader;
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache_search/cache_search.dart' show CacheSearchException, CoreCallTimes, GeoPoint, HttpTransport, MapPlace, SearchCore;
import 'package:flutter/foundation.dart' show LicenseEntryWithLineBreaks, LicenseRegistry, debugPrint;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'actions/act_core.dart';
import 'actions/action_registry.dart';
import 'actions/app_actions.dart';
import 'actions/setup_reader.dart';
import 'app_fs.dart';
import 'app_state.dart';
import 'brand.dart';
import 'browse/browse_state.dart';
import 'car/car_bridge.dart';
import 'car/car_drive.dart';
import 'car/car_pins.dart';
import 'car/car_places.dart';
import 'browse/web/device_api.dart';
import 'browse/web/device_fetch.dart';
import 'browse/web/device_library.dart';
import 'browse/web/build_api.dart' show HttpBuildApi;
import 'desktop/desktop_theme.dart';
import 'linked_folders/linked_folders.dart' show LinkedFolderApi, LinkedFolderController;
import 'browse/web/build_state.dart' show BuildController;
import 'browse/web/local_files.dart' show createBrowserUploader, createRawUploader;
import 'chat/ask_focus.dart';
import 'chat/chat_controller.dart';
import 'chat/chat_location.dart';
import 'chat/prompt_read_ahead.dart';
import 'litert/litert_flag.dart';
import 'litert/litert_runtime.dart';
import 'litert/litert_wiring.dart';
import 'chat/system_prompt.dart' show isoWithOffset;
import 'discover/discover_state.dart' show kDiscoverUrl;
import 'history/conversation_store.dart';
import 'history/store_open.dart';
import 'package:cache_ocr/cache_ocr.dart' show deviceOcrEngine;

import 'library/add_pdf/add_pdf_calls.dart';
import 'library/add_pdf/add_pdf_engines.dart';
import 'library/add_pdf/add_pdf_state.dart';
import 'library/add_pdf/watch_background.dart';
import 'library/add_pdf/watch_folders.dart';
import 'background/background_dispatcher.dart';
import 'background/background_lock.dart';
import 'background/fgs_add.dart';
import 'background/fgs_refused_note.dart';
import 'background/sync_background.dart';
import 'library/cds_shelf_source.dart' show libraryDeviceIdShared;
import 'library/group_library_metadata.dart';
import 'library/library_device.dart';
import 'layout/modules.dart' show OptionalModule;
import 'layout/layout_state.dart';
import 'layout/modal_watch.dart';
import 'location/location_service.dart';
import 'location/android_background_positions.dart';
import 'location/position_owner.dart';
import 'location/position_source.dart';
import 'tracks/track_elevation.dart';
import 'tracks/track_recorder.dart';
import 'tracks/track_strip.dart' show confirmTrackLocation;
import 'tracks/pace_counter.dart';
import 'tracks/pace_model.dart';
import 'package:geolocator/geolocator.dart' show Geolocator;
import 'maps/layers/core_layer_engine.dart';
import 'maps/layers/layer_def.dart' show AreaPhase;
import 'maps/maps_state.dart';
import 'car/car_overlay.dart';
import 'car/car_support.dart';
import 'car/car_voice_access.dart';
import 'car/phone_drive.dart';
import 'car/route_pushes.dart';
import 'car/siri_place_names.dart';
import 'nav/demo_backend.dart';
import 'nav/elevation/route_elevation.dart';
import 'nav/guidance_wakelock.dart';
import 'nav/nav_backend.dart';
import 'nav/notification_access.dart';
import 'nav/nav_position.dart';
import 'nav/nav_state.dart';
import 'nav/voice_guidance/voice_hidden_places.dart';
import 'nav/travel_prefs.dart';
import 'nav/voice/nav_voice.dart';
import 'nav/speaker.dart';
import 'nav/units.dart';
import 'net/fetch.dart' show fetchText;
import 'net/signed_out.dart';
import 'notebook/notebook_publisher.dart';
import 'notebook/notebook_model.dart';
import 'notebook/pin_image.dart' show PinStyle;
import 'screens/notebooks/map_spot_picker.dart' show MapSpotPicker;
import 'sharing/groups_models.dart' show FixedLocation, GroupSyncKind, GroupSyncUpdate;
import 'sharing/group_inventory_roots.dart';
import 'sources/zim_sidecar_recovery.dart';
import 'notebook/notebook_state.dart';
import 'notebook/places.dart';
import 'maps/ui/place_map.dart';
import 'notebook/media.dart' show storePhoto;
import 'notebook/sync/connections.dart';
import 'notebook/sync/connections_web.dart';
import 'notebook/sync/sync_engine.dart' show NotebookSync;
import 'screens/notebooks/icon_picker.dart' show MapIconSetup;
import 'screens/pin_screen.dart';
import 'settings/app_pin.dart';
import 'maps/user_layers.dart';
import 'screens/notebooks/notebook_screen.dart' show NotebookDeps;
import 'screens/notebooks/notebooks_screen.dart' show NotebooksScreen;
import 'screens/notebooks/places_screen.dart' show PlaceNotebookDeps, placeDirections;
import 'regions/directions_elevation.dart';
import 'regions/offroad_catalogue.dart';
import 'regions/region_catalogue.dart';
import 'regions/regions_state.dart';
import 'search/core_numbering.dart';
import 'settings/app_settings.dart';
import 'models/model_downloads.dart';
import 'models/hf_hub.dart' show HfFile;
import 'models/recommendations.dart' show RecommendedModels;
import 'models/search_model.dart';
import 'pdf/index/pdf_index_app.dart';
import 'pdf/index/pdf_index_state.dart';
import 'pdf/index/pdf_pages.dart' show pdfStepScale;
import 'settings/data_kinds.dart';
import 'settings/data_policy.dart';
import 'settings/hub.dart';
import 'settings/storage_usage.dart';
import 'settings/recently_deleted.dart';
import 'settings/token_store_open.dart';
import 'settings/web_search_setup.dart';
import 'platform/connection_keep.dart';
import 'groups/group_change_notices.dart';
import 'groups/group_invite_notices.dart';
import 'groups/group_place_map.dart';
import 'groups/group_place_notices.dart';
import 'groups/groups_controller.dart';
import 'groups/groups_background_location.dart';
import 'groups/groups_env.dart';
import 'groups/groups_pages.dart';
import 'groups/invite_share.dart';
import 'groups/groups_text.dart' show kDefaultAndroidName, kDefaultIPhoneName;
import 'platform/fresh_auth.dart' show confirmServerPassword;
import 'settings/location_access.dart';
import 'groups/groups_location_feed.dart';
import 'groups/groups_map_state.dart';
import 'sharing/file_inbox.dart';
import 'sharing/imported_bar.dart' show rootMessengerKey;
import 'sharing/link_inbox.dart';
import 'sharing/group_place_references.dart';
import 'nav/open_maps.dart';
import 'sharing/share_items.dart';
import 'sharing/share_rules.dart' show groupPackageIndexArgs;
import 'regions/regions_share.dart' show groupRegionIndexes;
import 'sharing/server_private_sharing.dart';
import 'sharing/settings_sync.dart';
import 'sharing/sharing_state.dart';
import 'sharing/synced_settings.dart';
import 'video/token_store.dart';
import 'package:workmanager/workmanager.dart';

import 'weather/alert_notifier.dart';
import 'weather/alert_watch.dart';
import 'weather/background.dart';
import 'weather/browser_notification.dart';
import 'weather/desktop_alert_client.dart';
import 'weather/foreground_updates.dart';
import 'weather/weather_files.dart';
import 'weather/live_core.dart';
import 'weather/place_alerts.dart';
import 'weather/places.dart';
import 'roads/road_sources.dart' show kRoadSourcesAsset;
import 'roads/road_state.dart';
import 'weather/weather_state.dart';
import 'maps/layers/starter_defs.dart' show readLiveSourceAssets;
import 'search/numbering_state.dart';
import 'search/core_tool_host.dart';
import 'settings/space.dart' show Space, usableBytesOnDisk;
import 'search/pdf_index_work.dart';
import 'platform/battery.dart' show kBatteryChannel, readBattery;
import 'search/index_throttle.dart';
import 'search/core_index_calls.dart';
import 'platform/app_log.dart';
import 'platform/backup_scope.dart';
import 'platform/launch_clock.dart';
import 'platform/startup_maintenance.dart';
import 'platform/file_worker.dart';
import 'platform/app_log_io.dart';
import 'platform/memory.dart';
import 'platform/model_release.dart';
import 'platform/phone_screen.dart';
import 'platform/phone_window.dart';
import 'search/index_scheduler.dart';
import 'search/index_status.dart' show indexItemDetail;
import 'search/indexes_share.dart';
import 'sources/libraries_state.dart';
import 'sources/sources_state.dart';
import 'video/caption_search.dart' show CoreCaptionSearch;
import 'video/video_state.dart';
import 'screens/settings/about_pages.dart' show kCreditsAsset;
import 'browse/reader_resources.dart' show kFakeIndexedDbLicenseAsset;
import 'nav/voice/word_list.dart' show kBundledLexiconLicenceAsset;
import 'browse/browse_screen.dart';
import 'regions/ui/regions_screen.dart';
import 'screens/models_screen.dart';
import 'screens/shell.dart';
import 'screens/videos/library_screen.dart' as videos show LibraryScreen;
import 'theme.dart';
import 'keyboard.dart';
import 'platform.dart' as plat;

/// The process-cold launch milestones.
final LaunchClock launchClock = LaunchClock(logInfo);

void main() {
  launchClock.begin();
  final binding = WidgetsFlutterBinding.ensureInitialized();
  unawaited(binding.waitUntilFirstFrameRasterized.then((_) => launchClock.firstRasterizedFrame()));
  // A core call the server answers 401 (the browser's session ended) shows the way back to the sign-in page.
  HttpTransport.onUnauthorized = reportSignedOut;
  // Cache's own log (Settings > Storage > Advanced): errors as they happen, and what happened since the last start.
  logDartErrors();
  unawaited(openAppLog());
  // The credits (native libraries, Rust crates, data sources, art) join the licences Flutter lists for the packages.
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(['Cache: libraries, data and art'], await rootBundle.loadString(kCreditsAsset));
  });
  // fake-indexeddb (inside every ZIM page the readers show) is Apache-2.0: its licence text, kept at third_party/fake-indexeddb/LICENSE.
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(['fake-indexeddb'], await rootBundle.loadString(kFakeIndexedDbLicenseAsset));
  });
  // The Kokoro US English lexicon bundled with the app (Apache-2.0, csukuangfj/kokoro-multi-lang-v1_0): its licence text.
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(['Kokoro US English lexicon (lexicon-us-en.txt)'], await rootBundle.loadString(kBundledLexiconLicenceAsset));
  });
  // LiteRT-LM, the .litertlm engine on Android and iPhone (Apache-2.0; not a pub package): its licence text.
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(['LiteRT-LM'], await rootBundle.loadString(kLiteRtLmLicenseAsset));
  });
  // Background updates of weather, alerts and fires (scheduled once something is switched on; see scheduleBackgroundUpdates).
  if (plat.isAndroid || plat.isIOS) backgroundReady = Workmanager().initialize(cacheBackgroundDispatcher);
  // A cachelink: link the app was opened with, or that arrives while it runs (the native side holds it; see LinkInbox).
  unawaited(linkInbox.start());
  // A GPX, KML or Markdown file opened in Cache from another app (copied by the native side; see FileInbox).
  unawaited(fileInbox.start());
  fileInbox.listenForScreen();
  // A tap on one of Android's guidance notifications: the Maps tab (the native side holds it; see OpenMapsInbox).
  unawaited(openMapsInbox.start());
  runApp(const CacheApp());
}

class CacheApp extends StatefulWidget {
  const CacheApp({super.key, this.recording});
  final AppRecording? recording;

  @override
  State<CacheApp> createState() => _CacheAppState();
}

class _CacheAppState extends State<CacheApp> {
  bool _recordingOwnerAlive = true;
  late final AppRecording _recording = widget.recording ?? createAppRecording(
    policy: AppRecordingPolicy.candidate(), build: kAppBuild,
    platform: switch (plat.operatingSystem) {
      'android' => DiagnosticPlatform.android, 'ios' => DiagnosticPlatform.ios,
      'linux' => DiagnosticPlatform.linux, 'macos' => DiagnosticPlatform.macos,
      'windows' => DiagnosticPlatform.windows, 'web' => DiagnosticPlatform.browser,
      _ => DiagnosticPlatform.unknown,
    }, nativeEndpoint: _existingRecordingEndpoint);
  DiagnosticRecorder? _diagnostics() => _recordingOwnerAlive ? _recording.currentRecorder : null;
  DiagnosticNativeEndpoint? _existingRecordingEndpoint() =>
    !plat.isWeb && sharing.running && !sharing.onServer ? _SharingRecordingEndpoint(sharing) : null;
  void _onSharingForRecording() => _recording.onSharingSignal(sharing.status);

  // The chat model is never loaded at start, by the car or with the phone's screen: it loads when Ask opens (AppState.init).
  late final AppState app = AppState(diagnostics: _diagnostics);
  final _startupMaintenance = StartupMaintenance();
  late final SourcesState sources = SourcesState(diagnostics: _diagnostics, indexAtStartup: plat.isWeb);
  late final BrowseState browse = BrowseState(sources: sources, policy: policy, libraries: libraries, device: device, downloader: ZimDownloader(freeSpace: usableBytesOnDisk, diagnostics: _diagnostics));
  // In a browser the Library lives on the device the browser is signed in to: what is installed, the downloads it runs (they go on
  // with the tab closed) and the uploads from this computer. Null on a phone.
  late final DeviceLibrary? device = _makeDevice();

  DeviceLibrary? _makeDevice() {
    if (!plat.isWeb) return null;
    final api = HttpDeviceApi();
    deviceFetchApi = api;
    final fs = createAppFs();
    final linkedFolders = LinkedFolderController(api: LinkedFolderApi());
    final d = DeviceLibrary(
      api: api,
      fs: fs,
      uploader: createBrowserUploader(),
      onItemsChanged: () => sources.refresh(),
      build: BuildController(api: HttpBuildApi(), uploader: createRawUploader(), fs: fs, linkedFolders: linkedFolders),
    );
    sources.removeOnDevice = (z, {required groupDelete}) => d.remove('zim', z.fileName, groupDelete: groupDelete);
    d.addListener(() => sources.setDeviceSizes({for (final i in d.items) if (i.kind == 'zim') i.name: i.bytes}));
    return d;
  }
  // Libraries (Qdrant collections the core searches): added from a file or a link, in their own folder beside the ZIMs.
  late final LibrariesState libraries = LibrariesState(
    sources: sources,
    policy: policy,
    device: device,
    // The setup guide ships compressed in the assets; it is copied out to be added like any library file.
    bundledGuide: () async {
      if (plat.isWeb) return null; // a browser has no temporary folder to copy the guide into
      try {
        final bytes = await rootBundle.load('assets/guide/cache-guide.cache-library');
        final f = File('${await appTempPath()}/cache-guide.cache-library');
        await f.writeAsBytes(bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes), flush: true);
        return f;
      } catch (_) {
        return null;
      }
    },
  );
  late final AndroidBackgroundPositions _androidPositions = AndroidBackgroundPositions(
    onGroupHeartbeat: () async {
      if (!positionOwner.foreground && groupsBackground.running) await groupsFeed.onBackgroundHeartbeat();
    },
  );
  late final PositionOwner positionOwner = PositionOwner(
    phoneVisible: plat.isIOS ? phoneWindow.visible : null,
    source: plat.isAndroid ? _androidPositions.positions : null,
    updateInPlace: plat.isAndroid ? _androidPositions.update : null,
  );
  late final GeolocatorSource positionSource = GeolocatorSource(
    positions: (settings) => positionOwner.positions(PositionUse.screen, settings),
  );
  late final LocationService location = LocationService(
    source: positionSource,
    diagnostics: _diagnostics,
    onFix: (f) => chatLocation.update(f),
  );
  late final ChatLocation chatLocation = ChatLocation(
    location: location,
    synchronize: (f) async {
      if (await sources.whenCoreReady() == null) return false;
      return sources.setLocation(f?.lat, f?.lon, accuracyM: f?.accuracyM ?? -1, at: f?.time);
    },
  );
  // The layer engine in the core (cs_layers_*): the catalogue, the tile server the map reads from, area downloads.
  late final AppSettings settings = AppSettings(diagnostics: _diagnostics);

  /// Voice search from the car: the iPhone's microphone and speech permissions (car/car_voice_access.dart). Only started on an iPhone.
  SiriPlaceNames? _siriNames;
  late final CarVoiceAccess carVoice = CarVoiceAccess(settings: settings, openSettings: () => location.openAppSettings());
  // The rule for mobile data, asked by every download (map areas, ZIMs, videos).
  late final DataPolicy policy = DataPolicy(settings: settings);
  late final ModelDownloads modelDownloads = ModelDownloads(app: app, policy: policy, searchModel: kSearchModel.file, diagnostics: _diagnostics);
  // The search model (bge-m3): one copy embeds the queries of the map search, the library search and the assistant's search.
  // It comes with the first chat model and sits in the models folder.
  late final SearchModel searchModel = SearchModel(
    diagnostics: _diagnostics,
    app: app,
    downloads: modelDownloads,
    modelsDir: () async => Directory('${await appFilesPath()}/models'),
  );
  late final PdfIndexState pdfIndex = appPdfIndex(sources: sources, diagnostics: _diagnostics);
  late final MapsState maps = MapsState(
    deleteReachesOtherDevices: () => sharing.mapsTakenByAnotherDevice,
    engine: CoreLayerEngine(
      openCore: sources.openMapLayers,
      ownsCore: !plat.isWeb,
      layersConfig: () => sources.layersSection,
      policy: policy,
      // Size estimates on a core of their own, so they never queue in front of the map, the Library and the reader.
      openPlanner: (layers) => SearchCore.open(const [], extra: {'layers': layers}, diagnostics: _diagnostics),
    ),
  );
  late final VideoState video = VideoState(
    deleteReachesOtherDevices: () => sharing.videosTakenByAnotherDevice,
    diagnostics: _diagnostics,
    tokens: platformTokenStore(),
    policy: policy,
    captionSearch: CoreCaptionSearch(() => sources.core),
    indexesDir: () async => Directory('${await appSupportPath()}/$kIndexesDirName'),
  );
  late final GroupTrackedTokenStore? _groupKeyTokens =
      !plat.isWeb && sharing.groupExchange
          ? GroupTrackedTokenStore(platformTokenStore())
          : null;
  late final WebSearchSetup webSearch = WebSearchSetup(
    diagnostics: _diagnostics,
    settings: settings,
    secrets: _groupKeyTokens ?? platformTokenStore(),
    setWeb: (provider, key, online) async =>
        (await sources.whenCoreReady())?.setWeb(provider: provider, key: key, online: online),
    // Checking a key is one real search through the core's own web_search tool, the request the assistant will make.
    searchProbe: (key) async {
      final core = await sources.whenCoreReady();
      if (core == null) throw StateError('The search core is not available');
      await core.setWeb(provider: WebSearchSetup.provider, key: key, online: true);
      final conv = await core.newConversation();
      try {
        return (await conv.tool('web_search', {'query': 'Cache'}, now: isoWithOffset(DateTime.now()), perRequest: false)).content;
      } finally {
        await conv.free();
      }
    },
  );
  // Weather, alerts and fires: the sources that are on, their keys, the places watched, and Update now. The search core is told what it
  // may fetch (the policy) and holds the keys in memory only.
  late final WeatherState weather = WeatherState(
    diagnostics: _diagnostics,
    settings: settings,
    policy: policy,
    core: SearchLiveCore(sources.whenCoreReady),
    heldPlaceKeys: () async {
      final result = await notebooks.backend.call('recovery_place_keys');
      return (result['keys'] as List).cast<String>();
    },
    deleteSavedPlace: (key) async { await notebooks.deleteSavedPlaceToBatch(key); },
    secrets: _groupKeyTokens ?? platformTokenStore(),
    // A browser keeps these on Cache Server: the catalogues in the support folder, and the core's source folder (the server opens its
    // core with `<docs>/live-defs`) in the documents folder.
    catalogueDir: plat.isWeb ? null : () async => Directory('${await appSupportPath()}/live-catalogues'),
    catalogueFiles: plat.isWeb ? () => AppFsFiles.open(_appFs, AppRoot.support, 'live-catalogues') : null,
    liveDir: plat.isWeb
        ? null
        : () async {
            await sources.whenCoreReady();
            final dir = (sources.openedExtra['live'] as Map?)?['sources_dir'];
            return dir is String ? Directory(dir) : null;
          },
    liveFiles: plat.isWeb
        ? () async {
            await sources.whenCoreReady();
            return AppFsFiles.open(_appFs, AppRoot.docs, 'live-defs');
          }
        : null,
    onPlan: plat.isWeb ? (plan) => _appFs.writeStringAtomic(AppRoot.support, 'live_plan.json', jsonEncode(plan)) : null,
    builtIns: readLiveSourceAssets,
    position: () {
      final f = location.fix;
      return f == null ? null : (lat: f.lat, lon: f.lon);
    },
    regions: () => watchRegionsOf(regions.local),
    roads: RoadSources(settings: settings, loadShipped: () => rootBundle.loadString(kRoadSourcesAsset)),
    // The town "Where I am" is named after: the offline places data's nearest town, as the map search gives it for a point (the `town` field of its coordinates result).
    townOf: (lat, lon) async {
      final core = sources.core;
      if (core == null) return null;
      final r = await core.mapSearch('${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)}', limit: 1, meaning: false);
      for (final m in r.results) {
        if (m.isCoordinates) return m.town;
      }
      return null;
    },
    notifier: LocalAlertNotifier.instance,
    desktopAlerts: plat.isWeb && isDesktopAlertOrigin(Uri.base) ? DesktopAlertClient(HttpTransport(),
      canNotifyInTab: browserAlertPermissionGranted, notifyInTab: LocalAlertNotifier.instance.showDesktopNotice) : null,
    onPlacesChanged: () => appActions.publishWatch(),
    told: plat.isWeb ? ToldStore.appFs(_appFs) : ToldStore.lazy(() async => File('${await appSupportPath()}/alerts_told.json')),
  )..placeAlerts = placeAlerts;
  /// The app's files on Cache Server (a browser only; a phone reaches its own folders directly).
  late final AppFs _appFs = createAppFs();
  /// Each place's own alert rule (Places notebook, the place's gear).
  late final PlaceAlerts placeAlerts = PlaceAlerts.appFs(_appFs);
  /// The app's support folder, read at start (the alert memory and the last place live there).
  String? _supportPath;

  /// The phone's temporary folder, read at start (Clean up checks its leases).
  String? _tempPath;
  String? _documentsPath;
  String? _filesPath;

  Directory? _support(String name) => _supportPath == null ? null : Directory('$_supportPath/$name');
  Directory? _beside(Directory? dir, String name) => dir == null ? null : Directory('${dir.path}${Platform.pathSeparator}$name');

  /// What Cache keeps on the phone, by kind, and the folders that hold it: Storage measures this list and Sharing shares it, so they
  /// agree. A folder in `shared` has a fixed share id (the same kind on linked devices is one shared folder).
  late final List<DataKind> dataKinds = [
    DataKind(
      id: 'library',
      label: 'Library',
      icon: Icons.menu_book_outlined,
      shared: () => {'library': sources.zimsDir, 'libraries': libraries.dir},
      // Search indexes are built on each device: the ZIMs' in a folder of their own, each library's inside the library.
      local: () => [sources.indexesDir, _support(kIndexesDirName)],
      notShared: const {'library': kZimNotShared, 'libraries': kLibraryNotShared},
      count: () => sources.zims.length + libraries.libraries.length,
      list: () => BrowseScreen.inHub(browse: browse, active: true, layout: layout, hub: hub),
      items: () => libraryItems(sources, libraries),
      remoteItem: libraryRemoteItem,
      alongside: libraryAlongside,
    ),
    DataKind(
      id: 'models',
      label: 'Models',
      icon: Icons.memory,
      shared: () => {'models': app.modelsDir},
      count: () => app.models.length + (app.searchModel == null ? 0 : 1),
      list: () => ModelsScreen(app: app, sharing: sharing),
      items: () => modelItems(app),
      remoteItem: modelRemoteItem,
    ),
    DataKind(
      id: 'regions',
      label: 'Regions',
      icon: Icons.map_outlined,
      // The layer engine's tiles and the region engine's routing, places and off-road.
      shared: () => {
        'maps': sources.layersSection['dir'] is String ? Directory(sources.layersSection['dir'] as String) : null,
        'regions': _support('regions'),
      },
      // What each device makes for itself in those folders (fetched indexes, the viewed-tile cache, SQLite's -shm) never syncs.
      notShared: const {'maps': kMapLayersNotShared, 'regions': kRegionsNotShared},
      count: () => regions.local.length,
      list: () => RegionsScreen(regions: regions, initialTab: 1, sharing: sharing),
      shareLabel: 'Maps',
      items: () => mapItems(maps.engine, regions),
      itemDepth: const {'maps': 2},
      remoteItem: (share, path, bytes) => mapRemoteItem(maps.engine, share, path, bytes),
    ),
    DataKind(
      id: 'videos',
      label: 'Videos and weather',
      icon: Icons.smart_display_outlined,
      shared: () => {'videos': video.dir},
      // Weather is fetched by each device.
      local: () => [_support('live-catalogues'), weather.liveFolder],
      list: () => videos.LibraryScreen(video: video, sharing: sharing),
      shareLabel: 'Videos',
      items: () => videoItems(video),
      itemDepth: const {'videos': 3},
      remoteItem: videoRemoteItem,
    ),
    DataKind(
      id: 'notebooks',
      label: 'Notebooks',
      icon: Icons.book_outlined,
      // The notebooks as Markdown files with their photos, which notebook sync keeps the same on linked devices.
      shared: () => {'notebooks': _support(kNotebookShareDir)},
      // The notebooks themselves: their database, photos and files.
      local: () => [_support('notebook')],
      count: () => notebooks.notebooks.length,
      list: () => NotebooksScreen(deps: notebookDeps),
      items: () => notebookItems(notebooks),
      remoteItem: notebookRemoteItem,
      // Every notebook's photos share one folder; a photo goes only when an entry of a shared notebook refers to it.
      gated: const {'notebooks': 'photos'},
      allowed: (share, off) => notebookPhotosToSend(notebooks, off),
      setPrivate: (it, on) => setNotebookShared(notebooks, it, on),
    ),
    DataKind(
      id: 'history',
      label: 'Ask history',
      icon: Icons.chat_bubble_outline,
      localFiles: () => [
        if (_supportPath case final path?)
          for (final suffix in ['', '-wal', '-shm', '-journal']) File('$path/conversations.db$suffix'),
      ],
    ),
    // The Shared folder of 1.0 is gone: SharingState stops sharing it at start (retiredShares), and its files stay where they are.
  ];

  // Sharing and sync: Cache's own folders, by kind.
  late final SharingState sharing = SharingState(
    groupMaintenanceReady: () => _startupMaintenance.ready,
    // Groups switched off here: the engine starts with Groups off, before anything goes out. Switched on: nothing is given, and the
    // engine keeps what it saved (an Off it took but the switch had not shown yet is then brought to the switch, never undone here).
    groupsOffAtStart: () => layout.groupsOffAtStart,
    groupsLayoutHold: () => !layout.ready,
    announceLocation: () => location.enabled && location.fixIsCurrent() ? location.fix : null,
    policy: policy,
    supportDir: () async => Directory(await appSupportPath()),
    // Ignored in a browser: Cache Server names itself.
    deviceName: plat.isAndroid ? kDefaultAndroidName : (plat.isIOS ? kDefaultIPhoneName : plat.hostName),
    groupExchange: true,
    groupInventoryRoots: () => phoneGroupInventoryRoots(sources: sources, libraries: libraries, app: app, video: video),
    // In a browser the engine runs on Cache Server and this asks its sharing host; nothing else of the phone's driver applies there
    // (the network rule, the folders, background rounds).
    remote: plat.isWeb ? HttpTransport() : null,
    kinds: dataKinds,
    // Sync now first runs the notebook pass, so the round carries the latest notebook change (the phone only: a browser has none).
    beforeSync: plat.isWeb ? null : () => connections.syncAllAndWait(),
    // The notebooks are told in the notebook sync's own words (connections.dart say), never file by file.
    quiet: const ['notebooks'],
    // The search indexes sync whenever sharing is set up, whatever kinds are ticked; each linked device fetches only the indexes
    // of the sources it has (setOnly, kept in step with the core's sources: _syncIndexesOnly).
    always: [
      AlwaysShared(
        id: kIndexesShareId,
        name: 'Search indexes',
        dir: () => _support(kIndexesDirName),
        exclude: kIndexesNotShared,
        localDeletes: kIndexesLocalDeletes,
        last: kIndexesLast,
        hidden: kIndexesHidden,
      ),
    ],
    // Kept only with some linked devices and never listed: the settings log (Match and Send mine, governed by each device's page)
    // and the person's Bookshelves log (their own devices: Match only).
    linkShares: [
      LinkShare(id: kSettingsShareId, name: 'Settings', dir: () => _support(kSettingsShareDir), modes: kSettingsShareModes),
      LinkShare(id: kBookshelvesShareId, name: 'Bookshelves', dir: () => _support(kBookshelvesDir), modes: kBookshelvesShareModes),
    ],
  );

  late final ZimSidecarRecovery _zimSidecarRecovery = ZimSidecarRecovery(
    stateFile: () async => File('${await appSupportPath()}/group-zim-sidecars.json'),
    root: () => sources.zimsDir,
    heldItems: () async {
      if (!sharing.groupExchange || !sharing.running) return null;
      // Recovery is local. It can still finish with Groups switched off,
      // when the app has no active group checkpoint to replay.
      return ZimSidecarRecovery.readHeld(sharing.callQuiet, sharing.groupSync?.checkpoint);
    },
    log: logInfo,
  );

  void _sweepZimSidecars() {
    if (!plat.isWeb && sharing.running && sharing.groupExchange) {
      unawaited(_zimSidecarRecovery.sweep());
    }
  }

  void _wireGroupDeletes() {
    final group = sharing.groupDeletion;
    sources.holdGroupZim = (z) => group.hold(
      'library', z.fileName, path: z.path,
      onHeld: (id) => _zimSidecarRecovery.remember(z.fileName, id),
    );
    libraries.holdGroupLibrary = (l) => group.hold('libraries', l.folderName, path: l.path);
    app.holdGroupModel = (m) async {
      if (plat.isWeb && group.enabled()) {
        await app.syncServerModel();
        if (app.active?.path == m.path || app.loading != null) {
          throw const CacheSearchException('in_use', 'That model is loaded. Unload it first.');
        }
      }
      return group.hold('models', m.fileName, path: plat.isWeb ? null : m.path);
    };
    video.groupDeletion = group;
    (maps.engine as CoreLayerEngine).beforeAreaDelete = (area) {
      final root = sources.layersSection['dir'];
      final writer = area.sharedFrom;
      final path = root is! String ? null : writer == null
          ? '$root/store/${area.layerId}.sqlite'
          : '$root/store-share/${area.layerId}/$writer.sqlite';
      return group.checkEdit('maps', area.layerId, path: path);
    };
    regions.beforeRegionDelete = (id) async {
      if (!group.enabled()) return;
      final path = await regions.groupEditPath(id);
      await group.checkEdit('regions', 'regions', path: path);
    };
    final d = device;
    if (d != null) {
      d.holdGroupItem = (kind, name) => _buildGroupOperation(
        () => group.hold(kind == 'zim' ? 'library' : 'libraries', name),
      );
      d.build?.guardLibraryDelete = group.enabled;
      d.build?.beforeBookRemove = (id) => _buildGroupOperation(() => group.checkEdit('libraries', id));
    }
  }

  Future<T> _buildGroupOperation<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on CacheSearchException catch (e) {
      throw DeviceException(e.code, e.message);
    } catch (e) {
      throw DeviceException('sync', 'Could not check group sharing: $e');
    }
  }

  Future<void> _groupFilesApplied(GroupSyncUpdate update) async {
    final kinds = update.kinds;
    if (kinds.contains(GroupSyncKind.library)) {
      await _librariesRead;
      if (device case final d?) {
        await d.rescan();
        await d.refresh();
      } else if (libraries.dir case final root?) {
        await inventoryFileWorker.run((update, root.path), _cleanGroupLibraryMetadata);
      }
      if (!plat.isWeb) await _zimSidecarRecovery.rememberUpdate(update);
      await libraries.rescan();
    }
    if (kinds.contains(GroupSyncKind.maps)) {
      await Future.wait([_mapsRead, _regionsRead]);
      await maps.engine.refreshInstalled();
      await regions.refresh();
    }
    if (kinds.contains(GroupSyncKind.models)) {
      await _appRead;
      await app.refreshModels();
    }
    if (kinds.contains(GroupSyncKind.videos)) {
      await _videoRead;
      await video.applyGroupChanges(update);
    }
    if (kinds.contains(GroupSyncKind.notebooks)) {
      if (plat.isWeb) {
        await notebooks.refreshFromSync();
      } else if (await sources.whenCoreReady() != null) {
        await connections.syncAllAndWait();
      }
    }
    if (kinds.any((k) => k == GroupSyncKind.library || k == GroupSyncKind.maps || k == GroupSyncKind.videos)) {
      await sources.refresh();
      await indexing.kick();
    }
    _recoveryChanged();
  }


  // Groups: the list and its actions, the screens' environment, where the members are for the map, and the feed that gives the sharing
  // engine this phone's position while location is shared with any group.
  late final GroupsController groupsController = GroupsController(sharing, inviteLayout: layout);
  // The background service runs only for groups whose person said "Yes, keep sharing" when Cache is closed.
  late final GroupsBackgroundLocation groupsBackground = GroupsBackgroundLocation(
    access: GeolocatorAccessProbe(),
    wanted: () => groupsController.anyBackground && _groupsMaySend(),
    positions: (settings) => positionOwner.positions(PositionUse.groups, settings),
  );
  late final GroupsEnv groupsEnv = GroupsEnv(
    groups: groupsController,
    settingsSync: settingsSync,
    // A browser is not a phone: this server has no position of its own to give a group, and no background location service.
    location: plat.isWeb ? null : location,
    background: plat.isWeb ? null : groupsBackground,
    openPlace: (e) => openPlaceEventOnMap(e, nav: nav, maps: maps),
    // Android 13 and later and the iPhone ask the person; a browser asks on its own (see _askBrowserForGroups).
    askNotifications: () async => plat.isWeb ? askBrowserNotifications() : (plat.isIOS ? groupNotificationAsk?.ask() : PlatformNotificationAccess().request()),
    notificationStatus: (plat.isAndroid || plat.isIOS) ? () => PlatformNotificationAccess().status() : null,
    // Cache on Linux has no GPS: a group shows the place the server was told it is in, picked on the map (the notebooks' own picker) or typed.
    fixedLocation: plat.isWeb,
    // A browser has no screen lock: a removal asks for Cache Server's sign-in password again.
    serverPassword: plat.isWeb ? (p) => confirmServerPassword(p) : null,
    pickSpot: plat.isWeb
        ? (context, start) async {
            final map = placeNotebookDeps.pickerMap;
            if (map == null) return null;
            final got = await Navigator.of(context).push<NbPlace>(MaterialPageRoute(
              fullscreenDialog: true,
              builder: (ctx) => MapSpotPicker(
                map: map,
                places: notebookPlaces,
                start: start == null ? null : NbPlace(lat: start.lat, lon: start.lon),
                icon: Icons.place,
                tint: Theme.of(ctx).colorScheme.primary,
                pinStyle: PinStyle.icon,
              ),
            ));
            return got == null ? null : FixedLocation(lat: got.lat, lon: got.lon, label: got.label);
          }
        : null,
  );
  late final GroupsMapState groupsMap = GroupsMapState(groupsController);
  /// Tells about a Nearby group invite while Cache is in the background (Android and iPhone); built when the app starts (see initState).
  /// Tells about a change in a group (a request to join, someone joined, left, was removed, a rename) while Cache is in the background (Android).
  /// Asks for notification permission (iPhone) when this device first shares its location with a group.
  late final GroupNotificationAsk? groupNotificationAsk = plat.isIOS ? GroupNotificationAsk(groups: groupsController, access: PlatformNotificationAccess()) : null;
  late final GroupChangeNotices? groupChangeNotices = (plat.isAndroid || plat.isIOS || plat.isWeb) ? GroupChangeNotices(groups: groupsController, sink: const LocalGroupChangeSink(), muted: _groupsMuted) : null;
  late final GroupInviteNotices? groupInviteNotices = (plat.isAndroid || plat.isIOS || plat.isWeb) ? GroupInviteNotices(groups: groupsController, sink: const LocalGroupInviteSink(), muted: _groupsMuted) : null;
  late final GroupPlaceNotices? groupPlaceNotices = (plat.isAndroid || plat.isIOS || plat.isWeb) ? GroupPlaceNotices(groups: groupsController, sink: const LocalGroupPlaceSink(), muted: _groupsMuted) : null;

  /// The Groups module is off: its notifications say nothing (the engine sends nothing to the groups either; see _groupsModuleToEngine).
  bool _groupsMuted() => layout.modulesSeeded && !layout.optionalOn(OptionalModule.groups);

  /// Keeps the Groups module switch and the engine's durable Groups off in line, the engine being the record (see
  /// GroupsController.reconcileModule); and when the switch changes, the notifications that wait are looked at again (a request
  /// notification goes while Groups is off).
  /// Groups may hand fixes to the engine: the module switch is on and the engine says Groups is on (not before it has said).
  bool _groupsMaySend() => !sharing.groupsHeldForLayout &&
      groupsMaySend(seeded: layout.modulesSeeded, moduleOn: layout.optionalOn(OptionalModule.groups), engineOff: sharing.groupsOff);

  void _groupsModuleToEngine() {
    if (!layout.modulesSeeded) return;
    groupsFeed.onSharingChanged();
    unawaited(groupsBackground.apply());
    final muted = _groupsMuted();
    if (muted != _wasMuted) {
      _wasMuted = muted;
      groupChangeNotices?.check();
    }
    if (!layout.ready || sharing.groupsHeldForLayout) return;
    unawaited(groupsController.reconcileModule(moduleOn: layout.optionalOn(OptionalModule.groups), setModuleOn: (on) => layout.setOptionalOn(OptionalModule.groups, on)));
  }

  bool? _wasMuted;
  late final GroupsLocationFeed groupsFeed = GroupsLocationFeed(
    fixes: Listenable.merge([location, groupsBackground]),
    currentFix: () {
      final screen = location.enabled && location.fixIsCurrent() ? location.fix : null;
      final away = groupsBackground.fix;
      if (screen != null && location.phoneInFront && location.takenInFront(screen)) return screen;
      return screen != null && (away == null || screen.time.isAfter(away.time)) ? screen : (away ?? screen);
    },
    refreshFix: () => location.phoneInFront ? location.refreshForGroupSharing() : groupsBackground.refresh(),
    // Gated until the Groups switch and the engine's durable Off agree that Groups is on (at startup the engine may not have been
    // told yet of an Off made while it could not be): nothing goes to any group before that.
    sharingOn: () => groupsController.anySharing && _groupsMaySend(),
    sharingPolicy: () => groupsController.groups.where((g) => g.sharing.isSharing)
        .map((g) => '${g.id}:${g.sharing.precision.name}:${g.sharing.background}').join(','),
    // A reading from the background location service (or one taken while Cache is not in front) is a background one: the engine gives
    // it only to groups that chose to keep sharing then. See groupFixIsBackground.
    send: (f) {
      final background = groupFixIsBackground(f, backgroundFix: groupsBackground.fix, takenInFront: location.takenInFront(f));
      return sharing.reportGroupPosition(f.lat, f.lon, accuracyM: f.accuracyM, at: f.time, background: background,
        sendNow: plat.isAndroid && background && groupsBackground.running);
    },
  );
  late final PlaceNameCache _placeNames = PlaceNameCache(weather, settings);

  /// Settings between linked devices, per setting (each linked device's page in Sharing and sync): what goes is
  /// sharing/synced_settings.dart; the keys ticked for a device go to it alone, held by the sync engine in memory.
  late final SettingsSync settingsSync = SettingsSync(
    sharing: sharing,
    settings: appSyncedSettings(
      app: app,
      layout: layout,
      settings: settings,
      maps: maps,
      weather: weather,
      placeNames: () => _placeNames.names,
      recommended: () => RecommendedModels.shared.models,
    ),
    keys: () => appSyncedKeys(weather: weather, webSearch: webSearch, secrets: plat.isWeb ? const NoTokenStore() : const SecureTokenStore()),
    onServerKeysChanged: () => unawaited(hub.apiKeys.rescan()),
    storeKey: (name, value) => keepSyncedKey(name, value, weather: weather, webSearch: webSearch),
    groupVault: _groupKeyTokens != null
        ? appGroupKeyVault(weather: weather, webSearch: webSearch, secrets: _groupKeyTokens)
        : null,
    groupRetentionDays: () => settings.deletedItemRetention.days,
    groupPlaceReferences: (group) async => GroupPlaceReferences.read(
      directory: Directory('${await appSupportPath()}/notebook-sync'),
      group: group, entries: notebooks.entries, exchange: sharing.groupNotebookCall,
    ),
    onGroupKeyRecoveryChanged: _recoveryChanged,
    dir: () async => _support(kSettingsShareDir),
    // Only when the person taps Download: a model a linked device uses is never downloaded on its own.
    downloadModel: (d) => modelDownloads.start(HfFile(
      repo: d['repo'] as String? ?? '',
      path: d['path'] as String? ?? '',
      size: (d['size'] as num?)?.toInt() ?? 0,
      sha256: d['sha256'] as String?,
      revision: d['revision'] as String? ?? 'main',
      url: d['url'] is String ? Uri.tryParse(d['url'] as String) : null,
    )),
    placesHere: () async => {for (final p in await weather.placeChoices()) if (p.id.startsWith('place:')) p.id.substring(6)},
  );

  /// The one scheduler of automatic index work (search/index_scheduler.dart): the core's builds and seals (behind
  /// IndexCoreCalls.none until the core has index_source and index_seal) and the ZIMs' PDFs (the PDF state queues nothing by
  /// itself: its autoStart is null). It runs while the app is open, with the battery and storage rules, against the storage of
  /// the indexes folder.
  /// The core's index work (captions and EPUBs of ZIMs, saved videos' captions) through cs_job_start("index_source").
  late final AppIndexCoreCalls coreIndexCalls = AppIndexCoreCalls(
    statuses: () => sources.statuses,
    videos: () => video.saved,
    startJob: (kind, params) async {
      final core = sources.core;
      return core == null ? null : CoreIndexJob(await core.startJob(kind, params));
    },
    indexesDir: () => _support(kIndexesDirName)?.path,
    videoDir: () => video.dirPath,
    duty: () => indexThrottle.duty,
    // a finished index job: the status is read again, so the Library and the queue say it is built
    onJobDone: () => unawaited(sources.refreshIndexes()),
  );

  /// The one throttle for background index work (search/index_throttle.dart): a control loop over heat, battery, the person
  /// using Cache and the model generating, applied to core jobs (cs_job_set) and to the PDF loop (indexPermit).
  late final IndexThrottle indexThrottle = IndexThrottle(
    mobile: !plat.isWeb && (Platform.isAndroid || Platform.isIOS),
    speed: settings.indexingNormal ? IndexSpeed.normal : IndexSpeed.gentle,
  );

  /// The models folder (the search model, bge-m3, is there).
  Future<Directory> _modelsDir() async => Directory('${await appFilesPath()}/models');

  /// Add PDF: one PDF becomes a book in the person's own library, by the core's ingest job, as index work the scheduler runs.
  late final AddPdfState addPdf = AddPdfState(
    calls: const CoreIngestCalls(),
    dir: () async => _support('ingest'),
    engines: _addPdfEngines,
    libraries: libraries,
    ocrEngine: deviceOcrEngine,
    // a background run is adding PDFs: it is asked to stop, and the jobs are offered again at the next look
    mayRun: () async {
      final l = _bgLock;
      return l == null || await l.takeOver(kAddPdfWork, wait: Duration.zero);
    },
    bookshelves: _addPdfShelves,
    // the book is in: the Library, Catalog and Bookshelves read the libraries again
    onDone: (_) => libraries.rescan(),
    // the person's own Pause or Resume wins over the notification's: it forgets the PDF
    onPauseDecided: (job) => forgetFgsPausedId(backgroundDir(_supportPath ?? '.'), job.id),
    wordsPending: (path) => libraries.wordsPendingAt(path),
  );

  /// The `bookshelves` argument of the core's ingest job: the Bookshelves folder, this device's id, the libraries.
  Future<Map<String, dynamic>?> _addPdfShelves() async {
    final dev = await libraryDeviceIdShared?.call();
    final dir = _support(kBookshelvesDir);
    if (dev == null || !validDeviceId(dev) || dir == null) return null;
    return {
      'dir': dir.path,
      'dev': dev,
      'libraries': [
        for (final l in libraries.libraries)
          if (libraries.idOf(l) case final id?) {'library_id': id, 'dir': l.path},
      ],
    };
  }

  /// The one lock with the background runs (background/background_lock.dart), once the support folder is known.
  BackgroundLock? _bgLock;

  /// The foreground service for adding PDFs in the background (background/fgs_add.dart): whether leaving starts it, the one
  /// question about notifications, and the in-app notice of how the last background add ended.
  final GlobalKey<NavigatorState> _navKey = GlobalKey<NavigatorState>();
  late final FgsAddNoticeState _fgsNotice = FgsAddNoticeState(backgroundDir: () => backgroundDir(_supportPath ?? '.'), jobs: () => addPdf.jobs);
  late final FgsAddCoordinator _fgsArm = FgsAddCoordinator(
    platform: const MethodChannelFgsPlatform(),
    android: !plat.isWeb && Platform.isAndroid,
    jobs: () => addPdf.jobs,
    // region map downloads: the service also carries them when Cache is left (the notification's Pause pauses them)
    layerJobs: () => [
      for (final a in maps.engine.allAreas)
        if (a.phase == AreaPhase.running)
          FgsLayerJob(id: a.id, label: DirectionsElevation.owns(a) ? 'Directions' : a.label, done: a.doneTiles, total: a.totalTiles, bytes: a.bytes),
    ],
    onLayerPause: () async {
      for (final a in maps.engine.allAreas.where((a) => a.phase == AreaPhase.running).toList()) {
        await maps.engine.pause(a.id);
      }
    },
    battery: readBattery,
    askedFile: () => File('${backgroundDir(_supportPath ?? '.')}${Platform.pathSeparator}fgs-notify-asked'),
    ask: _askFgsNotifications,
    // Recents (and any leave the app's own lifecycle has not reported yet): Android says so, and the work is handed off now
    onLeft: () {
      if (_atFront) _toBack();
    },
    onRefused: () => unawaited(showFgsRefusedNote(() => _navKey.currentContext)),
  );
  Timer? _bgOpenTimer;
  int _bgSeen = 0;
  int _watchCount = -1;

  /// "Show how adding and downloading are going?" with Allow and Not now, before Android's own prompt (Android 13 and later), once.
  Future<bool> _askFgsNotifications() async {
    final c = _navKey.currentContext;
    if (c == null || !c.mounted) return false;
    return await showDialog<bool>(
          context: c,
          builder: (ctx) => AlertDialog(
            title: const Text(FgsWords.askTitle),
            content: const Text(FgsWords.askText),
            actions: [
              TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text(FgsWords.askNotNow)),
              TextButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text(FgsWords.askAllow)),
            ],
          ),
        ) ??
        false;
  }

  /// The adds changed: whether leaving now starts the service is told to Android again.
  void _onAddsForFgs() {
    if (_bgLock == null) return;
    unawaited(_fgsArm.update().catchError((Object e) {
      logError('Background add (service): the start decision failed', error: e);
      return FgsStart.nothingToAdd;
    }));
  }

  /// The app is open: the lock says so (and keeps saying so while it is).
  void _bgAppOpen() {
    _bgLock?.appOpened();
    _bgOpenTimer ??= Timer.periodic(BackgroundLock.refreshEvery, (_) => _bgLock?.appOpened());
  }

  /// Back at the front: a background run adding PDFs is stopped first; when one ran meanwhile, Add PDF's jobs and the watched
  /// folders are read again; then index work and the watched folders' check go on.
  Future<void> _backToFront() async {
    _atFront = true;
    final l = _bgLock;
    if (l != null) {
      _bgAppOpen();
      await l.takeOver(kAddPdfWork);
      // a background run wrote to the libraries (a watched folder's PDF became a book in My books) while this app's core held them:
      // they are read again (the list, the core's view of the shard, the own libraries' packs), and the scheduler, started below,
      // then lists the words the new book still needs (W2, W3: Pixel and emulator, 2026-11-15)
      _bgSeen = await l.catchUp(_bgSeen, [addPdf.reload, watchFolders.reload, libraries.rescan]);
    }
    if (!mounted) return;
    // a background add that failed or ended before it was done is said in the app (the service's own notifications are silent)
    _fgsNotice.load();
    _onAddsForFgs();
    if (_startupMaintenance.released) indexing.setOpen(true);
    // watched folders are checked each time Cache comes back to the front (not again within a minute)
    if (_startupMaintenance.released) unawaited(watchFolders.checkAll(minGap: const Duration(minutes: 1)));
  }

  /// Cache is at the front (false from going to the back until it comes back).
  bool _atFront = true;

  /// To the back: once the index work that ran has really stopped and Add PDF's jobs are on disk, background runs may go ahead,
  /// and PDFs a watched folder found that are still to add are added in the background while charging (Android). Letting go
  /// earlier let a background slice start a PDF the app was still pausing (the job folder was still held; Pixel, 2026-11-10).
  void _toBack() {
    _atFront = false;
    // one hand-off at a time (Android's "left" and the lifecycle's "hidden" both come for one leave)
    if (_handingOff != null) return;
    _handingOff = _toBackAfterPause().whenComplete(() => _handingOff = null);
    unawaited(_handingOff);
  }

  Future<void>? _handingOff;

  Future<void> _toBackAfterPause() async {
    try {
      await backgroundHandOff(
        diagnostics: _diagnostics,
        closed: closeIndexForHandOff(indexing),
        save: () async {
          await addPdf.save();
          await watchFolders.save();
        },
        atFront: () => _atFront,
        release: () {
          _bgOpenTimer?.cancel();
          _bgOpenTimer = null;
          _bgLock?.appClosed();
        },
        hasWork: () => Platform.isAndroid && addPdf.active.any((j) => j.watchId != null && !j.pausedByPerson),
        // while the add service is starting it holds the lock; the unprotected charging run waits (it was taking the lock first)
        queueAdd: () => queueAddAfterHandOff(serviceStarting: _fgsArm.armed),
      );
      await _writeBackgroundContext();
    } catch (e, st) {
      logError('Background hand-off failed', error: e, stack: st);
    }
  }

  Future<void> _writeBackgroundContext() async {
    final s = _supportPath;
    if (s == null || !Platform.isAndroid) return;
    await writeWatchAddContext(support: s, bookshelves: await _addPdfShelves());
  }

  bool? _syncScheduledFor, _syncMobile;
  bool _sharingReadByBackground = false;

  /// The Android service that keeps Reticulum connected while Cache is in the background: on while sharing runs with a linked device or
  /// this device is in a group.
  final ConnectionKeep _connectionKeep = ConnectionKeep();

  void _onSharingForConnection() {
    unawaited(_connectionKeep.apply(connectionKeepWanted(
      android: plat.isAndroid,
      reticulum: sharing.reticulumOn,
      sharingRunning: sharing.running && !sharing.onServer,
      linkedDevices: sharing.peers.length,
      groups: groupsController.groups.length,
    )));
  }

  /// Background sync is scheduled while sharing is set up (and its network rule follows "mobile data for downloads").
  void _onSharingForBackground() {
    if (!_sharingReadByBackground) return; // what sharing.json says is not read yet: not 'off'
    final on = sharing.enabled, mobile = settings.mobileForDownloads;
    if (_syncScheduledFor == on && _syncMobile == mobile) return;
    _syncScheduledFor = on;
    _syncMobile = mobile;
    unawaited(scheduleBackgroundSync(enabled: on, mobileData: mobile));
  }

  /// The watched folders changed: the background count runs while any are watched (Android).
  void _onWatchFolders() {
    final n = watchFolders.folders.length;
    if (_watchCount >= 0 && (n > 0) == (_watchCount > 0)) {
      _watchCount = n;
      return;
    }
    _watchCount = n;
    unawaited(scheduleWatchDetect(anyFolders: n > 0, diagnostics: _diagnostics));
  }

  /// Watch a folder: new PDFs in a folder the person chose go through Add PDF by themselves. Checked when Cache opens; on Android
  /// also every [kWatchEvery] as index work (the indexing rules: charging, battery, heat). iOS checks only when Cache opens.
  late final WatchFoldersState watchFolders = WatchFoldersState(
    addPdf: addPdf,
    dir: () async => _support('ingest'),
    every: !plat.isWeb && Platform.isAndroid ? kWatchEvery : null,
  );

  Future<Map<String, dynamic>> _addPdfEngines() async => addPdfEngines(support: Directory(_supportPath ?? (await appSupportPath())), modelsDir: await _modelsDir(), diagnostics: _diagnostics);

  late final IndexScheduler indexing = IndexScheduler(
    throttle: indexThrottle,
    sources: [
      CoreIndexWork(coreIndexCalls),
      PdfIndexWork(pdfIndex..autoStart = null, () => [for (final z in sources.zims) pdfZimRef(sources, z)]),
      if (!plat.isWeb) addPdf,
      if (!plat.isWeb) watchFolders,
    ],
    space: () => Space.of(_support(kIndexesDirName)?.path ?? _supportPath ?? '.'),
  );

  void _kickIndexing() {
    if (!plat.isWeb && _startupMaintenance.released) unawaited(indexing.kick());
  }

  bool _modelRunning = false;

  /// An Ask turn in progress holds the search model (no idle release in the middle of it).
  void _onChatForSearchModel() => searchModel.holdForTurn(chat.busy);

  /// The model loading or writing an answer holds the index work: the scheduler stops what runs, so its memory is back first.
  /// The memory is logged as the model starts, to see what each takes.
  void _onChatForIndexing() {
    final on = chat.busy || app.loading != null;
    // a fresh reading (on iOS the cached one can be minutes old); the line may follow the next ones by the reading's few ms
    if (on && !_modelRunning) {
      final what = app.loading != null ? 'loading' : 'answering';
      unawaited(memorySnapshot().then((m) => logInfo('Model starts ($what); $m')));
    }
    if (!on && _modelRunning) unawaited(memorySnapshot().then((m) => logInfo('Model done; $m')));
    _modelRunning = on;
    indexThrottle.setGenerating(on);
  }

  void _onSettingsForIndexing() => indexThrottle.setSpeed(settings.indexingNormal ? IndexSpeed.normal : IndexSpeed.gentle);

  /// Tells sharing which indexes this device fetches: those of the sources the core has open.
  void _syncIndexesOnly() {
    if (plat.isWeb) return;
    unawaited(sharing.setOnly(
      kIndexesShareId,
      indexesFetchOnly(sources.statuses, savedVideos: [for (final v in video.saved) v.captionsIndex?.sourceId ?? '${v.instance}/${v.uuid}']),
    ));
    unawaited(sharing.setNeverFetch(kIndexesShareId, indexesNeverFetch(sources.rejected)));
    _syncGroupPackageIndexes();
  }

  String? _groupIndexPlan;

  void _syncGroupPackageIndexes() {
    if (plat.isWeb || !sharing.groupExchange || !_startupMaintenance.released) return;
    final root = _support(kIndexesDirName);
    if (root == null || !root.existsSync()) return;
    final regionIndexes = groupRegionIndexes(regions.status);
    final plan = groupPackageIndexArgs(root.absolute.path, [
      ...groupLibraryIndexSources(sources, libraries),
      ...groupVideoIndexSources(video),
      ...regionIndexes.sources,
    ], [...indexesNeverFetch(sources.rejected), ...regionIndexes.excluded]);
    final encoded = jsonEncode(plan);
    if (encoded == _groupIndexPlan) return;
    _groupIndexPlan = encoded;
    unawaited(sharing.setGroupPackageIndexes(plan).catchError((Object error) {
      if (_groupIndexPlan == encoded) _groupIndexPlan = null;
      logInfo('Group package index selection could not be updated (${error.runtimeType})');
    }));
  }
  // Regions and downloads: the region catalogue (kept in the support folder so it works offline once seen), the core's road routing
  // tiles and the map layers' area downloads. When the ready regions change, the routing the search core opens with is built again.
  // When a region's places are merged or removed, the search core reads the places again and an open map search runs again.
  late final RegionsState regions = RegionsState(
    voice: _navVoice.manager,
    diagnostics: _diagnostics,
    policy: policy,
    focus: askFocus,
    supportDir: () async => Directory(await appSupportPath()),
    catalogue: RegionCatalogue(dir: () async => Directory('${await appSupportPath()}/region-catalogue')),
    // Off-road: the published packs (offroad/current.json), each region downloads the ones that cover it.
    offroadCatalogue: OffroadCatalogue(dir: () async => Directory('${await appSupportPath()}/region-catalogue')),
    maps: maps,
    // Deleting a region deletes it on every linked device that shares Maps: the delete's confirmation says so.
    syncedWithOtherDevice: () => sharing.mapsTakenByAnotherDevice,
    // A region downloads from where the phone is, outwards.
    position: () {
      final f = location.fix;
      return f == null ? null : (lat: f.lat, lon: f.lon);
    },
    onPlacesChanged: () async {
      try {
        final generation = regions.placesGeneration;
        if (generation != null) await sources.refreshRegionPlaces(generation);
      } catch (_) {
        // A core older than cs_places_refresh reads the merged database on its own.
      }
      await nav.placesChanged();
    },
  );
  late final SettingsHub hub = SettingsHub(
    diagnostics: _diagnostics,
    settings: settings,
    policy: policy,
    webSearch: webSearch,
    weather: weather,
    sharing: sharing,
    groups: groupsEnv,
    groupsMap: groupsMap,
    settingsSync: settingsSync,
    regions: regions,
    indexing: plat.isWeb ? sources.serverIndex : indexing,
    storage: StorageUsage(
      kinds: [for (final k in dataKinds) if (k.inStorage) k],
      // In a browser: the figures come from the server (its Library and its disk), not from folders.
      device: device,
      deviceCleanupDetails: readServerCleanupDetails,
      deviceCleanUpDetails: () => runServerCleanupDetails(throwOnFailure: true),
      recentlyDeleted: recentlyDeleted,
      freeIn: () => app.modelsDir ?? sources.zimsDir,
      // Unfinished downloads (ZIMs, libraries, models) and the temporary folder.
      leftovers: () => [
        if (sources.zimsDir != null) sources.partialDir,
        _beside(libraries.dir, '.partial'),
        _beside(app.modelsDir, '.partial'),
      ],
      recoverTemps: (delete) async {
        _supportPath ??= await appSupportPath();
        _documentsPath ??= await appDocumentsPath();
        _filesPath ??= await appFilesPath();
        _tempPath ??= await appTempPath();
        var bytes = 0;
        for (final path in [_supportPath, _documentsPath, _filesPath, _tempPath].whereType<String>().toSet()) {
          bytes += await recoverTemporaryFiles(Directory(path), delete: delete, scratch: path == _tempPath, retiredPacks: path == _documentsPath || path == _filesPath);
        }
        bytes += await recoverSystemTemporaryFiles(delete: delete);
        return bytes;
      },
      retired: () => [for (final p in {if (_documentsPath != null) '$_documentsPath/packs', if (_filesPath != null) '$_filesPath/packs'}) Directory(p)],
      // A ZIM download a crash or a force stop left is a paused download (Resume carries on), not a leftover.
      keep: () => browse.resumableParts,
      // Damaged downloads: the files whose published size and SHA-256 are kept (the off-road packs).
      manifests: () => regions.offroadManifests,
      groupDeletion: sharing.groupDeletion,
      busy: () =>
          browse.transfers.values.any((t) => t.phase != TransferPhase.failed && t.phase != TransferPhase.blockedByMobileData) ||
          modelDownloads.current != null ||
          (libraries.task?.running ?? false) ||
          video.tasks.any((t) => t.isActive),
    ),
  );
  late final LayoutState layout = LayoutState();
  /// Held while Ask generates an answer: background work (sync, downloads, indexing) starts nothing new meanwhile (chat/ask_focus.dart).
  late final AskFocus askFocus = AskFocus();
  late final ChatController chat = _makeChat()
    ..onAnswered = () {
      // LiteRT only: its checkpoint cannot be rewound, so a compacted history is read ahead while the person reads.
      if (activeModelIsLiteRt(app)) unawaited(compactionReadAhead.start());
    }
    ..onInterrupted = () => compactionReadAhead.cancel('the chat moved on');
  ChatController _makeChat() => ChatController(
    diagnostics: _diagnostics,
    focus: askFocus,
    // No Dart tools: the model only ever gets the core's. A question asked while the core starts waits for it.
    tools: const [],
    // Try again (or the next question) after the core could not start starts it again.
    waitForCore: () async => await sources.retryCore() != null,
    newNumbering: () =>
        sources.coreReady ? CoreNumbering(sources.newConversation) : null,
    // Once the core is open every tool it has installed is offered and runs through its dispatch (cs_tool).
    newHost: (numbering) => sources.core == null || numbering is! CoreNumbering
        ? null
        : CoreToolHost(diagnostics: _diagnostics, core: sources.core!, numbering: numbering, queryVector: sources.toolQueryVector, runAction: actionRegistry.run, onWebSearch: webSearch.noteSearch),
    numberingState: CoreNumberingState(() => sources.core),
    locationKnown: () => chatLocation.turnKnown,
    finalTry: () => settings.liteRtFinalTry,
    backendName: () => activeModelIsLiteRt(app) ? app.liteRt.backend : 'llama',
    prepareTurn: chatLocation.prepare,
    actions: actionRegistry,
    actCore: actCore,
  );
  /// Reads the chat prompt's start into the model's cache while Ask is shown (chat/prompt_read_ahead.dart). It reads what the chat
  /// would send, never loads the model, and sits out a hot device by the same heat signal as the index work.
  late final PromptReadAhead promptReadAhead = PromptReadAhead(
    engine: readAheadEngineFor(
      app,
      llama: LocalReadAhead(app.session, extras: () => app.activeSettings.requestExtras, busy: () => chat.busy),
      busy: () => chat.busy,
    ),
    request: (cancelled) => chat.warmRequest(isCancelled: cancelled),
    isHot: () async {
      await indexThrottle.read();
      return indexThrottle.hot;
    },
    waitForFix: chatLocation.waitForFix,
    readsNewChat: () => activeModelIsLiteRt(app),
  );
  /// Reads the prompt start as soon as a LiteRT model is loaded, with Ask open or not.
  late final LoadedReadAhead loadedReadAhead = LoadedReadAhead(
    generation: () => app.modelGeneration,
    loadedModel: () => loadedLiteRtModel(app),
    start: (why) => unawaited(promptReadAhead.start(why)),
  );
  /// After an answer whose next question will find the history compacted, reads that history into the model's cache in the
  /// background (the same heat rule as [promptReadAhead]).
  late final PromptReadAhead compactionReadAhead = PromptReadAhead(
    label: 'Compaction read ahead',
    engine: LiteRtReadAhead(app.liteRt, extras: () => app.activeSettings.requestExtras, busy: () => chat.busy),
    request: (cancelled) => chat.compactedWarmRequest(isCancelled: cancelled),
    isHot: () async {
      await indexThrottle.read();
      return indexThrottle.hot;
    },
  );
  // What the assistant can do through the act tool: each module's actions, handed back by the core for read and open (host_run) and
  // run by a tap on a confirm card for change. The chat installs a conversation's definitions in the core when it starts.
  final ActionRegistry actionRegistry = ActionRegistry();
  late final ActCore actCore = CoreActCore(() => sources.core);
  late final AppActions appActions = AppActions(
    registry: actionRegistry,
    setup: setupDepsFrom(
      settings: settings,
      policy: policy,
      regions: regions,
      sources: sources,
      libraries: libraries,
      weather: weather,
      webSearch: webSearch,
      app: app,
      location: location,
    ),
    places: PlacesDeps(
      save: ({required name, required lat, required lon, label}) async {
        final core = await sources.whenCoreReady() ?? (throw StateError('The search core is not available'));
        final saved = await core.savePlace(name: name, lat: lat, lon: lon, label: label);
        // The core made its entry in the Places notebook.
        unawaited(notebooks.reload());
        return saved;
      },
      list: () async => (await sources.whenCoreReady() ?? (throw StateError('The search core is not available'))).savedPlaces(),
    ),
    watch: WatchDeps(choices: weather.placeChoices, watched: () => settings.watchedPlaces, setWatched: settings.setWatched),
    sources: SourceDeps(
      available: (r) => weather.rowSources(r).isNotEmpty,
      needsKey: (r) => weather.rowSources(r).any((c) => !weather.keyReady(c)),
      setOn: weather.setRowOn,
    ),
  );
  // Notebooks: kept by the core (cs_notebook) in the support folder; their Log notebooks and the Journal publish act actions.
  late final NotebookState notebooks = NotebookState(
    backend: CoreNotebookBackend(sources.whenCoreReady),
    beforeFirstRead: () => _notebookStartupRecovery,
    mediaDir: () async => Directory('${await appSupportPath()}/notebook'),
    retention: () => settings.deletedItemRetention,
    refreshRetention: plat.isWeb ? settings.reload : null,
    hostedRecovery: plat.isWeb,
    sharedDelete: _notebookDeleteIsShared,
    captureRecoveryEffects: plat.isWeb ? null : _captureNotebookRecoveryEffects,
    capturePendingRecoveryEffect: plat.isWeb ? null : (id) async {
      await _layoutRead;
      return layout.capturePendingRecoveryShortcuts(id);
    },
    applyRecoveryEffect: plat.isWeb ? null : _applyNotebookRecoveryEffect,
    reloadRecoveryPreferences: plat.isWeb ? _reloadNotebookRecoveryPreferences : null,
    reloadRecoveryLayers: () => userLayers.reload(),
  );

  late final TrackRecorder tracks = TrackRecorder(
    backend: notebooks.backend,
    position: positionSource,
    stream: (settings) => positionOwner.positions(PositionUse.recording, settings),
    serviceChanges: Geolocator.getServiceStatusStream,
    foreground: () => positionOwner.foreground,
    android: plat.isAndroid,
    ios: plat.isIOS,
    saved: notebooks.refreshFromSync,
    elevation: (segments) => trackElevation(maps.engine, segments),
  );

  late final PaceCounter paces = PaceCounter(recorder: tracks, source: const PhoneSteps(), android: plat.isAndroid);

  late final Future<void> _notebookStartupRecovery = () async {
    await Future.wait([_layoutRead, _settingsRead, sources.whenCoreOpen()]);
    await notebooks.replayRecoveryEffects();
    if (!mounted) return;
    _recoveryReady = true;
    chat.historyRevision.addListener(_recoveryChanged);
    final state = WidgetsBinding.instance.lifecycleState;
    if (!plat.isWeb && (state == null || state == AppLifecycleState.resumed || state == AppLifecycleState.inactive)) {
      recentlyDeleted.resume();
    }
  }();
  late final RecentlyDeleted recentlyDeleted = RecentlyDeleted(
    notebooks: notebooks,
    history: () => _store,
    restoreChat: chat.restoreDeletedConversation,
    onNotebookRestored: (item) {
      if (item.kind == 'Saved place') unawaited(placeNotebookDeps.placesChanged?.call());
    },
    hosted: plat.isWeb,
    fileRecovery: sharing.fileRecoveryCall,
    restoreFile: sharing.restoreFileHold,
    keyHolds: sharing.groupExchange ? settingsSync.groupKeyRecoveryRows : null,
    restoreKey: sharing.groupExchange ? settingsSync.restoreGroupKey : null,
    purgeKeys: sharing.groupExchange ? ({required expired}) => settingsSync.purgeGroupKeys(expired: expired) : null,
    beforeExpiry: plat.isWeb ? null : connections.syncAllAndWait,
    onPurged: () {
      if (!plat.isWeb) connections.changed();
      chat.historyRevision.value++;
      if (hub.storage.measured) {
        unawaited(hub.storage.measure());
      } else {
        hub.storage.readFree();
      }
    },
    log: (error) => logError('Recently deleted could not be checked', error: error.runtimeType),
  );
  bool _recoveryReady = false;

  bool _notebookDeleteIsShared(Notebook book, NbEntry? entry) {
    if (book.tracksBook || entry?.track != null || entry?.draft == true || sharing.peers.isEmpty) return false;
    final included = notebooks.privateSharing?.included(book.id) ?? false;
    if (entry?.private == true && !included) return false;
    return sharing.itemOn(dataKinds.firstWhere((k) => k.id == 'notebooks'), ShareItem(
      share: 'notebooks', path: NotebookSync.folderNameOf(book), name: book.name, private: book.private, on: included,
    ));
  }

  void _recoveryChanged() {
    if (mounted && _recoveryReady) unawaited(recentlyDeleted.refresh());
  }

  Future<Map<String, dynamic>?> _captureNotebookRecoveryEffects(String op, String id) async {
    if (op == 'notebook_delete') {
      return layout.recoveryShortcuts(id);
    }
    String? key = op == 'place_delete' ? id : null;
    if (op == 'entry_delete') {
      final entry = await notebooks.entry(id);
      if (entry != null && !entry.draft && entry.place?.key != null &&
          (await notebooks.storedNotebook(entry.notebookId))?.savedPlaces == true) {
        key = entry.place!.key;
      }
    }
    if (key == null) return null;
    final watched = settings.recoveryWatch(key);
    if (watched == null) logError('Notebook recovery could not capture the watch from preferences.json');
    return {'place_key': key, 'watched': watched, 'alert_rule': await placeAlerts.recoveryRule(key)};
  }

  Future<void> _applyNotebookRecoveryEffect(Map payload, bool restore) async {
    if (payload['notebook_id'] is String) {
      layout.applyRecoveryShortcuts(payload, restore: restore);
    }
    if (payload['place_key'] case final String key) {
      settings.applyRecoveryWatch(key, watched: restore && payload['watched'] == true);
      await placeAlerts.applyRecoveryRule(key, restore ? PlaceAlertRule.fromJson(payload['alert_rule']) : PlaceAlertRule.same);
    }
  }

  Future<void> _reloadNotebookRecoveryPreferences() async {
    await Future.wait([layout.reload(), settings.reload(), placeAlerts.reload()]);
  }
  late final NotebookPublisher notebookActions = NotebookPublisher(registry: actionRegistry, notebook: notebooks);
  late final PlaceChoices notebookPlaces = PlaceChoices(
    here: () async => switch (location.fix) {
      final f? => (lat: f.lat, lon: f.lon),
      null => null,
    },
    saved: () async => [
      for (final p in await (await sources.whenCoreReady())?.savedPlaces() ?? const [])
        NbPlace(lat: p.lat, lon: p.lon, label: p.name, key: p.key),
    ],
    search: (q) async {
      if (!nav.backend.available) return const [];
      final f = location.fix;
      final r = await nav.backend.search(q, near: f == null ? null : GeoPoint(f.lat, f.lon));
      return [for (final p in r.results) NbPlace(lat: p.lat, lon: p.lon, label: p.name)];
    },
  );
  late final NotebookDeps notebookDeps = NotebookDeps(
      notebook: notebooks, places: notebookPlaces, layout: layout, placesDeps: placeNotebookDeps, userLayers: userLayers, connections: connections, deviceConnections: deviceConnections, pin: kAppLockEnabled ? appPin : null,
      shareAvailable: () => sharing.enabled, sharing: sharing, icons: MapIconSetup.of(maps));
  // In a browser, Obsidian and Logseq are folders of the computer Cache runs on, which Cache there keeps in step with the notebooks
  // (Notebooks > Connections); the phone's connections below are folders of the phone.
  late final ServerConnections? deviceConnections = plat.isWeb ? ServerConnections(HttpTransport()) : null;
  // Obsidian, Logseq and notebook sync: the folders the notebooks are kept in step with.
  late final NotebookConnections connections = NotebookConnections(
    notebook: notebooks,
    dir: () async => Directory('${await appSupportPath()}/notebook-sync'),
    shareFolder: () => _supportPath == null ? null : Directory('$_supportPath/$kNotebookShareDir'),
    shareOn: () => sharing.running && sharing.shareOf('notebooks') != null,
    onActivity: (line) => sharing.addActivity(line),
    groupExchange: plat.isWeb ? null : sharing.groupNotebookCall,
    holdGroupDelete: plat.isWeb ? null : notebooks.holdIncomingDelete,
    onHeldDelete: (line, key) => sharing.addActivity(line, recentlyDeletedKey: key),
    // Before notebook sync writes photos out, the engine is told which may go (nothing leaves for an entry not shared).
    prepareShare: () => sharing.refreshGate(),
    readShareVersions: () => sharing.callQuiet('share_file_versions', {'id': 'notebooks'}),
    storePhoto: (id, bytes) async {
      await storePhoto(notebooks, bytes, id: id);
    },
  );
  Timer? _shareSync;
  // The optional app PIN: asked when Cache opens.
  late final AppPin appPin = AppPin(platformTokenStore());
  // The user's repeater lists and the lines and areas of files imported into Places notebooks (cs_userlayer*).
  late final UserLayersState userLayers = UserLayersState((call, [arg]) async {
    final core = await sources.whenCoreReady() ?? (throw StateError('The search core is not available'));
    return core.userLayers(call, arg);
  });
  // The Places notebooks: the saved places' weather and alert switches (watched-place ids), each place's alert rule, the place map
  // and directions.
  /// Where the place map opens with no position: the Maps tab's last camera, else the middle of the saved places, else a downloaded region's centre.
  Future<({double lat, double lon, double zoom})?> _placeMapFallback() async {
    final last = maps.savedCamera;
    if (last != null && last.zoom >= 6) return placeFallbackCamera(last: last);
    final saved = await notebookPlaces.saved();
    if (saved.isNotEmpty) return placeFallbackCamera(places: saved);
    await maps.loadInventory();
    return placeFallbackCamera(regions: [for (final a in maps.engine.allAreas) a.bounds]);
  }

  void _onNotebooksForWeather() => unawaited(weather.savedPlacesChanged());

  late final PlaceNotebookDeps placeNotebookDeps = PlaceNotebookDeps(
    readTrack: tracks.readGeometry,
    // The Tracks notebook's "Record a track": the map button's start (same location explanation), then Maps, where the strip shows.
    recordTrack: plat.isAndroid || plat.isIOS ? (context) async {
      await tracks.start(explain: () => confirmTrackLocation(context));
      nav.requestMap();
    } : null,
    watched: (id) => settings.watchedPlaces.contains(id),
    setWatched: settings.setWatched,
    alerts: placeAlerts,
    placesChanged: () async {
      await weather.placeChoices();
      weather.positionChanged();
      appActions.publishWatch();
      await nav.refreshSaved();
    },
    alertSetting: () => switch (settings.popUpFor) {
      PopUpFor.serious => 'Serious only, from Notifications',
      PopUpFor.all => 'All alerts, from Notifications',
      PopUpFor.none => 'None, from Notifications',
    },
    alertKinds: () => {for (final c in weather.enabledSources) c.id == 'alerts' ? 'alerts' : c.category}.where(kAlertKinds.containsKey).toList(),
    regions: () async => [for (final p in await weather.placeChoices()) if (p.kind == PlaceKind.region) (id: p.id, name: p.name)],
    hereOnMap: () => location.enabled,
    setHereOnMap: (on) => unawaited(location.setEnabled(on)),
    map: (context, pin, onPick, look) => PlaceMap(maps: maps, themeId: app.theme, pin: pin, onPick: onPick, look: look, fallback: _placeMapFallback),
    pickerMap: (context, target, onMoving, onCentre, onTap) => PlaceMap(maps: maps, themeId: app.theme, pin: target, onPick: onTap, onMoving: onMoving, onCentre: onCentre, showPin: false, fallback: _placeMapFallback),
    directions: (p, name) => placeDirections(nav, p, name),
    // Show on map: Maps focused on the place (its card), the way Directions gets there, without a route
    showOnMap: (p, name) => nav.showPlace(MapPlace(id: 'place:${p.lat},${p.lon}', type: 'place', name: name, kind: '', address: p.label ?? '', lat: p.lat, lon: p.lon, matched: '', formats: const {})),
    openUrl: hub.openUrl,
  );
  // The navigation voice: Joe on Android and iPhone (the phone's own voice says what it cannot), the phone's own voice elsewhere (nav/voice).
  late final NavVoice _navVoice = NavVoice.forApp(phoneVoice: FlutterTtsSpeaker(), piper: plat.isAndroid || plat.isIOS, kokoro: plat.isAndroid, supportDir: () async => Directory(await appSupportPath()), policy: policy);
  // The map's search, routes and turn-by-turn guidance: on the core when it has them, on recorded answers for screenshots
  // (--dart-define=CACHE_NAV_DEMO=<folder>), never both.
  late final NavState nav = NavState(
    diagnostics: _diagnostics,
    groupsMap: groupsMap,
    placeRecovery: notebooks,
    onPlaceRestored: () async { await placeNotebookDeps.placesChanged?.call(); },
    savedPlacesShared: () => notebooks.notebooks.any((book) => book.savedPlaces && _notebookDeleteIsShared(book, null)),
    supportsLiveNavigation: plat.isAndroid || plat.isIOS,
    backend: const String.fromEnvironment('CACHE_NAV_DEMO').isNotEmpty
        ? DemoMapBackend(Directory(const String.fromEnvironment('CACHE_NAV_DEMO')))
        : CoreMapBackend(() => sources.core!, embedder: searchModel.embedder.call, isAvailable: () => sources.coreReady && sources.openedExtra.containsKey('routing')),
    coreMessage: const String.fromEnvironment('CACHE_NAV_DEMO').isNotEmpty ? null : () {
      if (sources.coreOpening) return 'Loading places and directions…';
      if (sources.unavailable != null) return 'Places and directions could not open';
      return null;
    },
    coreChanges: sources,
    location: location,
    speaker: CarAwareSpeaker(_navVoice.speaker, car: () => _car, diagnostics: _diagnostics),
    positionSource: carDrive,
    simulatedDrive: () => carDrive.simulating,
    fmt: Fmt(unitsForLocale(WidgetsBinding.instance.platformDispatcher.locale)),
    onFollow: (m) => maps.setFollow(m),
    // One guidance line a minute in the app log while a route is followed (fixes, the core's answer, failures).
    guidanceLogEvery: const Duration(minutes: 1),
    // The way of travel and its options are kept across restarts.
    prefs: TravelPrefs(),
    // Voice guidance: the step chosen in Maps settings, and the places said to be the wrong landmark (kept on this phone, forgotten when the
    // places are updated to a new build).
    voiceLevel: maps.voiceLevelForMode,
    hiddenPlaces: VoiceHiddenPlaces(),
    placesBuild: () => regions.placesBuild,
    routeChoiceData: () {
      final routing = regions.installedRoutingKey;
      final core = sources.core;
      if (routing == null || core == null || !sources.coreReady) return null;
      return (routing, regions.placesGeneration, core);
    },
    routeChoiceDataChanges: Listenable.merge([regions, sources]),
    routeChoicePowerLimited: () => indexThrottle.thermalWarm || (indexThrottle.reading?.low ?? false),
    onChoiceElevation: (route) => routeElevation.request(route, following: true),
  );
  // Guidance's position: the phone's GPS, or the car's test drive along the route (Android Auto's onAutoDriveEnabled).
  // The elevation of the route shown: one for the phone's Maps screen and the car's climb card.
  late final RouteElevation routeElevation = RouteElevation(start: tileServerElevationJobs(maps.engine, along: (r) => nav.progress?.routeId == r.routeId ? nav.progress!.distanceAlongM : 0));
  late final CarDriveSource carDrive = CarDriveSource(
    GeolocatorNavSource(positions: (settings) => positionOwner.positions(PositionUse.guidance, settings)),
    route: () => nav.route,
  );
  // Android Auto's car screen (lib/car): it shows and drives the guidance above; there is no second guidance.
  CarBridge? _car;
  // Whether the phone's drive screen is showing to a person; the car is told (car/phone_drive.dart).
  final PhoneDrive _phoneDrive = PhoneDrive();
  // The screen stays on while guiding (it dimmed on the dashboard even with the phone set to stay on while charging).
  late final GuidanceWakeLock _guidanceAwake = GuidanceWakeLock(nav, drive: _phoneDrive);
  CacheThemeId _applied = CacheThemeId.dark;

  bool _themeRead = false;
  bool _layoutReadForLaunch = false;
  bool _firstShellFrameScheduled = false;

  final IgnoreRoutePushes _noRoutePushes = IgnoreRoutePushes();

  /// iPhone: keeps everything but Cache's settings out of phone backups (platform/backup_scope.dart). Nothing on other platforms.
  final BackupSweeper _backupSweeper = BackupSweeper(support: appSupportPath, docs: appDocumentsPath);

  @override
  void initState() {
    super.initState();
    // Before the app's own navigator starts listening: a page address from the platform is never pushed as a route.
    WidgetsBinding.instance.addObserver(_noRoutePushes);
    _backupSweeper.start();
    positionOwner.attach();
    if (plat.isAndroid || plat.isIOS) {
      tracks.attach();
      paces.attach();
    }
    ModelDownloads.shared = modelDownloads;
    // The route's elevation profile feeds the voice's crests and dips (Co-pilot and Rally): one reader of the elevation tiles.
    nav.addListener(_voiceElevation);
    routeElevation.addListener(_voiceElevation);
    // A download is named as its row in Models names it (the recommended list's name, once the list is read), not only while
    // Models is open: Settings says "Downloading Gemma 4 E2B", not the file name. Without the list, the file name without .gguf.
    modelDownloads.nameOf = (f) {
      if (modelDownloads.isSearchModel(f)) return 'Search model';
      for (final r in RecommendedModels.shared.models) {
        if (r.file == f.fileName) return r.name;
      }
      return f.fileName.replaceFirst(RegExp(r'\.(gguf|litertlm)$', caseSensitive: false), '');
    };
    // A model the recommended list names loads with the settings the list gives it (none today: the usual ones).
    app.settingsFor = (e) {
      for (final r in RecommendedModels.shared.models) {
        if (r.file == e.fileName && r.size == e.size) return r.settings;
      }
      return null;
    };
    // A model the recommended list names shows the list's name; any other is named by its file's own metadata. The built-in list is
    // read at start (no network), so a model that is only resting shows its list name too.
    app.followRecommended(RecommendedModels.shared);
    // The meaning search of the map uses the search model to embed the query; so do the library search and the assistant.
    SearchModel.shared = searchModel;
    // A core call that took over two seconds is logged with its name, its wait in the core's queue and its run (no arguments).
    CoreCallTimes.onSlow = (op, queued, ran) => logInfo(CoreCallTimes.line(op, queued, ran));
    sources.embedding = searchModel;
    // In a browser the search model is the server's: ask whether it is there (meaning search follows the answer).
    if (plat.isWeb) unawaited(searchModel.refreshServer());
    // Making a ZIM's PDFs searchable on this device.
    pdfIndexShared = pdfIndex;
    _guidanceAwake;
    _navVoice.start(
      nav: nav,
      guiding: () => nav.guiding,
      routeShown: () => nav.routes.isNotEmpty,
      routeKey: () => nav.route,
      promptPlan: nav.promptPlan,
      nextManeuver: () => nav.guiding ? nav.progress?.next?.index : null,
      planRevision: () => nav.voiceNotesRevision,
    );
    app.liteRtBackendSetting = () => settings.liteRtBackendChoice;
    app.addListener(_onApp);
    // Back on the screen: a weather update that is due runs now (iOS runs background tasks only when it chooses).
    _lifecycle = AppLifecycleListener(
      onResume: () {
        device?.onFocus();
        if (!plat.isWeb && _recoveryReady) recentlyDeleted.resume();
        unawaited(regions.resumeInstalledChecks());
        unawaited(weather.updateIfDue(kBackgroundEvery));
        _foregroundUpdates.front();
        if (!plat.isWeb) unawaited(connections.syncAll());
        // Reticulum is not stopped in the back; where the system took its sockets (iOS), its links are looked at now.
        if (!layout.ready) unawaited(layout.reload());
        unawaited(sharing.onFront());
        groupInviteNotices?.onFront();
        groupChangeNotices?.onFront();
        if (!plat.isWeb) unawaited(_backToFront());
        // iOS can take the map tile server's socket away while the app is in the back: the core starts a new one if so.
        if (!plat.isWeb) unawaited(maps.engine.recheckServer());
      },
      // The search model is let go when Cache goes to the back. Coming back to the front does not load it: opening Ask or a
      // search box does (SearchModel.aboutToSearch).
      onStateChange: (state) {
        searchModel.onLifecycle(state);
        if (!plat.isWeb) app.liteRtLifecycle(front: state == AppLifecycleState.resumed);
        // The chat model is let go after a grace period in the back with no answer being written; back in front cancels it.
        switch (state) {
          case AppLifecycleState.hidden:
          case AppLifecycleState.paused:
            if (!plat.isWeb && _recoveryReady) recentlyDeleted.pause();
            promptReadAhead.toBackground();
            compactionReadAhead.toBackground();
            _modelRelease.toBackground();
            // A join request or change that came while Cache was in front and was not answered: told in the notifications now.
            groupChangeNotices?.onBack();
          case AppLifecycleState.resumed:
            _modelRelease.toFront();
            // Where the phone's window stands is asked again: a missed message must not leave the phone's map still.
            if (plat.isIOS) unawaited(phoneWindow.refresh());
          case AppLifecycleState.inactive:
          case AppLifecycleState.detached:
            break;
        }
      },
      // Automatic index work runs only while the app is open (the server builds the indexes for a browser).
      onHide: () {
        logInfo('App: to the back');
        _foregroundUpdates.back();
        if (!plat.isWeb) indexing.setOpen(false);
        if (!plat.isWeb) _toBack();
      },
      // On the screen again (a desktop window shown without being clicked into does not "resume").
      onShow: () {
        logInfo('App: to the front');
        _foregroundUpdates.front();
      },
    );
    unawaited(_startupMaintenance.ready.then((released) {
      if (!released || !mounted || plat.isWeb) return;
      sources.startIndexMaintenance();
      if (_atFront) indexing.setOpen(true);
      _kickIndexing();
      _syncGroupPackageIndexes();
    }));
    indexThrottleShared = indexThrottle;
    askFocusShared = askFocus;
    // The workers that hold off while Ask answers (named in the log). Indexing follows the throttle (chat.busy, _onChatForIndexing).
    for (final name in ['Indexing', 'Notebook sync', 'Settings sync', 'Downloads', 'Region downloads']) {
      askFocus.register(name);
    }
    indexSchedulerShared = indexing;
    // In a browser the server does the index work; the line and the sheet show what its `index.state` says.
    if (plat.isWeb) {
      serverIndexProgressShared = sources.serverIndex;
      if (device?.build case final b?) sources.serverIndex.attachBuilds(b);
    }
    // A PDF step may take longer in proportion as the throttle slows the work.
    pdfStepScale = () {
      final d = indexThrottle.duty;
      return d.paused || d.share <= 0 ? 1 : 1 / d.share.clamp(0.05, 1.0);
    };
    // Several libraries of one name (the Project Gutenberg ZIMs): the queue tells them apart by the catalogue's summary.
    indexItemDetail = (key) {
      final z = sources.zimById(key.substring(key.indexOf('/') + 1));
      if (z == null) return null;
      final summary = sources.originOf(z)?.summary ?? '';
      return summary.isNotEmpty ? summary : z.fileName.replaceFirst(RegExp(r'\.zim$', caseSensitive: false), '');
    };
    coreIndexShared = coreIndexCalls;
    // The model generating an answer pauses background index work; the speed setting applies at once.
    chat.addListener(_onChatForIndexing);
    // The search model is not let go in the middle of an Ask turn; its idle time starts again when the turn ends.
    chat.addListener(_onChatForSearchModel);
    app.addListener(_onChatForIndexing);
    settings.addListener(_onSettingsForIndexing);
    // iOS says when the thermal state changes: read it at once.
    kBatteryChannel.setMethodCallHandler((call) async {
      if (call.method == 'changed') await indexThrottle.read(fresh: true);
      return null;
    });
    // Memory is short (Android's onTrimMemory at the levels below, or iOS's memory warning): the chat model, by far the most memory
    // Cache holds, is let go first while no answer is being written, and loads again when Ask opens. The search model goes only when
    // there is no chat model to let go (or it is answering): it is much smaller, and the car's and the map's searches wait on its
    // reload. Holding the chat model is how Cache came to be the app Android killed.
    listenMemoryTrim((level, reading) {
      // Android 14 and later no longer send levels 10 to 19; older Androids do. Going to the back (UI_HIDDEN and beyond) also starts
      // the grace period of the background release.
      if (trimMeansBackground(level)) _modelRelease.toBackground();
      if (releaseModelOn(level, reading) || releaseChatModelNowOn(level)) {
        unawaited(_memoryShort('Android trim level $level', () => searchModel.onTrim(level)));
      }
    }, onWarning: () => unawaited(_memoryShort('iOS memory warning', searchModel.onMemoryWarning)));
    if (kAppLockEnabled) appPin.init();
    applySystemUi(_applied);
    unawaited(sources.whenCoreReady().then((_) => launchClock.coreReady()));
    // Bookshelves writes where a person places a book in this device's own library log.
    if (!plat.isWeb) libraryDeviceIdShared = () => libraryDeviceId(sharing: sharing);
    _appRead = app.init(onPreferencesRead: () {
      if (mounted) setState(() => _themeRead = true);
    }).then((_) => launchClock.appReady());
    final settingsRead = _settingsRead = settings.init();
    sources.webForRequest = () => webSearch.requestWeb;
    settingsRead.then((_) => webSearch.init());
    // The weather part starts once the settings are read and the core is open; then background updates are kept in step with what is
    // switched on, and the place the background runs use is kept up to date.
    // path_provider has no browser side: there the folders stay unknown (null), which the code below already treats as "not here".
    final Future<void> supportRead = plat.isWeb ? Future.value() : appSupportPath().then((p) => _supportPath = p);
    if (!plat.isWeb) {
      appTempPath().then((p) {
        _tempPath = p;
        if (plat.isAndroid || plat.isIOS) unawaited(InviteShareFiles(p, android: plat.isAndroid).removeStale());
        return p;
      }).catchError((_) => '');
    }
    if (!plat.isWeb) appDocumentsPath().then((p) => _documentsPath = p).catchError((_) => '');
    if (!plat.isWeb) appFilesPath().then((p) => _filesPath = p).catchError((_) => '');
    if (!plat.isWeb) {
      addPdfShared = addPdf;
      watchFoldersShared = watchFolders;
      // the lock with the background runs: the app is open; a background run adding PDFs is stopped, and what it changed is
      // read again. Then the watched folders are checked, once the libraries can be read (a first PDF may make My books).
      unawaited(supportRead.then((_) async {
        final s = _supportPath;
        if (s == null) return;
        final l = _bgLock = BackgroundLock(Directory(backgroundDir(s)));
        _bgSeen = l.generation;
        _bgAppOpen();
        final ran = l.runs(kAddPdfWork);
        await l.takeOver(kAddPdfWork);
        if (ran) {
          await addPdf.reload();
          await watchFolders.reload();
        }
        watchFolders.addListener(_onWatchFolders);
        if (Platform.isAndroid) {
          fgsNoticeShared = _fgsNotice;
          await addPdf.load();
          _fgsNotice.load();
          addPdf.addListener(_onAddsForFgs);
          maps.engine.addListener(_onAddsForFgs);
          kFgsAppChannel.setMethodCallHandler(_fgsArm.handleCall);
        }
        await watchFolders.load();
        _onWatchFolders();
        await _writeBackgroundContext();
      }).then((_) => sources.whenCoreReady()).then((_) async {
        if (await _startupMaintenance.ready && mounted) await watchFolders.checkAll();
      }).catchError((Object e) {
        logError('Watch a folder: the check at start', error: e);
      }));
      // the startup self-check of Add PDF's engines, logged at Standard once Cache has settled
      unawaited(supportRead.then((_) => addPdf.load()).then((_) => Future<void>.delayed(const Duration(seconds: 20))).then((_) async {
        final s = _supportPath;
        if (s == null || !mounted) {
          logInfo('Add PDF self-check: skipped (${s == null ? 'no support folder' : 'the app closed'})');
          return;
        }
        logDetail('Add PDF self-check: reading the engines');
        await addPdfSelfCheck(addPdf.calls, await _addPdfEngines(), memo: File('$s/ingest/probe.json'));
      }).catchError((Object e) {
        logError('Add PDF self-check', error: e);
      }));
    }
    // Weather starts from what it keeps on the phone (the sources that are on, the last data shown, the saved places) as soon as
    // the settings are read, so Home's card and the Weather screen show it before the core is open; the steps that need the core
    // wait for it inside start.
    final weatherStart = settingsRead.then((_) => supportRead).then((_) => weather.start());
    // (its error, if any, is met where it is awaited below)
    unawaited(weatherStart.then((_) {}, onError: (Object _) {}));
    // Once the core is open: at the first start, or after Try again in Ask started it again.
    settingsRead.then((_) => supportRead).then((_) => sources.whenCoreOpen()).then((core) async {
      await _soft('notebook recovery', () => _notebookStartupRecovery);
      final notebookRead = _soft('notebooks', notebooks.start);
      // In a browser a part that cannot start (it needs a phone feature) is logged and the rest still starts; on a phone nothing changes.
      await _soft('web search', webSearch.apply);
      await _soft('alert notifier', LocalAlertNotifier.instance.init);
      await _soft('weather', () async {
        await weatherStart;
        weather.addListener(_onWeather);
        _onWeather();
        unawaited(weather.updateIfDue(kBackgroundEvery));
        if (plat.isWeb) {
          // A browser: the server's own timer fetches with no tab open, so while a tab is open the alerts that arrived are checked.
          weather.watchWhileOpen(every: const Duration(minutes: 5), due: kBackgroundEvery);
        } else {
          // Left open in front, the app updates by itself from here on (not on Android, whose scheduled job does).
          final state = WidgetsBinding.instance.lifecycleState;
          if (state == null || state == AppLifecycleState.resumed || state == AppLifecycleState.inactive) _foregroundUpdates.front();
        }
      });
      await _soft('actions', appActions.publishAll);
      // Notebooks are published after the app's own actions, so they are listed last.
      await _soft('notebooks', () async {
        await notebookRead;
        notebookActions.start();
      });
      unawaited(userLayers.reload());
      // Settings between linked devices, once every setting it watches has been read.
      if (!plat.isWeb) {
        await _soft('settings sync', () async {
          await Future.wait([_appRead, _layoutRead, _mapsRead]);
          await settingsSync.start();
        });
      } else {
        // A browser: the server runs the settings log and holds the keys; this reads which keys can be ticked and which are.
        settingsSync.watchServerKeys();
      }
      // Connected folders follow each saved change; notebook sync also looks for what linked devices sent every 2 minutes.
      final before = notebooks.onChanged;
      notebooks.onChanged = () {
        before?.call();
        _recoveryChanged();
        if (!plat.isWeb) connections.changed();
      };
      // A browser's switches are the server's (its notebook sync keeps them); a phone's are NotebookConnections'.
      notebooks.privateSharing = plat.isWeb ? ServerPrivateSharing(sharing) : connections;
      // Connected folders and device sharing are the phone's own (they need its folders), so a browser starts neither.
      if (!plat.isWeb) {
        unawaited(connections.syncAll());
        _shareSync = Timer.periodic(const Duration(minutes: 2), (_) {
          if (sharing.running && (sharing.shareOf('notebooks') != null || sharing.groupNotebookRevision != null)) {
            unawaited(connections.syncAll());
          }
        });
      }
    });
    // A place saved on the map joins the Places list the watch actions name.
    nav.events.listen((e) {
      if (e is PlaceSaved) {
        appActions.publishWatch();
        unawaited(notebooks.reload());
        if (!plat.isWeb) connections.changed();
      }
      // A place removed from its card is no longer watched; the core deleted its entry in the Places notebook.
      if (e is PlaceRemoved) {
        if (!e.recoveryManaged) {
          settings.forgetWatched(['place:${e.key}']);
          unawaited(placeAlerts.forget('place:${e.key}'));
        }
        appActions.publishWatch();
        unawaited(notebooks.reload());
        if (!plat.isWeb) connections.changed();
      }
    });
    // A notebook that came in (Notebooks sharing switched on) may hold a saved place a linked device watches: its weather appears.
    notebooks.addListener(_onNotebooksForWeather);
    location.addListener(_rememberPlace);
    // Home's Weather and Alerts cards and the place lists follow "Where I am" as its position arrives and moves.
    location.addListener(weather.positionChanged);
    nav.addListener(_onNav);
    // What a device-to-device sync brings into the Library's folders shows in the Library list at once.
    _wireGroupDeletes();
    sharing.onGroupSyncApplied = _groupFilesApplied;
    sharing.onShareChanged = (ids) {
      if (!plat.isWeb && ids.contains('group-notebooks')) unawaited(connections.syncAll());
      if (plat.isWeb && ids.contains('group-notebooks-applied')) unawaited(notebooks.refreshFromSync());
      if (ids.contains('library') || ids.contains('libraries')) unawaited(libraries.rescan());
      // A video a sync brought shows in the Videos list at once.
      if (ids.contains('videos')) unawaited(video.shareChanged(ids));
      // A snapshot that came by sync is attached when the core is given its sources again.
      if (ids.contains(kIndexesShareId)) {
        unawaited(sources.refreshIndexes());
        unawaited(indexing.kick());
      }
      // A linked device's settings changes arrived: applied at once.
      if (ids.contains(kSettingsShareId) && settingsSync.started) unawaited(settingsSync.pull());
      _recoveryChanged();
    };
    // A browser tab: the server applied settings from a linked device to its files, so the tab reads them again (no saving).
    if (plat.isWeb) {
      sharing.onSettingsApplied = () {
        unawaited(app.reload());
        unawaited(layout.reload());
        unawaited(settings.reload());
        unawaited(maps.reload());
        unawaited(weather.reloadOwn());
      };
    }
    sources.addListener(_syncIndexesOnly);
    // Sources came or went (a ZIM downloaded, its PDFs listed): the scheduler looks for work at once.
    sources.addListener(_kickIndexing);
    // Saved videos came or went: their captions' indexes are fetched and built too.
    video.addListener(_syncIndexesOnly);
    if (sharing.groupExchange) regions.addListener(_syncGroupPackageIndexes);
    video.addListener(_kickIndexing);
    if (plat.isWeb) {
      // A browser tells about group changes, invites and arrivals through its own notifications (weather/browser_notification.dart) while
      // its tab is hidden; it asks for the permission once there is a group. It sends no position (see groupsEnv).
      groupInviteNotices?.check();
      groupChangeNotices?.check();
      groupPlaceNotices?.check();
      groupsController.addListener(_askBrowserForGroups);
      sharing.addListener(_groupsModuleToEngine);
      layout.addListener(_groupsModuleToEngine);
    }
    // The saved layout is read from the start: the Groups switch in it is passed to the sharing engine when it opens (below).
    _layoutRead = layout.init();
    void layoutReadForLaunch() {
      // A failed read leaves the default layout visible and keeps the Groups layout hold.
      if (mounted) setState(() => _layoutReadForLaunch = true);
    }
    unawaited(_layoutRead.then((_) => layoutReadForLaunch(), onError: (Object error, StackTrace stack) {
      logError('Home layout could not be read', error: error, stack: stack);
      layoutReadForLaunch();
    }));
    if (!plat.isWeb) {
      // The folders shared from the start (the indexes, the settings and Bookshelves logs) are in the support folder.
      sharing.addListener(_onSharingForBackground);
      sharing.addListener(_sweepZimSidecars);
      groupsController.addListener(groupsFeed.onSharingChanged);
      groupsController.addListener(groupsBackground.apply);
      groupInviteNotices?.check();
      groupChangeNotices?.check();
      groupNotificationAsk?.check();
      groupPlaceNotices?.check();
      groupsFeed.attach();
      groupsBackground.attach();
      sharing.addListener(_onSharingForRecording);
      sharing.addListener(_onSharingForConnection);
      if (sharing.groupExchange) sharing.addListener(_syncGroupPackageIndexes);
      groupsController.addListener(_onSharingForConnection);
      sharing.addListener(_groupsModuleToEngine);
      layout.addListener(sharing.groupsSwitchChanged);
      layout.addListener(_groupsModuleToEngine);
      settings.addListener(_onSharingForBackground);
      // Groups set Off is passed at open (groups_off), so the engine opens only once the layout holding that switch was read.
      Future.wait([settingsRead, supportRead]).then((_) => openSharingAfterLayout(_layoutRead, sharing.init)).whenComplete(() {
        _sharingReadByBackground = true;
        _onSharingForBackground();
      });
    } else {
      // A browser shows what Cache Server's sharing host runs (set up or not); it starts nothing of its own.
      unawaited(sharing.init());
    }
    // Regions are the server's in a browser (its engine downloads with no tab open), so they start on both.
    _regionsRead = settingsRead.then((_) => regions.init());
    final librarySourcesRead = sources.init();
    if (!plat.isWeb) {
      unawaited(_startupMaintenance.ready.then((released) async {
        if (released && mounted) await pdfIndex.init();
      }));
    }
    if (device != null) unawaited(device!.start());
    _librariesRead = libraries.init(maintenance: plat.isWeb ? null : _startupMaintenance.ready);
    unawaited(Future.wait([settingsRead, librarySourcesRead, browse.init()]).then((_) => browse.startInstalledUpdates()));
    _videoRead = _startupMaintenance.ready.then((released) async {
      if (released && mounted) await video.init();
    });
    location.init();
    _mapsRead = maps.init();
    if (plat.isAndroid) {
      unawaited(readCarScreenSupport(diagnostics: _diagnostics).then((v) => carScreenSupported.value = v));
      _car = _newCarBridge();
      // While a car screen is attached the position keeps coming, whatever the phone's screen does (location_service.dart).
      _car!.connected.addListener(_onCarScreen);
      unawaited(_car!.start());
    } else if (plat.isIOS) {
      carVoiceShared = carVoice;
      unawaited(settingsRead.then((_) => carVoice.start()));
      // CarPlay: only a build made with the car screen has a car side to link to (car/car_support.dart). This runs with no
      // view when CarPlay started the app, so nothing here waits for a frame or for the app to be resumed. Settings' Car
      // group (carScreenSupported) stays Android's: its switches are for what the Android car draws over the map.
      unawaited(readCarScreenSupport(diagnostics: _diagnostics).then((on) {
        if (!on || !mounted) return;
        _car = _newCarBridge();
        // As on Android: the phone's drive screen, the wake lock and the position stream all go by whether a car is attached.
        _car!.connected.addListener(_onCarScreen);
        unawaited(_car!.start());
        // Siri knows the saved places' names from the phone too, not only after the car listed them.
        _siriNames = SiriPlaceNames(
          read: () async => [for (final s in await (await sources.whenCoreReady())?.savedPlaces() ?? (throw StateError('The search core is not available'))) s.name],
          changes: [notebooks],
          events: nav.events,
        )..start();
      }));
      // The phone's maps rest while the phone's window is not on its screen (platform/phone_window.dart).
      unawaited(phoneWindow.start());
    }
    unawaited(_openHistory(settingsRead));
  }

  /// The car screen's link to the phone's guidance (Android Auto; CarPlay in an iPhone build made with it).
  CarBridge _newCarBridge() => CarBridge(
        diagnostics: _diagnostics,
        nav: nav,
        maps: maps,
        drive: carDrive,
        elevation: routeElevation,
        theme: () => app.theme,
        themeChosen: () => app.themeChosen,
        overlay: () => carOverlaySwitches(phoneDrive: _phoneDrive.signal.value),
        phoneDrive: _phoneDrive.signal,
        carries: _phoneDrive.extras,
        settings: app,
        ready: () => sources.whenCoreReady(),
        // Saved places and the place search on a handle of their own: not behind the main core's library work.
        places: CoreCarPlaces(config: sources.whenConfigReady),
        // The phone map's pins (notebook places, saved places, shown repeater lists) on the car's map.
        pins: CarPins.of(notebooks: notebooks, userLayers: userLayers, maps: maps),
        // A current position for the car (no prompt: the explanation answers no, so only a permission already given is used).
        onConnected: () async {
          await location.request(explain: () async => false);
        },
        onCarSeen: plat.isIOS ? carVoice.carConnected : null,
      );

  void _onCarScreen() {
    final attached = _car?.connected.value ?? false;
    _phoneDrive.carConnected.value = attached;
    // A car on screen counts as the app shown: weather updates now if due and by the timer. On leaving, the timer stops unless
    // the phone's screen is in front (ForegroundUpdates holds both). _carLeft then also says back() for the phone's side, which
    // changes nothing more.
    _foregroundUpdates.car(attached);
    if (attached) unawaited(weather.updateIfDue(kBackgroundEvery));
    location.carScreen(attached);
    if (!attached) _carLeft();
  }

  /// The car has left. When Android Auto started Cache with the phone app closed, nothing shows Cache now and nothing will say
  /// so: a start counts as in front, and only a phone screen's lifecycle ends that (before the engine was kept for the life of
  /// the process, the run simply ended here). So Cache goes to the back by itself, as it does when the phone's screen is
  /// hidden: index work stops and is handed to the background, the models are let go after their usual wait, the position
  /// stream stops and the "running" mark is taken away. Nothing is loaded or started. The phone's screen coming to the front
  /// brings it all back the usual way ([_backToFront] and the lifecycle listeners).
  void _carLeft() {
    if (!nothingShowsTheApp(inFront: _atFront, screen: WidgetsBinding.instance.lifecycleState)) return;
    logInfo('The car has left and the phone screen is not open: Cache goes to the back');
    searchModel.onLifecycle(AppLifecycleState.paused);
    promptReadAhead.toBackground();
    compactionReadAhead.toBackground();
    _modelRelease.toBackground();
    _foregroundUpdates.back();
    indexing.setOpen(false);
    _toBack();
    location.noScreen();
    markAppNotOpen();
  }

  /// Runs one start-up step. In a browser a step that fails is logged and the next one still runs; elsewhere the error goes on as before.
  Future<void> _soft(String what, Future<void> Function() step) async {
    try {
      await step();
    } catch (e, stack) {
      if (!plat.isWeb) rethrow;
      debugPrint('Start-up step "$what" skipped: $e\n$stack');
    }
  }

  Future<void> _appRead = Future.value();
  Future<void> _settingsRead = Future.value();
  Future<void> _layoutRead = Future.value();
  Future<void> _mapsRead = Future.value();
  Future<void> _regionsRead = Future.value();
  Future<void> _librariesRead = Future.value();
  Future<void> _videoRead = Future.value();

  ConversationStore? _store;
  late final AppLifecycleListener _lifecycle;

  /// The weather update while Cache is left open in front: every five minutes it checks whether an update is due (the background
  /// schedule's interval since the last good one, as when Cache opens) and makes it then, not forced, so each source's refresh time
  /// and quota hold. A check that is not due does nothing. Where no scheduled job runs for an app in front.
  late final ForegroundUpdates _foregroundUpdates = ForegroundUpdates(
    diagnostics: _diagnostics,
    every: kForegroundTick,
    on: () => weather.enabledSources.isNotEmpty,
    update: () => weather.updateIfDue(kBackgroundEvery),
    wanted: foregroundUpdatesWanted(),
  );
  late final BackgroundModelRelease _modelRelease = BackgroundModelRelease(
    diagnostics: _diagnostics,
    // A load in flight holds the release like an answer does: it never unloads a model the person just asked for, and when the
    // load ends with Cache still in the back, a new grace period starts.
    busy: () => chat.busy || app.loading != null,
    // A browser tab does not own the server's shared model. Its lifecycle must
    // never unload an answer another tab is using.
    loaded: () => app.modelIsLocal && app.active != null,
    release: () => app.release().then((_) async => logInfo('Model let go; ${await memorySnapshot()}')),
    changes: Listenable.merge([chat, app]),
  );

  /// The chat model goes a while after Ask is left ([kAskIdleRelease]); an answer, a load or the prompt read ahead holds it.
  late final AskIdleRelease _askIdleRelease = AskIdleRelease(
    diagnostics: _diagnostics,
    busy: () => chat.busy || app.loading != null || promptReadAhead.reading,
    loaded: () => app.modelIsLocal && app.active != null,
    release: () => app.release().then((_) async => logInfo('Model let go; ${await memorySnapshot()}')),
  );
  int? _backendGeneration;
  bool? _scheduledFor;
  bool _askedNotifications = false;
  bool _askedGroupNotifications = false;

  /// In a browser: the notification permission is asked for the first time there is a group to tell about.
  void _askBrowserForGroups() {
    if (_askedGroupNotifications || groupsController.groups.isEmpty) return;
    _askedGroupNotifications = true;
    unawaited(askBrowserNotifications());
  }
  String? _lastPlaceSaved;

  /// Background updates run while something is switched on; the first time, notification permission is asked for (alert pop-ups).
  Future<void> _onWeather() async {
    final on = weather.enabledSources.isNotEmpty;
    if (_scheduledFor != on) {
      _scheduledFor = on;
      await scheduleBackgroundUpdates(anythingOn: on);
      if (on && !_askedNotifications) {
        _askedNotifications = true;
        await (plat.isWeb ? askBrowserNotifications() : PlatformNotificationAccess().request());
      }
    }
    _rememberPlace();
  }

  /// A map search waiting for its area's places keeps the regions' status read, so it runs again when they land.
  void _onNav() {
    if (nav.placesState == PlacesState.fetching) regions.watchPlaces();
  }

  /// Keeps the phone's last position and the downloaded regions where a background run can read them.
  void _rememberPlace() {
    final support = _supportPath;
    if (support == null) return;
    final f = location.fix;
    final last = LastPlace(
      here: f == null ? null : (lat: double.parse(f.lat.toStringAsFixed(3)), lon: double.parse(f.lon.toStringAsFixed(3))),
      regions: watchRegionsOf(regions.local),
    );
    final key = jsonEncode(last.toJson());
    if (key == _lastPlaceSaved) return;
    _lastPlaceSaved = key;
    last.write(LastPlace.fileIn(Directory(support)));
  }

  /// The conversations live in the app's private storage.
  Future<void> _openHistory(Future<void> settingsRead) async {
    if (!plat.isWeb) {
      try {
        await settingsRead;
      } catch (e) {
        logError('Chat history could not load the retention preference', error: e);
      }
    }
    if (!mounted) return;
    try {
      final store = await openHistoryStore(
        onChanged: () {
          if (mounted) chat.historyRevision.value++;
        },
        onInvalidated: (id) {
          if (mounted) chat.historyInvalidated(id);
        },
        retention: () => settings.deletedItemRetention,
      );
      if (!mounted) {
        store.close();
        return;
      }
      _store = store;
      chat.attachStore(store);
      _recoveryChanged();
    } catch (_) {
      // Without the database the app still answers; it just keeps no history.
    }
  }

  void _onApp() {
    if (app.theme != _applied) {
      _applied = app.theme;
      applySystemUi(_applied);
    }
    // The chat talks to whatever model is active. A different model carries on the open conversation.
    if (_backendGeneration != app.modelGeneration) {
      _backendGeneration = app.modelGeneration;
      final choice = chatBackendFor(app);
      chat.setBackend(
        choice.backend,
        modelName: app.active == null ? '' : app.displayName(app.active!),
        queuePosition: choice.queuePosition,
        toolFamily: chatToolFamilyFor(app),
      );
    }
    // After the chat has its backend (above). Not in the background: the read would keep the phone busy unseen.
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == null || state == AppLifecycleState.resumed || state == AppLifecycleState.inactive) scheduleMicrotask(loadedReadAhead.check);
  }

  void _voiceElevation() {
    final r = nav.route, prof = routeElevation.profile;
    if (r == null || !nav.guiding || prof == null || !routeElevation.isCompleteFor(r)) return;
    nav.setVoiceElevation(prof, routeM: r.distanceM, key: '${r.routeId}:${identityHashCode(prof)}');
  }

  @override
  void dispose() {
    _startupMaintenance.dispose();
    nav.removeListener(_voiceElevation);
    routeElevation.removeListener(_voiceElevation);
    _recordingOwnerAlive = false;
    sharing.removeListener(_onSharingForRecording);
    sharing.removeListener(_onSharingForConnection);
    groupsController.removeListener(_onSharingForConnection);
    sharing.removeListener(_groupsModuleToEngine);
    layout.removeListener(sharing.groupsSwitchChanged);
    layout.removeListener(_groupsModuleToEngine);
    unawaited(_connectionKeep.apply(false));
    if (widget.recording == null) _recording.dispose();
    WidgetsBinding.instance.removeObserver(_noRoutePushes);
    _backupSweeper.stop();
    _lifecycle.dispose();
    _foregroundUpdates.dispose();
    _modelRelease.dispose();
    _askIdleRelease.dispose();
    _shareSync?.cancel();
    connections.dispose();
    deviceConnections?.dispose();
    app.removeListener(_onApp);
    weather.removeListener(_onWeather);
    location.removeListener(_rememberPlace);
    location.removeListener(weather.positionChanged);
    notebooks.removeListener(_onNotebooksForWeather);
    nav.removeListener(_onNav);
    app.session.dispose();
    browse.dispose();
    _car?.connected.removeListener(_onCarScreen);
    _car?.dispose();
    if (identical(carVoiceShared, carVoice)) carVoiceShared = null;
    carVoice.dispose();
    _siriNames?.dispose();
    _phoneDrive.dispose();
    _guidanceAwake.dispose();
    nav.dispose();
    sources.removeListener(_syncIndexesOnly);
    sources.removeListener(_kickIndexing);
    video.removeListener(_syncIndexesOnly);
    if (sharing.groupExchange) {
      regions.removeListener(_syncGroupPackageIndexes);
      sharing.removeListener(_syncGroupPackageIndexes);
    }
    video.removeListener(_kickIndexing);
    chat.removeListener(_onChatForIndexing);
    chat.removeListener(_onChatForSearchModel);
    app.removeListener(_onChatForIndexing);
    settings.removeListener(_onSettingsForIndexing);
    settings.removeListener(_onSharingForBackground);
    sharing.removeListener(_onSharingForBackground);
    sharing.removeListener(_sweepZimSidecars);
    indexing.dispose();
    _bgOpenTimer?.cancel();
    watchFolders.removeListener(_onWatchFolders);
    addPdf.removeListener(_onAddsForFgs);
    maps.engine.removeListener(_onAddsForFgs);
    _fgsNotice.dispose();
    watchFolders.dispose();
    indexThrottle.dispose();
    if (identical(askFocusShared, askFocus)) askFocusShared = null;
    askFocus.dispose();
    pdfIndex.dispose();
    searchModel.dispose();
    libraries.dispose();
    device?.dispose();
    sources.dispose();
    video.dispose();
    // Settings sync listens to the states below: it lets go of them first.
    settingsSync.dispose();
    layout.dispose();
    location.dispose();
    regions.dispose();
    _navVoice.dispose();
    maps.dispose();
    webSearch.dispose();
    weather.dispose();
    groupsController.removeListener(_askBrowserForGroups);
    groupsFeed.detach();
    groupsBackground.dispose();
    if (plat.isAndroid || plat.isIOS) {
      paces.dispose();
      tracks.dispose();
    }
    unawaited(positionOwner.close());
    groupsMap.dispose();
    groupInviteNotices?.dispose();
    groupChangeNotices?.dispose();
    groupNotificationAsk?.dispose();
    groupPlaceNotices?.dispose();
    groupsController.dispose();
    sharing.dispose();
    notebookActions.dispose();
    chat.historyRevision.removeListener(_recoveryChanged);
    recentlyDeleted.dispose();
    notebooks.dispose();
    settings.dispose();
    _store?.close();
    super.dispose();
  }

  /// Memory is short ([why]): the chat model is let go when one is loaded and not in use ([releaseOnMemoryShort]); otherwise
  /// [releaseSearch] lets the search model go. The log line carries a fresh memory reading (on iOS the last one can be minutes old).
  Future<void> _memoryShort(String why, void Function() releaseSearch) async {
    final what = releaseOnMemoryShort(chatLoaded: app.active != null, chatBusy: chat.busy || app.loading != null);
    if (what == MemoryShortRelease.searchModel) {
      releaseSearch();
      logInfo('Memory short ($why): the search model goes; ${await memorySnapshot()}');
      return;
    }
    final released = app.release();
    logInfo('Memory short ($why): the chat model goes; ${await memorySnapshot()}');
    await released;
    logInfo('Model let go; ${await memorySnapshot()}');
  }

  /// A phone screen has come to the front for the first time: the first one of this run, or a new one after Android closed the
  /// last (on Android the app outlives its screen: platform/phone_screen.dart). What the start did for the screen it expected
  /// is done for this one.
  void _onPhoneScreen() {
    // The system bars are the screen's own (MainActivity): a new screen has not been told how to show them.
    applySystemUi(_applied);
  }

  @override
  Widget build(BuildContext context) {
    // Only Android keeps the app running past its screen (the engine is kept for the life of the process).
    if (!plat.isAndroid) return _interface(context);
    // Each phone screen gets the interface built from the start; the state above stays (platform/phone_screen.dart).
    return PhoneScreenScope(
      onScreen: _onPhoneScreen,
      placeholder: ColoredBox(color: cacheTokens[_applied]!.background),
      builder: _interface,
    );
  }

  Widget _interface(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([app, appPin]),
      builder: (context, _) {
        final locked = appLockAsked(appPin);
        final pinRead = !kAppLockEnabled || appPin.isSet != null;
        final released = StartupCover.canRelease(themeRead: _themeRead, layoutRead: _layoutReadForLaunch, pinRead: pinRead);
        return MaterialApp(
          navigatorKey: _navKey,
          scaffoldMessengerKey: rootMessengerKey,
          navigatorObservers: [pagePushWatcher, rootModalObserver],
          title: 'Cache',
          debugShowCheckedModeBanner: false,
          theme: buildTheme(app.theme),
          actions: keyboardActions,
          scrollBehavior: const CacheScrollBehavior(),
          builder: (context, child) {
            if (released) {
              launchClock.overlayReleased(requiresPin: locked);
              if (!locked && !_firstShellFrameScheduled) {
                _firstShellFrameScheduled = true;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted) return;
                  launchClock.firstShellFrame();
                  _startupMaintenance.shellDrawn();
                });
              }
            }
            return StartupCover(
              themeRead: _themeRead,
              layoutRead: _layoutReadForLaunch,
              pinRead: pinRead,
              // Any touch, scroll or wheel: background index work slows down meanwhile.
              child: Listener(
                behavior: HitTestBehavior.translucent,
                onPointerDown: (_) => indexThrottle.noteActivity(),
                onPointerMove: (_) => indexThrottle.noteActivity(),
                onPointerSignal: (_) => indexThrottle.noteActivity(),
                // While the log keeps everything, a line at the top says so on every screen.
                child: ListenableBuilder(
                  listenable: appLog,
                  // one shape whether the banner shows or not, so the app below keeps its state when it comes and goes
                  builder: (context, _) => Column(
                    children: [
                      // a browser whose session ended: one way back to the sign-in page, whatever the page said
                      const SignedOutBanner(),
                      const LogEverythingBanner(),
                      // the banner holds the status bar's room while it shows
                      Expanded(child: MediaQuery.removePadding(context: context, removeTop: appLog.everythingUntil != null, child: DesktopThemeScope(child: child!))),
                    ],
                  ),
                ),
              ),
            );
          },
          home: locked ? PinLockScreen(pin: appPin) : _withGroupInvites(Shell(
            recording: _recording,
            tracks: tracks,
            paces: (plat.isAndroid || plat.isIOS) ? paces : null,
            app: app,
            chat: chat,
            sources: sources,
            location: location,
            chatLocation: chatLocation,
            readAhead: promptReadAhead,
            maps: maps,
            video: video,
            browse: browse,
            nav: nav,
            elevation: routeElevation,
            phoneDrive: _phoneDrive,
            layout: layout,
            hub: hub,
            notebooks: notebookDeps,
            startFirstRunOnMaps: true,
            discoverFetch: () => fetchText(Uri.parse(kDiscoverUrl)),
            onAskShown: _askIdleRelease.askShown,
          )),
        );
      },
    );
  }

  /// A Nearby group invite shows its question over whatever page is open, not only on Sharing (a browser too: it shows the same prompt).
  Widget _withGroupInvites(Widget home) => GroupInviteGate(env: groupsEnv, muted: _groupsMuted, taps: (plat.isAndroid || plat.isIOS || plat.isWeb) ? LocalAlertNotifier.instance.groupInviteTaps : null, requestTaps: (plat.isAndroid || plat.isIOS || plat.isWeb) ? LocalAlertNotifier.instance.groupRequestTaps : null, child: home);
}

void _cleanGroupLibraryMetadata((GroupSyncUpdate, String) input) =>
    cleanHeldLibraryMetadata(input.$1, Directory(input.$2));

class _SharingRecordingEndpoint implements DiagnosticNativeEndpoint {
  _SharingRecordingEndpoint(this.sharing);
  final SharingState sharing;
  @override
  Future<Map<String, dynamic>> callDiagnostics(Map<String, Object?> args) =>
    sharing.callQuiet('diagnostics', args);
}
