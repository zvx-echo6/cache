import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import '../../../packages/cache_search/lib/src/native_io.dart';
import '../../../app/lib/library/group_library_metadata.dart';
import '../../../app/lib/sharing/groups_models.dart';
import '../../../app/lib/video/video_prefs.dart';
import '../../../app/lib/sources/zim_sidecar_recovery.dart';
import 'core_open.dart';
import 'desktop_alerts.dart';
import 'own_libraries.dart';
import 'fs_ops.dart';
import 'guide_install.dart';
import 'history_ops.dart';
import 'host_load.dart';
import 'index_driver.dart';
import 'indexes_sync.dart';
import 'keystore.dart';
import '../../../app/lib/sharing/group_place_references.dart';
import 'pdf_zim_indexer.dart';
import 'starter_layers.dart';
import 'line_protocol.dart';
import 'live_timer.dart';
import 'core_notebook_store.dart';
import 'folder_connections.dart';
import 'folder_pick_ops.dart';
import 'notebook_sync_host.dart';
import 'pass_lock.dart';
import 'regions_ops.dart';
import 'recovery_expiry.dart';
import 'server_settings_sync.dart';
import 'sharing_host.dart';
import 'technical_recording.dart';
import 'video_ops.dart';

/// Cache for Linux's core helper. CACHE_CORE_LIB is the absolute path of libcache_search.so (cache_search.dll on Windows).
/// CACHE_STARTER_LAYERS is the web build's folder of starter map layer definitions (see starter_layers.dart). CACHE_NOTEBOOK_TEMPLATES is the web build's folder of notebook templates (`templates.json`, `starters.json`; see notebook_sync_host.dart). /// CACHE_KEYSTORE is the keystore file (see keystore.dart). CACHE_APP_SUPPORT and CACHE_APP_DOCS are the app's support and documents folders on the server (both required); `fs.*` ops and
/// the core's config work on them. CACHE_DATA is the server's data folder: with it the helper runs the sharing host (bin/sharing_host.dart:
/// the sync engine, on `<data>/sync`), which starts here when sharing was set up and stops when stdin ends. CACHE_VALHALLA_SHIM is the full path of libvalhalla_shim.so (the core's road router).
/// Speaks the line protocol of bin/line_protocol.dart on stdin/stdout; logs go to stderr only.
Future<void> main() async {
  final path = Platform.environment['CACHE_CORE_LIB'];
  if (path == null || path.isEmpty) {
    stderr.writeln('cache_core_helper: CACHE_CORE_LIB is not set');
    exit(2);
  }
  final DynamicLibrary lib;
  try {
    lib = DynamicLibrary.open(path);
  } catch (e) {
    stderr.writeln('cache_core_helper: cannot open $path: $e');
    exit(2);
  }
  final dirs = AppDirs.fromEnvironment(Platform.environment);
  if (dirs == null) {
    stderr.writeln('cache_core_helper: CACHE_APP_SUPPORT and CACHE_APP_DOCS are not set');
    exit(2);
  }
  for (final d in [dirs.support, dirs.docs]) {
    d.createSync(recursive: true);
  }
  HostTechnicalRecording? recording;
  final dispatcher = RecordingCoreDispatcher(() => FfiCsNative(lib), () => recording?.currentRecorder);
  void log(String m) => stderr.writeln('cache_core_helper: $m');
  // The keystore file is outside both fs.* roots: CACHE_KEYSTORE, else beside them in <support>/../keystore.json.
  final keystorePath = Platform.environment['CACHE_KEYSTORE'];
  final groupExchange = Platform.environment['CACHE_GROUP_EXCHANGE'] == '1';
  final keys = KeyStore(File(keystorePath != null && keystorePath.isNotEmpty ? keystorePath : '${dirs.support.parent.path}/keystore.json'),
      log: log, trackGroupKeys: groupExchange);
  final extras = serverCoreExtras(dirs);
  // The starter map layers, put in place before the core opens and reads them (the phone does this at every start).
  final starter = Platform.environment['CACHE_STARTER_LAYERS'];
  if (starter != null && starter.isNotEmpty) installStarterLayers(Directory(starter), Directory('${dirs.support.path}/layer-defs'), log: log);
  // The PDFs inside ZIMs are read by the server program itself (`cache pdf-text`, MuPDF); without it (a helper run by hand) they are
  // not indexed.
  final pdfExe = Platform.environment['CACHE_PDF_TEXT_EXE'];
  final indexes = extras['indexes_dir'];
  final pdf = pdfExe != null && pdfExe.isNotEmpty && indexes is String
      ? PdfWork(core: DispatcherPdfCore(dispatcher), read: PdfTextProcess(pdfExe, '${dirs.support.path}/tmp/pdf-text').read, indexesDir: indexes)
      : null;
  // The saved videos (the browser's downloads, kept in <docs>/videos): their captions are indexed by the driver, and a finished
  // download kicks it.
  late final VideoOps videoOps;
  // What the sharing host fetches of the indexes share, kept in step with the core (set below, once the host exists).
  IndexesSync? indexesSync;
  void updateIndexes() {
    final s = indexesSync;
    if (s != null) unawaited(s.update());
  }

  // The source list the server last gave, so the helper can give the core its sources again after a sync changed the indexes share.
  final givenSources = GivenSources();
  final load = HostLoad(preferences: File('${dirs.support.path}/preferences.json'));
  final indexer = IndexDriver(dispatcher,
      log: log, extra: extras, load: load, pdf: pdf, savedVideos: () => videoOps.savedVideos(), videoDir: '${dirs.docs.path}/videos');
  videoOps = VideoOps(dirs, () => FfiCsNative(lib), log: log, resolve: keys.resolve, onSaved: () {
    indexer.kick();
    updateIndexes();
  }, onRemoved: updateIndexes);
  // saved HLS videos from before are rewritten as plain MP4 in the background, a while after start (not in its way)
  Timer(const Duration(seconds: 30), () => unawaited(videoOps.repairSaved()));
  // The guide library the app bundles, which the server's web build carries: installed here so guide search has something to search.
  final guidePath = Platform.environment['CACHE_GUIDE_LIBRARY'];
  final guide = guidePath != null && guidePath.isNotEmpty
      ? GuideInstaller(dispatcher, dirs, File(guidePath), log: log, onChanged: indexer.useSources)
      : null;
  // The person's own libraries (My books) that sync here: made to match their packs on this server (their shard is each device's).
  final own = OwnLibrarySync(dispatcher, dirs, log: log, onChanged: indexer.useSources, onDone: () {
    indexer.kick();
    updateIndexes();
  });
  final rescanOp = RescanOp(dirs, dispatcher, log: log, indexer: indexer, own: own, given: givenSources, onRescanned: updateIndexes);
  // Weather, alerts and fires stay fresh with no tab open (what a phone's background run does).
  const notificationBus = DesktopNotificationBus();
  final liveTimer = LiveTimer(dispatcher, support: dirs.support, log: log, desktop: DesktopAlerts(
    support: dirs.support,
    enabledFile: File('${(dirs.data ?? dirs.support.parent).path}/desktop-alerts-enabled.json'),
    available: notificationBus.available,
    show: notificationBus.show,
  ))..start();
  // The browser's way to the region engine (and the off-road pack downloads), which run on the server with no tab open.
  final regionsOps = RegionsOps(
    dirs.support,
    config: (serverCoreExtras(dirs)['regions'] as Map).cast<String, Object?>(),
    open: (c) => FfiRegionsEngine.open(lib, c),
    log: log,
  );
  final data = dirs.data;
  if (data == null) log('CACHE_DATA is not set: no sharing host');
  final SharingHost? sharing = data == null
      ? null
      : SharingHost(dataDir: data, supportDir: dirs.support, docsDir: dirs.docs, deviceName: Platform.localHostname, libraryPath: path, log: log,
          engineConfig: {
            if (groupExchange) 'group_exchange': true,
            if (Platform.environment['CACHE_GROUP_ONLY'] == '1') 'group_only': true,
          },
          // the engine's own lines go to the server's app log (cache.log): the server reads this prefix on the helper's stderr
          engineLog: (l) => stderr.writeln('cache-log: $l'));
  final recordingIdentity = hostRecordingIdentity();
  final technicalRecording = HostTechnicalRecording(
    directory: Directory('${(data ?? dirs.support.parent).path}/diagnostics'),
    build: recordingIdentity.build,
    sourceRevision: recordingIdentity.source,
    sharing: sharing,
  );
  recording = technicalRecording;
  // Recovery lists existing schema spools; it never starts a new recording.
  unawaited(technicalRecording.prepare());
  // The settings log, run here with no tab open: a browser's write of a settings file (FsOps) and a linked device's change
  // (the settings share) both end in it.
  ServerSettingsSync? settingsSync;
  if (sharing != null) {
    final host = sharing;
    final groupPlaces = CoreNotebookStore(
      call: (op, args) => (dispatcher.handle('notebook', {'op': op, 'args': args}) as Map).cast<String, dynamic>(),
      mediaDir: Directory('${dirs.support.path}/notebook'),
    );
    settingsSync = ServerSettingsSync(support: dirs.support, running: () => host.running, myId: () => host.myId, peers: () => host.peers, askSince: () => host.askSince,
        log: log, keys: keys, setSecrets: host.setSecrets, takeSecrets: host.takeSecrets,
        groupCall: groupExchange ? host.groupPreferenceCall : null,
        groupPlaceReferences: groupExchange ? (group) => GroupPlaceReferences.read(
          directory: Directory('${dirs.support.path}/notebook-sync'),
          group: group, entries: groupPlaces.entries, exchange: host.groupNotebookCall,
        ) : null,
        onGroupKeyChanged: (name) => keys.applyGroupKey(name, dispatcher),
        onWebKeyKept: () => keys.replay(dispatcher));
    host.settingsApplied = () => settingsSync!.applied;
    host.keyNames = settingsSync.keyNames;
    host.onLinkSet = settingsSync.linkSetByBrowser;
    host.setKeyOn = settingsSync.setKeyOnFromBrowser;
    host.includeKeys = settingsSync.includeKeyDevices;
    host.setIncludeKeys = settingsSync.setIncludeKeys;
    host.onUnlinked = settingsSync.forgetPeer;
    host.groupPreferenceBrowserCall = settingsSync.groupBrowserCall;
    unawaited(settingsSync.start());
  }
  // One pass at a time across the notebook sync with linked devices and the notes folders (the phone's one guard).
  final passLock = PassLock();
  // Notebook sync with the linked devices, run here with no tab open: the notebooks in the core and `<support>/notebook-share` are
  // kept the same by the phone's engine; a browser's change to the notebooks (the write hook below) exports.
  NotebookSyncHost? notebookSync;
  late final FolderConnections folders;
  final notebookRecovery = NotebookRecoveryHost(
    support: dirs.support,
    dispatch: (op, args) => (dispatcher.handle('notebook', {'op': op, 'args': args}) as Map).cast<String, dynamic>(),
    changed: () {
      notebookSync?.changed();
      folders.changed();
    },
    fileChanged: (path) => unawaited(settingsSync?.fileChanged(path) ?? Future<void>.value()),
    log: log,
  );
  if (sharing != null) {
    final host = sharing;
    final notebookStore = CoreNotebookStore(
      call: (op, args) => notebookRecovery.syncWrite(host, op, args),
      mediaDir: Directory('${dirs.support.path}/notebook'),
    );
    host.notebookShareIdentity = (id) async {
      final identities = (await notebookStore.groupSyncCall('group_sync_identities', const {}))['identities'] as List;
      return identities.cast<Map>().where((row) => row['local_id'] == id).firstOrNull?['sync_id'] as String?;
    };
    final nb = NotebookSyncHost(
      support: dirs.support,
      store: notebookStore,
      shareOn: () => host.running && host.shareOf('notebooks') != null,
      groupExchange: host.groupNotebookCall,
      holdGroupDelete: notebookStore.holdIncomingDelete,
      prepareShare: host.refreshGate,
      offChanged: host.refreshOff,
      readShareVersions: () => host.call('share_file_versions', {'id': 'notebooks'}, trusted: true),
      onHeldDelete: host.addNotebookActivity,
      templates: serverTemplates(Platform.environment['CACHE_NOTEBOOK_TEMPLATES'], log: log),
      lock: passLock,
      log: log,
    );
    attachNotebookSync(host, nb);
    notebookSync = nb;
  }
  // Obsidian and Logseq folders of this computer, chosen in the browser's folder picker (`devfs.list`): the notebooks in the core and
  // the folder are kept the same by the phone's engine (`nbfolders.*`), with no tab open. It needs no sharing.
  folders = FolderConnections(
    support: dirs.support,
    protectNotebookStorage: groupExchange,
    store: CoreNotebookStore(
      call: (op, args) => notebookRecovery.syncWrite(sharing, op, args),
      mediaDir: Directory('${dirs.support.path}/notebook'),
    ),
    templates: serverTemplates(Platform.environment['CACHE_NOTEBOOK_TEMPLATES'], log: log),
    changedNotebooks: () => notebookSync?.changed(),
    lock: passLock,
    log: log,
  );
  // Not awaited: the helper is ready at once, and sharing starts (when it was set up) in the background.
  if (sharing != null) {
    indexesSync = IndexesSync(
      host: sharing, dispatcher: dispatcher, savedVideos: () => videoOps.savedVideos(),
      regionStatus: () => (regionsOps.handle('regions.call', {
        'method': 'status', 'args': {'group_packages': true},
      }) as Map).cast<String, dynamic>(),
      log: log,
    );
    // a snapshot of the search indexes that arrived is attached when the core is given its sources again, and the driver is kicked
    final indexesArrived = IndexesShareReaction(
      refreshSources: () => rescanOp.handle('sources.rescan', {'sources': givenSources.value}),
      kick: indexer.kick,
      log: log,
    );
    // a pack of My books that another device added arrives in the libraries share: made searchable here
    sharing.onShareChanged = (ids) {
      if (ids.contains('libraries')) unawaited(own.run());
      indexesArrived(ids);
      final s = settingsSync;
      if (s != null) unawaited(s.shareChanged(ids));
      final n = notebookSync;
      if (n != null) unawaited(n.shareChanged(ids));
    };
    final zimSidecars = ZimSidecarRecovery(
      stateFile: () async => File('${dirs.support.path}/group-zim-sidecars.json'),
      root: () => Directory('${dirs.docs.path}/zims'),
      heldItems: () => ZimSidecarRecovery.readHeld(
        (method, args) => sharing.call(method, args.cast<String, dynamic>(), trusted: true), null,
      ),
      log: log,
    );
    sharing.onGroupRecoveryPoll = zimSidecars.sweep;
    sharing.onGroupSyncApplied = (update) async {
      final kinds = update.kinds;
      if (kinds.contains(GroupSyncKind.library)) {
        cleanHeldLibraryMetadata(update, Directory('${dirs.docs.path}/libraries'));
        await zimSidecars.rememberUpdate(update);
        await own.run();
      }
      if (kinds.contains(GroupSyncKind.videos)) {
        await VideoPrefs(file: File('${dirs.support.path}/${VideoPrefs.fileName}')).applyGroupDeletes(
          update, videosRoot: Directory('${dirs.docs.path}/videos'),
        );
      }
      if (kinds.contains(GroupSyncKind.notebooks)) await notebookSync?.run();
      if (kinds.any((k) => k == GroupSyncKind.library || k == GroupSyncKind.maps || k == GroupSyncKind.videos)) {
        rescanOp.handle('sources.rescan', const {});
        indexer.kick();
      }
    };
    // The share engine starts first (the notebook pass needs it); the first pass follows, and the core opens a moment after start,
    // so a pass that cannot read the notebooks yet is only logged and the next trigger (a share change, a write) does it again.
    unawaited(sharing.init().then((_) => notebookSync?.start()));
  }
  final nbSync = notebookSync;
  final history = HistoryOps(Directory('${dirs.support.path}/history'), log: log)..startExpiry();
  final expiry = RecoveryExpiry(
    notebook: notebookRecovery.call,
    history: history,
    applySharedChanges: () async { await nbSync?.run(); },
    notebookPurged: nbSync?.changed,
    purgeExpiredFiles: () async {
      if (sharing == null || !sharing.running || !sharing.groupExchange || sharing.status['groups_off'] == true) return false;
      final result = await sharing.call('group_recovery_purge_expired', const {}, trusted: true);
      return result['files_pending'] == true;
    },
    log: log,
  );
  await serveLines(
    stdin,
    (line) async {
      stdout.writeln(line);
      await stdout.flush();
    },
    dispatcher,
    log: log,
    handlers: [
      liveTimer,
      technicalRecording,
      OpenOp(dirs, dispatcher, log: log, indexer: indexer, guide: guide, own: own, given: givenSources, onOpened: () {
        updateIndexes();
        notebookRecovery.replayAfterCommit();
        history.stopExpiry();
        expiry.start();
        unawaited(notebookSync?.start() ?? Future<void>.value());
        unawaited(folders.start());
        regionsOps.afterOpen();
        keys.replay(dispatcher);
      }),
      rescanOp,
      IndexStateOp(indexer),
      IndexPauseOp(indexer),
      IndexRetryOp(indexer),
      FeaturesOp(dirs),
      FsOps(support: dirs.support, docs: dirs.docs, protectNotebookSharing: groupExchange,
          onWritten: (p) => unawaited(settingsSync?.fileChanged(p) ?? Future<void>.value())),
      regionsOps,
      videoOps,
      history,
      expiry,
      notebookRecovery,
      keys,
      FolderPickOps(),
      folders,
      if (sharing != null) SharingOps(sharing),
    ],
    // A browser's write to the notebooks exports to the linked devices' folder and to the connected Obsidian and Logseq folders.
    hook: NotebookWriteHook(() {
      nbSync?.changed();
      folders.changed();
    }, then: keys, recovery: notebookRecovery, recoveryPurged: nbSync?.changed),
    notebookSave: (request, save) => saveNotebookFromBrowser(
      request, save, groupExchange: groupExchange, sharing: sharing, read: notebookRecovery.dispatch,
    ),
    onEnd: () async {
      history.stopExpiry();
      expiry.stop();
      await technicalRecording.close();
      settingsSync?.stop();
      notebookSync?.stop();
      folders.stop();
      await sharing?.stop();
    },
  );
  indexer.stop();
  liveTimer.stop();
  await stdout.flush();
  exit(0);
}
