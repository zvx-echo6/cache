import 'dart:io';
import 'temporary_file.dart';

/// Dart-owned recovery sites. Native output families are handled by cache_temp.
/// Measurement uses the same writer/lease checks as recovery, without deleting.
int recoverDartTemps(
  Directory root, {
  bool delete = true,
  bool retiredPacks = false,
  List<String> scratchPrefixes = const [],
}) {
  if (FileSystemEntity.typeSync(root.path, followLinks: false) !=
      FileSystemEntityType.directory)
    return 0;
  final parent = root.uri.pathSegments.where((s) => s.isNotEmpty).last;
  final scratch = [
    ...scratchPrefixes,
    if (parent == 'pdf-text') 'pdf-text-',
    if (parent == 'technical-recording-share') 'diagnostic-export-',
  ];
  var bytes = 0;
  final atomic = <String>{};
  final legacy = <String>{};
  final history = <String>{};
  final records = <String>{};
  for (final entry in root.listSync(followLinks: false)) {
    final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (name == 'packs' && retiredPacks) continue;
    if (entry is Directory) {
      if (scratch.any(name.startsWith) ||
          (name.startsWith('pdfindex') && root.resolveSymbolicLinksSync() == Directory.systemTemp.resolveSymbolicLinksSync()) ||
          (parent == 'incoming' && name.startsWith('.template-')) ||
          RegExp(r'^extract-[0-9]+-[0-9]+-[0-9]+$').hasMatch(name) ||
          name.endsWith('.cache-work') ||
          File('${entry.path}/.lease.cache-write-lock').existsSync())
        continue;
      bytes += recoverDartTemps(entry, delete: delete);
    } else if (entry is File) {
      final match = RegExp(
        r'^\.(.+)\.(pid-[0-9]+-[0-9]+-[0-9]+|[0-9]+-[0-9]+)\.tmp$',
      ).firstMatch(name);
      if (match != null) atomic.add(match.group(1)!);
      // The diagnostic checkpoint's fixed bounded temporary output is protected
      // by its external writer lock, even when an old recording is still open.
      if (name == '.manifest.json.0.tmp') legacy.add('manifest.json');
      if (name.startsWith('jobs.json.') && name.endsWith('.tmp'))
        legacy.add('jobs.json');
      if (root.uri.pathSegments.where((s) => s.isNotEmpty).last == 'history') {
        final h = RegExp(
          r'^(c[0-9]+\.json|tombstones\.json)\.[0-9]+\.tmp$',
        ).firstMatch(name);
        if (h != null) history.add(h.group(1)!);
      }
      if (root.uri.pathSegments.where((s) => s.isNotEmpty).last ==
          'firstaid-records') {
        final r = RegExp(
          r'^\.([a-f0-9]{32})\.[a-f0-9]{32}\.tmp$',
        ).firstMatch(name);
        if (r != null) records.add(r.group(1)!);
      }
    }
  }
  // The fixed diagnostic checkpoint and its old timestamp names are one family.
  atomic.removeAll(legacy);
  for (final target in atomic) {
    bytes += TemporaryFile.recoverAtomicTemps(
      File('${root.path}/$target'),
      delete: delete,
    );
  }
  for (final target in legacy) {
    final file = File('${root.path}/$target');
    final writer = TemporaryFile.tryAcquire(
      file,
      lockFile: target == 'manifest.json'
          ? TemporaryFile.externalLockFor(file)
          : null,
      manageTemporary: false,
    );
    if (writer == null) continue;
    try {
      bytes += writer.recoverLegacy(
        target == 'manifest.json' ? '.$target.' : '$target.',
        '.tmp',
        delete: delete,
        acceptToken: target == 'manifest.json'
            ? (token) => RegExp(r'^[0-9-]+$').hasMatch(token)
            : null,
      );
    } finally {
      writer.close();
    }
  }
  for (final target in history) {
    bytes += TemporaryFile.recoverLegacyIn(
      root,
      '$target.',
      '.tmp',
      pidToken: true,
      delete: delete,
    );
  }
  for (final id in records) {
    final writer = TemporaryFile.tryAcquire(
      File('${root.path}/$id.json'),
      manageTemporary: false,
    );
    if (writer == null) continue;
    try {
      bytes += writer.recoverLegacy(
        '.$id.',
        '.tmp',
        delete: delete,
        acceptToken: (token) => RegExp(r'^[a-f0-9]{32}$').hasMatch(token),
      );
    } finally {
      writer.close();
    }
  }
  for (final prefix in scratchPrefixes) {
    bytes += TemporaryDirectory.recover(root, prefix, delete: delete);
  }
  return bytes;
}

/// Browser export scratch; ordinary uploads and symlinks are preserved. The
/// newest descendant determines the existing one-day grace period.
int recoverIncoming(Directory root, {bool delete = true, DateTime? now}) {
  if (FileSystemEntity.typeSync(root.path, followLinks: false) !=
      FileSystemEntityType.directory)
    return 0;
  var bytes = 0;
  for (final entry in root.listSync(followLinks: false)) {
    try {
      final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (!(entry is File &&
              RegExp(r'^\.settings-[0-9]+\.json$').hasMatch(name)) &&
          !(entry is Directory &&
              RegExp(r'^\.template-[0-9]+$').hasMatch(name)))
        continue;
      var latest = entry.statSync().modified;
      var size = entry is File ? entry.lengthSync() : 0;
      if (entry is Directory) {
        for (final child in entry.listSync(
          recursive: true,
          followLinks: false,
        )) {
          if (child is Link) continue;
          if (child is File) size += child.lengthSync();
          final modified = child.statSync().modified;
          if (modified.isAfter(latest)) latest = modified;
        }
      }
      if ((now ?? DateTime.now()).difference(latest) >=
          const Duration(days: 1)) {
        if (delete) entry.deleteSync(recursive: true);
        bytes += size;
      }
    } on FileSystemException {
      // A concurrent browser operation may have finished this export.
    }
  }
  return bytes;
}
