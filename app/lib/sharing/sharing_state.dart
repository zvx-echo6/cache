import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cache_search/cache_search.dart';
import 'package:flutter/foundation.dart';

import '../background/background_lock.dart';
import '../background/sync_background.dart' show groupAppCheckpointFile, readGroupAppCheckpoint, syncBackgroundDir, syncConfigFile, writeSyncConfig;
import '../files.dart';
import '../location/position_source.dart' show Fix;
import '../settings/data_kinds.dart';
import '../settings/data_policy.dart';
import '../settings/space.dart' show reserveFor, totalBytesOnDisk;
import '../platform/app_log.dart';
import '../platform/multicast_lock.dart';
import '../platform/bluetooth.dart';
import '../platform/device_lock.dart';
import '../platform/owner_check.dart';
import '../notebook/sync/group_notebook_state.dart' show groupDerivedUuid;
import 'bluetooth_session.dart';
import '../groups/group_place_events.dart';
import 'groups_models.dart';
import 'group_share_choices.dart';
import 'stored_group_presence.dart';
import 'identity_keep.dart';
import 'linked_file_recovery.dart';
import 'nearby.dart' show EngineCall;
import 'sync_diagnostics.dart';
import 'install_marker.dart';
import 'share_rules.dart' show kGroupPackageFolders, kLibraryHidden, kLibraryLast, kSetGroupPackageIndexes, kSettingsShareId;

/// Whether sync and Reticulum may use IP on this connection: any connection but none. The mobile data setting for downloads
/// ([AppSettings.mobileForDownloads]) gates the large downloads only.
bool reticulumNetworkAllowed(ConnectionKind kind) => kind != ConnectionKind.none;

/// Sync over mobile data runs, but only notes and files up to 10 MB go (what Bluetooth carries); the big kinds (libraries, maps,
/// models, videos) wait for Wi-Fi unless "Mobile data downloads" is on. True on mobile data with that setting off: the engine's
/// `metered` policy.
bool reticulumMetered(ConnectionKind kind, bool mobileForDownloads) => kind == ConnectionKind.mobile && !mobileForDownloads;

/// The sync engine as the Sharing screen sees it: set up or not, its status (polled while anything watches), and the actions.
/// Sharing starts only once the person sets it up; until then nothing is published or listened for.
///
/// What is shared is chosen per kind (the kind's switch) and per item inside it (a library, a map layer, a model, a notebook, a
/// video). Under the hood each kind's folder stays one share, carrying the list of the items switched off on this device (the
/// engine's `off`, see cache_sync's Config): never one share per item. An item switched off is neither fetched nor offered, and
/// a kind switched off is not shared at all; either way the files stay.
///
/// What drives the engine is a [SharingDriver]: on a phone or desktop the app runs the engine itself ([_PhoneDriver]); in a browser
/// Cache Server runs it and the browser asks its sharing host ([_WebDriver], given a [remote]). The read side (status, peers,
/// shares, offers, items) is the same for both.
class SharingState extends ChangeNotifier {
  SharingState({
    required this.policy,
    required this.supportDir,
    required this.kinds,
    this.always = const [],
    this.linkShares = const [],
    this.quiet = const [],
    this.deviceName = 'Cache device',
    this._opener,
    int Function(String dir)? reserveBytes,
    bool? reticulum,
    MulticastLock? multicast,
    BluetoothPlatform? bluetooth,
    String? Function()? deviceKind,
    void Function(String line)? log,
    Timer Function(Duration after, void Function() run)? timer,
    List<String> Function()? drainLog,
    Timer Function(Duration every, void Function() run)? every,
    Timer Function(Duration every, void Function() run)? positionsEvery,
    CoreTransport? remote,
    InstallMarkerStore? installMarker,
    IdentityKeepStore? identityKeep,
    this.beforeSync,
    this.announceLocation,
    this.groupsOffAtStart,
    this.groupsLayoutHold,
    bool groupExchange = true,
    this.groupInventoryRoots,
    this.groupMaintenanceReady,
  }) : _phoneGroupExchange = groupExchange,
       _log = log ?? ((l) => logInfo(l)),
       _timer = timer ?? Timer.new,
       _drainLog = drainLog ?? drainSyncLog,
       _every = every ?? ((d, run) => Timer.periodic(d, (_) => run())),
       _positionsEvery = positionsEvery ?? ((d, run) => Timer.periodic(d, (_) => run())),
       // Reticulum runs on Android, Linux and iOS, not in a browser.
       _reticulum = reticulum ?? (!kIsWeb && (Platform.isAndroid || Platform.isLinux || Platform.isIOS)),
       // Android needs a multicast lock held while it runs; nothing else does.
       _multicast = multicast ?? (!kIsWeb && Platform.isAndroid ? MulticastLock() : null),
       _bluetoothPlatform = bluetooth ?? (!kIsWeb && (Platform.isAndroid || Platform.isIOS) ? BluetoothPlatform() : null),
       // The kind travels only in the Nearby name request: Android says phone or tablet; nothing else says.
       _deviceKind = deviceKind ?? (!kIsWeb && Platform.isAndroid ? _androidKind : () => null),
       _reserveBytes = reserveBytes ?? _storageReserve,
       // The install marker (install_marker.dart) is for Android and iPhone only: on Linux the folder is a file in the person's own
       // data folder, under their own backup choices.
       _marker = installMarker ?? (!kIsWeb && (Platform.isAndroid || Platform.isIOS) ? const ChannelInstallMarkerStore() : null),
       // The second copy of the device's key beside the marker (identity_keep.dart): phones only, as the marker.
       _keep = identityKeep ?? (!kIsWeb && (Platform.isAndroid || Platform.isIOS) ? const ChannelIdentityKeepStore() : null),
       // ignore: prefer_initializing_formals
       _remote = remote;

  /// Run, and waited for, before a Sync now round starts: the notebook pass that writes pending notebook changes into the share
  /// folder (it otherwise runs 2 s after a change and every 2 minutes), so the round carries the latest change.
  final Future<void> Function()? beforeSync;

  /// Reads only the existing location owner's latest fix. Never starts GPS or asks permission.
  final Fix? Function()? announceLocation;

  /// The Groups switch as the app holds it (true: the person turned Groups off, also while the engine was not running); null: not
  /// known yet. Given to the engine when it opens (`groups_off`, here and in the background round), which applies it before anything
  /// goes out.
  final bool? Function()? groupsOffAtStart;
  final bool Function()? groupsLayoutHold;

  /// An unread layout temporarily holds outgoing sharing without changing the saved switch.
  bool get groupsHeldForLayout {
    final driver = _driver;
    return groupsLayoutHold?.call() == true ||
        (driver is _PhoneDriver && (driver._groupsHeld || driver._updatingGroupsHold));
  }

  final bool _phoneGroupExchange;
  bool? _hostGroupExchange;
  bool? _hostSharingConfigured;
  bool get groupExchange => _remote == null ? _phoneGroupExchange : _hostGroupExchange == true;
  bool get groupChoicesEnabled => _groupSyncAllowed;

  /// Until the browser has its first host snapshot, group exchange may be on.
  bool get notebookPrivacyMayAffectGroups => onServer ? _hostGroupExchange != false : groupExchange;

  String? _groupWideningBlockedReason;
  String? get groupWideningBlockedReason => _groupWideningBlockedReason;

  Future<void> refreshGroupWideningAvailability() async {
    if (onServer || !groupChoicesEnabled) return;
    final available = await DeviceLock.available();
    if (_disposed || available == null) return;
    if (available) {
      if (_groupWideningBlockedReason == null) return;
      _groupWideningBlockedReason = null;
      _changed();
    } else {
      groupWideningScreenLockAbsent();
    }
  }

  void groupWideningScreenLockAbsent() {
    if (_groupWideningBlockedReason == kSharingScreenLockRequired) return;
    _groupWideningBlockedReason = kSharingScreenLockRequired;
    _changed();
  }
  final Future<Map<String, String>> Function()? groupInventoryRoots;
  final Future<bool> Function()? groupMaintenanceReady;
  Future<void> Function(GroupSyncUpdate update)? onGroupSyncApplied;
  GroupSyncSnapshot _groupSync = const GroupSyncSnapshot.unavailable();
  GroupSyncSnapshot? get groupSync => !_groupSyncAllowed
      ? null
      : status['id'] == _groupDevice ? _groupSync : const GroupSyncSnapshot.unavailable();
  Map<String, Map<String, GroupMemberCompatibility>> _groupCompatibility = const {};
  bool _disposed = false;
  GroupMemberCompatibility? groupMemberCompatibility(String group, String member) =>
      _groupSyncAllowed && status['id'] == _groupDevice ? (_groupCompatibility[group]?[member]) : null;

  bool get _groupSyncAllowed => !_disposed && groupExchange && !groupsHeldForLayout &&
      groupsOff != true && groupsOffAtStart?.call() != true;

  Future<void>? _readingGroupSync;
  bool _groupSyncReadAgain = false;
  GroupCheckpoint? _groupApplied;
  String? _groupDevice;
  int? _groupListRevision;

  Future<void> refreshGroupSync() async {
    if (!running || !_groupSyncAllowed) return;
    if (_driver case final _PhoneDriver driver when !driver._groupInventoryReleased) return;
    final pending = _readingGroupSync;
    if (pending != null) {
      _groupSyncReadAgain = true;
      return pending;
    }
    return _readingGroupSync = Future<void>.microtask(() async {
      try {
        do {
          _groupSyncReadAgain = false;
          await _refreshGroupSync();
        } while (_groupSyncReadAgain && running && _groupSyncAllowed);
      } finally {
        _readingGroupSync = null;
      }
    });
  }

  Future<void> _refreshGroupSync() async {
    final driver = _driver;
    if (driver is _PhoneDriver) await driver._groupPackagePreparation;
    if (!running || !_groupSyncAllowed) return;
    final device = status['id'];
    final groupRevision = groupsRev;
    bool stillCurrent() => running && _groupSyncAllowed && status['id'] == device;
    try {
      if (device != _groupDevice) {
        _groupDevice = device as String?;
        _groupApplied = null;
        _groupListRevision = null;
        _groupCompatibility = const {};
        const unavailable = GroupSyncSnapshot.unavailable();
        if (!_groupSync.sameState(unavailable)) {
          _groupSync = unavailable;
          _changed();
        }
        if (!onServer) _groupApplied = await readGroupAppCheckpoint((await supportDir()).path, device);
      }
      if (!stillCurrent()) return;
      final revisionChanged = groupRevision != _groupListRevision;
      final update = await GroupSyncUpdate.read(
        callQuiet, _groupApplied,
        current: _groupSync.available ? _groupSync : null,
        refreshSnapshot: revisionChanged,
        log: _log,
      );
      if (update == null || !stillCurrent() || !update.snapshot.enabled) return;
      final snapshot = update.snapshot;
      final stateChanged = !_groupSync.sameState(snapshot);
      final checkpoint = update.appliedCheckpoint;
      if (!stateChanged && !revisionChanged && checkpoint == _groupApplied && !update.full && update.changes.isEmpty) return;
      if (update.kinds.isNotEmpty || update.changes.isNotEmpty) await onGroupSyncApplied?.call(update);
      if (!stillCurrent()) return;
      final groups = snapshot.groups;
      final previousGroups = _groupSync.groups;
      // The engine bumps the group list revision for roster and compatibility
      // changes too, which need not alter an inventory or the group name.
      final listChanged = revisionChanged || groups.length != previousGroups.length || groups.values.any((g) {
        final previous = previousGroups[g.id];
        return previous?.on != g.on || previous?.name != g.name;
      });
      final compat = listChanged || snapshot.checkpoint != _groupSync.checkpoint
          ? await _readGroupCompatibility(groups)
          : _groupCompatibility;
      final compatibilityChanged = compat.length != _groupCompatibility.length ||
          compat.entries.any((e) => !mapEquals(e.value, _groupCompatibility[e.key]));
      if (!stillCurrent()) return;
      if (!onServer && checkpoint != null && checkpoint != _groupApplied) {
        final file = groupAppCheckpointFile((await supportDir()).path);
        await file.parent.create(recursive: true);
        if (!stillCurrent()) return;
        await writeStringAtomic(file, jsonEncode({
          'device': device, 'epoch': checkpoint.epoch, 'cursor': checkpoint.cursor,
        }));
      }
      if (!stillCurrent()) return;
      if (stateChanged || compatibilityChanged) _groupSync = snapshot;
      _groupCompatibility = compat;
      _groupApplied = checkpoint;
      _groupListRevision = groupRevision;
      if (stateChanged || compatibilityChanged) _changed();
    } catch (error) {
      _log('Group sync state could not be refreshed (${error.runtimeType})');
    }
  }

  Future<Map<String, Map<String, GroupMemberCompatibility>>> _readGroupCompatibility(Map<String, GroupSyncGroup> groups) async {
    final compat = <String, Map<String, GroupMemberCompatibility>>{};
    for (final g in groups.values.where((g) => g.on)) {
      try {
        final response = await callQuiet('group_sync_status', {'group': g.id});
        compat[g.id] = {
          for (final member in response['members'] as List)
            member['device'] as String: switch (member['compatibility']['state']) {
              'compatible' => GroupMemberCompatibility.compatible,
              'update_required' => GroupMemberCompatibility.updateRequired,
              'unknown' => GroupMemberCompatibility.unknown,
              _ => throw const FormatException('Invalid group compatibility'),
            },
        };
      } catch (_) {
        // A failed status lookup carries no compatibility answer; do not keep a stale older-build warning on screen.
      }
    }
    return compat;
  }

  /// Resolve a confirmed deletion at the file host. False leaves the
  /// existing local operation responsible. A thrown lookup always stops it.
  late final GroupDeletion groupDeletion = GroupDeletion(
    (method, args) async {
      if (!_disposed && groupExchange && method == 'group_item_for_path' && !running && await _sharingNeverSetUp()) {
        if (!_disposed && !enabled && !starting && !running) return {'enabled': true, 'item': null};
      }
      if (_disposed || !groupExchange || !running ||
          (method == 'group_delete_item' && !_groupSyncAllowed)) {
        throw const CacheSearchException('sync', 'Group sharing could not be checked.');
      }
      return callQuiet(method, args);
    },
    enabled: () => groupExchange || (onServer && _hostGroupExchange == null),
    afterHold: refreshGroupSync,
  );

  Future<bool> _sharingNeverSetUp() async {
    if (enabled || starting) return false;
    if (onServer) return _hostSharingConfigured == false;
    final support = (await supportDir()).path;
    for (final path in [
      '$support/sharing.json', syncConfigFile(support).path, '$support/sync/sync.json', '$support/sync/.circle-items',
    ]) {
      if (await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.notFound) return false;
    }
    return true;
  }
  Map<String, Object?>? _groupPackageIndexes;

  /// Replace the local plan after changes to sources or their snapshots.
  Future<void> setGroupPackageIndexes(Map<String, Object?> plan) async {
    if (!groupExchange || _remote != null) return;
    _groupPackageIndexes = plan;
    final driver = _driver;
    if (driver is _PhoneDriver) await driver._sendGroupPackageIndexes();
  }

  /// The Groups switch moved: the background round's settings are written again, so its engine starts with the same choice.
  void groupsSwitchChanged() {
    final d = _driver;
    if (d is _PhoneDriver && d._lastConfig != null) {
      unawaited(d._updateGroupsHold());
      unawaited(d._writeSnapshot());
    }
  }

  Future<void> _prepare() async {
    try {
      await beforeSync?.call();
    } catch (e) {
      _log('Sync now: the notebook pass failed ($e)');
    }
  }

  /// Folders linked devices keep the same whatever the person ticks (the search indexes), once sharing is set up.
  final List<AlwaysShared> always;

  /// Shares whose files the Activity does not list one by one (the engine's `quiet`): the notebooks, which the notebook sync tells in
  /// its own words ("3 entries arrived from your other devices"); a file line would name the person's notebook files.
  final List<String> quiet;

  /// Folders kept only with some linked devices, by how settings go between them (the device's page): never listed under
  /// Sharing and sync, set up once sharing is (see [LinkShare]).
  final List<LinkShare> linkShares;

  final DataPolicy policy;
  final Future<Directory> Function() supportDir;
  /// The kinds that can be shared (the app's one list of kinds and folders, which Storage measures too). Each folder has a fixed share
  /// id, so the same kind of thing on two linked devices is one shared folder (tick Models on both and their models are kept the same).
  final List<DataKind> kinds;

  /// Ignored in a browser: Cache Server names itself.
  final String deviceName;
  final SyncOpener? _opener;

  /// The device-only install marker checked before the engine opens its folder; null where there is none (Linux, a browser).
  final InstallMarkerStore? _marker;

  /// The second copy of the device's key, beside the marker; null where there is no marker.
  final IdentityKeepStore? _keep;

  /// This device was started as a new, unlinked one because its sync folder came from another phone (a restore). Said once on
  /// the Sharing and sync page ([dismissNewDevice]); kept in sharing.json until then.
  bool newDevice = false;

  /// The page has shown the new-device message: it is not shown again.
  Future<void> dismissNewDevice() => _dismissing = _driver.dismissNewDevice();

  /// The latest [dismissNewDevice] call's write; completes when sharing.json is saved. The page calls it fire-and-forget, so a
  /// caller that must see the saved file (a test) awaits this.
  Future<void> get dismissed => _dismissing;
  Future<void> _dismissing = Future<void>.value();

  /// Cache Server's `/api/core` in a browser (a test gives a fake): when set, the engine is the server's and this asks its sharing
  /// host. Null: the app runs the engine itself.
  final CoreTransport? _remote;

  /// The engine runs Reticulum's Wi-Fi discovery (the config key `reticulum`): Android, Linux and iOS. Peers found that way say `via: 'wifi'`.
  final bool _reticulum;

  /// What this device calls itself in the Nearby name request (`phone`, `tablet`), or null to leave it out.
  final String? Function() _deviceKind;

  /// Android: a tablet when the shortest screen side is 600 dp or more, otherwise a phone.
  static String? _androidKind() {
    final views = PlatformDispatcher.instance.views;
    if (views.isEmpty) return null;
    final v = views.first;
    return deviceKindForShortestSide(v.physicalSize.shortestSide / v.devicePixelRatio);
  }

  /// The Android multicast lock, taken just before the engine opens and let go when it stops; null where none is needed.
  final MulticastLock? _multicast;
  final BluetoothPlatform? _bluetoothPlatform;

  /// What Cache leaves free on the phone, for the volume holding a folder: the same rule Storage shows ([reserveFor]).
  final int Function(String dir) _reserveBytes;

  static int _storageReserve(String dir) => reserveFor(totalBytesOnDisk(dir));

  /// Where the start's timing lines go (the app's log), and how the one-shot "still starting" timer is made (tests make their own).
  final void Function(String line) _log;
  final Timer Function(Duration after, void Function() run) _timer;

  /// Takes the engine's lines about its start ([SyncCore.takeLog]), and how the 1 s drain while the start runs is made. The engine
  /// never calls into Dart; the lines are asked for.
  final List<String> Function() _drainLog;
  final Timer Function(Duration every, void Function() run) _every;
  final Timer Function(Duration every, void Function() run) _positionsEvery;
  /// How often the engine's lines are taken while a start is running (so a start that hangs leaves its last step in the log).
  static const Duration kDrainEvery = Duration(seconds: 1);

  void _drainNow() {
    try {
      for (final l in _drainLog()) {
        _log(l);
      }
    } catch (_) {}
  }

  /// How long a start may take before the log says it is still going.
  static const Duration kSlowStart = Duration(seconds: 60);

  /// Shared folders earlier versions had and this one does not: the Shared folder (1.0). Each stops being shared at start; its
  /// files stay where they are, and nothing is deleted on any device.
  static const List<String> retiredShares = ['shared'];

  late final SharingDriver _driver = _remote != null ? _WebDriver(this, _remote) : _PhoneDriver(this);

  String? error;
  bool bluetoothWanted = false;
  BluetoothStatus bluetoothStatus = const BluetoothStatus();

  Future<void> setBluetooth(bool on) async {
    final driver = _driver;
    if (driver is _WebDriver) {
      await driver.setBluetooth(on);
      return;
    }
    if (driver is! _PhoneDriver || _bluetoothPlatform == null) throw UnsupportedError('Bluetooth is not available on this device');
    await driver.setBluetooth(on);
  }

  Future<void> allowBluetooth() async {
    final platform = _bluetoothPlatform;
    final driver = _driver;
    if (platform == null || driver is! _PhoneDriver) return;
    await platform.requestPermissions();
    await driver._applyPolicy();
  }
  Map<String, dynamic> status = const {};

  /// Whether this is Cache Server seen from a browser (the server's sharing host drives it), not a phone or a desktop.
  bool get onServer => _driver is _WebDriver;

  bool get enabled => _driver.enabled;
  bool get running => _driver.running;
  bool get starting => _driver.starting;

  /// Whether this platform runs Reticulum (not a browser).
  bool get reticulumOn => _reticulum;

  /// Cache came back to the front: the engine is told to look at its links now (the same call a change of network makes). Nothing
  /// is stopped when Cache goes to the back; where the system takes the sockets away meanwhile (iOS), this brings them back at once.
  Future<void> onFront() async {
    if (!running) return;
    if (!onServer) {
      try {
        await _driver.callQuiet('network_changed');
      } catch (_) {}
    }
    if (groupExchange) await refreshGroupSync();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  /// The items switched off, by kind id ([ShareItem.key]s), kept in sharing.json beside "enabled" (the server's, in a browser). A
  /// kind with none listed has every item on: what a kind ticked before items existed shares as it did.
  final Map<String, Set<String>> _off = {};

  /// Since when links are new ones (ms, kept in sharing.json as `ask_since`): the time this version first ran, or sharing was
  /// set up. A link made since starts with nothing going between the two until the person answers; one made before keeps
  /// counting as Match (see [linkedSinceAsking]).
  int? _askSince;

  /// [peer] was linked since this version asks how settings go ([_askSince]).
  bool linkedSinceAsking(String peer) {
    final at = peerOf(peer)?['linked'];
    return _askSince != null && at is int && at >= _askSince!;
  }

  /// Cache Server only: the private notebooks switched on ("Include in sync and sharing"), by notebook id, as the server last said.
  /// The server keeps them (its notebook sync is the one that leaves a private notebook out); a browser only shows and sets them.
  final Set<String> _privateIncluded = {};
  Set<String> get privateIncluded => Set.unmodifiable(_privateIncluded);

  /// Cache Server only: switches a private notebook's "Include in sync and sharing" on the server.
  Future<void> setPrivateIncluded(String notebookId, bool on, {String? fresh}) => _driver.setPrivateIncluded(notebookId, on, fresh: fresh);

  /// Starts sharing if it was set up before.
  Future<void> init() => _driver.init();

  /// The first time: creates this device's identity and starts sharing.
  Future<void> setUp() => _driver.setUp();

  /// This device's key (its identity for linked devices), once sharing runs.
  String? get myId => status['id'] as String?;

  /// What this device and [peer] keep about their link (how settings go between them), as last set on either; null until set.
  Map<String, dynamic>? linkOf(String peer) => (peerOf(peer)?['link'] as Map?)?.cast<String, dynamic>();

  /// Sets what this device and [peer] keep about their link; [peer] takes it with the next sync.
  Future<bool> setLink(String peer, Map<String, Object?> link, {AskOwner? askOwner}) async =>
      await _changeLinkedSettings('set_link', {'peer': peer, 'link': link}, askOwner) != null;

  /// The keys for [peer] ({secure-storage name: key}): held by the sync engine in memory only and sent only to [peer], over its
  /// own encrypted connection, when it asks. Empty: none.
  Future<void> setSecrets(String peer, Map<String, String> secrets) => _driver.setSecrets(peer, secrets);

  /// Cache Server only: the names of the keys the server keeps that can go to a linked device, each with the devices it is ticked
  /// for, and the devices with "Include API keys" on. Names and ticks only: a key itself never reaches a browser.
  Future<ServerKeys> serverKeys() async => _serverKeys(await _call('key_names'));

  /// Cache Server only: ticks or unticks the key [name] for [peer]; answers like [serverKeys].
  Future<ServerKeys?> setServerKeyOn(String peer, String name, bool on, {AskOwner? askOwner}) async {
    final reply = await _changeLinkedSettings('set_key_on', {'peer': peer, 'name': name, 'on': on}, askOwner);
    return reply == null ? null : _serverKeys(reply);
  }

  /// Cache Server only: the "Include API keys" switch for [peer]; answers like [serverKeys].
  Future<ServerKeys?> setServerIncludeKeys(String peer, bool on, {AskOwner? askOwner}) async {
    final reply = await _changeLinkedSettings('set_include_keys', {'peer': peer, 'on': on}, askOwner);
    return reply == null ? null : _serverKeys(reply);
  }

  Future<Map<String, dynamic>?> _changeLinkedSettings(String method, Map<String, Object?> args, AskOwner? askOwner) async {
    try {
      return await _call(method, args);
    } on CacheSearchException catch (error) {
      if (!onServer || askOwner == null || error.code != 'proof_required') rethrow;
      final proof = await _ownerProof(askOwner);
      return proof == null ? null : _driver.callFresh(method, args, proof.fresh);
    }
  }

  ServerKeys _serverKeys(Map<String, dynamic> r) => (
    keys: [
      for (final k in (r['keys'] as List? ?? const []))
        if (k is Map && k['name'] is String) (name: k['name'] as String, on: {for (final p in (k['on'] as List? ?? const [])) '$p'}),
    ],
    include: {for (final p in (r['include'] as List? ?? const [])) '$p'},
  );

  /// The keys linked devices sent since the last call, by device ({device: {name: key}}), handed over once.
  Future<Map<String, Map<String, String>>> takeSecrets() => _driver.takeSecrets();

  /// What this device fetches of the always-shared folder [id] from now on: the paths [patterns] cover (the sync engine's
  /// patterns), as the sources on this device change. Kept, and given to the engine at its next start too.
  Future<void> setOnly(String id, List<String> patterns) => _driver.setOnly(id, patterns);

  /// Before something writes files into a gated folder (notebook sync, its photos): the engine's list of what may be sent from
  /// it is made current at once.
  Future<void> refreshGate() => _driver.refreshGate();

  /// What this device never fetches of the always-shared folder [id] (on top of [setOnly]): kept, and given to the engine at its
  /// next start too.
  Future<void> setNeverFetch(String id, List<String> patterns) => _driver.setNeverFetch(id, patterns);

  Future<void> refresh() => _driver.refresh();

  /// The kinds under "Shared with linked devices", in their order there.
  List<DataKind> get shareKinds {
    const order = ['library', 'regions', 'models', 'notebooks', 'videos'];
    final list = [for (final k in kinds) if (k.shared().isNotEmpty && _driver.showsKind(k)) k];
    int at(DataKind k) => order.contains(k.id) ? order.indexOf(k.id) : order.length + kinds.indexOf(k);
    return list..sort((a, b) => at(a).compareTo(at(b)));
  }

  /// The kind shares something here (its switch is on).
  bool kindOn(DataKind k) => sharesOfKind(k).isNotEmpty;

  /// What this device and each linked device hold of each shared folder, by share id (the engine's `share_items`), as last read.
  final Map<String, List<Map<String, dynamic>>> _listed = {};

  /// Reads again what each shared folder holds, here and on the linked devices (the items a device has not fetched yet show too).
  Future<void> refreshItems() => _driver.refreshItems();

  /// Every item of [k]: those on this device (as the app lists them), then those only a linked device holds.
  List<SharedItem> itemsOf(DataKind k) {
    final out = <String, SharedItem>{for (final it in k.items?.call() ?? const <ShareItem>[]) it.key: SharedItem(it, here: true)};
    for (final id in k.shared().keys) {
      for (final row in _listed[id] ?? const <Map<String, dynamic>>[]) {
        final path = row['name'];
        if (path is! String || path.isEmpty) continue;
        final peers = [for (final p in (row['peers'] as List? ?? const [])) (p as Map).cast<String, dynamic>()];
        final mine = (row['bytes'] as num?)?.toInt() ?? 0;
        final theirs = peers.fold<int>(0, (n, p) => max(n, (p['bytes'] as num?)?.toInt() ?? 0));
        final names = [for (final p in peers) if (p['peer_name'] is String) p['peer_name'] as String];
        final it = k.remoteItem != null ? k.remoteItem!(id, path, theirs) : ShareItem.plain(id, path, theirs);
        if (it == null) continue;
        final had = out[it.key];
        final here = ((row['files'] as num?)?.toInt() ?? 0) > 0;
        out[it.key] = had == null
            ? SharedItem(it, here: here, peers: names, listedBytes: here ? mine : theirs)
            : had.and(peers: names, listedBytes: here ? mine : theirs);
      }
    }
    return out.values.toList();
  }

  /// Whether [it] of [k] is shared: never while the kind is off; a private item only once switched on; any other item unless
  /// switched off.
  bool itemOn(DataKind k, ShareItem it) {
    if (!kindOn(k)) return false;
    if (it.private) return it.on ?? false;
    return !(_off[k.id]?.contains(it.key) ?? false);
  }

  /// Whether the library folder [folder] (an own library such as My books) is synced with another device: its item in the Library
  /// kind is shared (the kind's switch is on and the item is not switched off) and at least one device is linked. Sync is fully
  /// shared both ways, so every linked device takes it.
  bool libraryTakenByAnotherDevice(String folder) {
    final k = kinds.where((k) => k.id == 'library').firstOrNull;
    if (k == null || !itemOn(k, ShareItem(share: 'libraries', path: folder, name: folder))) return false;
    return peers.isNotEmpty;
  }

  /// Whether a region deleted here is deleted on another device too: the Maps share (the Regions kind) is on and at least one device is
  /// linked. Sync is fully shared both ways, so every linked device takes the delete.
  bool get mapsTakenByAnotherDevice {
    final k = kinds.where((k) => k.id == 'regions').firstOrNull;
    return k != null && kindOn(k) && peers.isNotEmpty;
  }

  /// Whether deleting a saved video here also deletes it from linked devices sharing Videos.
  bool get videosTakenByAnotherDevice {
    final k = kinds.where((k) => k.id == 'videos').firstOrNull;
    return k != null && kindOn(k) && peers.isNotEmpty;
  }

  /// Switches one item on or off. Switching one on in a kind that is off shares the kind with that item alone.
  Future<void> setItem(DataKind k, ShareItem it, bool on, {String? fresh}) => _driver.setItem(k, it, on, fresh: fresh);

  /// Called with the ids of the shared folders whose files a sync added, changed or removed, once the folder has nothing more to
  /// fetch (a library is never read half-way through). The app reads those folders again (Library's list, for one), so what a
  /// sync brought shows at once instead of after a restart.
  void Function(Set<String> shareIds)? onShareChanged;

  /// A browser tab only: called when the server's host says it applied settings from a linked device (its `settings_applied`
  /// counter moved), so the tab reads its settings files again. Not called for the first reading, which only notes the count.
  void Function()? onSettingsApplied;
  int? _settingsApplied;

  void _noteSettingsApplied(Object? count) {
    if (count is! int) return;
    final before = _settingsApplied;
    _settingsApplied = count;
    if (before != null && before != count) onSettingsApplied?.call();
  }

  /// The last settled totals and index revision. The revision catches edits
  /// whose size stays the same; totals keep older native cores compatible.
  final Map<String, (int, int, String?)> _settled = {};
  String? _groupNotebookRevision;
  String? get groupNotebookRevision => groupExchange && groupsOff == true ? null : status['group_notebooks_rev'] as String?;

  void _noteShareChanges() {
    final changed = <String>{};
    final groupRev = groupNotebookRevision;
    if (groupRev != _groupNotebookRevision) {
      _groupNotebookRevision = groupRev;
      if (!groupExchange || groupRev != null) changed.add('group-notebooks');
    }
    for (final sh in shares) {
      final id = sh['id'];
      if (id is! String) continue;
      final revision = sh['revision'];
      final now = (((sh['files'] as num?) ?? 0).toInt(), ((sh['bytes'] as num?) ?? 0).toInt(), revision is String ? revision : null);
      final before = _settled[id];
      // The first look only notes where the folder stands (what it held at start the app has read already), even mid-sync, so
      // what that sync brings is still a change when it settles.
      if (before == null) {
        _settled[id] = now;
        continue;
      }
      if (((sh['pending_files'] as num?) ?? 0) > 0) continue;
      _settled[id] = now;
      if (before != now) changed.add(id);
    }
    if (changed.isNotEmpty) onShareChanged?.call(changed);
  }

  Future<Map<String, dynamic>> _call(String m, [Map<String, Object?> a = const {}]) => _driver.call(m, a);

  Future<Map<String, dynamic>> groupNotebookCall(String method, Map<String, dynamic> args) async {
    if (!running || groupNotebookRevision == null) return {'circles': const []};
    return _driver.callQuiet(method, args);
  }

  /// Group preferences with values run on the device that owns the stores.
  Future<Map<String, dynamic>> groupPreferenceCall(String method, Map<String, dynamic> args) async {
    if (!groupExchange || !running || onServer) return {'enabled': false};
    return _driver.callQuiet(method, args);
  }

  /// Local file recovery belongs to the engine on this device, including when this is a browser tab.
  Future<Map<String, dynamic>> fileRecoveryCall(String method, Map<String, Object?> args) => _fileRecovery(method, args);

  Future<Map<String, dynamic>> _fileRecovery(String method, Map<String, Object?> args, {OwnerProof? proof}) async {
    if (!running) return const {};
    final GroupSyncCall call = proof == null
        ? _driver.callQuiet
        : (method, args) => _driver.callFresh(method, args, proof.fresh, refresh: false);
    if (!onServer && !_groupSyncAllowed) return linkedFileRecovery(call, method, args);
    return call(method, args);
  }

  /// Null means the owner check was declined or could not be completed.
  Future<Map<String, dynamic>?> restoreFileHold(String key, {required bool reshares, AskOwner? askOwner}) async {
    if (!running || _disposed) return const {};
    Future<Map<String, dynamic>?> checkedRestore() async {
      final proof = askOwner == null ? null : await _ownerProof(askOwner);
      if (proof == null) return null;
      return _fileRecovery('group_recovery_restore', {'id': key, 'reshare': true}, proof: proof);
    }

    final reply = reshares
        ? await checkedRestore()
        : await fileRecoveryCall('group_recovery_restore', {'id': key});
    if (reply?['error'] == 'proof_required') return checkedRestore();
    return reply;
  }

  String get name => (status['name'] as String?) ?? deviceName;

  /// The entry points the person entered (the engine's `entry_points`), as last read. The browser receives the server's
  /// cached public list with its sharing state; the engine keeps private-network credentials on the host.
  List<EntryPoint> entries = const [];

  /// A server refresh failure leaves its last public settings visible, with this explanation until its next successful poll.
  String? entriesError;

  /// The entry point with this id, or null (removed, or not read yet).
  EntryPoint? entryOf(String id) => entries.where((e) => e.id == id).firstOrNull;

  /// The host of the entry point [id], or null when it is not in the list.
  String? entryHostOf(String id) => entryOf(id)?.host;

  /// How many entry points are on (the count the Sharing page says).
  int get entriesOn => entries.where((e) => e.on).length;

  /// The id of the entry point a route comes in through (`entry:ID` in a peer's `via`), or null for any other route.
  static String? entryIdOfVia(Object? via) => via is String && via.startsWith('entry:') ? via.substring(6) : null;

  /// How many of the linked devices answer through the entry point [id] right now.
  int onlineThrough(String id) => peers.where((p) => p['live'] != false && p['error'] == null && entryIdOfVia(p['via']) == id).length;

  /// How the link to the linked device [peer] is judged now ("fast", "medium" or "slow"; step 3), or null when the engine does not say.
  String? speedOf(String peer) => peerOf(peer)?['speed'] as String?;

  /// What the engine holds back from [peer] until a faster connection (`waiting` in the status): `{peer, peer_name, share_id, share,
  /// path, what: "file" or "list", size, reason}`.
  List<Map<String, dynamic>> waitingFor(String peer) => [
    for (final w in (status['waiting'] as List? ?? const []))
      if (w is Map && w['peer'] == peer) w.cast<String, dynamic>(),
  ];

  /// Reads the entry points again (the poll does it with the status).
  Future<void> refreshEntries() => _driver.refresh();

  /// Adds an entry point (no [id]) or edits one. A field left null stays as it was; a [passphrase] left null keeps the one saved.
  /// Returns the id. The engine refuses an address it can't use, a port outside 1 to 65535, a private one with no network name or
  /// passphrase, and one already in the list, each with its own plain message.
  Future<String> entryPointSet({
    String? id,
    String? host,
    int? port,
    bool? private,
    String? networkName,
    String? passphrase,
    bool? on,
    int? capBytes,
  }) async {
    final r = await _call('entry_point_set', {
      'id': ?id,
      'host': ?host,
      'port': ?port,
      'private': ?private,
      'network_name': ?networkName,
      'passphrase': ?passphrase,
      'on': ?on,
      'cap_bytes': ?capBytes,
    });
    return (r['id'] as String?) ?? id ?? '';
  }

  /// Turns one entry point on or off (off keeps its settings).
  Future<void> entryPointOn(String id, bool on) => _call('entry_point_on', {'id': id, 'on': on});

  /// Removes one entry point from this device and every linked device.
  Future<void> entryPointRemove(String id) => _call('entry_point_remove', {'id': id});

  final List<Map<String, dynamic>> _extraLog = [];

  /// A line this app adds to the Activity (the notebook sync's: the engine's own log has the file transfers).
  void addActivity(String text, {String? recentlyDeletedKey}) {
    _extraLog.insert(0, {'text': text, 'at': DateTime.now().millisecondsSinceEpoch, 'recently_deleted_key': ?recentlyDeletedKey});
    if (_extraLog.length > 100) _extraLog.removeRange(100, _extraLog.length);
    notifyListeners();
  }

  /// The Activity: the engine's log and this app's own lines, newest first.
  List<Map<String, dynamic>> get activity => [
        for (final e in (status['log'] as List? ?? const []).whereType<Map>())
          {
            ...e.cast<String, dynamic>(),
            if (e['recoveryKey'] case final String key
                when fileRecoveryKey(key) != null || (groupExchange && key.startsWith('api_key:')))
              'recently_deleted_key': key,
          },
        ..._extraLog,
      ]..sort((a, b) => ((b['at'] as int?) ?? 0).compareTo((a['at'] as int?) ?? 0));

  List<Map<String, dynamic>> get peers => [for (final p in (status['peers'] as List? ?? const [])) (p as Map).cast<String, dynamic>()];
  List<Map<String, dynamic>> get shares => [for (final p in (status['shares'] as List? ?? const [])) (p as Map).cast<String, dynamic>()];
  List<Map<String, dynamic>> get offers => [for (final p in (status['offers'] as List? ?? const [])) (p as Map).cast<String, dynamic>()];
  Map<String, dynamic>? get transfer => (status['transfer'] as Map?)?.cast<String, dynamic>();
  String? get paused => status['paused'] as String?;

  Map<String, dynamic>? shareOf(String id) => shares.where((s) => s['id'] == id).firstOrNull;
  Map<String, dynamic>? peerOf(String id) => peers.where((p) => p['id'] == id).firstOrNull;
  List<Map<String, dynamic>> offersOf(String id) => offers.where((o) => o['id'] == id).toList();

  /// The shares of [k]'s folders that are set up.
  List<Map<String, dynamic>> sharesOfKind(DataKind k) => [for (final id in k.shared().keys) ?shareOf(id)];

  /// What linked devices offer for [k]'s folders.
  List<Map<String, dynamic>> offersOfKind(DataKind k) => [for (final id in k.shared().keys) ...offersOf(id)];

  /// An engine call that does not refresh the status after it: what the Nearby page asks every half second (see nearby.dart).
  Future<Map<String, dynamic>> callQuiet(String method, [Map<String, Object?> args = const {}]) => _driver.callQuiet(method, args);

  Future<Map<String, dynamic>> groupNearby(String method, [Map<String, Object?> args = const {}]) =>
      callQuiet(method, {...args, if (onServer && groupExchange) 'group_invites_only': true});

  /// The installing flag also gates the new pairing policy, so existing Linked
  /// behavior is preserved while exchange is disabled.
  Future<OwnerProof?> checkLinkOwner(AskOwner ask) => groupExchange ? _ownerProof(ask) : Future.value(const OwnerProof());

  Future<OwnerProof?> _ownerProof(AskOwner ask) async {
    final proof = await ask();
    if (_disposed || proof == null || (onServer && (proof.fresh?.isEmpty ?? true))) return null;
    return proof;
  }

  void _requireLinkOwner(OwnerProof? proof) {
    if (groupExchange && (proof == null || (onServer && (proof.fresh?.isEmpty ?? true)))) {
      throw const CacheSearchException('proof_required', 'Confirm the owner check to link a device');
    }
  }

  Future<String> linkCode({OwnerProof? proof}) async => (await openLinkCode(proof: proof)).code;

  /// The password proof is used by link_code. E9 can return a separate
  /// page-scoped pairing session for the browser's Nearby calls.
  Future<({String code, EngineCall nearby, bool singleLink})> openLinkCode({OwnerProof? proof}) async {
    _requireLinkOwner(proof);
    final singleLink = groupExchange;
    final result = await _driver.callFresh('link_code', const {}, singleLink ? proof?.fresh : null);
    final session = result['pairing_session'];
    Future<Map<String, dynamic>> nearby(String method, [Map<String, Object?> args = const {}]) {
      if (!singleLink || !onServer) return callQuiet(method, args);
      if (session is! String || session.isEmpty) {
        throw const CacheSearchException('unavailable', 'Nearby linking is unavailable on this server');
      }
      return callQuiet(method, {...args, 'pairing_session': session});
    }
    return (code: result['code'] as String, nearby: nearby, singleLink: singleLink);
  }

  /// Links with the device that showed [code]: its key and its name.
  Future<({String peer, String name})> link(String code, {OwnerProof? proof}) {
    _requireLinkOwner(proof);
    return _driver.link(code, fresh: groupExchange ? proof?.fresh : null);
  }

  /// Unlinks [peer]. [fresh]: a browser's one-use proof that the sign-in password was just typed (see [SharingDriver.callFresh]).
  Future<void> unlink(String peer, {String? fresh}) => _driver.callFresh('unlink', {'peer': peer}, fresh);
  Future<void> rename(String name) => _call('set_name', {'name': name});

  /// What this device calls the linked device [peer].
  Future<void> renamePeer(String peer, String name) => _call('set_peer_name', {'peer': peer, 'name': name});

  // ---- Groups: the engine's `group_*` calls (see groups_models.dart for the values). The engine needs Reticulum, so these fail
  // with its reason where there is none; each throws a CacheSearchException with the engine's plain message when refused. ----

  /// The counter `status` gives for what `groups`, `group_members` and `group_invites` answer: a change means ask again. Null before
  /// the engine has said.
  int? get groupsRev => (status['groups_rev'] as num?)?.toInt();

  /// The counter `status` gives for what `group_positions` answers.
  int? get positionsRev => (status['positions_rev'] as num?)?.toInt();

  /// The Groups module is off on this device (the engine's `groups_off`, kept by the engine across a restart): no position or Activity
  /// goes out to any group, whatever each group's own choice (kept for when it comes back on). Null before the engine has said.
  bool? get groupsOff => status['groups_off'] as bool?;

  /// Turns Groups off or on in the engine (durable; see [groupsOff]).
  Future<void> setGroupsEnabled(bool on) => _call('groups_set_enabled', {'on': on});

  Future<void> enableGroupsForJoin() async {
    final reply = await _call('groups_enable_for_join');
    if (reply['ok'] != true || reply['off'] != false) {
      throw const CacheSearchException('sync', 'Groups could not start with location sharing paused. Try again.');
    }
  }

  /// How often [positions] asks the engine whether the positions changed while someone listens.
  static const kPositionsEvery = Duration(seconds: 2);

  /// The groups this device is in.
  Future<List<Group>> groups() async {
    final reply = await _driver.callQuiet('groups');
    if (reply['groups'] is! List) throw const FormatException('Invalid group list');
    final groups = Group.listFrom(reply);
    if (groups.any((group) => group.id.isEmpty)) throw const FormatException('Invalid group list');
    return groups;
  }

  Future<GroupShareChoices> groupShareChoices(String group) async {
    _requireGroupChoices();
    final choices = GroupShareChoices.fromJson(await _driver.callQuiet('group_share_state', {'group': group}));
    if (choices.group != group) throw const FormatException('Invalid group share state');
    return choices;
  }

  Future<String> serverNotebookShareIdentity(String notebookId) async {
    _requireGroupChoices();
    final remote = _remote;
    if (remote == null) throw StateError('Cache Server is required');
    final reply = await remote.call('sharing.notebook_identity', {'notebook': notebookId});
    final id = reply is Map ? reply['sync_id'] : null;
    if (id is! String || id.isEmpty) throw const CacheSearchException('unavailable', 'The notebook’s group identity is unavailable');
    return id;
  }

  /// Where an existing notebook would travel if its whole-book privacy flag
  /// were removed. Compare portable IDs and origin policy, never titles.
  Future<List<Group>?> publicNotebookRecipients({
    required bool savedPlaces,
    required String? origin,
    bool linkedOrigin = false,
    required Future<String> Function() portableId,
  }) async {
    if (!notebookPrivacyMayAffectGroups) return const [];
    if (_disposed) return null;
    try {
      if (!running || starting) {
        final remote = _remote;
        if (remote == null) {
          final dir = Directory('${(await supportDir()).path}/sync');
          return await storedGroupPresence(dir) == false ? const [] : null;
        }
        final reply = await remote.call('sharing.group_presence', const {});
        return reply is Map && reply['has_groups'] == false ? const [] : null;
      }
      final reply = await _driver.callQuiet('groups');
      if (reply['groups'] is! List) return null;
      final memberships = Group.listFrom(reply);
      if (memberships.isEmpty) return const [];
      if (!groupChoicesEnabled) return null;
      return await _notebookRecipients(memberships, savedPlaces: savedPlaces, origin: origin, linkedOrigin: linkedOrigin, portableId: portableId);
    } catch (_) {
      return null;
    }
  }

  Future<List<Group>> _notebookRecipients(
    List<Group> memberships, {
    required bool savedPlaces,
    required String? origin,
    required bool linkedOrigin,
    required Future<String> Function() portableId,
  }) async {
    final choices = await Future.wait(memberships.map((group) => groupShareChoices(group.id)));
    final enabled = <(Group, GroupShareKindChoices)>[];
    for (var i = 0; i < memberships.length; i++) {
      final notebooks = choices[i].kinds[GroupSyncKind.notebooks];
      if (notebooks == null) throw const FormatException('Missing group notebook choices');
      if (notebooks.draft.enabled) {
        if (!notebooks.inventoryAvailable) throw const CacheSearchException('unavailable', 'Group notebook choices are unavailable');
        enabled.add((memberships[i], notebooks));
      }
    }
    if (enabled.isEmpty) return const [];
    final id = savedPlaces ? null : await portableId();
    return [
      for (final (group, choices) in enabled)
        if (choices.draft.allowsPublicNotebook(
          group.id, id ?? groupDerivedUuid('cache-saved-places-v1', [group.id]), origin, linkedOrigin: linkedOrigin,
        )) group,
    ];
  }

  /// Bind the edit to the choices displayed when it started.
  Future<GroupSharePreview> previewGroupShare(String group, GroupSyncKind kind, GroupShareDraft draft, {required GroupShareKindChoices basis}) async {
    _requireGroupChoices();
    return GroupSharePreview.fromJson(group, kind, draft, await _driver.callQuiet('group_share_preview', {
      'group': group, 'kind': kind.shareWireName, 'draft': draft.toJson(),
    }), basis: basis);
  }

  GroupShareKindChoices _kindChoices(GroupShareChoices choices, GroupSyncKind kind) =>
      choices.kinds[kind] ?? (throw const FormatException('Missing group sharing choices'));

  void _requireGroupChoices() {
    if (!groupChoicesEnabled || !running) throw const CacheSearchException('unavailable', 'Group sharing choices are unavailable');
  }

  (GroupSharePreview, Future<GroupShareResult>)? _groupShareInFlight;
  final _completedGroupShare = Expando<GroupShareResult>();

  /// Apply precisely the preview shown by the caller. A stale response replaces
  /// that preview for display. Only a later explicit action may accept it.
  Future<GroupShareResult> commitGroupShare(GroupSharePreview preview, {required AskOwner askOwner}) {
    if (!preview.widening) return _applyGroupShare(preview.group, preview.kind, preview.draft, basis: preview.basis, preview: preview);
    final complete = _completedGroupShare[preview];
    if (complete != null) return Future.value(complete);
    final pending = _groupShareInFlight;
    if (pending != null) {
      return identical(pending.$1, preview) ? pending.$2 : Future.value(const GroupShareResult(GroupShareOutcome.busy));
    }
    final work = Future<GroupShareResult>.microtask(() async {
      try {
        if (!groupChoicesEnabled || !running) return const GroupShareResult(GroupShareOutcome.unavailable);
        if (preview.generation != preview.basis.generation) {
          return _retryGroupShare(preview.group, preview.kind, preview.draft, preview.basis, GroupShareOutcome.stale);
        }
        if (_groupWideningBlockedReason != null) return const GroupShareResult(GroupShareOutcome.noProof);
        final proof = await _ownerProof(askOwner);
        if (proof == null) return const GroupShareResult(GroupShareOutcome.noProof);
        final result = await _applyGroupShare(preview.group, preview.kind, preview.draft, basis: preview.basis, preview: preview, proof: proof);
        if (result.outcome == GroupShareOutcome.applied || result.preview != null) _completedGroupShare[preview] = result;
        return result;
      } finally {
        _groupShareInFlight = null;
      }
    });
    _groupShareInFlight = (preview, work);
    return work;
  }

  /// Removal and Off are immediate. The engine refuses any draft that would
  /// widen current sharing, including if the choices changed since display.
  Future<GroupShareResult> narrowGroupShare(String group, GroupSyncKind kind, GroupShareDraft draft, {required GroupShareKindChoices basis}) =>
      _applyGroupShare(group, kind, draft, basis: basis);

  Future<GroupShareResult> _applyGroupShare(
    String group, GroupSyncKind kind, GroupShareDraft draft, {required GroupShareKindChoices basis, GroupSharePreview? preview, OwnerProof? proof}
  ) async {
    if (!groupChoicesEnabled || !running) return const GroupShareResult(GroupShareOutcome.unavailable);
    final args = {'group': group, 'kind': kind.shareWireName, 'draft': draft.toJson()};
    try {
      if (proof == null && draft.enabled) {
        final current = _kindChoices(await groupShareChoices(group), kind);
        if (current.generation != basis.generation) {
          return _retryGroupShare(group, kind, draft, basis, GroupShareOutcome.stale);
        }
      }
      final reply = proof == null
          ? await _driver.callQuiet('group_share_narrow', {
              ...args,
              if (draft.enabled) 'selection_generation': basis.generation,
            })
          : await _driver.callFresh('group_share_commit', {
              ...args,
              'preview': preview!.token,
              if (!onServer) 'owner_checked': true,
            }, proof.fresh, refresh: false);
      final choices = GroupShareChoices.fromJson(reply);
      if (choices.group != group) throw const FormatException('Invalid group share state');
      _changed();
      return GroupShareResult(GroupShareOutcome.applied, choices: choices);
    } on CacheSearchException catch (error) {
      return switch (error.code) {
        'stale' || 'widening' => _retryGroupShare(group, kind, draft, basis, GroupShareOutcome.stale),
        'proof_required' || 'fresh_auth_required' => _retryGroupShare(group, kind, draft, basis, GroupShareOutcome.noProof),
        'not_member' || 'unknown_item' => const GroupShareResult(GroupShareOutcome.refreshRequired),
        _ => const GroupShareResult(GroupShareOutcome.unavailable),
      };
    }
  }

  Future<GroupShareResult> _retryGroupShare(
    String group, GroupSyncKind kind, GroupShareDraft draft, GroupShareKindChoices basis, GroupShareOutcome outcome,
  ) async {
    GroupShareChoices? choices;
    try {
      choices = await groupShareChoices(group);
      final current = _kindChoices(choices, kind);
      final updated = draft.rebase(basis.draft, current.draft);
      final preview = await previewGroupShare(group, kind, updated, basis: current);
      return GroupShareResult(outcome, choices: choices, preview: preview);
    } on CacheSearchException catch (error) {
      if (error.code == 'not_member' || error.code == 'unknown_item') {
        return const GroupShareResult(GroupShareOutcome.refreshRequired);
      }
      return GroupShareResult(outcome, choices: choices);
    } catch (_) {
      return GroupShareResult(outcome, choices: choices);
    }
  }

  /// A new group with this device as its only member; its id.
  Future<String> createGroup(String name) async => (await _call('group_create', {'name': name}))['group'] as String;

  /// The members of [group].
  Future<List<GroupMember>> groupMembers(String group) async => GroupMember.listFrom(await _driver.callQuiet('group_members', {'group': group}));

  /// Renames [group] (any member): done at once when no other member could answer, else a request the others answer.
  Future<GroupChange> renameGroup(String group, String name) async => GroupChange.fromJson(await _call('group_rename', {'group': group, 'name': name}));

  /// Adds a linked device [peer] to [group] at once (any member).
  /// Invites linked device [peer] to [group]: true when an invite was sent (`pending`: the device is asked on its own screen), false when
  /// it is in the group already (the engine answers the group, with nothing sent).
  Future<bool> addLinkedToGroup(String group, String peer) async => (await _call('group_add_linked', {'group': group, 'peer': peer}))['pending'] == true;

  /// A code for [group], good for 15 minutes for any number of devices (any member).
  Future<GroupInviteCode> groupInviteCode(String group) async => GroupInviteCode.fromJson(await _call('group_invite_code', {'group': group}));

  /// Joins with a code someone showed; waits while the engine listens for the member that made it (up to about a minute). The members
  /// are asked then: the answer is a request that waits ([GroupJoin.pending], then [groupJoinStatus]), or the group when it is in.
  /// [anchor]: what the link or QR carried (see link_url.dart kLinkAnchorKey), so the engine takes only the group it names.
  Future<GroupJoin> joinGroupWithCode(String code, {String? anchor, String? name}) async =>
      GroupJoin.fromJson(await _call('group_join_code', {'code': code, 'anchor': ?anchor, 'name': ?name}));

  /// The join requests this device holds: open ones, and answered ones for an hour.
  Future<List<JoinRequest>> groupJoinRequests() async => JoinRequest.listFrom(await _driver.callQuiet('group_join_requests'));

  /// This device's answer to a join request (the first answer anyone gives counts).
  Future<void> answerJoinRequest(String request, {required bool approve}) => _call('group_join_answer', {'request': request, 'approve': approve});

  /// The requests this device made to join a group and has not finished with (they survive a restart).
  Future<List<PendingJoin>> groupJoining() async => PendingJoin.listFrom(await _driver.callQuiet('group_joining'));

  /// This device is done with a request it made (the card for a no or a time-out is closed).
  Future<void> dismissJoin(String request) => _call('group_join_dismiss', {'request': request});

  /// How the request this device made stands.
  Future<JoinStatus> groupJoinStatus(String request) async => JoinStatus.fromJson(await _driver.callQuiet('group_join_status', {'request': request}));

  /// The activity log, newest first: of one [group], or of every group; with [since], only what happened after it.
  Future<List<ActivityEntry>> groupActivity({String? group, DateTime? since}) async =>
      ActivityEntry.listFrom(await _driver.callQuiet('group_activity', {'group': ?group, if (since != null) 'since': since.millisecondsSinceEpoch}));

  /// Invites the nearby device [nearbyId] (from the Nearby list) to [group] (any member). Waits for the other device to show the
  /// words; the person checks they match on both phones, then [confirmGroupInvite].
  Future<GroupNearbyInvite> inviteNearbyToGroup(String group, String nearbyId) async =>
      GroupNearbyInvite.fromJson(await _call('group_invite_nearby', {'group': group, 'nearby_id': nearbyId}));

  /// The inviter checked that the three words match: only now will the other device's join be taken.
  Future<void> confirmGroupInvite(String invite) => _call('group_invite_confirm', {'invite': invite});

  /// The Nearby invites this device was given.
  Future<List<GroupInvite>> groupInvites() async => GroupInvite.listFrom(await _driver.callQuiet('group_invites'));

  /// Answers a Nearby invite: join (waits for the inviter's tap on the words; the group when it is in, or the request that waits
  /// for another member's yes) or not now (null).
  Future<GroupJoin?> answerGroupInvite(String invite, {required bool join}) async {
    final r = await _call('group_answer', {'invite': invite, 'join': join});
    return join ? GroupJoin.fromJson(r) : null;
  }

  /// Leaves [group]: dropped here at once.
  /// With [admission] (from the join reply), the engine leaves only while that is still the group's latest admission; otherwise it
  /// keeps the group and answers `kept`. True: the group was kept.
  Future<bool> leaveGroup(String group, {int? admission}) async =>
      (await _call('group_leave', {'group': group, 'admission': ?admission}))['kept'] == true;

  /// Takes [dev] out of [group] (the app asks for the screen lock first): done at once when no other member could answer, else a
  /// request the others answer.
  Future<GroupChange> removeFromGroup(String group, String dev, {String? fresh}) async =>
      GroupChange.fromJson(await _driver.callFresh('group_remove', {'group': group, 'dev': dev}, fresh));

  /// What this device shares with [group]; what is left out stays as it was. [pausedUntil] pauses until that time; [clearPause] ends
  /// a pause (with [pausedUntil] set, the pause wins). Answers the setting as it is now.
  /// [background]: whether positions go to the group while Cache is closed ("Yes, keep sharing") or only while it is open.
  Future<GroupSharing> setGroupLocation(String group, {bool? on, GroupPrecision? precision, DateTime? pausedUntil, bool clearPause = false, bool? background, bool onlyIfPaused = false}) async {
    final r = await _call('group_set_location', {
      if (onlyIfPaused) 'only_if_paused': true,
      'group': group,
      'on': ?on,
      'background': ?background,
      if (precision != null) 'precision': precision.wire,
      if (pausedUntil != null) 'paused_until': pausedUntil.millisecondsSinceEpoch ~/ 1000 else if (clearPause) 'paused_until': null,
    });
    return GroupSharing.fromJson(r['location']);
  }

  /// Pauses location sharing with every group until [until] (the later end counts per group); null ends it.
  Future<void> pauseAllGroups(DateTime? until) => _call('group_pause_all', {'paused_until': until == null ? null : until.millisecondsSinceEpoch ~/ 1000});

  /// Gives the engine the phone's latest fix (the app feeds fixes, including in the background; the beat decides what is shared).
  /// [accuracyM] in metres; [at] defaults to now on the engine's side.
  /// [background]: the fix came while Cache was closed or in the back; the engine gives it only to groups whose person chose "Yes, keep
  /// sharing".
  Future<void> reportGroupPosition(double lat, double lon, {double accuracyM = 0, DateTime? at, bool background = false, bool sendNow = false}) => _driver.callQuiet('group_report_position', {
    if (background) 'background': true,
    if (sendNow) 'send_now': true,
    'lat': lat,
    'lon': lon,
    'acc': accuracyM,
    if (at != null) 't': at.millisecondsSinceEpoch,
  });

  /// Cache on Linux only (a browser): the fixed place the server has been told it is in, or null. The server gives it to the groups
  /// it shares with as this device's position; a phone uses its GPS and never asks.
  Future<FixedLocation?> deviceLocation() async => FixedLocation.fromJson((await _call('device_location'))['location']);

  /// Cache on Linux only: sets the server's fixed place. Answers it as saved (the server checks the ranges and the name's length).
  Future<FixedLocation?> setDeviceLocation(double lat, double lon, {String? label}) async =>
      FixedLocation.fromJson((await _call('device_location_set', {'lat': lat, 'lon': lon, if (label != null && label.trim().isNotEmpty) 'label': label.trim()}))['location']);

  /// Cache on Linux only: forgets the server's fixed place (the groups stop being given one).
  Future<void> clearDeviceLocation() => _call('device_location_clear');

  /// The location events (arrived, landed, stops) of [group], or of every group when it is null: those changed after [since] when it is
  /// given; with [baseline] none, only the number to ask "since" from later.
  Future<GroupPlaceEvents> groupPlaceEvents({String? group, int? since, bool baseline = false}) async => GroupPlaceEvents.fromJson(await _driver.callQuiet('group_place_events', {
    'group': ?group,
    'since': ?since,
    if (baseline) 'baseline': true,
  }));

  /// This phone's "Arrival notifications" switch for [group] (on until turned off); [on] sets it. The answer is what it is now.
  Future<bool> groupArrivalNotices(String group, {bool? on}) async {
    final r = await _driver.callQuiet('group_place_settings', {'group': group, 'arrival_notices': ?on});
    return r['arrival_notices'] != false;
  }

  /// The positions in [group] now, with the counter they are at.
  Future<GroupPositions> groupPositions(String group) async => GroupPositions.fromJson(await _driver.callQuiet('group_positions', {'group': group}));

  /// The positions in [group]: the current rows at once, then again whenever the engine's `positions_rev` moves. It asks every
  /// [kPositionsEvery], and only while the stream has a listener (the first one starts it, the last one leaving stops it). A failed
  /// ask is an error event; the polling goes on.
  Stream<List<GroupPosition>> positions(String group) {
    Timer? timer;
    int? seen;
    var busy = false;
    late final StreamController<List<GroupPosition>> controller;
    Future<void> poll({required bool first}) async {
      if (busy || controller.isClosed) return;
      busy = true;
      try {
        final rev = first ? null : (((await _driver.callQuiet('status'))['positions_rev']) as num?)?.toInt();
        if (first || rev == null || rev != seen) {
          final got = await groupPositions(group);
          seen = got.rev;
          if (controller.hasListener && !controller.isClosed) controller.add(got.positions);
        }
      } catch (e, st) {
        if (controller.hasListener && !controller.isClosed) controller.addError(e, st);
      } finally {
        busy = false;
      }
    }

    controller = StreamController<List<GroupPosition>>(
      onListen: () {
        unawaited(poll(first: true));
        timer = _positionsEvery(kPositionsEvery, () => unawaited(poll(first: false)));
      },
      onCancel: () {
        timer?.cancel();
        timer = null;
      },
    );
    return controller.stream;
  }

  /// Sync now: everything ("Sync all now").
  Future<void> syncNow() async {
    await syncNowResult();
  }

  Future<Map<String, dynamic>> syncNowResult() async {
    await _prepare();
    return _call('sync_now');
  }

  /// Sync now for one kind ("Sync all" on its page): its shared folders only.
  Future<Map<String, dynamic>> syncKind(DataKind k) async {
    await _prepare();
    final ids = [for (final id in k.shared().keys) if (shareOf(id) != null) id];
    if (ids.isEmpty) return const {};
    return _call('sync_now', {'shares': ids});
  }

  /// Sync now for one item: its paths in its shared folder only.
  Future<Map<String, dynamic>> syncItem(ShareItem it) => _call('sync_now', {
    'share': it.share,
    'paths': [it.path, for (final k in kinds) ...?k.alongside?.call(it.share, it.path)],
  });

  /// Sync now with one linked device only.
  Future<Map<String, dynamic>> syncPeer(String peer) async {
    await _prepare();
    return _call('sync_now', {'peer': peer});
  }

  /// The snackbar uses the round receipt for contacts and work. Sharing configuration decides whether any folder in scope is
  /// shared at all. Search indexes and Bookshelves do not count as folders the person chose to share.
  String syncResult({Map<String, dynamic> reply = const {}, Iterable<String>? shareIds, String? peer, required String working}) {
    final ids = shareIds?.toSet();
    final counted = {for (final k in kinds) ...k.shared().keys, kSettingsShareId};
    final devices = [for (final p in peers) if (peer == null || p['id'] == peer) p];
    String mode(Map<String, dynamic> p) => ((p['link'] as Map?)?['mode'] as String?) ?? 'match';
    final scoped = {
      for (final sh in shares)
        if (counted.contains(sh['id']) &&
            (ids == null || ids.contains(sh['id'])) &&
            devices.any((p) => sh['with'] is! List || (sh['with'] as List).contains(mode(p))))
          sh['id'],
    };
    if (scoped.isEmpty) return 'Nothing is shared yet';
    final round = reply['round'];
    if (round is! Map || round['contacts'] is! Map) return 'Sync requested';
    if (round['complete'] == true) {
      switch (round['blocked']) {
        case 'store_converting': return 'Moving the file store to its new format';
        case 'no_network': return 'Sync is paused: no network it may use';
        case 'stopping': return 'Sharing is stopping';
      }
    }
    final contacts = (round['contacts'] as Map).values;
    final unreachable = contacts.where((contact) => contact == 'unreachable').length;
    final unavailable = '$unreachable device${unreachable == 1 ? '' : 's'} not reachable';
    if (round['complete'] != true) return unreachable == 0 ? 'Sync requested' : 'Sync requested · $unavailable';
    final pending = round['pending_shares'];
    if (pending is! List) return unreachable == 0 ? 'Sync requested' : 'Sync requested · $unavailable';
    final unfinished = contacts.any((contact) => contact != 'answered' && contact != 'unreachable');
    if (unfinished) return unreachable == 0 ? 'Sync requested' : 'Sync requested · $unavailable';
    if (unreachable > 0) return pending.any(scoped.contains) ? '$working · $unavailable' : unavailable;
    if (pending.any(scoped.contains)) return working;
    // "Up to date" needs every device that should be in sync reached in this round and not shown as Not reachable on its card.
    final inScope = [
      for (final p in devices)
        if (shares.any((sh) => scoped.contains(sh['id']) && (sh['with'] is! List || (sh['with'] as List).contains(mode(p))))) p,
    ];
    final cardUnreachable = inScope.where((p) => p['connection_state'] == 'unreachable').length;
    if (cardUnreachable > 0) {
      return 'Sync requested · $cardUnreachable device${cardUnreachable == 1 ? '' : 's'} not reachable';
    }
    final missed = inScope.any((p) => (round['contacts'] as Map)[p['id']] != 'answered');
    return contacts.isNotEmpty && !missed && contacts.every((contact) => contact == 'answered') ? 'Up to date' : 'Sync requested';
  }

  /// Switches one kind on or off: every folder of it. Switching it on shares every item (a private one stays as it is); off
  /// stops sharing it, and the files stay.
  Future<void> setShared(DataKind k, bool on, {String? fresh}) => _driver.setShared(k, on, fresh: fresh);

  @override
  void dispose() {
    _disposed = true;
    _driver.dispose();
    super.dispose();
  }
}

/// What drives the engine behind [SharingState]: it starts and stops it, keeps the state's status and share lists current, and runs
/// the actions that need more than one engine call. Two implementations: [_PhoneDriver] (the app's own engine) and [_WebDriver] (Cache
/// Server's, through its sharing host).
abstract class SharingDriver {
  bool get enabled;
  bool get running;
  bool get starting;

  /// Whether the Sharing page lists [k] under "Shared with linked devices" (the phone lists every kind).
  bool showsKind(DataKind k);

  Future<void> init();
  Future<void> setUp();

  /// The new-device message was shown (see [SharingState.newDevice]).
  Future<void> dismissNewDevice();
  Future<void> refresh();
  Future<void> refreshItems();

  /// One engine method, then the status read again. Throws when sharing is not set up.
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]);

  /// [call] without the status refresh after it (the Nearby page's 500 ms polling).
  Future<Map<String, dynamic>> callQuiet(String method, [Map<String, Object?> args = const {}]);

  /// [call] with Cache Server's one-use proof that the owner just typed the sign-in password ([fresh]; a browser's removal or unlink).
  /// The phone's engine needs none (its screen lock was asked): there it is [call].
  Future<Map<String, dynamic>> callFresh(String method, Map<String, Object?> args, String? fresh, {bool refresh = true});
  Future<({String peer, String name})> link(String code, {String? fresh});
  Future<void> setShared(DataKind k, bool on, {String? fresh});
  Future<void> setItem(DataKind k, ShareItem it, bool on, {String? fresh});

  /// A private notebook's "Include in sync and sharing" (Cache Server's: the phone keeps it with its notebook sync).
  Future<void> setPrivateIncluded(String notebookId, bool on, {String? fresh});
  Future<void> setOnly(String id, List<String> patterns);

  /// Brings what the engine may send from the gated folders (the notebooks' photos) up to date now.
  Future<void> refreshGate();
  Future<void> setNeverFetch(String id, List<String> patterns);
  Future<void> setSecrets(String peer, Map<String, String> secrets);
  Future<Map<String, Map<String, String>>> takeSecrets();
  void dispose();
}

/// The phone's (and the desktop's) driver: the app opens the sync engine itself, keeps `sharing.json`, and does everything the
/// engine needs on its own device.
class _PhoneDriver implements SharingDriver {
  _PhoneDriver(this.s);

  final SharingState s;

  SyncCoreLike? _core;
  late final BluetoothSession? _bluetooth = s._bluetoothPlatform == null ? null : BluetoothSession(s._bluetoothPlatform!);
  Future<void>? _policyTail;
  bool _disposed = false;
  bool _tickBusy = false;
  bool _enabled = false;
  bool _starting = false;
  Timer? _poll;
  Timer? _slowStart;
  Timer? _busyRetry;
  Timer? _drain;
  StreamSubscription<ConnectionKind>? _net;

  @override
  bool get enabled => _enabled;
  @override
  bool get running => _core != null;
  @override
  bool get starting => _starting;
  @override
  bool showsKind(DataKind k) => true;

  List<AlwaysShared> get always => s.always;
  List<LinkShare> get linkShares => s.linkShares;
  List<DataKind> get kinds => s.kinds;
  DataPolicy get policy => s.policy;
  List<DataKind> get shareKinds => s.shareKinds;
  Map<String, Set<String>> get _off => s._off;

  Future<File> _flag() async => File('${(await s.supportDir()).path}/sharing.json');

  /// Starts sharing if it was set up before.
  @override
  Future<void> init() async {
    try {
      final f = await _flag();
      if (!await f.exists()) return;
      final j = jsonDecode(await f.readAsString());
      if (j is! Map) return;
      final off = j['off'];
      if (off is Map) {
        _off
          ..clear()
          ..addAll({for (final e in off.entries) if (e.value is List) '${e.key}': {for (final k in e.value as List) '$k'}});
      }
      // Everything _save writes is loaded before a migration save, including this device's Bluetooth choice.
      s.bluetoothWanted = j['bluetooth'] == true;
      final enabled = j['enabled'] == true;
      _enabled = enabled;
      final since = j['ask_since'];
      if (since is int) {
        s._askSince = since;
      } else {
        // The first run of this version: every link there is now was made before it.
        s._askSince = DateTime.now().millisecondsSinceEpoch;
        await _save();
      }
      s.newDevice = j['new_device'] == true;
      if (enabled) {
        await _start();
      }
    } catch (e) {
      s.error = 'Sharing could not start: $e';
      s._changed();
    }
  }

  Future<void> _save() async {
    final f = await _flag();
    await f.parent.create(recursive: true);
    await writeStringAtomic(
      f,
      jsonEncode({
        'enabled': _enabled,
        if (s.bluetoothWanted) 'bluetooth': true,
        'ask_since': ?s._askSince,
        if (s.newDevice) 'new_device': true,
        if (_off.values.any((v) => v.isNotEmpty)) 'off': {for (final e in _off.entries) if (e.value.isNotEmpty) e.key: [...e.value]..sort()},
      }),
    );
  }

  @override
  Future<void> dismissNewDevice() async {
    if (!s.newDevice) return;
    s.newDevice = false;
    s._changed();
    try {
      await _save();
    } catch (e) {
      logError('Sharing: could not keep that the new-device message was shown', error: e);
    }
  }

  /// The first time: creates this device's identity and starts sharing.
  @override
  Future<void> setUp() async {
    _enabled = true;
    s._askSince ??= DateTime.now().millisecondsSinceEpoch;
    await _save();
    await _start();
  }

  String? _sentGroupPackageIndexes;
  final Map<String, String> _groupRoots = {};
  Map<String, String> _configuredGroupRoots = const {};
  Future<void>? _sendingGroupIndexes;
  Future<void>? _groupPackagePreparation;
  bool _groupInventoryReleased = true;

  Future<void> _sendGroupPackageIndexes() => _sendingGroupIndexes ??= _sendLatestGroupIndexes()
      .whenComplete(() { _sendingGroupIndexes = null; });

  Future<void> _sendLatestGroupIndexes() async {
    final core = _core;
    if (core == null || !s._groupSyncAllowed || !_groupInventoryReleased) return;
    await _registerGroupRoots(core);
    while (identical(_core, core) && s._groupSyncAllowed) {
      final plan = s._groupPackageIndexes;
      if (plan == null) return;
      final encoded = jsonEncode(plan);
      if (_sentGroupPackageIndexes == encoded) return;
      await core.call(kSetGroupPackageIndexes, plan);
      if (identical(_core, core)) _sentGroupPackageIndexes = encoded;
    }
  }

  Future<void> _registerGroupRoots(SyncCoreLike core) async {
    if (!s._groupSyncAllowed) return;
    for (final kind in kinds) {
      for (final entry in kind.shared().entries) {
        final dir = entry.value;
        if (!kGroupPackageFolders.contains(entry.key) || dir == null || !await dir.exists()) continue;
        final path = dir.absolute.path;
        if (_configuredGroupRoots[entry.key] != path) continue;
        if (_groupRoots[entry.key] == path) continue;
        try {
          await core.call('register_circle_root', {'folder': entry.key, 'path': path});
          _groupRoots[entry.key] = path;
        } catch (error) {
          s._log('Group package root could not be registered for ${entry.key} (${error.runtimeType})');
        }
      }
    }
  }

  Future<void> _prepareGroupPackages() async {
    if (!s.groupExchange) return;
    _sentGroupPackageIndexes = null;
    _groupRoots.clear();
    try {
      await _sendGroupPackageIndexes();
    } catch (error) {
      s._log('Group package index selection could not be sent (${error.runtimeType})');
    }
  }

  Future<void> _releaseGroupInventory(SyncCoreLike core) async {
    final ready = s.groupMaintenanceReady;
    if (ready == null || !await ready() || _disposed || !identical(_core, core)) return;
    _groupInventoryReleased = true;
    final preparation = _groupPackagePreparation = _prepareGroupPackages();
    try {
      await preparation;
      if (_disposed || !identical(_core, core)) return;
      await core.call('start_group_inventory');
      unawaited(s.refreshGroupSync());
    } catch (error) {
      _groupInventoryReleased = false;
      s._log('Group package inventory could not start (${error.runtimeType})');
    }
  }

  bool _groupsHeld = false, _updatingGroupsHold = false;
  bool get _holdGroups => s.groupsLayoutHold?.call() == true;
  Map<String, Object?> get _groupsConfig => {
    if (_holdGroups) 'groups_hold': true else 'groups_off': ?s.groupsOffAtStart?.call(),
  };

  Future<void> _updateGroupsHold() async {
    final core = _core;
    if (core == null || _disposed || _updatingGroupsHold || _groupsHeld == _holdGroups) return;
    _updatingGroupsHold = true;
    try {
      while (!_disposed && _groupsHeld != _holdGroups) {
        final hold = _holdGroups;
        if (!hold && s.groupsOffAtStart?.call() == true) {
          await core.call('groups_set_enabled', {'on': false});
          if (_disposed || _holdGroups) continue;
        }
        await core.call('groups_set_hold', {'hold': hold});
        _groupsHeld = hold;
        await _refreshStatus();
      }
    } catch (error) {
      s._log('Group sharing hold could not be updated (${error.runtimeType})');
    } finally {
      _updatingGroupsHold = false;
      s._changed();
    }
    unawaited(s.refreshGroupSync());
  }

  Future<void> _start({bool retrying = false}) async {
    if (_core != null || _starting || _disposed) return;
    _busyRetry?.cancel();
    _busyRetry = null;
    _starting = true;
    if (!retrying) {
      s.error = null;
      s._changed();
      s._log('Sharing: starting');
    }
    final took = Stopwatch()..start();
    // Only says so: a start that hangs leaves this line as the trace of where it stopped. Cancelled when the start ends.
    _slowStart = s._timer(SharingState.kSlowStart, () => s._log('Sharing: still starting after ${SharingState.kSlowStart.inSeconds} s'));
    // the engine's own lines about its start, taken (it never calls into Dart) while the start runs
    _drain = s._every(SharingState.kDrainEvery, s._drainNow);
    try {
      final support = (await s.supportDir()).path;
      if (_disposed) return;
      final dir = Directory('$support/sync');
      final lock = _lock ??= BackgroundLock(Directory(syncBackgroundDir(support)));
      lock.engineStarted(kSyncWork);
      _ownershipTimer ??= Timer.periodic(BackgroundLock.refreshEvery, (_) => lock.engineStarted(kSyncWork));
      if (lock.runs(kSyncWork)) {
        logInfo('Sync: a background round is running; asking it to stop');
        // The mark signals a possible holder. The native lease determines
        // whether an open can proceed, including after a process kill.
        await lock.takeOver(kSyncWork, wait: Duration.zero);
      }
      if (_disposed) return;
      // What each device builds for itself inside a shared folder never syncs (a library's search index).
      _configuredGroupRoots = s.groupExchange
          ? await s.groupInventoryRoots?.call() ?? {
              for (final kind in kinds)
                for (final entry in kind.shared().entries)
                  if (kGroupPackageFolders.contains(entry.key) && entry.value != null)
                    entry.key: entry.value!.absolute.path,
              for (final share in always)
                if (share.id == 'indexes')
                  if (share.dir() case final dir?) share.id: dir.absolute.path,
            }
          : const {};
      final config = <String, Object?>{
        'dir': dir.path,
        'name': s.deviceName,
        // No outgoing round starts before the current per-carrier policy has been applied.
        'network': false,
        // Until the first carrier policy arrives, start with the most restrictive download policy.
        'metered': true,
        ..._groupsConfig,
        if (s.groupExchange) 'group_inventory_roots': _configuredGroupRoots,
        if (s.groupExchange && s.groupMaintenanceReady != null) 'defer_group_inventory': true,
        if (s.groupExchange) 'group_notebook_db': '${dir.parent.path}/notebook/notebook.sqlite',
        // Reticulum's Wi-Fi discovery (the engine's `reticulum`; a peer it finds says `via: 'wifi'`).
        'reticulum': s._reticulum,
        'device_kind': ?s._deviceKind(),
        // Cache comes with one entry point (prns.cached.info), offered once to a device that has not had it (the engine's `default_entry`).
        'default_entry': true,
        // The engine keeps the same space free as Storage shows, so This device and Storage agree.
        'reserve_bytes': s._reserveBytes(support),
        'exclude': {for (final k in kinds) ...k.notShared, for (final a in always) a.id: a.exclude},
        'local_deletes': {for (final a in always) a.id: a.localDeletes},
        'last': {'libraries': kLibraryLast, for (final a in always) a.id: a.last},
        'hidden': {'libraries': kLibraryHidden, for (final a in always) a.id: a.hidden},
        // An always-shared folder fetches nothing until the app says what it may fetch (setOnly).
        'only': {for (final a in always) a.id: _only[a.id] ?? const <String>[]},
        'never_fetch': {for (final e in _neverFetch.entries) e.key: e.value},
        // The items switched off, from the start, so the first round already leaves them out.
        'off': {for (final k in shareKinds) for (final id in k.shared().keys) id: _sentOff[id] = _offOf(k, id)},
        // What may be sent from a folder every item uses (the notebooks' photos): only what something shared refers to.
        'gate': await _gates(),
        // Folders kept only with some linked devices (the Bookshelves log with Match devices, the settings log with Match and
        // Send mine).
        'with': {for (final l in linkShares) l.id: l.modes},
        'quiet': s.quiet,
      };
      final marker = s._marker;
      final keep = s._keep;
      Future<Map<String, Object?>> prepare() async {
        // This runs under the same native lease the engine will take over.
        final installMarker = marker!;
        final found = await prepareSyncFolder(syncDir: dir, store: installMarker);
        if (found.state == MarkerState.restored) {
          s._log('Sharing: the sync folder came from another phone; moved aside, starting as a new device');
          s.newDevice = true;
          await _save();
        }
        if (keep != null) {
          final kept = await keepIdentity(syncDir: dir, installId: await installMarker.read(), store: keep);
          if (kept == KeepState.restored) s._log("Sharing: this device's identity was brought back from its second copy");
          if (kept == KeepState.unknown) config['make_identity'] = false;
        }
        return config;
      }
      // Android hears multicast only while the lock is held; a lock that can't be taken leaves Wi-Fi discovery quiet, not sharing stopped.
      if (s._reticulum && s._multicast != null) {
        _holdsMulticast = true;
        if (!await s._multicast!.acquire()) logInfo('Sharing: the multicast lock was not held; Wi-Fi discovery will be quiet');
      }
      SyncCoreLike? opened;
      const busyLimit = Duration(seconds: 30);
      final busyWait = Stopwatch()..start();
      while (!_disposed && opened == null) {
        try {
          final opener = s._opener;
          opened = opener == null
              ? await openSyncCore(config, prepare: marker == null ? null : prepare)
              : await opener(marker == null ? config : await prepare());
        } on CacheSearchException catch (e) {
          if (e.code != 'busy' || retrying || busyWait.elapsed >= busyLimit) rethrow;
          // An expired mark or timed-out background open can still own the
          // native lease. The reservation fails before identity preparation.
          await lock.waitForSyncRelease(const Duration(milliseconds: 250));
        }
      }
      if (_disposed || opened == null) {
        await opened?.close();
        return;
      }
      final core = opened;
      _lastConfig = config;
      _core = core;
      s.error = null;
      _groupsHeld = config['groups_hold'] == true;
      _sentAnnounceLocation = null; // A fresh owning core must receive even an unchanged/unknown fix.
      _groupInventoryReleased = config['defer_group_inventory'] != true;
      if (_groupInventoryReleased) _groupPackagePreparation = _prepareGroupPackages();
      s._changed(); // Membership can read as soon as the core opens.
      unawaited(_updateGroupsHold());
      // A key the engine has just made (every copy was gone) is kept now; a copy that cannot be written is tried at the next start.
      if (marker != null && keep != null) {
        try {
          await keepIdentity(syncDir: dir, installId: await marker.read(), store: keep);
        } catch (e) {
          logError("Sharing: the second copy of this device's identity could not be kept", error: e);
        }
      }
      await _writeSnapshot();
      await _refreshStatus();
      await _applyPolicy();
      if (!_groupInventoryReleased) unawaited(_releaseGroupInventory(core));
      await _feedAnnounceLocation();
      await _retire();
      await _repointAll();
      await _addAlways();
      await _addLinkShares();
      await refreshItems();
      _net = policy.probe.changes.listen((_) async {
        try {
          // The policy (metered, network) first, so the engine looks at what changed with the new rule already in force.
          await _applyPolicy();
          await _core?.call('network_changed');
        } catch (_) {}
      });
      // Switching mobile data for downloads on or off applies at once, mid-transfer too.
      policy.settings.addListener(_onSettings);
      _poll = Timer.periodic(const Duration(seconds: 2), (_) => _tick());
      await _refreshStatus();
      s._log('Sharing: started in ${(took.elapsedMilliseconds / 1000).toStringAsFixed(1)} s');
    } catch (e) {
      final busy = _core == null && e is CacheSearchException && e.code == 'busy';
      if (!retrying || !busy) {
        s.error = 'Sharing could not start: ${e is CacheSearchException ? e.message : e}';
        // The kind of failure only: the text can carry paths, and this log is shared.
        s._log('Sharing: start failed after ${(took.elapsedMilliseconds / 1000).toStringAsFixed(1)} s (${e is CacheSearchException ? e.code : e.runtimeType})');
      }
      if (busy && _enabled && !_disposed) {
        // Keep foreground intent while the old owner drains. Each later
        // attempt checks the lease once and yields back to the app.
        _busyRetry = s._timer(const Duration(seconds: 1), () => unawaited(_start(retrying: true)));
      }
    } finally {
      if (_core == null) {
        if (_busyRetry == null) _releaseEngineMark();
        _releaseMulticast();
      }
      _slowStart?.cancel();
      _slowStart = null;
      _drain?.cancel();
      _drain = null;
      s._drainNow();
      _starting = false;
      s._changed();
    }
  }

  /// Every folder this device shares whose engine path is no longer where the app keeps it (the app's container path changes
  /// across iOS installs and updates): the same id is added again with the current path, which the engine re-points (it keeps
  /// the name, and its first scan after the move records no deletes). Run on every start.
  Future<void> _repointAll() async {
    final folders = <String, Directory?>{
      for (final a in always) a.id: a.dir(),
      for (final l in linkShares) l.id: l.dir(),
      for (final k in shareKinds) ...k.shared(),
    };
    for (final e in folders.entries) {
      final d = e.value;
      final sh = s.shareOf(e.key);
      if (d == null || sh == null || sh['path'] == d.path) continue;
      try {
        await d.create(recursive: true);
        await call('share_add', {'id': e.key, 'name': sh['name'], 'path': d.path});
      } catch (e2) {
        logError('Could not point a shared folder at its new place', error: e2, detail: '${sh['name']}');
      }
    }
    await _refreshStatus();
  }

  /// What each always-shared folder may fetch, as last set (see [setOnly]).
  final Map<String, List<String>> _only = {};

  /// Shares every always-shared folder that is not shared yet (its folder is made if it is missing).
  Future<void> _addAlways() async {
    for (final a in always) {
      final d = a.dir();
      if (d == null || s.shareOf(a.id) != null) continue;
      try {
        await d.create(recursive: true);
        await call('share_add', {'id': a.id, 'name': a.name, 'path': d.path});
      } catch (e) {
        logError('Could not share', error: e, detail: a.name);
      }
    }
  }

  /// Shares every folder of [linkShares] that is not shared yet (its folder is made if it is missing).
  Future<void> _addLinkShares() async {
    for (final l in linkShares) {
      final d = l.dir();
      if (d == null || s.shareOf(l.id) != null) continue;
      try {
        await d.create(recursive: true);
        await call('share_add', {'id': l.id, 'name': l.name, 'path': d.path});
      } catch (e) {
        logError('Could not share', error: e, detail: l.name);
      }
    }
  }

  @override
  Future<void> setSecrets(String peer, Map<String, String> secrets) async {
    final c = _core;
    if (c == null) return;
    await c.call('set_secrets', {'peer': peer, 'secrets': secrets});
  }

  @override
  Future<Map<String, Map<String, String>>> takeSecrets() async {
    final c = _core;
    if (c == null) return const {};
    final r = await c.call('take_secrets');
    final m = r['secrets'];
    if (m is! Map) return const {};
    return {
      for (final e in m.entries)
        if (e.value is Map) '${e.key}': {for (final k in (e.value as Map).entries) if (k.value is String) '${k.key}': k.value as String},
    };
  }

  @override
  Future<void> setOnly(String id, List<String> patterns) async {
    final sorted = [...patterns]..sort();
    final before = _only[id];
    if (before != null && listEquals(before, sorted)) return;
    _only[id] = sorted;
    final c = _core;
    if (c == null) return;
    try {
      await c.call('set_only', {'id': id, 'only': sorted});
      unawaited(_writeSnapshot());
    } catch (e) {
      logError('Sync: could not set what a device fetches', error: e, detail: _nameOf(id));
    }
  }

  final Map<String, List<String>> _neverFetch = {};

  @override
  Future<void> setNeverFetch(String id, List<String> patterns) async {
    final sorted = [...patterns]..sort();
    if (listEquals(_neverFetch[id] ?? const <String>[], sorted)) return;
    _neverFetch[id] = sorted;
    final c = _core;
    if (c == null) return;
    try {
      await c.call('set_never_fetch', {'id': id, 'never_fetch': sorted});
      unawaited(_writeSnapshot());
    } catch (e) {
      logError('Sync: could not set what a device never fetches', error: e, detail: _nameOf(id));
    }
  }

  String _nameOf(String id) => always.where((x) => x.id == id).firstOrNull?.name ?? id;

  bool? _lastMobile;

  Future<void> setBluetooth(bool on) async {
    s.bluetoothWanted = on;
    await _save();
    if (on && s.bluetoothStatus.permissions.isNotEmpty) await s._bluetoothPlatform!.requestPermissions();
    await _applyPolicy();
    if (!_disposed) s._changed();
  }

  void _onSettings() {
    if (_lastMobile == policy.settings.mobileForDownloads) return;
    _lastMobile = policy.settings.mobileForDownloads;
    _applyPolicy().catchError((_) {});
  }

  /// Sync and Reticulum use any connection there is (Wi-Fi, Ethernet, mobile data, other); the mobile data setting for downloads
  /// does not gate them.
  Future<void> _applyPolicy() {
    final previous = _policyTail;
    late final Future<void> next;
    next = (previous == null ? _applyCurrentPolicy()
        : previous.then<void>((_) => _applyCurrentPolicy(), onError: (Object _) => _applyCurrentPolicy()))
        .whenComplete(() { if (identical(_policyTail, next)) _policyTail = null; });
    _policyTail = next;
    return next;
  }

  Future<void> _applyCurrentPolicy() async {
    if (_disposed) return;
    final kind = await policy.probe.current();
    final ok = reticulumNetworkAllowed(kind);
    final metered = reticulumMetered(kind, policy.settings.mobileForDownloads);
    final core = _core;
    if (_disposed || core == null) return;
    final bluetooth = _bluetooth;
    if (bluetooth == null) {
      await core.call('set_policy', {'network': ok, 'metered': metered});
    } else {
      final state = await bluetooth.reconcile(wanted: s.bluetoothWanted, ipAllowed: ok, metered: metered, core: (m, a) => core.call(m, a));
      if (_disposed) return;
      s.bluetoothStatus = state;
      s._changed();
    }
  }

  String? _sentAnnounceLocation;

  Future<void> _feedAnnounceLocation() async {
    final source = s.announceLocation, core = _core;
    if (_disposed || source == null || core == null) return;
    final f = source();
    final age = f == null ? null : DateTime.now().difference(f.time);
    final valid = f != null && f.lat.isFinite && f.lon.isFinite && f.lat.abs() <= 90 && f.lon.abs() <= 180 &&
        f.accuracyM.isFinite && f.accuracyM >= 0 && f.accuracyM <= 50 && age != null && !age.isNegative && age <= const Duration(minutes: 2);
    final args = <String, Object?>{'fix': valid ? <String, Object?>{
      'lat': f.lat, 'lon': f.lon, 'accuracy_m': f.accuracyM, 'at_ms': f.time.millisecondsSinceEpoch,
    } : null};
    final encoded = jsonEncode(args);
    if (encoded == _sentAnnounceLocation) return;
    try {
      await core.call('set_announce_location', args);
      if (!_disposed) _sentAnnounceLocation = encoded;
    } catch (e) {
      // A scheduling hint must never stop sync, and positions must never reach a log.
      s._log('Announcement location unavailable (${e.runtimeType})');
    }
  }

  final _diagnostics = SyncDiagnostics();

  @override
  Future<void> refresh() async {
    await _refreshStatus(refreshInventory: false);
    await s.refreshGroupSync();
  }

  Future<void> _refreshStatus({bool refreshInventory = true}) async {
    final c = _core;
    if (c == null) return;
    final trace = _diagnostics.beginStatus();
    try {
      s.status = await c.call('status');
      _diagnostics.endStatus(trace);
      final dir = _lastConfig?['dir'];
      if (!_disposed && dir is String) _diagnostics.observe(s.status, storePath: dir);
      s._drainNow();
      s._noteShareChanges();
      s._changed();
      if (refreshInventory) unawaited(s.refreshGroupSync());
    } catch (e) {
      _diagnostics.endStatus(trace, error: e);
    }
    // The entry points (step 4); an engine without them leaves the list as it was.
    try {
      s.entries = EntryPoint.listFrom(await c.call('entry_points'));
      s._changed();
    } catch (e, st) {
      logError('Sharing: the entry point list could not be refreshed', error: e, stack: st);
    }
  }

  int _ticks = 0;

  /// Every 2 s the status; every 10 s what each linked device holds, and the items' list given to the engine again if it
  /// changed (a notebook made private, a new library here).
  Future<void> _tick() async {
    if (_disposed || _tickBusy) return;
    _tickBusy = true;
    try {
      if (_bluetooth != null) await _applyPolicy();
      await _feedAnnounceLocation();
      // The engine's lines said since the last look (the one-time store move's summary, left-out files and dropped tags) go to
      // the app's log (cache.log) as well as the Activity.
      s._drainNow();
      await _refreshStatus();
      await _updateGroupsHold();
      if (++_ticks % 5 == 0) {
        await refreshItems();
        await _applyOff();
        await _writeSnapshot();
      }
      // Photos follow the shared entries without waiting for a sync.
      if (_ticks % 15 == 0) await refreshGate();
    } finally {
      _tickBusy = false;
    }
  }

  BackgroundLock? _lock;
  Timer? _ownershipTimer;
  Map<String, Object?>? _lastConfig;
  String? _snapshot;

  /// The settings the engine runs with now, kept for the background round (which opens the same engine with the app closed): the
  /// open call's settings, with what was set since (`only`, `never_fetch`, the items switched off).
  Future<void> _writeSnapshot() async {
    // One write at a time (two would share the temp file); one asked while another is under way is done after it, from the
    // state as it is then.
    if (_writingNow) {
      _writeAgain = true;
      return;
    }
    _writingNow = true;
    try {
      do {
        _writeAgain = false;
        await _writeSnapshotNow();
      } while (_writeAgain);
    } finally {
      _writingNow = false;
    }
  }

  bool _writingNow = false, _writeAgain = false;

  Future<void> _writeSnapshotNow() async {
    final c = _lastConfig;
    if (c == null) return;
    final snap = jsonEncode({
      // The Groups switch as it is now, not as it was when the engine opened (left out when it gives none).
      for (final e in c.entries)
        if (e.key != 'groups_off' && e.key != 'groups_hold' && e.key != 'defer_group_inventory') e.key: e.value,
      ..._groupsConfig,
      'only': {for (final a in always) a.id: _only[a.id] ?? const <String>[]},
      'never_fetch': {for (final e in _neverFetch.entries) e.key: e.value},
      'off': {for (final e in _sentOff.entries) e.key: e.value},
      'gate': {for (final e in _sentGate.entries) e.key: e.value},
    });
    if (snap == _snapshot) return;
    _snapshot = snap;
    await writeSyncConfig((await s.supportDir()).path, jsonDecode(snap) as Map<String, Object?>);
  }

  Future<void> _retire() async {
    for (final id in SharingState.retiredShares) {
      if (s.shareOf(id) == null) continue;
      try {
        await call('share_remove', {'id': id});
        logInfo('Sync: stopped sharing a folder this version no longer shares; its files stay', detail: id);
      } catch (e) {
        logError('Sync: could not stop sharing a retired folder', error: e, detail: id);
      }
    }
  }

  @override
  Future<void> refreshItems() async {
    final c = _core;
    if (c == null) return;
    var changed = false;
    for (final k in shareKinds) {
      for (final id in k.shared().keys) {
        try {
          final r = await c.call('share_items', {'id': id, 'depth': k.itemDepth[id] ?? 1});
          final rows = [for (final i in (r['items'] as List? ?? const [])) (i as Map).cast<String, dynamic>()];
          s._listed[id] = rows;
          changed = true;
        } catch (_) {}
      }
    }
    if (changed) s._changed();
  }

  // The phone keeps this with its notebook sync (NotebookConnections), not here.
  @override
  Future<void> setPrivateIncluded(String notebookId, bool on, {String? fresh}) async {}

  @override
  Future<void> setItem(DataKind k, ShareItem it, bool on, {String? fresh}) async {
    if (on && !s.kindOn(k)) {
      _off[k.id] = {for (final x in s.itemsOf(k)) if (!x.item.private && x.item.key != it.key) x.item.key};
      await _save();
      if (it.private) await k.setPrivate?.call(it, true);
      await _addKind(k);
      return;
    }
    if (it.private) {
      await k.setPrivate?.call(it, on);
    } else {
      final off = _off.putIfAbsent(k.id, () => <String>{});
      on ? off.remove(it.key) : off.add(it.key);
      await _save();
    }
    await _applyOff();
    s._changed();
  }

  /// The paths switched off in the share [id] of [k], as the engine's patterns: the items switched off, and the private items
  /// not switched on.
  List<String> _offOf(DataKind k, String id) {
    final out = <String>{
      for (final key in _off[k.id] ?? const <String>{})
        if (key.startsWith('$id/')) ...[key.substring(id.length + 1), ...?k.alongside?.call(id, key.substring(id.length + 1))],
      for (final it in k.items?.call() ?? const <ShareItem>[])
        if (it.share == id && it.private && it.on != true) it.path,
    };
    return out.toList()..sort();
  }

  /// The off lists last given to the engine, by share id.
  final Map<String, List<String>> _sentOff = {};

  /// Gives the engine each share's items switched off, where that changed.
  Future<void> _applyOff() async {
    final c = _core;
    if (c == null) return;
    for (final k in shareKinds) {
      for (final id in k.shared().keys) {
        final off = _offOf(k, id);
        if (_sentOff[id] != null && listEquals(_sentOff[id], off)) continue;
        try {
          await c.call('set_off', {'id': id, 'off': off});
          _sentOff[id] = off;
        } catch (e) {
          logError('Sync: could not set the items switched off', error: e, detail: id);
        }
        // An item switched on or off changes which photos something shared refers to.
        await _applyGate(k, id);
      }
    }
  }

  /// The gate each share was last given (see [DataKind.gated]): the folder and the files in it that may be sent.
  final Map<String, Map<String, Object?>> _sentGate = {};

  /// The gate for [id] of [k] as it is now: null when the share has none. A failure to work it out sends nothing from the folder
  /// rather than everything.
  Future<Map<String, Object?>?> _gateOf(DataKind k, String id) async {
    final dir = k.gated[id];
    final allowed = k.allowed;
    if (dir == null || allowed == null) return null;
    try {
      return {'dir': dir, 'allow': await allowed(id, _offOf(k, id))};
    } catch (e) {
      logError('Sync: could not work out which files may be sent', error: e, detail: id);
      return {'dir': dir, 'allow': const <String>[]};
    }
  }

  Future<Map<String, Map<String, Object?>>> _gates() async {
    final out = <String, Map<String, Object?>>{};
    for (final k in shareKinds) {
      for (final id in k.shared().keys) {
        final g = await _gateOf(k, id);
        if (g != null) out[id] = _sentGate[id] = g;
      }
    }
    return out;
  }

  Future<void> _applyGate(DataKind k, String id) async {
    final c = _core;
    final g = await _gateOf(k, id);
    if (c == null || g == null) return;
    if (_sentGate[id] != null && jsonEncode(_sentGate[id]) == jsonEncode(g)) return;
    try {
      await c.call('set_gate', {'id': id, ...g});
      _sentGate[id] = g;
    } catch (e) {
      logError('Sync: could not set which files may be sent', error: e, detail: id);
    }
  }

  @override
  Future<void> refreshGate() async {
    for (final k in shareKinds) {
      for (final id in k.shared().keys) {
        if (k.gated[id] != null) await _applyGate(k, id);
      }
    }
    await _writeSnapshot();
  }

  @override
  Future<Map<String, dynamic>> call(String m, [Map<String, Object?> a = const {}]) async {
    final c = _core;
    if (c == null) throw const CacheSearchException('sync', 'Sharing is not set up');
    final r = await c.call(m, a);
    await _refreshStatus();
    return r;
  }

  @override
  Future<Map<String, dynamic>> callFresh(String m, Map<String, Object?> a, String? fresh, {bool refresh = true}) =>
      refresh ? call(m, a) : callQuiet(m, a);

  @override
  Future<Map<String, dynamic>> callQuiet(String m, [Map<String, Object?> a = const {}]) async {
    final c = _core;
    if (c == null) throw const CacheSearchException('sync', 'Sharing is not set up');
    return c.call(m, a);
  }

  @override
  Future<({String peer, String name})> link(String code, {String? fresh}) async {
    final r = await call('link', {'code': code});
    return (peer: r['peer'] as String? ?? '', name: r['name'] as String? ?? 'the other device');
  }

  @override
  Future<void> setShared(DataKind k, bool on, {String? fresh}) async {
    final folders = k.shared();
    if (!on) {
      for (final id in folders.keys) {
        if (s.shareOf(id) != null) await call('share_remove', {'id': id, 'keep_history': true});
      }
      s._changed();
      return;
    }
    if (folders.values.any((d) => d == null)) throw CacheSearchException('sync', '${k.label} is not ready yet');
    await _addKind(k);
  }

  /// Shares [k]'s folders, its items switched off given to the engine first (so the first round already leaves them out).
  Future<void> _addKind(DataKind k) async {
    final folders = k.shared();
    if (folders.values.any((d) => d == null)) throw CacheSearchException('sync', '${k.label} is not ready yet');
    await _applyOff();
    for (final e in folders.entries) {
      if (s.shareOf(e.key) != null) continue;
      await e.value!.create(recursive: true);
      await call('share_add', {'id': e.key, 'name': folders.length == 1 ? k.label : '${k.label} (${e.key})', 'path': e.value!.path});
    }
    await refreshItems();
    s._changed();
  }

  @override
  void dispose() {
    _disposed = true;
    _diagnostics.dispose();
    _busyRetry?.cancel();
    _busyRetry = null;
    _slowStart?.cancel();
    _drain?.cancel();
    _poll?.cancel();
    _net?.cancel();
    if (_core != null) policy.settings.removeListener(_onSettings);
    // The native lease stays held through the asynchronous close. Clear the
    // advisory mark synchronously so shutdown cannot write into a removed folder.
    _releaseEngineMark();
    unawaited(_bluetooth?.close().catchError((Object e) { s._log('Sharing: Bluetooth shutdown failed (${e.runtimeType})'); }));
    if (_core case final core?) {
      unawaited(core.close().catchError((Object e) {
        s._log('Sharing: shutdown failed (${e.runtimeType})');
      }));
    }
    _releaseMulticast();
  }

  void _releaseEngineMark() {
    _ownershipTimer?.cancel();
    _ownershipTimer = null;
    _lock?.engineStopped(kSyncWork);
    _lock = null;
  }

  bool _holdsMulticast = false;

  void _releaseMulticast() {
    if (!_holdsMulticast) return;
    _holdsMulticast = false;
    unawaited(s._multicast?.release());
  }
}

/// The browser's driver: the engine runs on Cache Server, in its helper's sharing host, which keeps sharing set up, starts it with
/// the server and polls its status once for every tab. This reads the host's cached state every 2 s (`sharing.state`) and sends the
/// person's choices as `sharing.*` ops; nothing here opens an engine, reads a folder or keeps `sharing.json`. Only the kinds the
/// host can share fully so far are listed (Library and Models); the others come with later slices.
class _WebDriver implements SharingDriver {
  int? _hostGroupNotebooksApplied;
  _WebDriver(this.s, this.t);

  final SharingState s;
  final CoreTransport t;

  /// The kinds listed in a browser for now.
  static const Set<String> kindIds = {'library', 'models', 'notebooks'};

  /// How long a link may take (the engine waits for the other device) before the browser gives up waiting.
  static const Duration kLinkWait = Duration(minutes: 3);

  bool _enabled = false, _running = false, _starting = false;
  Timer? _poll;
  int _ticks = 0;
  bool _reading = false, _disposed = false;

  @override
  bool get enabled => _enabled;
  @override
  bool get running => _running;
  @override
  bool get starting => _starting;
  @override
  bool showsKind(DataKind k) => kindIds.contains(k.id);

  Future<Map<String, dynamic>> _op(String op, [Map<String, dynamic> args = const {}]) async {
    final r = await t.call(op, args);
    return r is Map ? r.cast<String, dynamic>() : const {};
  }

  /// Takes what the host says as the state: whether sharing is set up and running, the engine's status, the items switched off.
  void _apply(Map<String, dynamic> snap) {
    if (_disposed) return;
    final exchange = snap['group_exchange'];
    if (exchange is bool) {
      s._hostGroupExchange = exchange;
    } else if (snap['running'] is bool) {
      s._hostGroupExchange = false;
    }
    s._hostSharingConfigured = snap['sharing_configured'] as bool?;
    _enabled = snap['enabled'] == true;
    _running = snap['running'] == true;
    _starting = snap['starting'] == true;
    final err = snap['error'];
    s.error = err is String && err.isNotEmpty ? err : null;
    final since = snap['ask_since'];
    s._askSince = since is int ? since : null;
    final off = snap['off'];
    s._off
      ..clear()
      ..addAll({if (off is Map) for (final o in off.entries) if (o.value is List) '${o.key}': {for (final k in o.value as List) '$k'}});
    final inc = snap['private_included'];
    s._privateIncluded
      ..clear()
      ..addAll({if (inc is List) for (final x in inc) '$x'});
    final st = snap['status'];
    s.status = st is Map ? st.cast<String, dynamic>() : const {};
    s.entries = EntryPoint.listFrom({'entries': snap['entries']});
    s.entriesError = snap['entries_error'] as String?;
    s.bluetoothWanted = snap['bluetooth_wanted'] == true;
    final bluetooth = snap['bluetooth'];
    final hostBluetooth = bluetooth is Map && bluetooth['supported'] == true && bluetooth['backend'] == 'bluez';
    s.bluetoothStatus = bluetooth is Map ? BluetoothStatus(
      supported: hostBluetooth,
      enabled: hostBluetooth && bluetooth['enabled'] == true,
      active: hostBluetooth && bluetooth['active'] == true,
      healthMessage: bluetooth['health_message'] is String ? bluetooth['health_message'] as String : null,
      error: bluetooth['error'] is String ? bluetooth['error'] as String : null,
    ) : const BluetoothStatus();
    s._drainNow();
    s._noteShareChanges();
    s._noteSettingsApplied(snap['settings_applied']);
    final changed = snap['changed'];
    final applied = changed is Map ? changed['group-notebooks-applied'] : null;
    if (s._groupSyncAllowed && applied is int && applied != _hostGroupNotebooksApplied) {
      _hostGroupNotebooksApplied = applied;
      s.onShareChanged?.call({'group-notebooks-applied'});
    }
    s._changed();
  }

  Future<Map<String, dynamic>> _state() async {
    final snap = await _op('sharing.state');
    _apply(snap);
    await s.refreshGroupSync();
    return snap;
  }

  Future<void> setBluetooth(bool on) async {
    _apply(await _op('sharing.bluetooth', {'on': on}));
  }

  @override
  Future<void> init() async {
    if (_disposed) return;
    try {
      await _state();
    } catch (e) {
      if (_disposed) return;
      s.error = 'Sharing could not start: ${e is CacheSearchException ? e.message : e}';
      s._changed();
    } finally {
      // This only reads the host's cache. Another tab may set sharing up, and
      // an unavailable host may recover after the first request failed.
      _startPoll();
    }
  }

  @override
  Future<void> dismissNewDevice() async {}

  @override
  Future<void> setUp() async {
    _apply(await _op('sharing.setup'));
    _startPoll();
    await refreshItems();
  }

  void _startPoll() {
    if (_disposed || _poll != null) return;
    _ticks = 0;
    _poll = Timer.periodic(const Duration(seconds: 2), (_) => _tick());
    unawaited(refreshItems());
  }

  /// Every 2 s the state; every 10 s what each linked device holds.
  Future<void> _tick() async {
    if (_disposed || _reading) return;
    _reading = true;
    try {
      await refresh();
      if (++_ticks % 5 == 0) await refreshItems();
    } finally {
      _reading = false;
    }
  }

  @override
  Future<void> refresh() async {
    if (_disposed) return;
    try {
      await _state();
    } catch (_) {}
  }

  @override
  Future<void> refreshItems() async {
    if (_disposed || !_running) return;
    var changed = false;
    for (final k in s.shareKinds) {
      for (final id in k.shared().keys) {
        if (_disposed) return;
        try {
          final r = await _op('sharing.call', {'method': 'share_items', 'args': {'id': id, 'depth': k.itemDepth[id] ?? 1}});
          if (_disposed) return;
          s._listed[id] = [for (final i in (r['items'] as List? ?? const [])) (i as Map).cast<String, dynamic>()];
          changed = true;
        } catch (_) {}
      }
    }
    if (changed && !_disposed) s._changed();
  }

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) async {
    if (!_running) throw const CacheSearchException('sync', 'Sharing is not set up');
    final r = await _op('sharing.call', {'method': method, 'args': args});
    await refresh();
    return r;
  }

  @override
  Future<Map<String, dynamic>> callFresh(String method, Map<String, Object?> args, String? fresh, {bool refresh = true}) async {
    if (!_running) throw const CacheSearchException('sync', 'Sharing is not set up');
    final r = await _op('sharing.call', {'method': method, 'args': args, 'fresh': ?fresh});
    if (refresh) await this.refresh();
    return r;
  }

  @override
  Future<Map<String, dynamic>> callQuiet(String method, [Map<String, Object?> args = const {}]) async {
    if (!_running) throw const CacheSearchException('sync', 'Sharing is not set up');
    return _op('sharing.call', {'method': method, 'args': args});
  }

  /// Starts the link on the server (which returns at once) and reads its progress until it is done or has failed.
  @override
  Future<({String peer, String name})> link(String code, {String? fresh}) async {
    if (!_running) throw const CacheSearchException('sync', 'Sharing is not set up');
    await _op('sharing.link_start', {'code': code, 'fresh': ?fresh});
    final waited = Stopwatch()..start();
    while (waited.elapsed < kLinkWait && !_disposed) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final l = (await _state())['link'];
      if (l is! Map) continue;
      if (l['state'] == 'done') return (peer: l['peer'] as String? ?? '', name: l['name'] as String? ?? 'the other device');
      if (l['state'] == 'failed') {
        throw CacheSearchException(l['kind'] as String? ?? 'sync', l['error'] as String? ?? 'Could not link');
      }
    }
    throw const CacheSearchException('sync', 'Could not link');
  }

  @override
  Future<void> setShared(DataKind k, bool on, {String? fresh}) async {
    _apply(await _op('sharing.set_kind', {'kind': k.id, 'on': on, 'fresh': ?fresh}));
    if (on) await refreshItems();
  }

  @override
  Future<void> setPrivateIncluded(String notebookId, bool on, {String? fresh}) async =>
      _apply(await _op('sharing.set_private', {'notebook': notebookId, 'on': on, 'fresh': ?fresh}));

  @override
  Future<void> setItem(DataKind k, ShareItem it, bool on, {String? fresh}) async {
    // Switching one on in a kind that is off shares the kind with that item alone, which needs every item of the kind.
    final all = on && !s.kindOn(k) ? [for (final x in s.itemsOf(k)) if (!x.item.private) x.item.key] : null;
    // A private item has its own switch (the server's notebook sync keeps it); the host's off list follows from it. Only a kind
    // that is off needs the kind switched on as well, with every other item as it is.
    final privateNotebook = s.groupExchange && it.private && k.id == 'notebooks';
    if (it.private && !privateNotebook) {
      await k.setPrivate?.call(it, on);
      if (all == null) return;
    }
    _apply(await _op('sharing.set_item', {
      'kind': k.id, 'key': it.key, 'on': on, 'all': ?all, 'fresh': ?fresh, if (privateNotebook) 'private_notebook': true,
    }));
    if (all != null) await refreshItems();
  }

  // What each folder fetches and the keys are the server's own work, not the browser's.
  @override
  Future<void> setOnly(String id, List<String> patterns) async {}
  @override
  Future<void> refreshGate() async {}
  @override
  Future<void> setNeverFetch(String id, List<String> patterns) async {}
  @override
  Future<void> setSecrets(String peer, Map<String, String> secrets) async {}
  @override
  Future<Map<String, Map<String, String>>> takeSecrets() async => const {};

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
  }
}

/// A folder linked devices keep the same whatever the person ticks, and its sync rules (the sync engine's patterns, see
/// cache_sync's Config): [exclude] never travels, a delete under [localDeletes] stays on the device that made it, a file under
/// [last] comes after the rest of what arrives with it. What it fetches is set with [SharingState.setOnly].
/// An entry point: an rnsd the person entered (address and port, plus a network name and passphrase for a private one), as the
/// engine's `entry_points` lists it. The passphrase is never given back, only whether there is one.
class EntryPoint {
  const EntryPoint({
    required this.id,
    required this.host,
    required this.port,
    this.private = false,
    this.networkName,
    this.hasPassphrase = false,
    this.on = true,
    this.capBytes = defaultCapBytes,
    this.state = 'connecting',
    this.checked,
    this.builtin = false,
  });

  /// The biggest file that goes through an entry point unless the person says otherwise (50 MB).
  static const int defaultCapBytes = 50 * 1024 * 1024;

  final String id;
  final String host;
  final int port;
  final bool private;
  final String? networkName;
  final bool hasPassphrase;
  final bool on;
  final int capBytes;

  /// Where it stands now: `off`, `connecting`, `connected`, `not_answering`, `nothing_heard` or `not_running`.
  final String state;

  /// When that was looked at (ms since the Unix epoch).
  final int? checked;

  /// The Cache relay (prns.cached.info) that Cache comes with: it can be turned off, not removed or edited.
  final bool builtin;

  static EntryPoint? from(Object? v) {
    if (v is! Map || v['id'] is! String || v['host'] is! String) return null;
    return EntryPoint(
      id: v['id'] as String,
      host: v['host'] as String,
      port: (v['port'] as num?)?.toInt() ?? 0,
      private: v['private'] == true,
      networkName: v['network_name'] as String?,
      hasPassphrase: v['has_passphrase'] == true,
      on: v['on'] != false,
      capBytes: (v['cap_bytes'] as num?)?.toInt() ?? defaultCapBytes,
      state: (v['status'] as String?) ?? 'connecting',
      checked: (v['checked'] as num?)?.toInt(),
      builtin: v['builtin'] == true,
    );
  }

  /// The list the engine's `entry_points` answers (`{"entries": [...]}`).
  static List<EntryPoint> listFrom(Map<String, dynamic> r) => [
    for (final e in (r['entries'] as List? ?? const [])) ?from(e),
  ];
}

class AlwaysShared {
  const AlwaysShared({
    required this.id,
    required this.name,
    required this.dir,
    this.exclude = const [],
    this.localDeletes = const [],
    this.last = const [],
    this.hidden = const [],
  });

  final String id;
  final String name;
  final Directory? Function() dir;
  final List<String> exclude;
  final List<String> localDeletes;
  final List<String> last;

  /// Hidden files that do travel (a name starting with "." otherwise never does).
  final List<String> hidden;
}

/// A folder kept only with the linked devices whose link is one of [modes] (`match`, `send`; the engine makes a new link `off`
/// until the person answers, and gave the links made before that `match` once), and never listed under Sharing and sync:
/// the person's Bookshelves log with their own devices (Match), the settings log with the devices settings go to or come from.
class LinkShare {
  const LinkShare({required this.id, required this.name, required this.dir, required this.modes});

  final String id;
  final String name;
  final Directory? Function() dir;
  final List<String> modes;
}

/// One item as the Sharing screens list it: the item, whether this device holds it, and the linked devices that do.
class SharedItem {
  const SharedItem(this.item, {required this.here, this.peers = const [], this.listedBytes});

  final ShareItem item;
  final bool here;
  final List<String> peers;

  /// Its size as the engine lists it (here, or else on a linked device).
  final int? listedBytes;

  /// Its size here as the app knows it, else as listed (for an item only a linked device holds, every file of it added up).
  int get bytes => (here ? (item.bytes ?? listedBytes) : (listedBytes ?? item.bytes)) ?? 0;

  /// The same item listed again (a map layer's database and its -wal): their sizes add up, and their devices.
  SharedItem and({required List<String> peers, int? listedBytes}) => SharedItem(
    item,
    here: here,
    peers: {...this.peers, ...peers}.toList(),
    listedBytes: this.listedBytes == null && listedBytes == null ? null : (this.listedBytes ?? 0) + (listedBytes ?? 0),
  );
}

/// What the state needs from the engine (the real one is [SyncCore]; tests give a fake).
abstract class SyncCoreLike {
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args]);
  Future<void> close();
}

/// What a Cache Server tells a browser about keys: the keys it holds with the devices each is ticked for, and the devices with
/// "Include API keys" on.
typedef ServerKeys = ({List<({String name, Set<String> on})> keys, Set<String> include});

typedef SyncOpener = Future<SyncCoreLike> Function(Map<String, Object?> config);

/// The real engine ([SyncCore]) as the state and the background run use it.
Future<SyncCoreLike> openSyncCore(Map<String, Object?> config, {Future<Map<String, Object?>> Function()? prepare}) async {
  try {
    return _RealCore(await SyncCore.open(config, prepare: prepare));
  } finally {
    // the engine's lines about this open (it never calls into Dart): this isolate's log gets them, the background run's too
    drainSyncLogToLog();
  }
}

/// The engine's lines about its start ([SyncCore.takeLog]), taken now.
List<String> drainSyncLog() => SyncCore.takeLog();

/// Takes the engine's lines about its start and writes each to the app's log.
void drainSyncLogToLog() {
  for (final l in SyncCore.takeLog()) {
    logInfo(l);
  }
}

class _RealCore implements SyncCoreLike {
  _RealCore(this._c);

  final SyncCore _c;

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) => _c.call(method, args);

  @override
  Future<void> close() => _c.close();
}

/// `tablet` when the shortest screen side is 600 dp or more, otherwise `phone` (Android's own rule of thumb).
String deviceKindForShortestSide(double dp) => dp >= 600 ? 'tablet' : 'phone';
