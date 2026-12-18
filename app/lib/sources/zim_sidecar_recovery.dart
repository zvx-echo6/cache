import 'dart:convert';
import 'dart:io';

import '../files.dart';
import '../sharing/groups_models.dart';

/// ZIM side files that the app leaves beside a held archive are still
/// needed for restore. Remember their catalogue IDs until recovery releases
/// them, including across an app restart.
class ZimSidecarRecovery {
  ZimSidecarRecovery({
    required this.stateFile,
    required this.root,
    required this.heldItems,
    required this.log,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Future<File> Function() stateFile;
  final Directory? Function() root;
  final Future<Set<String>?> Function() heldItems;
  final void Function(String) log;
  final DateTime Function() _now;
  DateTime? _lastSweep;
  Future<void> _tail = Future.value();

  Future<void> _serial(Future<void> Function() op) {
    final operation = _tail.then((_) => op());
    _tail = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  static bool _validName(String name) => name.toLowerCase().endsWith('.zim') &&
      !name.startsWith('.') && !name.contains('/') && !name.contains(r'\');

  Future<Map<String, Set<String>>> _read(File file) async {
    if (!await file.exists()) return {};
    final saved = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    return {
      for (final entry in saved.entries)
        if (_validName(entry.key)) entry.key: (entry.value as List).cast<String>().toSet(),
    };
  }

  Future<void> _write(File file, Map<String, Set<String>> rows) async {
    await file.parent.create(recursive: true);
    await writeStringAtomic(file, jsonEncode({for (final entry in rows.entries) entry.key: entry.value.toList()}));
  }

  Future<void> remember(String name, String id) => _remember([(name, id)]);

  Future<void> rememberUpdate(GroupSyncUpdate update) async {
    final zims = root();
    if (zims == null || !update.snapshot.enabled || !update.snapshot.available) return;
    final holds = <(String, String)>[];
    String? rootPath;
    void record(String id, Iterable<GroupFile> files) {
      for (final file in files) {
        if (file.folder != 'library' || !_validName(file.relativePath)) continue;
        try {
          rootPath ??= zims.resolveSymbolicLinksSync();
          if (File(file.path).parent.resolveSymbolicLinksSync() != rootPath) continue;
          holds.add((file.relativePath, id));
        } on FileSystemException {
          // An unreadable root cannot confirm where its side files live.
        }
      }
    }
    for (final change in update.changes) {
      if (change.type == GroupChangeType.hold) record(change.id, change.previousFiles);
    }
    for (final item in update.heldAfterReset) {
      record(item.id, item.files);
    }
    await _remember(holds);
  }

  Future<void> _remember(List<(String, String)> holds) async {
    if (holds.isEmpty) return;
    await _serial(() async {
      final file = await stateFile();
      final rows = await _read(file);
      var changed = false;
      for (final (name, id) in holds) {
        if (_validName(name) && (rows[name] ??= {}).add(id)) changed = true;
      }
      if (changed) await _write(file, rows);
    });
  }

  /// Check the catalogue separately because an empty recovery list is
  /// meaningful only while the engine can read its state.
  static Future<Set<String>?> readHeld(GroupSyncCall call, GroupCheckpoint? checkpoint) async {
    final delta = await GroupSyncDelta.read(call, checkpoint ?? (epoch: '', cursor: 0));
    if (!delta.enabled || !delta.available) return null;
    final reply = await call('group_recovery_list', {'includeExpired': true});
    if (reply['files_pending'] != false) return null;
    return {for (final row in reply['items'] as List) (row as Map)['itemId'] as String};
  }

  Future<void> sweep() async {
    final now = _now();
    if (_lastSweep case final last? when now.difference(last) < const Duration(minutes: 1)) return;
    _lastSweep = now;
    try {
      await _serial(() async {
        final zims = root();
        if (zims == null || !zims.existsSync()) return;
        final file = await stateFile();
        final rows = await _read(file);
        if (rows.isEmpty) return;
        final held = await heldItems();
        if (held == null) return;
        final released = [for (final entry in rows.entries) if (!entry.value.any(held.contains)) entry.key];
        if (released.isEmpty) return;
        for (final name in released) {
          final path = '${zims.path}/$name';
          for (final suffix in ['.origin.json', '.icon.png', '.illustration.png']) {
            if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.notFound) break;
            final side = File('$path$suffix');
            if (FileSystemEntity.typeSync(side.path, followLinks: false) == FileSystemEntityType.file) side.deleteSync();
          }
          rows.remove(name);
        }
        if (rows.isEmpty) {
          await file.delete();
        } else {
          await _write(file, rows);
        }
      });
    } catch (error) {
      log('ZIM recovery side files could not be checked (${error.runtimeType})');
    }
  }
}
