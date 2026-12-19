import 'dart:convert';
import 'dart:io';

/// Reads only whether the engine has stored memberships while it is stopped.
/// A missing file is an empty store. An unreadable store leaves presence unknown.
Future<bool?> storedGroupPresence(Directory syncDir) async {
  final file = File('${syncDir.path}/groups.json');
  try {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.file) return null;
    final saved = jsonDecode(await file.readAsString());
    if (saved is! Map) return null;
    final groups = saved['groups'];
    return groups is List ? groups.isNotEmpty : null;
  } on FileSystemException {
    return null;
  } on FormatException {
    return null;
  }
}
