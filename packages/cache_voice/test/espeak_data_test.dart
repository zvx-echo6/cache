import 'dart:io';

import 'package:cache_voice/cache_voice.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('cache_voice_data_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  final installer = EspeakDataInstaller(assets: DirectoryEspeakAssets(packageAssets));

  test('copies the data once and leaves it alone afterwards', () async {
    var copies = 0;
    final dir = await installer.ensureInstalled(tmp.path, onCopy: () => copies++);
    expect(dir, '${tmp.path}/espeak-ng-data');
    for (final f in ['en_dict', 'phontab', 'phonindex', 'phondata', 'intonations', 'lang/gmw/en-US']) {
      expect(File('$dir/$f').existsSync(), isTrue, reason: f);
    }
    expect(await installer.ensureInstalled(tmp.path, onCopy: () => copies++), dir);
    expect(copies, 1);
  });

  test('a missing or damaged file, or an older version, is repaired by a new copy', () async {
    var copies = 0;
    final dir = await installer.ensureInstalled(tmp.path, onCopy: () => copies++);
    File('$dir/phondata').deleteSync();
    await installer.ensureInstalled(tmp.path, onCopy: () => copies++);
    expect(copies, 2);
    expect(File('$dir/phondata').existsSync(), isTrue);

    File('$dir/${EspeakDataInstaller.markerName}').writeAsStringSync('older');
    await installer.ensureInstalled(tmp.path, onCopy: () => copies++);
    expect(copies, 3);
    expect(Directory('${tmp.path}/espeak-ng-data.tmp').existsSync(), isFalse);
  });

  test('a paused directions download resumes from its last verified pronunciation file', () async {
    final all = await installer.sizes(tmp.path);
    var reads = 0;
    await expectLater(installer.ensureInstalled(tmp.path, beforeFetch: () {
      if (++reads == 2) throw StateError('paused');
    }), throwsStateError);
    final pending = await installer.sizes(tmp.path);
    expect(pending.missing, inExclusiveRange(0, all.total));
    var resumed = 0;
    await installer.ensureInstalled(tmp.path, beforeFetch: () => resumed++);
    expect(resumed, 5);
    expect((await installer.sizes(tmp.path)).missing, 0);
  });

  test('a stage left by a crash is cleared', () async {
    Directory('${tmp.path}/espeak-ng-data.tmp').createSync();
    File('${tmp.path}/espeak-ng-data.tmp/junk').writeAsStringSync('x');
    final dir = await installer.ensureInstalled(tmp.path);
    expect(File('$dir/junk').existsSync(), isFalse);
    expect(Directory('${tmp.path}/espeak-ng-data.tmp').existsSync(), isFalse);
  });

  test('the espeak-ng data of the package is under 5 MB', () {
    var total = 0;
    for (final e in Directory(packageAssets).listSync(recursive: true)) {
      if (e is File) total += e.lengthSync();
    }
    expect(total, lessThan(5 * 1024 * 1024));
  });
}
