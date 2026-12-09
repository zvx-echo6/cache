// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show rootBundle;

/// Where the espeak-ng data files come from (the package's Flutter assets in an app).
abstract interface class EspeakAssetSource {
  /// The bytes of a file of the data folder; [relativePath] is relative to the folder (for example "en_dict").
  Future<Uint8List> read(String relativePath);
}

/// The package's assets, through the app's asset bundle.
class FlutterEspeakAssets implements EspeakAssetSource {
  const FlutterEspeakAssets();

  static const String prefix = 'packages/cache_voice/assets/espeak-ng-data';

  @override
  Future<Uint8List> read(String relativePath) async => (await rootBundle.load('$prefix/$relativePath')).buffer.asUint8List();
}

/// The data folder read from a directory on disk (tests, or a copy outside the bundle).
class DirectoryEspeakAssets implements EspeakAssetSource {
  const DirectoryEspeakAssets(this.dir);
  final String dir;

  @override
  Future<Uint8List> read(String relativePath) => File('$dir/$relativePath').readAsBytes();
}

/// espeak-ng reads its data with ordinary file calls, so it needs a real folder, not Flutter assets. This copies the assets
/// into a folder under the app's support directory and tells where it is.
///
/// Idempotent and versioned: manifest.json (made by scripts/build-espeak-data.sh) carries a version that changes with any byte of
/// the data. A folder that has the same version marker and every file at its listed size is left alone (nothing is read but
/// the manifest). Otherwise the whole folder is rebuilt in a staging folder, each file checked against its SHA-256, and
/// swapped in, so a crash cannot leave a half-copied folder that looks complete (the marker is written last).
class EspeakDataInstaller {
  EspeakDataInstaller({EspeakAssetSource? assets}) : assets = assets ?? const FlutterEspeakAssets();

  final EspeakAssetSource assets;

  static const String folderName = 'espeak-ng-data';
  static const String markerName = '.cache-voice-data-version';

  /// Makes sure `<supportDir>/espeak-ng-data` holds the current data and returns its path. [supportDir] must exist.
  /// [onCopy] is called when files had to be copied (for tests and logs).
  Future<String> ensureInstalled(String supportDir, {void Function()? onCopy}) async {
    final manifest = jsonDecode(utf8.decode(await assets.read('manifest.json'))) as Map<String, dynamic>;
    final version = manifest['version'] as String;
    final files = (manifest['files'] as List).cast<Map<String, dynamic>>();
    final target = '$supportDir/$folderName';

    if (_isCurrent(target, version, files)) return target;
    onCopy?.call();

    final stage = Directory('$supportDir/$folderName.tmp');
    if (stage.existsSync()) stage.deleteSync(recursive: true);
    stage.createSync(recursive: true);
    for (final f in files) {
      final path = f['path'] as String;
      final bytes = await assets.read(path);
      if (bytes.length != f['size'] || sha256.convert(bytes).toString() != f['sha256']) {
        stage.deleteSync(recursive: true);
        throw StateError('espeak-ng data file $path does not match the manifest');
      }
      final file = File('${stage.path}/$path');
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync(bytes, flush: true);
    }
    File('${stage.path}/$markerName').writeAsStringSync(version, flush: true);

    final old = Directory(target);
    if (old.existsSync()) old.deleteSync(recursive: true);
    stage.renameSync(target);
    return target;
  }

  bool _isCurrent(String target, String version, List<Map<String, dynamic>> files) {
    final marker = File('$target/$markerName');
    if (!marker.existsSync() || marker.readAsStringSync() != version) return false;
    for (final f in files) {
      final file = File('$target/${f['path']}');
      if (!file.existsSync() || file.lengthSync() != f['size']) return false;
    }
    return true;
  }
}
