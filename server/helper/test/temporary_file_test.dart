import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import '../../../packages/cache_search/lib/temporary_file.dart';
import 'package:cache_files/temporary_cleanup.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('cache-temp-test-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test(
    'Storage dry run and cleanup share atomic PID checks and scratch leases',
    () async {
      final child = await Process.start('sh', ['-c', 'exit 0']);
      final dead = child.pid;
      await child.exitCode;
      final stranded = File('${dir.path}/.settings.json.pid-$dead-1-1.tmp')
        ..writeAsStringSync('dead');
      final live = File('${dir.path}/.settings.json.pid-$pid-1-1.tmp')
        ..writeAsStringSync('live');
      live.setLastModifiedSync(
        DateTime.now().subtract(const Duration(days: 2)),
      );
      final scratch = await TemporaryDirectory.create(dir, 'pdfindex');
      File('${scratch.directory.path}/input').writeAsStringSync('leased');
      final abandoned = Directory('${dir.path}/template-abandoned')
        ..createSync();
      File('${abandoned.path}/.lease.cache-write-lock').writeAsStringSync('');
      File('${abandoned.path}/copy').writeAsStringSync('stranded');
      File('${dir.path}/keep.part').writeAsStringSync('resumable');
      final ordinary = Directory('${dir.path}/support/template-catalogue')
        ..createSync(recursive: true);
      final nested = File('${ordinary.path}/.state.json.pid-$dead-1-1.tmp')
        ..writeAsStringSync('dead');
      expect(
        recoverDartTemps(
          dir,
          delete: false,
          scratchPrefixes: const ['pdfindex', 'template'],
        ),
        16,
      );
      expect(stranded.existsSync() && abandoned.existsSync(), isTrue);
      expect(
        recoverDartTemps(dir, scratchPrefixes: const ['pdfindex', 'template']),
        16,
      );
      expect(stranded.existsSync() || abandoned.existsSync(), isFalse);
      expect(nested.existsSync(), isFalse);
      expect(ordinary.existsSync(), isTrue);
      expect(
        live.existsSync() &&
            scratch.directory.existsSync() &&
            File('${dir.path}/keep.part').existsSync(),
        isTrue,
      );
      await scratch.close();
    },
    skip: Platform.isWindows,
  );

  test(
    'a live writer in another process is protected and a killed one is recovered',
    () async {
      final target = File('${dir.path}/snapshot');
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
        expect(TemporaryFile.tryAcquire(target), isNull);
        expect(
          File('${dir.path}/.snapshot.cache-pending').readAsStringSync(),
          'interrupted output',
        );
      } finally {
        child.kill(ProcessSignal.sigkill);
        await child.exitCode;
      }
      final writer = TemporaryFile.acquireSync(target);
      try {
        expect(writer.file.existsSync(), isFalse);
        expect(target.readAsStringSync(), 'published');
      } finally {
        writer.close();
      }
    },
    skip: Platform.isWindows,
  );

  test('overlapping writers in the same process are also excluded', () {
    final target = File('${dir.path}/metadata');
    final writer = TemporaryFile.acquireSync(target);
    try {
      expect(TemporaryFile.tryAcquire(target), isNull);
    } finally {
      writer.close();
    }
  });

  test('an external lock preserves an exclusively data-owned folder', () async {
    final target = File('${dir.path}/manifest.json');
    final lock = TemporaryFile.externalLockFor(target);
    final writer = await TemporaryFile.acquire(target, lockFile: lock);
    final waiting = TemporaryFile.acquire(target, lockFile: lock);
    expect(TemporaryFile.tryAcquire(target, lockFile: lock), isNull);
    writer.close();
    final next = await waiting;
    next.file.writeAsStringSync('complete');
    next.file.renameSync(target.path);
    next.close();
    expect(dir.listSync().map((entry) => entry.path), [target.path]);
  });

  test(
    'old random temps are collected but recent and unrelated files stay',
    () {
      final target = File('${dir.path}/settings.json');
      final stale = File('${dir.path}/.settings.json.123-1.tmp')
        ..writeAsStringSync('partial');
      stale.setLastModifiedSync(
        DateTime.now().subtract(const Duration(hours: 1)),
      );
      final recent = File('${dir.path}/.settings.json.456-2.tmp')
        ..writeAsStringSync('active');
      final other = File('${dir.path}/.other.json.123.tmp')
        ..writeAsStringSync('keep');
      final writer = TemporaryFile.acquireSync(target);
      try {
        writer.recoverLegacy('.settings.json.', '.tmp');
        expect(stale.existsSync(), isFalse);
        expect(recent.existsSync(), isTrue);
        expect(other.existsSync(), isTrue);
      } finally {
        writer.close();
      }
    },
  );

  test(
    'scratch recovery leaves an active owner and reclaims a released crashed folder',
    () async {
      final owner = await TemporaryDirectory.create(dir, 'pdfindex');
      final active = await TemporaryDirectory.create(dir, 'pdfindex');
      expect(owner.directory.existsSync(), isTrue);
      await active.close();
      // A legacy scratch folder, older than its compatibility grace period.
      final stale = Directory('${dir.path}/pdfindex-old')..createSync();
      File('${stale.path}/large.pdf').writeAsStringSync('left behind');
      stale.statSync();
      // New-format interrupted scratch is recoverable immediately after its
      // lease is released; no completed output belongs inside this folder.
      final lease = TemporaryFile.tryAcquire(
        File('${stale.path}/lease'),
        lockFile: File('${stale.path}/.lease.cache-write-lock'),
      )!;
      lease.close();
      final next = await TemporaryDirectory.create(dir, 'pdfindex');
      expect(stale.existsSync(), isFalse);
      expect(owner.directory.existsSync(), isTrue);
      await owner.close();
      await next.close();
      expect(dir.listSync(), isEmpty);
    },
  );

  test(
    'closing parent scratch preserves a child reader until its lease ends',
    () async {
      final owner = await TemporaryDirectory.create(dir, 'pdf-text-');
      final child = TemporaryFile.tryAcquire(
        File('${owner.directory.path}/lease'),
        lockFile: File('${owner.directory.path}/.lease.cache-write-lock'),
        shared: true,
        manageTemporary: false,
      )!;
      await owner.close();
      expect(owner.directory.existsSync(), isTrue);
      final next = await TemporaryDirectory.create(dir, 'pdf-text-');
      expect(owner.directory.existsSync(), isTrue);
      child.close();
      final recovered = await TemporaryDirectory.create(dir, 'pdf-text-');
      expect(owner.directory.existsSync(), isFalse);
      await next.close();
      await recovered.close();
      expect(dir.listSync(), isEmpty);
    },
  );
}
