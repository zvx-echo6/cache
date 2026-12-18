import 'dart:io';

import '../sharing/groups_models.dart';
import '../sharing/share_rules.dart';

/// Remove orphaned search data after a hold or journal reset. A normal shard
/// can be an older library without a settings file, so keep populated shards.
void cleanHeldLibraryMetadata(GroupSyncUpdate update, Directory root) {
  if (!update.snapshot.enabled || !update.snapshot.available) return;
  final names = update.removedLibraries;
  if (update.full && root.existsSync()) {
    final installed = update.installedLibraries;
    for (final folder in root.listSync(followLinks: false).whereType<Directory>()) {
      final name = folder.uri.pathSegments.where((part) => part.isNotEmpty).last;
      if (!installed.contains(name)) names.add(name);
    }
  }
  for (final name in names) {
    if (name.isEmpty || name.startsWith('.') || name.contains('/') || name.contains(r'\')) continue;
    final folder = '${root.path}/$name';
    if (FileSystemEntity.typeSync(folder, followLinks: false) != FileSystemEntityType.directory ||
        File('$folder/cache-library.json').existsSync() ||
        File('${root.path}/.$name.publish-pending.json').existsSync() ||
        File('$folder/.publish.pending.json').existsSync() ||
        File('$folder/.local/publish-unavailable').existsSync()) {
      continue;
    }
    final shard = Directory('$folder/shard');
    if (isOwnLibraryFolderName(name) && FileSystemEntity.typeSync(shard.path, followLinks: false) == FileSystemEntityType.directory) {
      // My books rebuilds this shard from its packages. It is outside the
      // group manifest, and has no live source after the settings were held.
      shard.deleteSync(recursive: true);
    } else {
      _pruneEmpty(shard);
    }
    if (FileSystemEntity.typeSync(shard.path, followLinks: false) == FileSystemEntityType.notFound &&
        !File('$folder/cache-library.json').existsSync()) {
      final index = Directory('$folder/index');
      if (FileSystemEntity.typeSync(index.path, followLinks: false) == FileSystemEntityType.directory) {
        index.deleteSync(recursive: true);
      }
    }
  }
}

void _pruneEmpty(Directory directory) {
  if (FileSystemEntity.typeSync(directory.path, followLinks: false) != FileSystemEntityType.directory) return;
  for (final entry in directory.listSync(followLinks: false).whereType<Directory>()) {
    _pruneEmpty(entry);
  }
  if (directory.listSync(followLinks: false).isEmpty) {
    try {
      directory.deleteSync();
    } on FileSystemException {
      // A restore, import or reader may have used the directory again.
    }
  }
}
