// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show rootBundle;

/// Source of the pinned pronunciation manifest and its data files.
abstract interface class EspeakAssetSource {
  /// The bytes of a file of the data folder; [relativePath] is relative to the folder (for example "en_dict").
  Future<Uint8List> read(String relativePath);
}

/// Only the manifest ships in the app. Directions supplies the file downloader.
class FlutterEspeakAssets implements EspeakAssetSource {
  const FlutterEspeakAssets(this.download);

  final Future<List<int>> Function(String path) download;

  static const String prefix = 'packages/cache_voice/assets/espeak-ng-data';

  @override
  Future<Uint8List> read(String relativePath) async {
    if (relativePath == 'manifest.json') {
      return (await rootBundle.load('$prefix/manifest.json')).buffer.asUint8List();
    }
    return Uint8List.fromList(await download(relativePath));
  }
}

/// The data folder read from a directory on disk (tests, or a copy outside the bundle).
class DirectoryEspeakAssets implements EspeakAssetSource {
  const DirectoryEspeakAssets(this.dir);
  final String dir;

  @override
  Future<Uint8List> read(String relativePath) => File('$dir/$relativePath').readAsBytes();
}

/// espeak-ng reads a real directory. Reuse files that match the directions
/// manifest, verify replacements, and write the version marker after staging.
class EspeakDataInstaller {
  EspeakDataInstaller({required this.assets});

  final EspeakAssetSource assets;

  static const String folderName = 'espeak-ng-data';
  static const String _stagingVersion = '.staging-version';
  static const String markerName = '.cache-voice-data-version';

  Future<Map<String, dynamic>> _manifest() async =>
      jsonDecode(utf8.decode(await assets.read('manifest.json'))) as Map<String, dynamic>;

  bool _matches(File file, Map<String, dynamic> pin) =>
      file.existsSync() && file.lengthSync() == pin['size'] &&
      sha256.convert(file.readAsBytesSync()).toString() == pin['sha256'];

  /// Network bytes needed, including when an older app already unpacked some files.
  Future<({int total, int missing})> sizes(String supportDir) async {
    final manifest = await _manifest();
    var missing = 0;
    var total = 0;
    final stage = '$supportDir/$folderName.tmp';
    final staged = _versionMatches(stage, _stagingVersion, manifest['version'] as String);
    for (final pin in (manifest['files'] as List).cast<Map<String, dynamic>>()) {
      final file = File('$supportDir/$folderName/${pin['path']}');
      final bytes = pin['size'] as int;
      total += bytes;
      if (!_matches(file, pin) && !(staged && _matches(File('$stage/${pin['path']}'), pin))) {
        missing += bytes;
      }
    }
    return (total: total, missing: missing);
  }

  /// Makes sure `<supportDir>/espeak-ng-data` holds the current data and returns its path. [supportDir] must exist.
  /// [onCopy] is called when files had to be copied (for tests and logs).
  Future<String> ensureInstalled(String supportDir, {void Function()? onCopy, void Function()? beforeFetch}) async {
    final manifest = await _manifest();
    final version = manifest['version'] as String;
    final files = (manifest['files'] as List).cast<Map<String, dynamic>>();
    final target = '$supportDir/$folderName';

    if (_isCurrent(target, version, files)) return target;
    onCopy?.call();

    final stage = Directory('$supportDir/$folderName.tmp');
    final stagingMarker = File('${stage.path}/$_stagingVersion');
    if (!_versionMatches(stage.path, _stagingVersion, version)) {
      if (stage.existsSync()) stage.deleteSync(recursive: true);
      stage.createSync(recursive: true);
      stagingMarker.writeAsStringSync(version, flush: true);
    }
    for (final f in files) {
      final path = f['path'] as String;
      final existing = File('$target/$path');
      final file = File('${stage.path}/$path');
      if (_matches(file, f)) continue;
      file.parent.createSync(recursive: true);
      if (_matches(existing, f)) {
        await existing.copy(file.path);
        continue;
      }
      beforeFetch?.call();
      final bytes = await assets.read(path);
      if (bytes.length != f['size'] || sha256.convert(bytes).toString() != f['sha256']) {
        throw StateError('espeak-ng data file $path does not match the manifest');
      }
      file.writeAsBytesSync(bytes, flush: true);
    }
    File('${stage.path}/$markerName').writeAsStringSync(version, flush: true);

    final old = Directory(target);
    if (old.existsSync()) old.deleteSync(recursive: true);
    stage.renameSync(target);
    File('$target/$_stagingVersion').deleteSync();
    return target;
  }

  bool _versionMatches(String dir, String name, String version) {
    final marker = File('$dir/$name');
    return marker.existsSync() && marker.readAsStringSync() == version;
  }

  bool _isCurrent(String target, String version, List<Map<String, dynamic>> files) {
    if (!_versionMatches(target, markerName, version)) return false;
    for (final f in files) {
      final file = File('$target/${f['path']}');
      if (!_matches(file, f)) return false;
    }
    return true;
  }
}
