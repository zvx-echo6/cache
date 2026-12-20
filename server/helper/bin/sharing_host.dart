import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../../app/lib/files.dart' show writeStringAtomicSync;
import '../../../app/lib/notebook/notebook_model.dart';
import '../../../app/lib/notebook/sync/group_notebook_state.dart' show groupDerivedUuid;
import '../../../app/lib/sharing/group_share_choices.dart';
import '../../../app/lib/sharing/share_rules.dart';
import '../../../app/lib/sharing/groups_models.dart';
import '../../../app/lib/sharing/linked_file_recovery.dart';
import '../../../app/lib/sharing/settings_files.dart' show kSettingsFileMap, settingsGroupOf;
import '../../../app/lib/sharing/settings_log.dart' show linkIncludes, linkOfRecord, linkSends, linkTakes;
import '../../../app/lib/sharing/stored_group_presence.dart';
import '../../../app/lib/search/indexes_dir.dart' show kIndexesDirName;
import '../../../packages/cache_search/lib/src/errors.dart';
import '../../../packages/cache_search/lib/src/sync_core_io.dart';
import 'line_protocol.dart';

typedef NotebookExposure = ({Notebook book, bool restricted, bool draft, String? entryOrigin});
typedef NotebookExposureChange = ({NotebookExposure before, NotebookExposure after});

/// Cache for Linux's sharing host: the one owner of the sync engine on the server (the phone's `SharingState`, without Flutter).
///
/// A linked Linux machine is one more device like a phone: the engine (cache_sync, in libcache_search.so) is opened on `<data>/sync`
/// (the folder that holds the identity the Bookshelves log is named by), given the same config, shares, off lists and network
/// policy a phone gives it (app/lib/sharing/sharing_state.dart `_start`), and polled once every 2 s into a cached status that every
/// browser tab reads. Nothing in a browser drives the engine: a tab only asks the host (`sharing.*` ops, [SharingOps]).
///
/// What the host keeps, in `<data>/sharing.json` in the phone's format (`enabled`, `ask_since`, `off`, `bluetooth`): whether sharing
/// is set up, the items switched off and whether to use the host's Bluetooth adapter. The shares themselves are the engine's own
/// (`<data>/sync/sync.json`); the config that is not saved
/// (what never syncs, off lists, which links a share is kept with) is given again at every open. Sharing starts at helper start
/// when `sharing.json` says it is enabled, with no browser open, and not before it is set up.
///
/// Network: the engine's own defaults, as on a phone (n0's relays and lookup, the Mainline DHT, mDNS).
///
/// The host is the single owner of the engine, and its operations are plain methods ([invoke] is what the ops call), so later
/// work inside the host (settings sync, with its keys: [setSecrets] and [takeSecrets]) runs the same way a browser's request does,
/// except that a browser may not reach the keys.
class SharingHost {
  SharingHost({
    required this.dataDir,
    required this.supportDir,
    required this.docsDir,
    this.deviceName = 'Cache server',
    this.opener,
    this.libraryPath,
    this.engineConfig = const {},
    this.pollEvery = const Duration(seconds: 2),
    this.bluetoothRetryEvery = const Duration(seconds: 30),
    this.bluetoothNow,
    this.reportEvery = const Duration(minutes: 5),
    this.clock,
    this.pairingElapsed,
    this.log,
    this.drainLog,
    this.engineLog,
  }) : table = ShareTable.forServer(dataDir: dataDir, supportDir: supportDir, docsDir: docsDir);

  final Directory dataDir;
  final Directory supportDir;
  final Directory docsDir;
  final String deviceName;

  /// Opens the engine; the real one when null (the core library at [libraryPath]).
  final SyncOpener? opener;
  final String? libraryPath;

  /// Config supplied by the host, including the opt-in for group exchange.
  final Map<String, Object?> engineConfig;
  final Duration pollEvery;
  /// Failed, peerless Bluetooth sessions are retried by the host, never by a browser tab.
  final Duration bluetoothRetryEvery;
  final DateTime Function()? bluetoothNow;

  /// How often the fixed location is given to the engine again while some group is shared with (a fix the engine holds goes stale after
  /// ten minutes); [clock] is the host's clock (tests).
  final Duration reportEvery;
  final DateTime Function()? clock;
  final Duration Function()? pairingElapsed;
  final void Function(String message)? log;

  /// Takes the engine's buffered lines ([SyncCore.takeLog]; the real one when null). The engine never calls into Dart, so the lines
  /// are asked for: after the open and on every status refresh (the phone does the same, app/lib/sharing/sharing_state.dart).
  final List<String> Function()? drainLog;

  /// Where the engine's lines go (the server's app log, through the helper's stderr); [log] when null.
  final void Function(String line)? engineLog;
  final ShareTable table;

  SyncCoreLike? _core;
  Set<String> _groupLookupRoots = const {};
  bool _enabled = false;
  bool _starting = false;
  bool _stopped = false;
  String? error;
  Map<String, dynamic> status = const {};
  List<Map<String, dynamic>> _entries = const [];
  String? _entriesError;
  bool _bluetoothWanted = false;
  Map<String, dynamic> _bluetooth = const {'supported': false, 'enabled': false, 'active': false, 'peers': 0};
  DateTime? _bluetoothRetryAfter;
  String? _bluetoothAttemptError;
  DateTime? _bluetoothLogAfter;
  int _bluetoothRevision = 0;
  Future<void> _bluetoothChain = Future.value();
  Timer? _poll;
  bool _polling = false;
  DeviceLocation? _fixed;
  DateTime? _reportedAt;
  String? _reportedFor;
  int _ticks = 0;
  int? _askSince;
  final Map<String, Set<String>> _off = {};
  final Map<String, List<String>> _sentOff = {};
  final Map<String, List<String>> _only = {};
  final Map<String, List<String>> _neverFetch = {};
  Future<void> _chain = Future.value();

  /// `<data>/sharing.json` (the phone keeps it in its support folder; the server's is outside the folders a browser can write).
  File get flagFile => File('${dataDir.path}/sharing.json');
  Directory get syncDir => Directory('${dataDir.path}/sync');

  /// `<data>/identity-keep`: the engine's second copy of the device's key (cache_sync identity.rs; mode 600 in a 700 folder).
  Directory get keepDir => Directory('${dataDir.path}/identity-keep');

  bool get enabled => _enabled;

  /// The engine's own device id (from its status); null before the engine runs.
  String? get myId => status['id'] is String && (status['id'] as String).isNotEmpty ? status['id'] as String : null;

  /// When links began to be asked about (`ask_since`).
  int? get askSince => _askSince;

  /// How many settings changes from linked devices the host applied (set by the helper; tabs read their files again when it moves).
  int Function()? settingsApplied;
  bool get running => _core != null;
  bool get groupExchange => engineConfig['group_exchange'] == true;

  /// The host recorder borrows this exact engine incarnation. Never exposed by a browser operation.
  SyncCoreLike? get diagnosticCore => _core;

  /// Called with the ids of the shared folders whose files a sync added, changed or removed, once the folder has nothing more to
  /// fetch (a library is never read half-way through): what the server reads again after a sync (library rescan, indexes).
  void Function(Set<String> shareIds)? onShareChanged;
  Future<void> Function(GroupSyncUpdate update)? onGroupSyncApplied;
  GroupCheckpoint? _groupApplied;
  GroupSyncSnapshot? _groupSnapshot;
  Object? _groupSnapshotRevision;
  Future<void> Function()? onGroupRecoveryPoll;

  /// For each share id, how many times it has settled with other contents; a tab that sees the number move reads that folder again.
  final Map<String, int> _changed = {};

  // ---- one operation at a time

  /// Runs [f] after the operations before it; the engine's own calls are safe from several threads, but the host's lists and files
  /// are not.
  Future<T> _locked<T>(Future<T> Function() f) {
    final done = Completer<T>();
    _chain = _chain.then((_) async {
      try {
        done.complete(await f());
      } catch (e, st) {
        done.completeError(e, st);
      }
    });
    return done.future;
  }

  // ---- sharing.json

  /// Starts sharing if it was set up before (the phone's `init`).
  Future<void> init() => _locked(() async {
        try {
          final f = flagFile;
          if (!f.existsSync()) return;
          final j = jsonDecode(f.readAsStringSync());
          if (j is! Map) return;
          _bluetoothWanted = j['bluetooth'] == true;
          _fixed = DeviceLocation.fromJson(j['location']);
          final off = j['off'];
          if (off is Map) {
            _off
              ..clear()
              ..addAll({for (final e in off.entries) if (e.value is List) '${e.key}': {for (final k in e.value as List) '$k'}});
          }
          final since = j['ask_since'];
          if (since is int) {
            _askSince = since;
          } else {
            // The first run of this version: every link there is now was made before it.
            _askSince = DateTime.now().millisecondsSinceEpoch;
            _save();
          }
          if (j['enabled'] == true) {
            _enabled = true;
            await _start();
          }
        } catch (e) {
          error = 'Sharing could not start: $e';
          log?.call(error!);
        }
      });

  void _save() {
    final f = flagFile;
    f.parent.createSync(recursive: true);
    final text = jsonEncode({
      'enabled': _enabled,
      if (_bluetoothWanted) 'bluetooth': true,
      if (_fixed != null) 'location': _fixed!.toJson(),
      'ask_since': ?_askSince,
      if (_off.values.any((v) => v.isNotEmpty)) 'off': {for (final e in _off.entries) if (e.value.isNotEmpty) e.key: [...e.value]..sort()},
    });
    // Written under a hidden name and renamed over the file, so nothing reads half of it.
    final tmp = File('${f.path}.tmp');
    tmp.writeAsStringSync(text, flush: true);
    tmp.renameSync(f.path);
  }

  // ---- start and stop

  /// The first time: creates this device's identity and starts sharing.
  Future<void> setUp() => _locked(() async {
        _enabled = true;
        _askSince ??= DateTime.now().millisecondsSinceEpoch;
        _save();
        await _start();
      });

  Future<void> _start() async {
    if (_core != null || _starting || _stopped) return;
    _starting = true;
    error = null;
    _entries = const [];
    _entriesError = null;
    _resetBluetooth();
    try {
      syncDir.createSync(recursive: true);
      final exchange = engineConfig['group_exchange'] == true;
      final inventoryRoots = exchange ? _prepareGroupInventory() : const <String, String>{};
      _groupLookupRoots = exchange ? {
        ...inventoryRoots.values,
        '${syncDir.resolveSymbolicLinksSync()}/.circle-items/items',
      } : const {};
      final open = opener ?? _openReal;
      // The engine's lines about this open reach the log whether the open works or not.
      // What each device builds for itself inside a shared folder never syncs (a library's search index).
      final core = await open({
        'dir': syncDir.path,
        'name': deviceName,
        'exclude': {for (final k in table.kinds) ...k.notShared, for (final a in table.always) a.id: a.exclude},
        'local_deletes': {for (final a in table.always) a.id: a.localDeletes},
        'last': {'libraries': kLibraryLast, for (final a in table.always) a.id: a.last},
        'hidden': {'libraries': kLibraryHidden, for (final a in table.always) a.id: a.hidden},
        // An always-shared folder fetches nothing until the host says what it may fetch (setOnly).
        'only': {for (final a in table.always) a.id: _only[a.id] ?? const <String>[]},
        'never_fetch': {for (final e in _neverFetch.entries) e.key: e.value},
        // The items switched off, from the start, so the first round already leaves them out.
        'off': {for (final k in table.kinds) for (final id in k.shares.keys) id: _sentOff[id] = _offOf(k, id)},
        // What may be sent from a folder every item uses (the notebooks' photos): only what something shared refers to.
        'gate': await _gates(),
        // Folders kept only with some linked devices (the Bookshelves log with Match devices, the settings log with Match and Send mine).
        'with': {for (final l in table.links) l.id: l.modes},
        // Reticulum's Wi-Fi discovery on Cache on Linux (a peer it finds says `via: 'wifi'`); needs no lock and no open port.
        'reticulum': true,
        // What the Nearby name request says this device is.
        'device_kind': 'computer',
        // The second copy of the device's key, outside the sync folder: a key gone from <data>/sync comes back from it, so the
        // server keeps its id and its links (the Rust server's book builder reads the same pair, server/src/libbuild/booklog.rs).
        // Linux has no install marker (no phone backups travel here), so the copy is used without an install-id check.
        'identity_keep': keepDir.path,
        ...engineConfig,
        if (exchange) 'group_inventory_roots': inventoryRoots,
        if (exchange) 'group_notebook_db': '${supportDir.path}/notebook/notebook.sqlite',
      }).whenComplete(_drain);
      _core = core;
      _groupApplied = null;
      _groupSnapshot = null;
      _groupSnapshotRevision = null;
      // The server is always online: sync uses the network (the phone's rule for Wi-Fi).
      await core.call('set_policy', {'network': true});
      await _refresh();
      await _keepOwnLog();
      await _retire();
      await _addFolders([...table.always.map((a) => (a.id, a.name, a.dir)), ...table.links.map((l) => (l.id, l.name, l.dir))]);
      for (final entry in inventoryRoots.entries) {
        if (entry.key == kIndexesShareId) continue; // Native startup registers this package dependency root.
        try {
          await core.call('register_circle_root', {'folder': entry.key, 'path': entry.value});
        } catch (e) {
          log?.call('sharing: could not register group inventory for ${entry.key}: $e');
        }
      }
      if (exchange) {
        final plan = _pendingPackageIndexes ?? _packageIndexes;
        _pendingPackageIndexes = null;
        _packageIndexes = null;
        if (plan != null) {
          try {
            await _applyGroupPackageIndexes(core, plan);
          } catch (e) {
            log?.call('sharing: group package index selection could not be sent: $e');
          }
        }
      }
      _poll = Timer.periodic(pollEvery, (_) => _tick());
      await _refresh();
    } catch (e) {
      error = 'Sharing could not start: ${e is CacheSearchException ? e.message : e}';
      log?.call(error!);
      final c = _core;
      _core = null;
      _entries = const [];
      _entriesError = null;
      _resetBluetooth();
      _poll?.cancel();
      _poll = null;
      try {
        await c?.close();
      } catch (_) {}
    } finally {
      _starting = false;
    }
  }

  /// Stops the engine and the polling (the helper's input ended). Nothing is deleted, and the shares stay set.
  Future<void> stop() async {
    _stopped = true;
    _poll?.cancel();
    _poll = null;
    await _locked(() async {
      _pairingTimer?.cancel();
      _pairing = null;
      final c = _core;
      _core = null;
      _entries = const [];
      _entriesError = null;
      _resetBluetooth();
      try {
        await c?.close();
      } catch (e) {
        log?.call('sharing: stopping the engine failed: $e');
      }
    });
  }

  /// The server's own Bookshelves log, `log/<its id>.jsonl`, is never replaced by another device's copy of it (a backup put back on a
  /// phone is an older copy that looks newer to the engine). The Rust server is the one writer of that file; the other devices' logs
  /// still arrive beside it. The engine's own id is the id the log is named by (`<data>/sync` is the identity the server reads), so it
  /// is known only after the engine is open; it is set before the folder is shared, and again at every open.
  Future<void> _keepOwnLog() async {
    final id = status['id'];
    if (id is! String || id.isEmpty) return;
    final own = ['$kBookshelvesLogDir/$id.jsonl'];
    _neverFetch[kBookshelvesShareId] = own;
    await _engine('set_never_fetch', {'id': kBookshelvesShareId, 'never_fetch': own});
  }

  /// Shared folders earlier versions had and this one does not (the same list the phone retires).
  static const List<String> retiredShares = ['shared'];

  Future<void> _retire() async {
    for (final id in retiredShares) {
      if (shareOf(id) == null) continue;
      try {
        await _engine('share_remove', {'id': id});
        log?.call('sharing: stopped sharing a folder this version no longer shares; its files stay ($id)');
      } catch (e) {
        log?.call('sharing: could not stop sharing a retired folder ($id): $e');
      }
    }
  }

  /// Shares every folder given that is not shared yet (its folder is made if it is missing).
  Future<void> _addFolders(List<(String, String, Directory)> folders) async {
    for (final (id, name, dir) in folders) {
      if (shareOf(id) != null) continue;
      try {
        dir.createSync(recursive: true);
        await _engine('share_add', {'id': id, 'name': name, 'path': dir.path});
      } catch (e) {
        log?.call('sharing: could not share $name: $e');
      }
    }
  }

  static const _inventoryFolderIds = {'library', 'libraries', 'maps', 'regions', 'models', 'videos'};

  Map<String, String> get _groupInventoryRoots => {
    for (final kind in table.kinds)
      for (final entry in kind.shares.entries)
        if (_inventoryFolderIds.contains(entry.key)) entry.key: entry.value,
  };

  Map<String, String> _prepareGroupInventory() {
    final roots = <String, String>{};
    final localRoots = {
      ..._groupInventoryRoots,
      for (final share in table.always)
        if (share.id == kIndexesShareId) share.id: share.dir.path,
    };
    for (final entry in localRoots.entries) {
      try {
        final dir = Directory(entry.value)..createSync(recursive: true);
        roots[entry.key] = dir.resolveSymbolicLinksSync();
      } catch (e) {
        log?.call('sharing: could not prepare group inventory for ${entry.key}: $e');
      }
    }
    return roots;
  }

  void _checkInventoryLookupPath(Object? path) {
    if (path is! String) return; // The engine validates the request and also accepts a named unit.
    bool inside(String path, String root) => path == root || path.startsWith('$root/');
    const outside = CacheSearchException('bad_args', 'Item path is outside this device’s content folders');
    final roots = {..._groupLookupRoots, ..._groupInventoryRoots.values, '${syncDir.path}/.circle-items/items'};
    if (path.split('/').contains('..') || !roots.any((root) => inside(path, root))) throw outside;
    final String resolved;
    try {
      resolved = File(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      throw const CacheSearchException('bad_args', 'Could not resolve the item path');
    }
    if (!_groupLookupRoots.any((root) => inside(resolved, root))) throw outside;
  }

  // ---- this server's fixed location

  /// Sets (or, with null, clears) the fixed location: `{lat, lon, label?}`. Latitude is -90 to 90, longitude -180 to 180 and a label is
  /// at most 80 characters. Kept in `sharing.json`; given to the engine at once when sharing is running.
  Future<Map<String, dynamic>> _setLocation(Map<String, dynamic>? a) async {
    DeviceLocation? next;
    if (a != null) {
      final lat = a['lat'], lon = a['lon'];
      if (lat is! num || lon is! num || !lat.isFinite || !lon.isFinite || lat < -90 || lat > 90 || lon < -180 || lon > 180) {
        throw const CacheSearchException('bad_args', 'That is not a place on Earth: latitude is -90 to 90 and longitude -180 to 180');
      }
      final label = a['label'];
      if (label != null && label is! String) throw const CacheSearchException('bad_args', '"label" must be text');
      final text = (label as String?)?.trim();
      if (text != null && text.length > 80) throw const CacheSearchException('bad_args', 'The name is too long (80 characters at most)');
      next = DeviceLocation(lat.toDouble(), lon.toDouble(), text == null || text.isEmpty ? null : text);
    }
    await _locked(() async {
      _fixed = next;
      _reportedAt = null;
      _reportedFor = null;
      _save();
    });
    if (next == null) {
      await _clearReported();
    } else {
      await _reportFixed();
    }
    return {'ok': true, 'location': next?.toJson()};
  }

  /// The fixed location was removed: the engine drops the position it holds at once (so no beat sends the old place for the minutes
  /// it would still count as fresh) and closes the groups' location events. With no engine running there is nothing to drop. When the
  /// engine could not be told, the removal is reported as failed (the fixed location is gone here, but the engine would still give the
  /// old place for up to ten minutes): the person tries again.
  Future<void> _clearReported() async {
    final c = _core;
    if (c == null) return;
    try {
      await c.call('group_clear_position');
    } catch (e) {
      log?.call('sharing: the engine could not be told the fixed location was removed: $e');
      throw const CacheSearchException(
          'location_not_cleared', 'The location was removed here, but Cache could not stop sharing the last one yet. Try Remove location again.');
    }
  }

  /// Gives the engine the fixed location as this device's position (what a phone's tracker does with its GPS; the engine snaps it to
  /// each group's own precision and shares it only with groups that are on and not paused). Nothing is given while none is set or no
  /// group is being shared with; otherwise when what is shared changes (a group turned on, its precision changed) and every
  /// [reportEvery].
  Future<void> _reportFixed() async {
    final c = _core, p = _fixed;
    if (c == null || p == null) return;
    try {
      final now = (clock ?? DateTime.now)();
      final r = await c.call('groups');
      final list = r['groups'];
      final sharing = <String>[
        if (list is List)
          for (final g in list)
            if (g is Map && g['location'] is Map && (g['location'] as Map)['state'] == 'sharing') '${g['group']}:${(g['location'] as Map)['precision']}',
      ]..sort();
      if (sharing.isEmpty) {
        _reportedFor = '';
        return;
      }
      final sig = sharing.join(',');
      final last = _reportedAt;
      if (sig == _reportedFor && last != null && now.difference(last) < reportEvery) return;
      if (!identical(c, _core) || _fixed != p) return;
      await c.call('group_report_position', {'lat': p.lat, 'lon': p.lon, 'acc': 10});
      _reportedAt = now;
      _reportedFor = sig;
    } catch (e) {
      log?.call('sharing: the fixed location could not be given to the groups: $e');
    }
  }

  // ---- the status cache

  Future<void> _tick() async {
    final core = _core;
    if (_polling || core == null) return;
    _polling = true;
    try {
      await _refresh();
      if (identical(core, _core)) await _refreshGroupSync(core);
      if (engineConfig['group_exchange'] == true && identical(core, _core)) await onGroupRecoveryPoll?.call();
      await _reportFixed();
      // The photos an entry refers to change with the notebooks: the gate is kept current (the phone's every 30 s).
      if (++_ticks % 15 == 0) await refreshGate();
    } finally {
      _polling = false;
    }
  }

  Future<void> _refresh() async {
    final c = _core;
    if (c == null) return;
    try {
      final fresh = await c.call('status');
      if (identical(c, _core)) {
        status = fresh;
        _noteShareChanges();
      }
    } catch (_) {}
    try {
      // Read once for all browser tabs. Entry points are owned and persisted by the same engine as on the phone.
      // Keep only the public fields, including whether a passphrase exists, never the passphrase itself.
      final entries = _publicEntries(await c.call('entry_points'));
      if (identical(c, _core)) {
        _entries = entries;
        _entriesError = null;
      }
    } catch (_) {
      if (identical(c, _core)) _entriesError = 'Entry point status could not be refreshed. Cache will retry.';
    }
    await _refreshBluetooth(c);
    _drain();
  }

  // ---- the Linux host's Bluetooth adapter

  void _resetBluetooth() {
    _bluetoothRevision++;
    _bluetoothRetryAfter = null;
    _bluetoothAttemptError = null;
    _bluetoothLogAfter = null;
    _bluetooth = const {'supported': false, 'enabled': false, 'active': false, 'peers': 0};
  }

  /// Persist one host-owned choice, shared by every browser tab. The native radio methods remain private to the host.
  Future<void> setBluetooth(bool on) => _locked(() async {
        _needCore();
        if (on && _bluetooth['supported'] != true) {
          throw const CacheSearchException('unsupported', 'This Cache service does not have Linux Bluetooth support');
        }
        _bluetoothWanted = on;
        _bluetoothRevision++;
        _bluetoothRetryAfter = null;
        _save();
        await _refreshBluetooth(_core!);
      });

  Future<void> _refreshBluetooth(SyncCoreLike core) {
    // Refresh can also follow a background link or settings operation. Serialize radio changes separately, and fence every
    // awaited result by the exact engine and choice revision so a late start cannot undo Off or publish into a new engine.
    final next = _bluetoothChain.then((_) => _reconcileBluetooth(core));
    _bluetoothChain = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<void> _reconcileBluetooth(SyncCoreLike core) async {
    final revision = _bluetoothRevision;
    bool current() => identical(core, _core) && revision == _bluetoothRevision;
    if (!current()) return;
    final wanted = _bluetoothWanted;
    final startedAt = (bluetoothNow ?? DateTime.now)();
    String? failedCall;
    String failedWhy = '';
    // Which native call failed and why: kept for the browser and written to the log, at most once per retry interval.
    Future<Map<String, dynamic>> step(String name) async {
      try {
        return await core.call(name);
      } catch (e) {
        failedCall = name;
        failedWhy = e is CacheSearchException ? '${e.code}: ${e.message}' : '$e';
        if (current() && (_bluetoothLogAfter == null || !startedAt.isBefore(_bluetoothLogAfter!))) {
          _bluetoothLogAfter = startedAt.add(bluetoothRetryEvery);
          log?.call('sharing: Bluetooth $name failed: $failedWhy');
        }
        rethrow;
      }
    }

    try {
      var native = await step('bluetooth_status');
      if (!current()) return;
      // A portable Android bridge on Linux is useful to tests but is not a physical Linux adapter.
      final supported = native['supported'] == true && native['backend'] == 'bluez';
      if (!supported) {
        _bluetooth = {'supported': false, 'enabled': false, 'active': false, 'peers': 0,
          if (wanted) 'error': 'This Cache service does not have Linux Bluetooth support'};
        return;
      }
      final now = (bluetoothNow ?? DateTime.now)();
      final handle = native['handle'];
      final peers = (native['peers'] as num?)?.toInt() ?? 0;
      _bluetooth = {..._bluetooth, 'supported': true, 'backend': 'bluez', 'handle': handle, 'peers': peers};
      if (!wanted) {
        if (handle != null) {
          await step('bluetooth_stop');
          if (!current()) return;
          native = await step('bluetooth_status');
          if (!current()) return;
        }
        _bluetoothRetryAfter = null;
        _bluetoothAttemptError = null;
      } else if ((handle == null || native['terminal'] == true) &&
          (_bluetoothRetryAfter == null || !now.isBefore(_bluetoothRetryAfter!))) {
        _bluetoothRetryAfter = now.add(bluetoothRetryEvery);
        try {
          final started = await step('bluetooth_start');
          if (!current()) return;
          if (started['handle'] != handle) {
            _bluetooth = {..._bluetooth, 'handle': started['handle'], 'peers': 0};
          }
          _bluetoothAttemptError = null;
        } catch (_) {
          if (current()) _bluetoothAttemptError = 'Bluetooth could not start. Check the computer’s adapter and Bluetooth service access; Cache will retry. ($failedWhy)';
          rethrow;
        }
        if (!current()) return;
        native = await step('bluetooth_status');
        if (!current()) return;
      }
      final hasSession = native['handle'] != null;
      final ready = hasSession && native['ready'] == true;
      final terminal = native['terminal'] == true;
      final livePeers = (native['peers'] as num?)?.toInt() ?? 0;
      final message = native['health_message'];
      final failure = wanted
          ? terminal ? message : hasSession ? null : _bluetoothAttemptError
          : hasSession ? 'Bluetooth has not stopped yet. Cache will retry.' : null;
      _bluetooth = {
        'supported': true,
        'backend': 'bluez',
        'handle': native['handle'],
        'ready': native['ready'],
        'enabled': ready,
        'active': wanted && hasSession && !terminal && (ready || livePeers > 0),
        'peers': livePeers,
        for (final part in ['gatt', 'advertising', 'discovery', 'l2cap'])
          if (native[part] is String) part: native[part],
        if (wanted && !terminal && message is String) 'health_message': message,
        'error': failure,
      };
    } catch (e, st) {
      if (!current()) return;
      if (failedCall == null && (_bluetoothLogAfter == null || !startedAt.isBefore(_bluetoothLogAfter!))) {
        // The throw did not come from a core call (for example a malformed answer): log it with where it happened.
        _bluetoothLogAfter = startedAt.add(bluetoothRetryEvery);
        log?.call('sharing: Bluetooth check failed: $e at ${st.toString().split('\n').take(3).join(' | ')}');
      }
      // A radio failure does not change IP policy, close sharing, or fail helper startup.
      _bluetooth = {..._bluetooth, 'ready': null, 'enabled': false, 'active': false,
        'error': wanted
            ? failedCall == 'bluetooth_start' && _bluetoothAttemptError != null
                ? _bluetoothAttemptError
                : 'Bluetooth is unavailable. Check the computer’s adapter and Bluetooth service access; Cache will retry.${failedCall == null ? '' : ' ($failedCall: $failedWhy)'}'
            : 'Bluetooth status could not be confirmed. Cache will retry.${failedCall == null ? '' : ' ($failedCall: $failedWhy)'}'};
    }
  }

  static const _entryFields = {
    'id', 'host', 'port', 'private', 'network_name', 'has_passphrase', 'on', 'cap_bytes', 'status', 'checked',
  };

  static List<Map<String, dynamic>> _publicEntries(Map<String, dynamic> result) => [
        for (final entry in (result['entries'] as List? ?? const []))
          if (entry is Map && entry['id'] is String && entry['host'] is String)
            {for (final key in _entryFields) if (entry.containsKey(key)) key: entry[key]},
      ];

  /// Takes the engine's buffered lines and writes each to the log (the same lines, one each, as the phone's app log).
  void _drain() {
    try {
      for (final l in (drainLog ?? _drainReal)()) {
        (engineLog ?? log)?.call(l);
      }
    } catch (_) {}
  }

  List<String> _drainReal() => SyncCore.takeLog(libraryPath: libraryPath);

  /// Last settled totals and index revision. Older cores omit the revision; their totals remain the fallback.
  final Map<String, (int, int, String?)> _settled = {};
  String? _groupNotebookRevision;

  Future<void> _refreshGroupSync(SyncCoreLike core) async {
    if (engineConfig['group_exchange'] != true || status['groups_off'] == true) return;
    try {
      final revision = status['groups_rev'];
      final update = await GroupSyncUpdate.read(
        core.call, _groupApplied, current: _groupSnapshot, refreshSnapshot: revision != _groupSnapshotRevision,
        log: log,
      );
      if (update == null || !update.snapshot.enabled || !identical(core, _core) || status['groups_off'] == true) return;
      if (update.kinds.isNotEmpty || update.changes.isNotEmpty) await onGroupSyncApplied?.call(update);
      if (identical(core, _core)) {
        _groupApplied = update.appliedCheckpoint;
        _groupSnapshot = update.snapshot;
        _groupSnapshotRevision = revision;
        if (update.kinds.contains(GroupSyncKind.notebooks)) {
          const name = 'group-notebooks-applied';
          _changed[name] = (_changed[name] ?? 0) + 1;
        }
      }
    } catch (error) {
      log?.call('Group sync refresh will retry (${error.runtimeType})');
    }
  }

  Future<Map<String, dynamic>> groupNotebookCall(String method, Map<String, dynamic> args) async {
    final core = _core;
    if (core == null || status['group_notebooks_rev'] == null ||
        (engineConfig['group_exchange'] == true && status['groups_off'] == true)) return {'circles': const []};
    if (method == 'group_notebook_status') {
      return _locked(() async {
        if (!identical(core, _core)) return {'circles': const []};
        await _applyNotebookExclusions(core);
        return core.call(method, args);
      });
    }
    return core.call(method, args);
  }

  Future<Map<String, dynamic>> groupPreferenceCall(String method, Map<String, dynamic> args) async {
    final core = _core;
    if (core == null || engineConfig['group_exchange'] != true) return {'enabled': false};
    return core.call(method, args);
  }

  void _noteShareChanges() {
    final changed = <String>{};
    final exchange = engineConfig['group_exchange'] == true;
    final groupRev = exchange && status['groups_off'] == true ? null : status['group_notebooks_rev'] as String?;
    if (groupRev != _groupNotebookRevision) {
      _groupNotebookRevision = groupRev;
      if (!exchange || groupRev != null) changed.add('group-notebooks');
    }
    for (final sh in shares) {
      final id = sh['id'];
      if (id is! String) continue;
      final now = (
        ((sh['files'] as num?) ?? 0).toInt(),
        ((sh['bytes'] as num?) ?? 0).toInt(),
        sh['revision'] is String ? sh['revision'] as String : null,
      );
      final before = _settled[id];
      // The first look only notes where the folder stands, even mid-sync, so what that sync brings is still a change when it
      // settles.
      if (before == null) {
        _settled[id] = now;
        continue;
      }
      if (((sh['pending_files'] as num?) ?? 0) > 0) continue;
      _settled[id] = now;
      if (before != now) changed.add(id);
    }
    for (final id in changed) {
      _changed[id] = (_changed[id] ?? 0) + 1;
    }
    if (changed.isNotEmpty) onShareChanged?.call(changed);
  }

  List<Map<String, dynamic>> get peers => [for (final p in (status['peers'] as List? ?? const [])) (p as Map).cast<String, dynamic>()];
  List<Map<String, dynamic>> get shares => [for (final p in (status['shares'] as List? ?? const [])) (p as Map).cast<String, dynamic>()];
  Map<String, dynamic>? shareOf(String id) => shares.where((s) => s['id'] == id).firstOrNull;

  final _notebookActivity = <Map<String, dynamic>>[];

  void addNotebookActivity(String text, String itemKey) {
    _notebookActivity.insert(0, {
      'text': text, 'at': DateTime.now().millisecondsSinceEpoch, 'recently_deleted_key': itemKey,
    });
    if (_notebookActivity.length > 100) _notebookActivity.removeLast();
  }

  /// What the browser reads (`sharing.state`): the cached engine status, never a fresh engine call.
  ///
  /// `group_exchange` is the host's start configuration. `status` is the engine's `status` as
  /// last polled (`{}` before the engine runs); `kinds` is the share table (`[{id, label, shares: [share ids]}]`); `off` the items
  /// switched off by kind (item keys `<share>/<path>`); `changed` the per-share counter of settled changes; `link` the
  /// `link_start` progress. `entries` is the engine's public entry-point list, without private credentials. `bluetooth_wanted` is
  /// the persisted host choice; `bluetooth` separates compiled BlueZ support and adapter availability from authenticated peers.
  Map<String, dynamic> snapshot() => {
        'enabled': _enabled,
        'group_exchange': engineConfig['group_exchange'] == true,
        // Bookshelves creates the device identity even before Sharing is set up.
        'sharing_configured': _enabled || _starting ||
            FileSystemEntity.typeSync(flagFile.path, followLinks: false) != FileSystemEntityType.notFound ||
            FileSystemEntity.typeSync('${syncDir.path}/sync.json', followLinks: false) != FileSystemEntityType.notFound ||
            FileSystemEntity.typeSync('${syncDir.path}/.circle-items', followLinks: false) != FileSystemEntityType.notFound,
        'running': running,
        'starting': _starting,
        'error': error,
        'name': (status['name'] as String?) ?? deviceName,
        'status': {
          ...status,
          if (_notebookActivity.isNotEmpty)
            'log': [...(status['log'] as List? ?? const []), ..._notebookActivity],
        },
        'entries': [for (final entry in _entries) {...entry}],
        'entries_error': _entriesError,
        'bluetooth_wanted': _bluetoothWanted,
        'bluetooth': {..._bluetooth},
        'ask_since': _askSince,
        'kinds': [
          for (final k in table.kinds) {'id': k.id, 'label': k.label, 'shares': k.shares.keys.toList()},
        ],
        'off': {for (final e in _off.entries) if (e.value.isNotEmpty) e.key: ([...e.value]..sort())},
        'changed': {..._changed},
        'settings_applied': settingsApplied?.call() ?? 0,
        'private_included': privateIncluded?.call() ?? const <String>[],
        'link': {..._link},
      };

  // ---- what is shared

  /// Whether the kind shares something here (its switch is on).
  bool kindOn(ShareKind k) => k.shares.keys.any((id) => shareOf(id) != null);

  ShareKind _kind(Object? id) {
    for (final k in table.kinds) {
      if (k.id == id) return k;
    }
    throw CacheSearchException('bad_args', 'No such kind to share: $id');
  }

  /// Private items left out of a share: the paths the helper says are private and not switched on (the notebooks' folders). Set by
  /// the helper ([attachNotebookSync]).
  List<String> Function(String shareId)? extraOff;

  /// The files the engine may send from the gated folder of share [id] (the notebooks' photos), given the share's off list. Set by the
  /// helper; a gated share with none sends nothing.
  Future<List<String>> Function(String shareId, List<String> off)? photosAllowed;

  /// The private notebooks switched on ("Include in sync and sharing"), and the switch. Set by the helper.
  List<String> Function()? privateIncluded;
  Future<void> Function(String notebookId, bool on)? setPrivateIncluded;

  /// Resolves the editor's local notebook ID without exposing sync receipts.
  Future<String?> Function(String notebookId)? notebookShareIdentity;

  /// The paths switched off in the share [id] of [k], as the engine's patterns: the items switched off, and the private items not
  /// switched on.
  List<String> _offOf(ShareKind k, String id) => ({
        for (final key in _off[k.id] ?? const <String>{})
          if (key.startsWith('$id/')) key.substring(id.length + 1),
        ...?extraOff?.call(id),
      }).toList()
        ..sort();

  /// The off lists last given to the engine's `set_off` are in [_sentOff]; the gate each share was last given:
  final Map<String, Map<String, Object?>> _sentGate = {};

  /// The gate for [id] of [k] as it is now: null when the share has none. A failure to work it out sends nothing from the folder
  /// rather than everything.
  Future<Map<String, Object?>?> _gateOf(ShareKind k, String id) async {
    final dir = k.gated[id];
    if (dir == null) return null;
    final allowed = photosAllowed;
    if (allowed == null) return {'dir': dir, 'allow': const <String>[]};
    try {
      return {'dir': dir, 'allow': await allowed(id, _offOf(k, id))};
    } catch (e) {
      log?.call('sharing: could not work out which files may be sent ($id): $e');
      return {'dir': dir, 'allow': const <String>[]};
    }
  }

  Future<Map<String, Map<String, Object?>>> _gates() async {
    final out = <String, Map<String, Object?>>{};
    for (final k in table.kinds) {
      for (final id in k.shares.keys) {
        final g = await _gateOf(k, id);
        if (g != null) out[id] = _sentGate[id] = g;
      }
    }
    return out;
  }

  Future<void> _applyGate(ShareKind k, String id) async {
    final g = await _gateOf(k, id);
    if (_core == null || g == null) return;
    if (_sentGate[id] != null && jsonEncode(_sentGate[id]) == jsonEncode(g)) return;
    try {
      await _engine('set_gate', {'id': id, ...g});
      _sentGate[id] = g;
    } catch (e) {
      log?.call('sharing: could not set which files may be sent ($id): $e');
    }
  }

  /// Before something writes files into a gated folder (notebook sync, its photos), and every 30 s: the engine's list of what may be
  /// sent from it is made current.
  Future<void> refreshGate() => _locked(() async {
        for (final k in table.kinds) {
          for (final id in k.shares.keys) {
            if (k.gated[id] != null) await _applyGate(k, id);
          }
        }
      });

  /// The off lists (and what they change, the photo gate) are given to the engine again: the private notebooks left out changed.
  Future<void> refreshOff() => _locked(() async {
        if (_core == null) return;
        await _applyOff();
      });

  Future<void> _applyOff() async {
    for (final k in table.kinds) {
      for (final id in k.shares.keys) {
        final off = _offOf(k, id);
        if (_sentOff[id] != null && _sameList(_sentOff[id]!, off)) continue;
        try {
          await _engine('set_off', {'id': id, 'off': off});
          _sentOff[id] = off;
        } catch (e) {
          log?.call('sharing: could not set the items switched off ($id): $e');
        }
        // An item switched on or off changes which photos something shared refers to.
        await _applyGate(k, id);
      }
    }
  }

  /// Switches one kind on or off: every folder of it. On shares every item; off stops sharing it, and the files stay.
  Future<void> setKind(String kind, bool on) => _locked(() async {
        final k = _kind(kind);
        _needCore();
        if (!on) {
          for (final id in k.shares.keys) {
            // The engine keeps the share's history, so the kind switched on again keeps both devices' edits and deletes.
            if (shareOf(id) != null) await _engine('share_remove', {'id': id, 'keep_history': true});
          }
          return;
        }
        await _addKind(k);
      });

  /// Told after a kind was switched on (not awaited): notebook sync makes the notebooks and its folder the same at once. Set by the
  /// helper.
  Future<void> Function(String kind, bool on)? kindSet;

  /// Run before a kind's off list is given to the engine and its folders are shared (notebook sync reads which private notebooks are
  /// left out). Set by the helper; a failure is only logged.
  Future<void> Function(String kind)? beforeKindOn;

  /// Sets a private notebook's Linked inclusion from the Notebook kind's item row.
  Future<void> Function(String key, bool on)? setPrivateNotebookItem;

  Future<void> _addKind(ShareKind k) async {
    try {
      await beforeKindOn?.call(k.id);
    } catch (e) {
      log?.call('sharing: could not prepare ${k.id}: $e');
    }
    await _applyOff();
    await _addShares(k);
    final told = kindSet;
    if (told != null) unawaited(told(k.id, true));
  }

  Future<void> _addShares(ShareKind k) async {
    for (final e in k.shares.entries) {
      if (shareOf(e.key) != null) continue;
      final dir = Directory(e.value);
      dir.createSync(recursive: true);
      await _engine('share_add', {'id': e.key, 'name': k.shares.length == 1 ? k.label : '${k.label} (${e.key})', 'path': dir.path});
    }
  }

  /// Switches one item ([key] is `<share>/<path>`, [ShareItem.key] on the phone) on or off. Switching one on in a kind that is off
  /// shares the kind with that item alone, which needs [all], the keys of every item of the kind as the browser lists them.
  Future<void> setItem(String kind, String key, bool on, {List<String>? all}) => _locked(() async {
        final k = _kind(kind);
        _needCore();
        if (on && !kindOn(k)) {
          if (all == null) throw const CacheSearchException('bad_args', 'Switching an item on in a kind that is off needs "all": every item of the kind');
          _off[k.id] = {for (final x in all) if (x != key) x};
          _save();
          await _addKind(k);
          return;
        }
        final off = _off.putIfAbsent(k.id, () => <String>{});
        on ? off.remove(key) : off.add(key);
        _save();
        await _applyOff();
        await _refresh();
      });

  /// What the always-shared folder [id] fetches from now on (the engine's patterns); kept, and given at the next open too.
  Future<void> setOnly(String id, List<String> patterns) => _locked(() async {
        final sorted = [...patterns]..sort();
        final before = _only[id];
        if (before != null && _sameList(before, sorted)) return;
        _only[id] = sorted;
        if (_core == null) return;
        await _engine('set_only', {'id': id, 'only': sorted});
      });

  /// What the always-shared folder [id] never fetches, on top of [setOnly].
  Future<void> setNeverFetch(String id, List<String> patterns) => _locked(() async {
        final sorted = [...patterns]..sort();
        if (_sameList(_neverFetch[id] ?? const <String>[], sorted)) return;
        _neverFetch[id] = sorted;
        if (_core == null) return;
        await _engine('set_never_fetch', {'id': id, 'never_fetch': sorted});
      });

  Map<String, Object?>? _packageIndexes;
  Map<String, Object?>? _pendingPackageIndexes;

  Future<void> setGroupPackageIndexes(Map<String, Object?> plan) => _locked(() async {
        if (engineConfig['group_exchange'] != true) return;
        final core = _core;
        if (core == null) {
          _pendingPackageIndexes = plan;
          return;
        }
        if (jsonEncode(plan) == jsonEncode(_packageIndexes)) return;
        await _applyGroupPackageIndexes(core, plan);
      });

  Future<void> _applyGroupPackageIndexes(SyncCoreLike core, Map<String, Object?> plan) async {
    final result = await core.call(kSetGroupPackageIndexes, plan);
    if (result['ok'] != true) throw const CacheSearchException('sync', 'The group index selection was refused');
    _packageIndexes = plan;
  }

  /// The keys for [peer] ({name: key}), held by the engine in memory and sent only to [peer]. Inside the host only: a browser may not
  /// call it (see [invoke]).
  Future<void> setSecrets(String peer, Map<String, String> secrets) async {
    _needCore();
    await _engine('set_secrets', {'peer': peer, 'secrets': secrets});
  }

  /// The keys linked devices sent since the last call, by device, handed over once. Inside the host only.
  Future<Map<String, Map<String, String>>> takeSecrets() async {
    _needCore();
    final r = await _engine('take_secrets');
    final m = r['secrets'];
    if (m is! Map) return const {};
    return {
      for (final e in m.entries)
        if (e.value is Map) '${e.key}': {for (final k in (e.value as Map).entries) if (k.value is String) '${k.key}': k.value as String},
    };
  }

  /// Rechecks the stored notebook and the group choices on the server, then writes on the same host queue.
  Future<T> saveNotebookContent<T>(
    NotebookExposureChange? Function() read,
    T Function() save,
  ) => _locked(() async {
    bool needsProof;
    try {
      final content = read()?.after;
      needsProof = content != null && await _mayShareNotebookContent(content.book, restricted: content.restricted);
    } catch (_) {
      needsProof = true;
    }
    if (needsProof) throw _proofRequired;
    return save();
  });

  // Kept outside browser-writable storage. An import can finish while the Group engine
  // is unavailable, and replay must precede its next notebook publication.
  File get _notebookExclusionsFile => File('${dataDir.path}/notebook-import-exclusions.json');
  final _notebookExclusions = <Map<String, dynamic>>[];
  bool _notebookExclusionsLoaded = false;

  void _loadNotebookExclusions() {
    if (_notebookExclusionsLoaded) return;
    final file = _notebookExclusionsFile;
    if (file.existsSync()) {
      final rows = (jsonDecode(file.readAsStringSync()) as List).cast<Map<String, dynamic>>();
      _notebookExclusions.insertAll(0, rows);
    }
    _notebookExclusionsLoaded = true;
  }

  void _saveNotebookExclusions(Iterable<Map<String, dynamic>> pending) {
    writeStringAtomicSync(_notebookExclusionsFile, jsonEncode(pending.toList()));
  }

  Future<Map<String, dynamic>> _notebookExposureArgs(NotebookExposure scope) async {
    String? id;
    try {
      id = await notebookShareIdentity?.call(scope.book.id);
    } catch (_) {
      // The durable record keeps the local ID so publication can resolve it later.
    }
    return {
      'local_id': scope.book.id,
      'id': id,
      'saved_places': scope.book.savedPlaces,
      'origin': scope.book.groupOrigin,
      'linked_origin': scope.book.linkedOrigin,
      'entry_origin': scope.entryOrigin,
      'restricted': scope.restricted,
      'draft': scope.draft,
    };
  }

  Future<void> _applyNotebookExclusions(SyncCoreLike core) async {
    _loadNotebookExclusions();
    while (_notebookExclusions.isNotEmpty) {
      final pending = _notebookExclusions.first;
      for (final side in ['before', 'after']) {
        final scope = (pending[side] as Map).cast<String, dynamic>();
        scope['id'] ??= await notebookShareIdentity?.call(scope['local_id'] as String);
        if (scope['id'] == null) throw StateError('Notebook import identity is unavailable');
      }
      final result = await core.call('group_notebook_exclude_import', pending);
      final excluded = result['excluded'];
      if (excluded is! int) throw StateError('Notebook import exclusion is unavailable');
      _saveNotebookExclusions(_notebookExclusions.skip(1));
      _notebookExclusions.removeAt(0);
      if (excluded > 0) log?.call('notebook import: excluded from Group sharing until the owner includes it');
    }
  }

  Future<bool> _mayHaveGroups() async {
    final core = _core;
    if (core == null) return await storedGroupPresence(syncDir) != false;
    try {
      final groups = (await core.call('groups'))['groups'];
      return groups is! List || groups.isNotEmpty;
    } catch (_) {
      return true;
    }
  }

  Future<T> saveImportedNotebook<T>(NotebookExposureChange? Function() read, T Function() save) => _locked(() async {
    final change = read();
    if (change == null || !await _mayHaveGroups()) return save();
    final pending = {
      'before': await _notebookExposureArgs(change.before),
      'after': await _notebookExposureArgs(change.after),
    };
    _notebookExclusions.add(pending);
    try {
      _loadNotebookExclusions();
      _saveNotebookExclusions(_notebookExclusions);
    } catch (_) {
      log?.call('notebook import: Group exclusion could not be recorded yet');
    }
    T result;
    try {
      result = save();
    } catch (_) {
      _notebookExclusions.remove(pending);
      try {
        if (_notebookExclusionsLoaded) _saveNotebookExclusions(_notebookExclusions);
      } catch (_) {
        log?.call('notebook import: Group exclusion record could not be updated yet');
      }
      rethrow;
    }
    if (_core case final core?) {
      try {
        await _applyNotebookExclusions(core);
      } catch (_) {
        log?.call('notebook import: Group exclusion will retry before Group sharing');
      }
    }
    return result;
  });

  Future<bool> _mayShareNotebookContent(Notebook book, {required bool restricted}) async {
    final core = _core;
    if (core == null) return await storedGroupPresence(syncDir) != false;
    final reply = await core.call('groups', const {});
    if (reply['groups'] is! List) return true;
    final groups = Group.listFrom(reply);
    if (groups.isEmpty) return false;
    if (reply['off'] == true) return true;

    String? portableId;
    for (final group in groups) {
      final state = GroupShareChoices.fromJson(await core.call('group_share_state', {'group': group.id}));
      final choices = state.kinds[GroupSyncKind.notebooks];
      if (state.group != group.id || choices == null) return true;
      if (!choices.draft.enabled) continue;
      if (!choices.inventoryAvailable) return true;
      final id = book.savedPlaces
          ? groupDerivedUuid('cache-saved-places-v1', [group.id])
          : (portableId ??= await notebookShareIdentity?.call(book.id));
      if (id == null || id.isEmpty) return true;
      final draft = choices.draft;
      if (draft.allowsPublicNotebook(group.id, id, book.groupOrigin, linkedOrigin: book.linkedOrigin) &&
          (!restricted || draft.includePrivate.contains(id))) return true;
    }
    return false;
  }

  // ---- linking

  static const _pairingLifetime = Duration(minutes: 2);
  final _pairingClock = Stopwatch()..start();
  _BrowserPairing? _pairing;
  Timer? _pairingTimer;

  Duration get _pairingNow => pairingElapsed?.call() ?? _pairingClock.elapsed;

  Future<void> _closePairing() async {
    final page = _pairing;
    _pairing = null;
    _pairingTimer?.cancel();
    _pairingTimer = null;
    if (page?.opened == true) await _core?.call('pairing_close', const {});
  }

  _BrowserPairing _keepPairing(String session, {String? token}) {
    final lifetime = token == null ? const Duration(minutes: 15) : _pairingLifetime;
    final page = _BrowserPairing(token, session, _pairingNow + lifetime);
    _pairing = page;
    _pairingTimer = Timer(lifetime, () => unawaited(_locked(() async {
      if (identical(page, _pairing)) await _closePairing();
    }).catchError((Object error) {
      log?.call('sharing: could not close the expired Nearby page (${error.runtimeType})');
    })));
    return page;
  }

  Future<Map<String, dynamic>> _linkCode(bool fresh, String? session) async {
    if (!fresh || session == null) throw _proofRequired;
    await _closePairing();
    final reply = await _engine('link_code');
    final random = Random.secure();
    final token = base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)));
    _keepPairing(session, token: token);
    return {...reply, 'pairing_session': token};
  }

  Future<Map<String, dynamic>> _nearby(String method, Map<String, dynamic> args, String? session) async {
    if (args['group_invites_only'] == true || method == 'group_invite_nearby') {
      return _groupNearby(method, args, session);
    }
    final page = _pairing;
    if (page == null || page.token == null || session != page.session || args['pairing_session'] != page.token) throw _proofRequired;
    if (_pairingNow >= page.expires) {
      await _closePairing();
      throw _proofRequired;
    }
    if (method == 'pairing_close') {
      await _closePairing();
      return {};
    }
    _needCore();
    final core = _core!;
    if (method == 'pairing_open') {
      if (page.opened) throw _proofRequired;
      // A failed open uses this page as well, since the native call may have started discovery.
      page.opened = true;
      try {
        return await core.call(method, {'single_link': true});
      } catch (_) {
        await _closePairing();
        rethrow;
      }
    }
    if (!page.opened) throw _proofRequired;
    final state = await core.call('nearby_state', const {});
    final phase = state['state'];
    final terminal = phase == 'linked' || phase == 'dropped' || phase == 'idle' && page.started;
    if (terminal) {
      // Nearby polls the list first and then state. Deliver the final state once.
      if (method == 'nearby_list') return {'devices': const []};
      await _closePairing();
      if (method == 'nearby_state') return state;
      throw _proofRequired;
    }
    if (phase != 'idle') page.started = true;
    if (method == 'nearby_state') return state;
    if (method == 'nearby_list') return core.call(method, const {});
    if (method == 'nearby_link') {
      if (page.started) throw _proofRequired;
      page.started = true;
      try {
        return await core.call(method, {'id': _str(args, 'id')});
      } catch (_) {
        await _closePairing();
        rethrow;
      }
    }
    final ok = args['ok'];
    if (ok is! bool) throw const CacheSearchException('bad_args', '"ok" (true or false) is required');
    if (!ok) {
      try {
        return await core.call(method, {'ok': false});
      } finally {
        await _closePairing();
      }
    }
    if (phase != 'words' || page.answered) throw _proofRequired;
    page.answered = true;
    try {
      return await core.call(method, {'ok': true});
    } catch (_) {
      await _closePairing();
      rethrow;
    }
  }

  /// The Groups pages use the same radio, with an invite-only native page.
  Future<Map<String, dynamic>> _groupNearby(String method, Map<String, dynamic> args, String? session) async {
    if (session == null) throw _proofRequired;
    final page = _pairing;
    if (page != null && _pairingNow >= page.expires) await _closePairing();
    if (method == 'pairing_open') {
      if (_pairing != null) throw const CacheSearchException('busy', 'Another Nearby page is open');
      _needCore();
      _keepPairing(session).opened = true;
      try {
        return await _core!.call(method, {'group_invites_only': true});
      } catch (_) {
        await _closePairing();
        rethrow;
      }
    }
    final open = _pairing;
    if (open == null || open.token != null || open.session != session) throw _proofRequired;
    if (method == 'pairing_close') {
      await _closePairing();
      return {};
    }
    if (method == 'nearby_list' || method == 'nearby_state') {
      _needCore();
      return _core!.call(method, const {});
    }
    if (method == 'group_invite_nearby') return _engine(method, args);
    throw _proofRequired;
  }

  Map<String, dynamic> _link = {'state': 'idle'};

  /// Links with the device that showed [code] without waiting for it: returns at once, and the snapshot's `link` goes
  /// `{state: "linking"}`, then `{state: "done", peer, name}` or `{state: "failed", error, kind?}` (until the next `link_start`).
  Future<Map<String, dynamic>> linkStart(String code) async {
    _needCore();
    if (_link['state'] == 'linking') throw const CacheSearchException('busy', 'Already linking with a device');
    _link = {'state': 'linking'};
    unawaited(() async {
      try {
        final r = await _core!.call('link', {'code': code});
        _link = {'state': 'done', 'peer': r['peer'] as String? ?? '', 'name': r['name'] as String? ?? 'the other device'};
      } catch (e) {
        _link = {
          'state': 'failed',
          'error': e is CacheSearchException ? e.message : '$e',
          if (e is CacheSearchException && e.code != 'sync') 'kind': e.code,
        };
      }
      await _refresh();
    }());
    return {..._link};
  }

  // ---- the engine

  void _needCore() {
    if (_core == null) throw CacheSearchException('sync', error ?? 'Sharing is not set up');
  }

  Future<Map<String, dynamic>> _engine(String method, [Map<String, Object?> args = const {}]) async {
    _needCore();
    final r = await _core!.call(method, args);
    if (method == 'sync_now' && r['round'] is Map) {
      // The contact receipt is ready. Refresh the status cache without extending the bounded sync request
      // with another series of native calls while the server is waiting for this response.
      unawaited(_tick());
    } else {
      await _refresh();
    }
    return r;
  }

  /// The engine methods a browser may call through `sharing.call`: the ones that need no more than the device's own say. Everything
  /// else is the host's (shares, off lists and what links they are kept with come from the share table and the person's choices
  /// above; a browser does not name folders) or has its own op (`link`: `sharing.link_start`). `status` is served from the cache.
  ///
  /// `key_names` and `set_key_on` are not the engine's: the host answers them itself, from [keyNames] and [setKeyOn] (the settings
  /// sync's key list and tick). They give a browser the names of the keys that can go to a linked device and which are ticked, and
  /// take a tick; a key's value is in neither.
  static const Set<String> browserMethods = {'link_code', 'unlink', 'set_name', 'set_peer_name', 'set_link', 'sync_now', 'share_items', 'key_names', 'set_key_on', 'set_include_keys', ...nearbyMethods, ...entryPointMethods, ...groupMethods, ...deviceLocationMethods, ...shareChoiceMethods};

  static const Set<String> shareChoiceMethods = {'group_share_state', 'group_share_preview', 'group_share_commit', 'group_share_narrow'};

  /// Entry-point settings belong to this Cache device. The browser may edit them through the engine's validation;
  /// reads use the shared, public cache. Credentials submitted for a private network are never returned to a browser.
  static const Set<String> entryPointMethods = {'entry_points', 'entry_point_set', 'entry_point_on', 'entry_point_remove'};

  /// The Groups calls the app makes (the same ones the phones make; the browser is this device's own screen, so it has the device's own
  /// say, as with linking and Nearby). Each was decided on its own:
  ///  - reads: `groups`, `group_members`, `group_invites`, `group_join_requests`, `group_joining`, `group_join_status`,
  ///    `group_activity`, `group_positions`, `group_place_events` and [groupInventoryReads];
  ///  - make, join and invite: `group_create`, `group_invite_code`, `group_join_code`, `group_invite_nearby`, `group_invite_confirm`,
  ///    `group_add_linked`, `group_answer` (an invite), `group_join_answer` (a request to join), `group_join_dismiss`;
  ///  - change: `group_rename`, `group_remove`, `group_leave`. The phones ask for the screen lock before a removal; a browser gives the
  ///    password again (`POST /auth/confirm`), and `group_remove` (like `unlink`) is refused without it ([freshMethods]);
  ///  - Groups on or off on this device: `groups_set_enabled`. `group_delete_item` moves a publication to recovery.
  ///  - Storage recovery: restore and purge held files, and acknowledge the early-removal notice.
  ///  - location settings: `group_set_location`, `group_pause_all`, `group_place_settings`. A browser may switch sharing on and off, but it
  ///    sends no position: `group_report_position` is not allowed (see test/browser_parity_test.dart); the host gives the engine this server's
  ///    own fixed place itself ([deviceLocationMethods]).
  /// Not allowed: `group_make_admin` (the app no longer calls it: every member is equal) and the `test_*` hooks.
  static const Set<String> groupMethods = {
    'groups', 'group_members', 'group_invites', 'group_join_requests', 'group_joining', 'group_join_status', 'group_activity',
    'group_positions', 'group_place_events', 'group_create', 'group_invite_code', 'group_join_code', 'group_invite_nearby',
    'group_invite_confirm', 'group_add_linked', 'group_answer', 'group_join_answer', 'group_join_dismiss', 'group_rename',
    'group_remove', 'group_leave', 'group_set_location', 'group_pause_all', 'group_place_settings', 'groups_set_enabled',
    ...groupInventoryReads, ...groupPreferenceBrowserMethods, ..._fileRecoveryWrites, 'group_delete_item',
  };

  static const Set<String> groupPreferenceBrowserMethods = {
    'group_settings_preview', 'group_key_recovery_list', 'group_key_recovery_restore', 'group_key_recovery_purge',
  };

  Future<Map<String, dynamic>> Function(String method, Map<String, dynamic> args)? groupPreferenceBrowserCall;

  static const Set<String> groupInventoryReads = {
    'group_snapshot', 'group_changes_since', 'group_item_for_path', 'group_item_status', 'group_sync_status',
    ..._fileRecoveryReads,
  };

  static const _fileRecoveryReads = {'group_recovery_list', 'group_early_expiry_status'};
  static const _fileRecoveryWrites = {
    'group_recovery_restore', 'group_recovery_purge', 'group_recovery_purge_expired', 'group_recovery_purge_all',
    'group_early_expiry_mark_seen',
  };

  Future<Map<String, dynamic>> _fileRecovery(String method, Map<String, Object?> args, {bool fresh = false}) => _locked(() async {
    _needCore();
    final core = _core!.call;
    final GroupSyncCall call = groupExchange && status['groups_off'] != true
        ? core
        : (method, args) => linkedFileRecovery(core, method, args);
    final request = method == 'group_recovery_purge_expired' ? const <String, Object?>{} : args;
    final reply = method == 'group_recovery_restore'
        ? await _restoreHeldFile(call, request, fresh: fresh)
        : await call(method, request);
    if (_fileRecoveryWrites.contains(method)) await _refresh();
    return reply;
  });

  Future<Map<String, dynamic>> _restoreHeldFile(GroupSyncCall call, Map<String, Object?> args, {required bool fresh}) async {
    final id = args['id'] is String ? args['id'] : args['key'];
    if (id is! String || id.isEmpty) throw const CacheSearchException('bad_args', 'id is required');
    final reply = await call('group_recovery_list', {'id': id, 'includeExpired': true});
    final row = (reply['items'] as List? ?? const []).whereType<Map>().where((item) =>
        fileRecoveryKey(item['key']) != null && (item['key'] == id || item['id'] == id)).firstOrNull;
    if (row == null) return {'ok': false, 'reason': 'missing'};
    final key = row['key'] as String;
    final reshares = fileRestoreReshares(key, row['reshares']);
    if (reshares && !fresh) {
      return {'ok': false, 'error': 'proof_required', 'reshares': true};
    }
    return call('group_recovery_restore', {'id': key, if (fresh && (reshares || args['reshare'] == true)) 'reshare': true});
  }

  Future<bool> purgeExpiredFileHolds() async {
    if (!running) return false;
    final reply = await _fileRecovery('group_recovery_purge_expired', const {});
    return reply['files_failed'] as bool? ?? reply['files_pending'] == true;
  }

  /// This server's fixed location (a Linux machine has no GPS): read, set from a browser and cleared. The host keeps it with its settings
  /// and gives it to the engine as the device's position (see [_reportFixed]); a browser never sends a position itself.
  static const Set<String> deviceLocationMethods = {'device_location', 'device_location_set', 'device_location_clear'};

  /// The Nearby linking calls (while a browser's "Show my link code" page is open): the device's own say, like the rest.
  static const Set<String> nearbyMethods = {'pairing_open', 'pairing_close', 'nearby_list', 'nearby_link', 'nearby_state', 'nearby_answer'};

  /// The names of keys that can sync and the devices each is ticked for (`[{name, on: [device ids]}]`), set by the helper.
  List<Map<String, Object?>> Function()? keyNames;

  /// The devices with "Include API keys" on, set by the helper. When set, the key calls answer `include` with them.
  List<String> Function()? includeKeys;

  /// Switches "Include API keys" on or off for the device [peer]. Set by the helper.
  Future<void> Function(String peer, bool on)? setIncludeKeys;

  /// Told after an `unlink` went through (the device): the settings sync forgets that device's key choices. Set by the helper.
  Future<void> Function(String peer)? onUnlinked;

  /// Told after a browser's `set_link` went through: the device and its record as it was just before (a copy; null when it was not
  /// there). The settings sync seeds what the link now sends from it. Set by the helper; not called for the host's own calls.
  Future<void> Function(String peer, Map<String, dynamic>? before)? onLinkSet;

  /// Ticks or unticks the key [name] for the device [peer]; answers like [keyNames]. Set by the helper.
  Future<List<Map<String, Object?>>> Function(String peer, String name, bool on)? setKeyOn;

  /// The engine's key methods, which a browser may never reach (the host does them itself).
  static const Set<String> secretMethods = {'set_secrets', 'take_secrets'};

  Map<String, dynamic> _keyAnswer(List<Map<String, Object?>> keys) {
    final inc = includeKeys;
    return {'keys': keys, if (inc != null) 'include': inc()};
  }

  /// The engine methods a browser may call only with fresh authentication: the password given again just now, which the server checks
  /// (`POST /auth/confirm`) and marks with `fresh_ok` on the `sharing.call`. Being signed in is not enough to take a device out of a group
  /// or to unlink one, as the phones ask for the screen lock.
  static const Set<String> freshMethods = {'group_remove', 'unlink'};
  static const _proofRequired = CacheSearchException('proof_required', 'Enter your password again to do that');

  /// One engine method, as `sharing.call` runs it. [trusted] is true for the host's own code and false for a browser's request; [fresh]
  /// is true when the server checked the password again just now (required of a browser for [freshMethods]).
  Future<Map<String, dynamic>> call(String method, Map<String, dynamic> args, {bool trusted = false, bool fresh = false, String? browserSession}) async {
    if (method == 'status') {
      _needCore();
      return status;
    }
    if (!trusted && !browserMethods.contains(method)) {
      final why = secretMethods.contains(method) ? 'Keys are handled on the server only' : 'Not available from a browser';
      throw CacheSearchException('forbidden', '$why: $method');
    }
    if (!trusted && !fresh && freshMethods.contains(method)) {
      throw const CacheSearchException('fresh_auth_required', 'Enter your password again to do that');
    }
    if (method == 'group_recovery_restore' ||
        (!trusted && (_fileRecoveryReads.contains(method) || _fileRecoveryWrites.contains(method)))) {
      return _fileRecovery(method, args, fresh: fresh);
    }
    if (!trusted) {
      if (groupExchange && method == 'link_code') return _locked(() => _linkCode(fresh, browserSession));
      if (groupExchange && (nearbyMethods.contains(method) || method == 'group_invite_nearby')) {
        return _locked(() => _nearby(method, args, browserSession));
      }
      if (shareChoiceMethods.contains(method)) {
        final choices = {...args}..remove('owner_checked');
        if (method == 'group_share_commit' && fresh) choices['owner_checked'] = true;
        final draft = choices['draft'];
        final turningOff = method == 'group_share_narrow' && draft is Map && draft['enabled'] == false;
        return _locked(() async {
          final core = _core;
          if (!turningOff && groupExchange && core != null) await _applyNotebookExclusions(core);
          return _engine(method, choices);
        });
      }
    }
    if (groupPreferenceBrowserMethods.contains(method)) {
      return await groupPreferenceBrowserCall?.call(method, args) ?? {'enabled': false};
    }
    if (groupInventoryReads.contains(method)) {
      return _locked(() {
        _needCore();
        if (!trusted && method == 'group_item_for_path' && engineConfig['group_exchange'] == true) {
          _checkInventoryLookupPath(args['path']);
        }
        return _core!.call(method, args.cast<String, Object?>());
      });
    }
    if (method == 'device_location') return {'location': _fixed?.toJson()};
    if (method == 'device_location_set') return _setLocation(args);
    if (method == 'device_location_clear') return _setLocation(null);
    if (method == 'entry_points') {
      _needCore();
      if (_entriesError != null) throw CacheSearchException('sync', _entriesError!);
      return {'entries': [for (final entry in _entries) {...entry}]};
    }
    if (method == 'key_names') {
      final f = keyNames;
      if (f == null) throw const CacheSearchException('sync', 'Keys are not kept on this server');
      return _keyAnswer(f());
    }
    if (method == 'set_include_keys') {
      final f = setIncludeKeys, names = keyNames;
      if (f == null || names == null) throw const CacheSearchException('sync', 'Keys are not kept on this server');
      final on = args['on'];
      if (on is! bool) throw const CacheSearchException('bad_args', '"on" (true or false) is required');
      if (!trusted && groupExchange && on && !fresh) throw _proofRequired;
      await f(_str(args, 'peer'), on);
      return _keyAnswer(names());
    }
    if (method == 'set_key_on') {
      final f = setKeyOn;
      if (f == null) throw const CacheSearchException('sync', 'Keys are not kept on this server');
      final on = args['on'];
      if (on is! bool) throw const CacheSearchException('bad_args', '"on" (true or false) is required');
      if (!trusted && groupExchange && on && !fresh) throw _proofRequired;
      return _keyAnswer(await f(_str(args, 'peer'), _str(args, 'name'), on));
    }
    if (method == 'unlink') {
      final r = await _locked(() => _engine(method, args.cast<String, Object?>()));
      final peer = args['peer'], forget = onUnlinked;
      if (peer is String && forget != null) {
        try {
          await forget(peer);
        } catch (e) {
          log?.call('sharing: an unlinked device\'s key choices could not be forgotten: $e');
        }
      }
      return r;
    }
    if (!trusted && method == 'set_link' && (groupExchange || onLinkSet != null)) return _setBrowserLink(args, fresh: fresh);
    return _locked(() => _engine(method, args.cast<String, Object?>()));
  }

  Future<Map<String, dynamic>> _setBrowserLink(Map<String, dynamic> args, {required bool fresh}) async {
    final peer = groupExchange ? _str(args, 'peer') : args['peer'];
    final hear = onLinkSet;
    Map<String, dynamic>? before;
    final r = await _locked(() async {
      var current = peers;
      if (groupExchange) {
        _needCore();
        current = (await _core!.call('status'))['peers'].cast<Map<String, dynamic>>();
      }
      final p = current.where((p) => p['id'] == peer).firstOrNull;
      before = p == null ? null : (jsonDecode(jsonEncode(p)) as Map).cast<String, dynamic>();
      if (!groupExchange) return _engine('set_link', args.cast<String, Object?>());
      final next = args['link'];
      if (p == null || peer is! String) throw const CacheSearchException('not_found', 'That device is not linked');
      if (next is! Map || !const {'off', 'send', 'match'}.contains(next['mode']) ||
          next['mode'] == 'send' && next['from'] != peer && next['from'] != myId ||
          ['off_groups', 'off_keys'].any((field) => next[field] != null && next[field] is! List)) {
        throw const CacheSearchException('bad_args', 'A valid settings link is required');
      }
      if (!fresh && _linkWidens(peer, p, next.cast<String, Object?>())) throw _proofRequired;
      return _engine('set_link', {
        'peer': peer,
        'link': next,
        // Linked peers can update their record between our read and the engine's write.
        if (!fresh) 'if_link': {'linked': p['linked'], 'link_t': p['link_t'], 'link': p['link']},
      });
    });
    if (hear != null && peer is String) {
      try {
        await hear(peer, before);
      } catch (e) {
        log?.call('sharing: a link change could not be seeded: $e');
      }
    }
    return r;
  }

  bool _linkWidens(String peer, Map<String, dynamic> current, Map<String, Object?> next) {
    if (next['mode'] == 'off') return false;
    final previous = (current['link'] as Map?)?.cast<String, Object?>();
    final linked = current['linked'];
    final since = askSince;
    final oldMode = linkOfRecord(previous, peer: peer, myId: myId, linkedSinceAsking: since != null && linked is int && linked >= since);
    final newMode = linkOfRecord(next, peer: peer, myId: myId, linkedSinceAsking: true);
    if (linkSends(newMode) && !linkSends(oldMode) || linkTakes(newMode) && !linkTakes(oldMode)) return true;
    // Bookshelves only go over Match. An older record without a mode already had that share.
    if (next['mode'] == 'match' && (previous?['mode'] ?? 'match') != 'match') return true;
    return kSettingsFileMap.keys.any((key) {
      final group = settingsGroupOf(key);
      return linkIncludes(next, group: group, key: key) && !linkIncludes(previous ?? const {}, group: group, key: key);
    });
  }

  /// The one dispatch of the host's `sharing.*` ops (see [SharingOps]); the host's own code may use it as well with [trusted].
  Future<Object?> invoke(String op, Map<String, dynamic> a, {bool trusted = false}) async {
    final fresh = a['fresh_ok'] == true;
    if (!trusted && groupExchange && !fresh && (op == 'sharing.link_start' ||
        a['on'] == true && {'sharing.set_kind', 'sharing.set_item', 'sharing.set_private'}.contains(op))) {
      throw _proofRequired;
    }
    switch (op) {
      case 'sharing.state':
        return snapshot();
      case 'sharing.setup':
        await setUp();
        return snapshot();
      case 'sharing.bluetooth':
        final on = a['on'];
        if (on is! bool) throw const CacheSearchException('bad_args', '"on" (true or false) is required');
        await setBluetooth(on);
        return snapshot();
      case 'sharing.set_kind':
        await setKind(_str(a, 'kind'), a['on'] == true);
        return snapshot();
      case 'sharing.set_item':
        final kind = _str(a, 'kind');
        final key = _str(a, 'key');
        final on = a['on'] == true;
        final all = a['all'];
        if (groupExchange && kind == 'notebooks' && a['private_notebook'] == true) {
          final include = setPrivateNotebookItem;
          if (include == null) throw const CacheSearchException('sync', 'Notebooks are not synced on this server');
          final enableKind = on && !kindOn(_kind(kind));
          if (enableKind && all is! List) throw const CacheSearchException('bad_args', 'The notebook list is required');
          await include(key, on);
          if (!enableKind) return snapshot();
        }
        await setItem(kind, key, on, all: all is List ? [for (final x in all) '$x'] : null);
        return snapshot();
      case 'sharing.set_private':
        // A private notebook's "Include in sync and sharing" (the notebooks' own switch, kept by the notebook sync).
        final set = setPrivateIncluded;
        if (set == null) throw const CacheSearchException('sync', 'Notebooks are not synced on this server');
        final on = a['on'];
        if (on is! bool) throw const CacheSearchException('bad_args', '"on" (true or false) is required');
        await set(_str(a, 'notebook'), on);
        return snapshot();
      case 'sharing.link_start':
        return await linkStart(_str(a, 'code'));
      case 'sharing.notebook_identity':
        final resolve = notebookShareIdentity;
        if (engineConfig['group_exchange'] != true || resolve == null) {
          throw const CacheSearchException('unavailable', 'Group notebook identity is unavailable');
        }
        _needCore();
        return {'sync_id': await resolve(_str(a, 'notebook'))};
      case 'sharing.group_presence':
        if (engineConfig['group_exchange'] != true) return {'has_groups': false};
        return {'has_groups': await storedGroupPresence(syncDir)};
      case 'sharing.call':
        final args = a['args'];
        // `fresh_ok` is set only by the server, after the password was given again just now (POST /auth/confirm); see [freshMethods].
        return await call(_str(a, 'method'), args is Map ? args.cast<String, dynamic>() : const {},
            trusted: trusted, fresh: fresh, browserSession: a['browser_session'] as String?);
    }
    throw CacheSearchException('unsupported', 'No such sharing op: $op');
  }

  static String _str(Map<String, dynamic> a, String k) {
    final v = a[k];
    if (v is! String || v.isEmpty) throw CacheSearchException('bad_args', '"$k" (string) is required');
    return v;
  }

  Future<SyncCoreLike> _openReal(Map<String, Object?> config) async => _RealCore(await SyncCore.open(config, libraryPath: libraryPath));
}

class _BrowserPairing {
  _BrowserPairing(this.token, this.session, this.expires);

  final String? token;
  final String session;
  final Duration expires;
  bool opened = false;
  bool started = false;
  bool answered = false;
}

bool _sameList(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The helper's `sharing.*` ops: what a browser (and the Rust server) asks of the host. They reach the host only as untrusted
/// requests; the host's own work calls its methods directly.
class SharingOps implements OpHandler {
  SharingOps(this.host);

  final SharingHost host;

  static const Set<String> ops = {'sharing.state', 'sharing.setup', 'sharing.bluetooth', 'sharing.set_kind', 'sharing.set_item', 'sharing.set_private', 'sharing.link_start', 'sharing.notebook_identity', 'sharing.group_presence', 'sharing.call'};

  @override
  bool handles(String op) => op.startsWith('sharing.');

  @override
  Future<Object?> handle(String op, Map<String, dynamic> args) => host.invoke(op, args);
}

// ---- what the engine needs, and the share table

/// What the host needs from the engine (the real one is [SyncCore]; tests give a fake): the phone's `SyncCoreLike`.
abstract class SyncCoreLike {
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args]);
  Future<void> close();
}

typedef SyncOpener = Future<SyncCoreLike> Function(Map<String, Object?> config);

class _RealCore implements SyncCoreLike {
  _RealCore(this._c);

  final SyncCore _c;

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) => _c.call(method, args);

  @override
  Future<void> close() => _c.close();
}

/// One kind of thing that can be shared (the phone's `DataKind`, as far as sharing goes): its folders by their fixed share ids
/// (the same ids as on a phone, so a kind on two linked devices is one shared folder) and what never syncs in them.
class ShareKind {
  const ShareKind({required this.id, required this.label, required this.shares, this.notShared = const {}, this.gated = const {}});

  final String id;
  final String label;

  /// Share id -> the folder on the server.
  final Map<String, String> shares;
  final Map<String, List<String>> notShared;

  /// Share id -> a folder inside it that every item uses (the notebooks' `photos`), from which the engine sends only the files the
  /// host says may go (the engine's `gate`).
  final Map<String, String> gated;
}

/// A folder shared whatever is ticked once sharing is set up (the search indexes), with its sync rules.
class ShareAlways {
  const ShareAlways({required this.id, required this.name, required this.dir, this.exclude = const [], this.localDeletes = const [], this.last = const [], this.hidden = const []});

  final String id;
  final String name;
  final Directory dir;
  final List<String> exclude, localDeletes, last, hidden;
}

/// A folder kept only with the linked devices whose link is one of [modes] (the phone's `LinkShare`).
class ShareLink {
  const ShareLink({required this.id, required this.name, required this.dir, required this.modes});

  final String id;
  final String name;
  final Directory dir;
  final List<String> modes;
}

/// The server's share table: the phone's kinds (app/lib/main.dart `dataKinds`) on the server's folders, all under `<data>`
/// (`<support>` is `<data>/app/support`, `<docs>` is `<data>/app/docs`).
///
/// | share | folder |
/// |---|---|
/// | `library` | `<docs>/zims` |
/// | `libraries` | `<docs>/libraries` (never `*/index`) |
/// | `maps` | `<support>/layers` |
/// | `regions` | `<support>/regions` |
/// | `models` | `<data>/models` (never a download's `.part`) |
/// | `notebooks` | `<support>/notebook-share` |
/// | `videos` | `<docs>/videos` |
/// | `indexes` (always) | `<support>/shared-indexes` |
/// | `settings` (Match, Send mine) | `<support>/settings-sync` |
/// | `bookshelves` (Match) | `<data>/bookshelves` |
class ShareTable {
  ShareTable({required this.kinds, required this.always, required this.links});

  factory ShareTable.forServer({required Directory dataDir, required Directory supportDir, required Directory docsDir}) {
    final data = dataDir.path, support = supportDir.path, docs = docsDir.path;
    return ShareTable(
      kinds: [
        ShareKind(
          id: 'library',
          label: 'Library',
          shares: {'library': '$docs/zims', 'libraries': '$docs/libraries'},
          notShared: {'library': kZimNotShared, 'libraries': kLibraryNotShared},
        ),
        ShareKind(
          id: 'regions',
          label: 'Regions',
          shares: {'maps': '$support/layers', 'regions': '$support/regions'},
          notShared: {'maps': kMapLayersNotShared, 'regions': kRegionsNotShared},
        ),
        ShareKind(
          id: 'models',
          label: 'Models',
          shares: {'models': '$data/models'},
          // The embedder's download is `<file>.part` in this folder and is not hidden, so the engine would offer it.
          notShared: {'models': kServerModelsNotShared},
        ),
        ShareKind(
          id: 'notebooks',
          label: 'Notebooks',
          shares: {'notebooks': '$support/$kNotebookShareDir'},
          // Every notebook's photos share one folder; a photo goes only when an entry of a shared notebook refers to it.
          gated: {'notebooks': 'photos'},
        ),
        ShareKind(id: 'videos', label: 'Videos and weather', shares: {'videos': '$docs/videos'}),
      ],
      always: [
        ShareAlways(
          id: kIndexesShareId,
          name: 'Search indexes',
          dir: Directory('$support/$kIndexesDirName'),
          exclude: kIndexesNotShared,
          localDeletes: kIndexesLocalDeletes,
          last: kIndexesLast,
          hidden: kIndexesHidden,
        ),
      ],
      links: [
        ShareLink(id: kSettingsShareId, name: 'Settings', dir: Directory('$support/$kSettingsShareDir'), modes: kSettingsShareModes),
        // The server's Bookshelves log is `<data>/bookshelves` (the Rust server is its one writer), not a folder under support.
        ShareLink(id: kBookshelvesShareId, name: 'Bookshelves', dir: Directory('$data/$kBookshelvesDir'), modes: kBookshelvesShareModes),
      ],
    );
  }

  final List<ShareKind> kinds;
  final List<ShareAlways> always;
  final List<ShareLink> links;
}

/// The folder of the Bookshelves log's files inside the share (`<data>/bookshelves/log/<device id>.jsonl`, the Rust `LOG_DIR`).
const String kBookshelvesLogDir = 'log';

/// What never syncs in the server's models folder: a download in progress (`<file>.part`).
const List<String> kServerModelsNotShared = ['*.part', '**/*.part'];

/// A fixed place for this device: the Linux server has no GPS, so a person says where it is.
class DeviceLocation {
  const DeviceLocation(this.lat, this.lon, [this.label]);

  final double lat;
  final double lon;
  final String? label;

  Map<String, Object?> toJson() => {'lat': lat, 'lon': lon, if (label != null) 'label': label};

  static DeviceLocation? fromJson(Object? j) {
    if (j is! Map) return null;
    final lat = j['lat'], lon = j['lon'];
    if (lat is! num || lon is! num || lat < -90 || lat > 90 || lon < -180 || lon > 180) return null;
    final label = j['label'];
    return DeviceLocation(lat.toDouble(), lon.toDouble(), label is String && label.isNotEmpty ? label : null);
  }

  @override
  bool operator ==(Object other) => other is DeviceLocation && other.lat == lat && other.lon == lon && other.label == label;

  @override
  int get hashCode => Object.hash(lat, lon, label);
}
