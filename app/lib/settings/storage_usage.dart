import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../browse/web/device_api.dart' show ServerCleanup, ServerCleanupResult, readServerCleanup, readServerStorage, runServerCleanup;
import '../browse/web/device_library.dart' show DeviceLibrary;
import '../browse/zim_download.dart' show FreeSpace, freeBytesOnDisk;
import '../sharing/groups_models.dart' show GroupDeletion, GroupDeleteTarget;
import 'damaged_files.dart';
import 'data_kinds.dart';
import 'recently_deleted.dart';
import 'space.dart';

/// The bytes of every file under [dir] (0 when it does not exist or cannot be read). Links are not followed.
Future<int> directorySize(Directory dir, {Set<String>? seen}) async {
  var total = 0;
  try {
    if (FileSystemEntity.typeSync(dir.path, followLinks: false) != FileSystemEntityType.directory) return 0;
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is File && (seen == null || seen.add(e.absolute.path))) {
        try {
          total += await e.length();
        } catch (_) {}
      }
    }
  } catch (_) {}
  return total;
}

/// What the app keeps on the phone, by kind ([DataKind], the same list Sharing shares), measured from the files themselves; the free
/// space and what Cache leaves for the phone. Clean up removes unfinished downloads, damaged files, temporary files, and items
/// whose recovery deadline has passed.
class StorageUsage extends ChangeNotifier {
  StorageUsage({
    required this.kinds,
    required this.freeIn,
    this.leftovers = _noDirs,
    this.keep = _noKeep,
    this.manifests = _noManifests,
    this.groupDeletion,
    this.busy = _idle,
    this.recoverTemps = _noTemps,
    this.recentlyDeleted,
    this.retired = _noDirs,
    this.device,
    this.deviceKinds = readServerStorage,
    this.deviceCleanupBytes = readServerCleanup,
    this.deviceCleanupDetails,
    this.deviceCleanUp = runServerCleanup,
    this.deviceCleanUpDetails,
    FreeSpace? freeSpace,
    TotalSpace? totalSpace,
    DamagedFiles? damaged,
  }) : _freeSpace = freeSpace ?? freeBytesOnDisk,
       _totalSpace = totalSpace ?? totalBytesOnDisk,
       _damaged = damaged ?? DamagedFiles();

  /// In a browser: the server's Library (what is installed, and the disk it is on). Storage then reads those figures, because the
  /// browser has no folders of its own to measure. Null on a phone.
  final DeviceLibrary? device;

  /// In a browser: the bytes the server keeps for each kind, by kind id (null when it cannot say).
  final Future<Map<String, int>?> Function() deviceKinds;

  /// In a browser: what Clean up would free on the server, and Clean up itself (the bytes freed; null when it did not run).
  final Future<int?> Function() deviceCleanupBytes;
  final Future<int?> Function() deviceCleanUp;
  final Future<ServerCleanupResult?> Function()? deviceCleanUpDetails;
  final Future<ServerCleanup?> Function()? deviceCleanupDetails;
  final RecentlyDeleted? recentlyDeleted;
  final GroupDeletion? groupDeletion;

  /// The kinds Storage lists, in order.
  final List<DataKind> kinds;

  /// A folder on the file system the app writes to, for the free space.
  final Directory? Function() freeIn;

  /// Where unfinished downloads and temporary files collect (partial-download folders, the temporary folder). Clean up empties them.
  final List<Directory?> Function() leftovers;

  /// Files in those folders that are not leftovers: the partial files of downloads that can still be carried on (a ZIM download a
  /// crash stopped shows as paused, with Resume). They are neither counted nor removed by Clean up.
  final Set<String> Function() keep;

  /// The downloaded files that have a published manifest (size and SHA-256): one that does not match it is damaged, and Clean up
  /// removes it so it can be downloaded again. Files with no manifest are never checked.
  final List<FileManifest> Function() manifests;

  /// True while a download runs (its unfinished file is in use, so Clean up waits).
  final bool Function() busy;
  /// Shared ownership-aware recovery, with a dry run for measurement.
  final Future<int> Function(bool delete) recoverTemps;
  /// Obsolete app layouts with no remaining readers (currently Documents/packs).
  final List<Directory?> Function() retired;
  final FreeSpace _freeSpace;
  final TotalSpace _totalSpace;
  final DamagedFiles _damaged;

  /// The damaged files found by the last measure.
  List<FileManifest> damagedFiles = const [];

  static List<Directory?> _noDirs() => const [];
  static List<FileManifest> _noManifests() => const [];
  static Set<String> _noKeep() => const {};
  static bool _idle() => false;
  static Future<int> _noTemps(bool delete) async => 0;

  final Map<String, int> _bytes = {};

  /// Free bytes on the phone, or null when the system cannot say.
  int? freeBytes;

  /// The size of the phone's storage, or null when the system cannot say.
  int? totalBytes;

  /// What Clean up would free.
  int cleanupBytes = 0;
  bool cleanupRecoveryWarning = false;
  bool _deviceDue = false;
  bool get hasDue => _deviceDue || (recentlyDeleted?.hasDue ?? false);
  bool measured = false;
  Future<void>? _measurement;
  Future<int>? _cleanup;

  /// The bytes of the kind [id] (0 before it is measured).
  int bytesOf(String id) => _bytes[id] ?? 0;

  int get usedBytes => _bytes.values.fold(0, (a, b) => a + b);

  /// What Cache always leaves for the phone (10% of the storage, 5 to 20 GB).
  int get reserveBytes => reserveFor(totalBytes);

  /// Free space alone, which is cheap (the home page shows it).
  void readFree() {
    if (device != null) return _readFromDevice();
    final d = freeIn();
    final f = d == null ? null : _freeSpace(d.path);
    final t = d == null ? null : _totalSpace(d.path);
    if (f != freeBytes || t != totalBytes) {
      freeBytes = f;
      totalBytes = t;
      notifyListeners();
    }
  }

  /// The server's own figures: free and total space of its disk, and the Library's bytes (the kind that has an id of 'library').
  void _readFromDevice() {
    final s = device!.space;
    if (s.free != freeBytes || s.total != totalBytes) {
      freeBytes = s.free;
      totalBytes = s.total;
      notifyListeners();
    }
  }

  /// The leftover folders' bytes, less the files to [keep].
  Future<int> _leftoverBytes() async {
    final kept = keep();
    var t = await recoverTemps(false);
    t += await _sum(leftovers()) + await _sum(retired());
    for (final p in kept) {
      try {
        final f = File(p);
        if (f.existsSync() && leftovers().any((d) => d != null && p.startsWith('${d.path}/'))) t -= f.lengthSync();
      } catch (_) {}
    }
    return t < 0 ? 0 : t;
  }

  Future<int> _sum(List<Directory?> dirs) async {
    var t = 0;
    for (final d in dirs) {
      if (d != null) t += await directorySize(d);
    }
    return t;
  }

  /// Measures every folder.
  Future<void> measure() => _measurement ??= _measure().whenComplete(() => _measurement = null);

  Future<void> _measure() async {
    try {
      if (device != null) {
        await device!.refresh();
        _readFromDevice();
        // Each kind as the server measures it; without that, the Library is what is installed and the rest is not known.
        final sizes = await deviceKinds();
        if (sizes != null) {
          for (final k in kinds) {
            _bytes[k.id] = sizes[k.id] ?? 0;
          }
        } else {
          _bytes['library'] = device!.items.fold<int>(0, (a, i) => a + i.bytes);
        }
        final details = await deviceCleanupDetails?.call();
        cleanupBytes = details?.bytes ?? (deviceCleanupDetails == null ? await deviceCleanupBytes() ?? cleanupBytes : cleanupBytes);
        _deviceDue = details?.hasDue ?? _deviceDue;
        measured = device!.loaded;
        return;
      }
      readFree();
      final seen = <String>{};
      for (final k in kinds) {
        var bytes = 0;
        for (final dir in k.folders.whereType<Directory>()) {
          bytes += await directorySize(dir, seen: seen);
        }
        for (final file in k.localFiles()) {
          try {
            if (await FileSystemEntity.type(file.path, followLinks: false) == FileSystemEntityType.file &&
                seen.add(file.absolute.path)) {
              bytes += await file.length();
            }
          } on FileSystemException {
            // A journal can disappear while the store is writing.
          }
        }
        _bytes[k.id] = bytes;
      }
      // Sizes at once; the checksums (worked out once per file) follow.
      damagedFiles = await _damaged.find(manifests(), hash: false);
      cleanupBytes = await _leftoverBytes() + _bytesOf(damagedFiles);
      measured = true;
    } finally {
      notifyListeners();
    }
    unawaited(_checkSums());
  }

  int _bytesOf(List<FileManifest> files) {
    var t = 0;
    for (final m in files) {
      try {
        t += File(m.path).lengthSync();
      } catch (_) {}
    }
    return t;
  }

  Future<void>? _summing;

  Future<void> _checkSums() => _summing ??= () async {
        try {
          final found = await _damaged.find(manifests());
          final before = _bytesOf(damagedFiles);
          damagedFiles = found;
          cleanupBytes = cleanupBytes - before + _bytesOf(found);
          notifyListeners();
        } catch (_) {
        } finally {
          _summing = null;
        }
      }();

  /// Deletes what is in the leftover folders (not the folders themselves) and the damaged downloads, and measures again. Returns the
  /// bytes freed.
  Future<int> cleanUp() => _cleanup ??= _cleanUp().whenComplete(() => _cleanup = null);

  Future<int> _cleanUp() async {
    await _measurement;
    await _summing;
    if (busy()) return 0;
    cleanupRecoveryWarning = false;
    final before = cleanupBytes;
    readFree();
    final freeBefore = freeBytes;
    if (device != null) {
      try {
        final details = deviceCleanUpDetails;
        if (details == null) return await deviceCleanUp() ?? (throw StateError('Clean up could not finish.'));
        final result = await details() ?? (throw StateError('Clean up could not finish.'));
        cleanupRecoveryWarning = result.recoveryWarning;
        return result.freed;
      } finally {
        await recentlyDeleted?.refresh();
        await measure();
      }
    }
    final damaged = await _damaged.find(manifests());
    // Off-road packs are part of the Regions catalogue and can belong to a
    // group package. A successful hold owns its files from here on.
    final groups = groupDeletion;
    final held = groups == null || damaged.isEmpty ? const <GroupDeleteTarget>{} : await groups.holdAll([
      for (final file in damaged) (folder: 'regions', name: 'regions', path: file.path),
    ]);
    final heldPaths = held.map((target) => target.path).toSet();
    for (final m in damaged) {
      if (heldPaths.contains(m.path)) continue;
      try {
        await File(m.path).delete();
      } catch (_) {}
    }
    final kept = keep();
    for (final d in leftovers()) {
      if (d == null) continue;
      try {
        if (!await d.exists()) continue;
        await for (final e in d.list(followLinks: false)) {
          if (kept.contains(e.path)) continue;
          try {
            await e.delete(recursive: true);
          } catch (_) {}
        }
      } catch (_) {}
    }
    await recoverTemps(true);
    for (final d in retired()) {
      if (d == null || FileSystemEntity.typeSync(d.path, followLinks: false) != FileSystemEntityType.directory) continue;
      await d.delete(recursive: true);
    }
    try {
      await recentlyDeleted?.purge(expired: true);
    } finally {
      await measure();
    }
    final freeAfter = freeBytes;
    final temporary = (before - cleanupBytes).clamp(0, before);
    final measured = freeBefore == null || freeAfter == null ? 0 : freeAfter - freeBefore;
    return measured > temporary ? measured : temporary;
  }
}
