import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import '../../../packages/cache_search/lib/temporary_cleanup.dart';
import '../../../packages/cache_search/lib/temporary_file.dart';

void main() {
  test(
    'real cleanup FFI protects a Dart writer and reclaims its killed output',
    () async {
      final root = Directory.systemTemp.createTempSync('cache-cleanup-ffi-');
      final target = File('${root.path}/snapshot');
      target.writeAsStringSync('published');
      final child = await Process.start(Platform.resolvedExecutable, [
        '--packages=.dart_tool/package_config.json',
        'test/fixtures/temp_writer.dart',
        target.path,
      ]);
      try {
        expect(
          await child.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 15)),
          'ready',
        );
        expect(await recoverTemporaryFiles(root, delete: false), 0);
        expect(await recoverTemporaryFiles(root), 0);
        expect(
          File('${root.path}/.snapshot.cache-pending').readAsStringSync(),
          'interrupted output',
        );
        child.kill(ProcessSignal.sigkill);
        await child.exitCode;
        expect(await recoverTemporaryFiles(root, delete: false), 18);
        expect(
          File('${root.path}/.snapshot.cache-pending').existsSync(),
          isTrue,
        );
        expect(await recoverTemporaryFiles(root), 18);
        expect(target.readAsStringSync(), 'published');
        final external = TemporaryFile.tryAcquire(
          target,
          lockFile: TemporaryFile.externalLockFor(target),
        )!;
        try {
          external.file.writeAsStringSync('live external writer');
          expect(await recoverTemporaryFiles(root, delete: false), 0);
          expect(await recoverTemporaryFiles(root), 0);
          expect(external.file.readAsStringSync(), 'live external writer');
        } finally {
          external.close();
        }
      } finally {
        child.kill(ProcessSignal.sigkill);
        await child.exitCode;
        root.deleteSync(recursive: true);
      }
    },
    skip: Platform.environment['CACHE_TEMP_TEST_FFI'] != '1',
  );
}
