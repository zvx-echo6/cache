import 'dart:io';

import '../sharing/groups_models.dart';
import '../sharing/share_rules.dart';

/// Remove derived search data after the engine holds a library. A normal
/// shard can contain synced files, so only its empty directories are pruned.
void cleanHeldLibraryMetadata(GroupSyncUpdate update, Directory root) {
  for (final name in update.removedLibraries) {
    if (name.isEmpty || name.startsWith('.') || name.contains('/') || name.contains(r'\')) continue;
    final folder = '${root.path}/$name';
    if (FileSystemEntity.typeSync(folder, followLinks: false) != FileSystemEntityType.directory ||
        File('$folder/cache-library.json').existsSync()) {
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
