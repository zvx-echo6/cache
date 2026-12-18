import 'dart:io';

import '../app_fs.dart';
import '../app_state.dart';
import '../search/indexes_dir.dart';
import '../sources/libraries_state.dart';
import '../sources/sources_state.dart';
import '../video/video_state.dart';

/// The phone readers may still be starting when the sync engine opens.
/// Their defaults resolve from the same platform files and support roots.
Future<Map<String, String>> phoneGroupInventoryRoots({
  required SourcesState sources,
  required LibrariesState libraries,
  required AppState app,
  required VideoState video,
}) async {
  final files = await appFilesPath();
  final support = await appSupportPath();
  final roots = {
    'library': sources.zimsDir?.path ?? '$files/zims',
    'libraries': libraries.dir?.path ?? '$files/libraries',
    'models': app.modelsDir?.path ?? '$files/models',
    'videos': video.dir?.path ?? '$files/videos',
    'maps': sources.layersSection['dir'] as String? ?? '$support/layers',
    'regions': '$support/regions',
    'indexes': '$support/$kIndexesDirName',
  };
  return {for (final entry in roots.entries) entry.key: Directory(entry.value).absolute.path};
}
