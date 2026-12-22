@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:cache/platform/app_recording.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'recording_test_support.dart';

void main() {
  const channel = MethodChannel('dev.fluttercommunity.plus/share');
  testWidgets(
    'typed share supplies nonempty iPad anchor and cleans one scratch on failure',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('recording-share-');
      final c = createAppRecording(
        policy: recordingPolicy(),
        build: 65,
        platform: DiagnosticPlatform.ios,
        supportPath: () async => directory.path,
        tempPath: () async => '${directory.path}/tmp',
      );
      late BuildContext context;
      await tester.pumpWidget(
        Builder(
          builder: (c) {
            context = c;
            return const SizedBox.expand();
          },
        ),
      );
      var invokes = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        invokes++;
        final args = call.arguments as Map;
        expect(args['originWidth'], greaterThan(0));
        expect(args['originHeight'], greaterThan(0));
        final paths = (args['paths'] as List).cast<String>();
        expect(paths, hasLength(3));
        for (final path in paths) {
          expect(File(path).existsSync(), isTrue);
        }
        throw PlatformException(code: 'fixture');
      });
      try {
        await tester.runAsync(() async {
          await c.start();
          await c.stop();
          await recordingSettled();
          expect(await c.export(), isNotNull, reason: c.status.failure.name);
          await c.share(context);
          expect(invokes, 1);
          expect(c.status.failure, AppRecordingFailure.shareFailed);
          expect(
            Directory(
              '${directory.path}/tmp/technical-recording-share',
            ).existsSync(),
            isFalse,
          );
          expect(
            Directory('${directory.path}/technical-recordings').listSync(),
            hasLength(1),
          );
        });
      } finally {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
        c.dispose();
        await tester.runAsync(() => directory.delete(recursive: true));
      }
    },
  );
  testWidgets(
    'unmounted delayed share never invokes platform and leaves no scratch',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'recording-unmounted-',
      );
      late Completer<void> requested;
      late Completer<String> path;
      GatedRecordingWriter? writer;
      final c = createAppRecording(
        policy: recordingPolicy(),
        build: 65,
        platform: DiagnosticPlatform.ios,
        supportPath: () async => directory.path,
        writerFactory: (path, limits) {
          final recordingWriter = GatedRecordingWriter(path, limits)..gate.complete();
          writer = recordingWriter;
          return recordingWriter;
        },
        tempPath: () {
          requested.complete();
          return path.future;
        },
      );
      late BuildContext context;
      await tester.pumpWidget(
        Builder(
          builder: (c) {
            context = c;
            return const SizedBox.expand();
          },
        ),
      );
      var invokes = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        _,
      ) async {
        invokes++;
        return null;
      });
      late Future<void> sharing;
      try {
        await tester.runAsync(() async {
          requested = Completer<void>();
          path = Completer<String>();
          await c.start();
          await c.stop();
          await recordingSettled();
          expect(await c.export(), isNotNull, reason: c.status.failure.name);
          sharing = c.share(context);
          final outcome = await Future.any([
            requested.future.then((_) => 'entered'),
            sharing.then(
              (_) =>
                  'returned ${c.status.failure.name}, mounted ${context.mounted}',
            ),
          ]).timeout(const Duration(seconds: 1));
          expect(outcome, 'entered');
        });
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() async {
          path.complete('${directory.path}/tmp');
          await sharing;
          expect(invokes, 0);
          expect(Directory('${directory.path}/tmp').existsSync(), isFalse);
        });
      } finally {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
        c.dispose();
        await tester.runAsync(() async {
          // A bounded stop can return while the last disk write still owns the session.
          await writer?.closed.future;
          await directory.delete(recursive: true);
        });
      }
    },
  );
  testWidgets(
    'a share holds session protection and refuses overlapping scratch/start',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'recording-sharing-',
      );
      final c = createAppRecording(
        policy: recordingPolicy(),
        build: 65,
        platform: DiagnosticPlatform.ios,
        supportPath: () async => directory.path,
        tempPath: () async => '${directory.path}/tmp',
      );
      late BuildContext context;
      await tester.pumpWidget(
        Builder(
          builder: (c) {
            context = c;
            return const SizedBox.expand();
          },
        ),
      );
      late Completer<void> entered, release;
      var invokes = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        _,
      ) async {
        invokes++;
        entered.complete();
        await release.future;
        return null;
      });
      try {
        await tester.runAsync(() async {
          entered = Completer<void>();
          release = Completer<void>();
          await c.start();
          await c.stop();
          await recordingSettled();
          expect(await c.export(), isNotNull, reason: c.status.failure.name);
          final before = Directory(
            '${directory.path}/technical-recordings',
          ).listSync().map((d) => d.path).toSet();
          final sharing = c.share(context);
          final outcome = await Future.any([
            entered.future.then((_) => 'entered'),
            sharing.then(
              (_) =>
                  'returned ${c.status.failure.name}, mounted ${context.mounted}',
            ),
          ]).timeout(const Duration(seconds: 1));
          expect(outcome, 'entered');
          expect(c.canStart || c.canShare, isFalse);
          await c.start();
          await c.share(context);
          expect(invokes, 1);
          expect(
            Directory(
              '${directory.path}/technical-recordings',
            ).listSync().map((d) => d.path).toSet(),
            before,
          );
          expect(
            Directory(
              '${directory.path}/tmp/technical-recording-share',
            ).listSync(),
            hasLength(1),
          );
          release.complete();
          await sharing;
          expect(
            Directory(
              '${directory.path}/tmp/technical-recording-share',
            ).existsSync(),
            isFalse,
          );
        });
      } finally {
        if (!release.isCompleted) release.complete();
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
        c.dispose();
        await tester.runAsync(() => directory.delete(recursive: true));
      }
    },
  );
}
