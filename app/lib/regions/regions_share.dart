// What a device shares of its regions with linked devices, with one writer per file (Maps sync; see share_rules.dart). The region
// engine's own database (regions.sqlite) never syncs. Each device writes, under its own name in `<regions>/regions-share/`:
//  - `<device>.json`: its regions (name, kind, box, the parts it holds and how each stands, its map areas, off-road packs);
//  - `<device>.deletes.json`: the regions it deleted, each with the time, so every linked device deletes it too.
// A device reads its own list and every other device's, read-only: the Regions list is the union, this device's own first. A delete is
// applied by each device to its own copy (never written into another device's file); a region added after the delete is newer and
// stays. No Flutter and no package:cache_search imports.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../app_fs_base.dart';
import '../files.dart';
import '../platform/file_worker.dart';
import '../search/indexes_fetch.dart' show encodeSourceId;
import '../sharing/share_rules.dart';

/// The folder beside the region engine's database.
const String kRegionsShareDir = 'regions-share';

/// The file the region engine keeps this device's share name in (hidden: it never syncs).
const String kShareIdFile = '.share-id';

/// Only indexes for builds represented by the local directions and places
/// package. The engine also binds each index to an actual package component.
({List<GroupIndexSource> sources, List<String> excluded}) groupRegionIndexes(Map<String, dynamic> status) {
  final indexes = status['indexes'];
  final out = <GroupIndexSource>[];
  final excluded = <String>[];
  if (indexes is! Map) return (sources: out, excluded: excluded);
  for (final (part, kind, build) in [
    ('routing', 'region-index', status['build']),
    ('places', 'places-index', (status['places'] as Map?)?['build']),
  ]) {
    if (build is! String || build.isEmpty) continue;
    final rows = indexes[part];
    if (rows is! List) continue;
    for (final row in rows.whereType<Map>()) {
      if (row['source_id'] != build || row['location'] != 'snapshot') continue;
      final snapshots = row['snapshots'];
      if (snapshots is List && snapshots.isNotEmpty) {
        final preferred = row['package_snapshot'];
        if (row.containsKey('package_snapshot')) {
          for (final candidate in snapshots.whereType<String>()) {
            if (candidate != preferred) excluded.add('$kind/${encodeSourceId(build)}/snap/$candidate');
          }
          if (preferred is! String) continue;
        }
        final exact = preferred is String ? preferred : (snapshots.length == 1 && snapshots.single is String ? snapshots.single as String : null);
        out.add((folder: 'regions', unit: '**', kind: kind, sourceId: build, buildId: exact));
      }
    }
  }
  return (sources: out, excluded: excluded);
}

/// A region another device shares.
class PeerRegion {
  const PeerRegion({
    required this.id,
    required this.name,
    required this.device,
    required this.added,
    this.kind,
    this.bbox,
    this.routing = false,
    this.places = false,
    this.mapRequested,
    this.mapDeferred = false,
    this.areas = const [],
    this.offroad = const [],
    this.terrain = const [],
    this.directionsTerrain = const [],
    this.routingPart,
    this.placesPart,
  });

  final String id;
  final String name;
  final String device;

  /// When the other device added it (milliseconds): a delete made after this ends it.
  final int added;
  final String? kind;
  final List<double>? bbox;
  final bool routing;
  final bool places;
  final bool? mapRequested;
  final bool mapDeferred;
  final List<String> areas;
  final List<Map<String, dynamic>> offroad;
  final List<String> terrain;
  final List<String> directionsTerrain;

  /// How the other device's parts stood when it wrote this (`state`, and `bytes` once ready).
  final Map<String, dynamic>? routingPart;
  final Map<String, dynamic>? placesPart;

  factory PeerRegion.fromJson(String device, String id, Map<String, dynamic> j) => PeerRegion(
    id: id,
    name: j['name'] as String? ?? id,
    device: device,
    added: (j['added'] as num?)?.toInt() ?? 0,
    kind: j['kind'] as String?,
    bbox: j['bbox'] is List && (j['bbox'] as List).length == 4 ? [for (final v in j['bbox'] as List) (v as num).toDouble()] : null,
    routing: j['routing'] == true,
    places: j['places'] == true,
    mapRequested: j['mapRequested'] as bool?,
    mapDeferred: j['mapDeferred'] == true,
    areas: [for (final a in (j['areas'] as List? ?? const [])) a as String],
    offroad: [for (final p in (j['offroad'] as List? ?? const [])) if (p is Map) p.cast<String, dynamic>()],
    terrain: [for (final a in (j['terrain'] as List? ?? const [])) a as String],
    directionsTerrain: [for (final a in (j['directionsTerrain'] as List? ?? const [])) a as String],
    routingPart: (j['routingPart'] as Map?)?.cast<String, dynamic>(),
    placesPart: (j['placesPart'] as Map?)?.cast<String, dynamic>(),
  );
}

/// A region deleted on a device, and when (milliseconds).
class RegionDelete {
  const RegionDelete(this.id, this.at);

  final String id;
  final int at;

  /// Whether this delete ends a region that was added at [added] (milliseconds).
  bool ends(int added) => at >= added;
}

/// A device name as a file name: letters, digits, `-` and `_`.
bool safeDevice(String s) => s.isNotEmpty && s.length <= 64 && RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(s);

/// What a region state needs of the share files: the phone's [RegionsShare] (plain files, answers at once) and the browser's
/// [AppFsRegionsShare] (the server's files, answers later).
abstract class RegionsShareStore {
  FutureOr<bool> writeOwn(Map<String, Map<String, dynamic>> regions);
  FutureOr<List<PeerRegion>> readPeers();
  FutureOr<List<RegionDelete>> readDeletes({bool peers = true});
  FutureOr<void> recordDelete(String id, {int? at});
}

List<PeerRegion> _peersOf(String dev, Map<String, dynamic>? j) {
  final out = <PeerRegion>[];
  final regions = j?['regions'];
  if (regions is! Map) return out;
  for (final e in regions.entries) {
    if (e.value is! Map) continue;
    try {
      out.add(PeerRegion.fromJson(dev, e.key as String, (e.value as Map).cast<String, dynamic>()));
    } catch (_) {}
  }
  return out;
}

List<RegionDelete> _deletesOf(Map<String, dynamic>? j) => [
  for (final d in (j?['deletes'] as List? ?? const []))
    if (d is Map && d['id'] is String && d['at'] is num) RegionDelete(d['id'] as String, (d['at'] as num).toInt()),
];

/// The browser's share files: the same files [RegionsShare] reads and writes on a phone, reached through the server's fs.*
/// operations ([AppFs]): `<support>/regions/regions-share/` on Cache Server, which the Maps share syncs with the linked devices.
class AppFsRegionsShare implements RegionsShareStore {
  AppFsRegionsShare(this.fs);

  final AppFs fs;

  static const String _dir = 'regions/$kRegionsShareDir';

  Future<String?> _ownId() async {
    try {
      final t = (await fs.readString(AppRoot.support, 'regions/$kShareIdFile'))?.trim();
      return t != null && safeDevice(t) ? t : null;
    } catch (_) {
      return null;
    }
  }

  String? _lastWritten;

  Future<Map<String, dynamic>?> _json(String path) async {
    try {
      final text = await fs.readString(AppRoot.support, path);
      return text == null ? null : (jsonDecode(text) as Map).cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  Future<List<AppFsEntry>> _files() async {
    try {
      return [for (final e in await fs.list(AppRoot.support, _dir)) if (!e.isDir) e];
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<bool> writeOwn(Map<String, Map<String, dynamic>> regions) async {
    final id = await _ownId();
    if (id == null) return false;
    final text = jsonEncode({'v': 1, 'regions': regions});
    final path = '$_dir/$id.json';
    if (_lastWritten == text && await fs.exists(AppRoot.support, path)) return false;
    await fs.mkdir(AppRoot.support, _dir);
    await fs.writeStringAtomic(AppRoot.support, path, text);
    _lastWritten = text;
    return true;
  }

  @override
  Future<List<PeerRegion>> readPeers() async {
    final own = await _ownId();
    final devs = <String>[];
    for (final e in await _files()) {
      if (!e.name.endsWith('.json') || e.name.endsWith('.deletes.json')) continue;
      final dev = e.name.substring(0, e.name.length - 5);
      if (safeDevice(dev) && dev != own) devs.add(dev);
    }
    devs.sort();
    return [for (final dev in devs) ..._peersOf(dev, await _json('$_dir/$dev.json'))];
  }

  @override
  Future<List<RegionDelete>> readDeletes({bool peers = true}) async {
    final own = await _ownId();
    final out = <RegionDelete>[];
    for (final e in await _files()) {
      if (!e.name.endsWith('.deletes.json')) continue;
      final dev = e.name.substring(0, e.name.length - '.deletes.json'.length);
      if (!safeDevice(dev) || (dev != own && !peers)) continue;
      out.addAll(_deletesOf(await _json('$_dir/${e.name}')));
    }
    return out;
  }

  @override
  Future<void> recordDelete(String id, {int? at}) async {
    final dev = await _ownId();
    if (dev == null) return;
    final mine = (await readDeletes(peers: false)).where((d) => d.id != id).toList();
    mine.add(RegionDelete(id, at ?? DateTime.now().millisecondsSinceEpoch));
    await fs.mkdir(AppRoot.support, _dir);
    await fs.writeStringAtomic(AppRoot.support, '$_dir/$dev.deletes.json', jsonEncode({'deletes': [for (final d in mine) {'id': d.id, 'at': d.at}]}));
  }
}

/// This device's share files in the region engine's folder [regionsDir].
class RegionsShare implements RegionsShareStore {
  RegionsShare(this.regionsDir);

  final Directory regionsDir;

  Directory get dir => Directory('${regionsDir.path}/$kRegionsShareDir');

  /// This device's share name (made by the region engine when it opens), or null.
  String? get ownId {
    try {
      final t = File('${regionsDir.path}/$kShareIdFile').readAsStringSync().trim();
      return safeDevice(t) ? t : null;
    } catch (_) {
      return null;
    }
  }

  String? _lastWritten;
  final Map<String, (int, DateTime, String)> _read = {};

  Future<(List<PeerRegion>, List<RegionDelete>)> readInventory() async {
    final (peers, deletes, read) = await inventoryFileWorker.run(
      (regionsDir.path, Map<String, (int, DateTime, String)>.of(_read)),
      _readInventory,
    );
    _read.addAll(read);
    return (peers, deletes);
  }

  static (List<PeerRegion>, List<RegionDelete>, Map<String, (int, DateTime, String)>) _readInventory(
      (String, Map<String, (int, DateTime, String)>) input) {
    final (path, read) = input;
    final share = RegionsShare(Directory(path)).._read.addAll(read);
    return (share.readPeers(), share.readDeletes(), share._read);
  }

  // The files are small, and the calls are made from the region state's refresh, which screens and tests await on the UI's own turn:
  // plain synchronous file calls, so none waits for an event loop turn that is not coming.

  /// Writes this device's regions, [regions] by id, when they differ from what was last written. Returns whether a file was written.
  @override
  bool writeOwn(Map<String, Map<String, dynamic>> regions) {
    final id = ownId;
    if (id == null) return false;
    final text = jsonEncode({'v': 1, 'regions': regions});
    final f = File('${dir.path}/$id.json');
    if (_lastWritten == text && f.existsSync()) return false;
    dir.createSync(recursive: true);
    writeStringAtomicSync(f, text);
    _lastWritten = text;
    return true;
  }

  /// The regions the other devices share, in device order (a name that is not a device, a conflict copy, a hidden or half-written
  /// file is not read).
  @override
  List<PeerRegion> readPeers() {
    final own = ownId;
    final out = <PeerRegion>[];
    if (!dir.existsSync()) return out;
    final files = <(String, File)>[];
    for (final e in dir.listSync()) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last;
      if (!name.endsWith('.json') || name.endsWith('.deletes.json')) continue;
      final dev = name.substring(0, name.length - 5);
      if (!safeDevice(dev) || dev == own) continue;
      files.add((dev, e));
    }
    files.sort((a, b) => a.$1.compareTo(b.$1));
    for (final (dev, f) in files) {
      out.addAll(_peersOf(dev, _json(f)));
    }
    return out;
  }

  /// Every region delete shared: this device's own and, with [peers], the other devices'.
  @override
  List<RegionDelete> readDeletes({bool peers = true}) {
    final own = ownId;
    final out = <RegionDelete>[];
    if (!dir.existsSync()) return out;
    for (final e in dir.listSync()) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last;
      if (!name.endsWith('.deletes.json')) continue;
      final dev = name.substring(0, name.length - '.deletes.json'.length);
      if (!safeDevice(dev) || (dev != own && !peers)) continue;
      out.addAll(_deletesOf(_json(e)));
    }
    return out;
  }

  /// Notes that this device deleted region [id] now, so every linked device deletes it too.
  @override
  void recordDelete(String id, {int? at}) {
    final dev = ownId;
    if (dev == null) return;
    final mine = readDeletes(peers: false).where((d) => d.id != id).toList();
    mine.add(RegionDelete(id, at ?? DateTime.now().millisecondsSinceEpoch));
    dir.createSync(recursive: true);
    writeStringAtomicSync(File('${dir.path}/$dev.deletes.json'), jsonEncode({'deletes': [for (final d in mine) {'id': d.id, 'at': d.at}]}));
  }

  Map<String, dynamic>? _json(File f) {
    try {
      final st = f.statSync();
      final key = f.path;
      final had = _read[key];
      if (had != null && had.$1 == st.size && had.$2 == st.modified) return jsonDecode(had.$3) as Map<String, dynamic>?;
      final text = f.readAsStringSync();
      _read[key] = (st.size, st.modified, text);
      return (jsonDecode(text) as Map).cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }
}
