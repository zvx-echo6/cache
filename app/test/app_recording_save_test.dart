@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache/platform/app_recording.dart';
import 'package:cache/platform/diagnostic_recording.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'recording_test_support.dart';
import '../../packages/cache_search/test/component_recording_fixture.dart'
    show ComponentWriter;

class _Picker extends FilePickerPlatform {
  int calls = 0;
  Uri? response;
  Object? error;
  Uint8List? bytes;
  Completer<Uri?>? gate;
  final entered = Completer<void>();
  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    Function(FilePickerStatus)? onFileSaving,
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) {
    calls++;
    expect(fileName, 'cache-technical-recording.json');
    expect(mimeType, 'application/json');
    this.bytes = Uint8List.fromList(bytes);
    if (!entered.isCompleted) entered.complete();
    if (error case final e?) throw e;
    return gate?.future ?? Future.value(response);
  }
}

Future<DiagnosticSnapshot> _snapshot() async {
  final recorder = DiagnosticRecorder(
    resource: DiagnosticResource(
      build: 68,
      platform: DiagnosticPlatform.android,
      stream: DiagnosticStream.application,
      generation: 1,
    ),
    limits: recordingPolicy().limits,
    writer: ComponentWriter(),
  )..start(coverage: {DiagnosticComponent.core: DiagnosticCoverage.recording});
  recorder
      .begin(DiagnosticOperation.coreCall)
      .end(DiagnosticOutcome.failed, reason: DiagnosticReason.coreIo);
  return recorder.stop(drainBudget: const Duration(milliseconds: 100));
}

void _exactFiles(Uint8List bytes, DiagnosticExportBundle bundle) {
  final envelope = jsonDecode(utf8.decode(bytes)) as Map;
  expect(envelope.keys, unorderedEquals(['format', 'version', 'files']));
  expect(envelope['format'], 'cache-technical-recording');
  expect(envelope['version'], 1);
  final expected = {
    'diagnostic-records.jsonl': bundle.recordsJsonl,
    'diagnostic-manifest.json': bundle.manifestJson,
    'diagnostic-summary.txt': bundle.summaryText,
  };
  final files = envelope['files'] as List;
  expect(files, hasLength(3));
  for (final f in files.cast<Map>()) {
    expect(f.keys, unorderedEquals(['name', 'content']));
    expect(expected, contains(f['name']));
    expect(
      utf8.encode(f['content'] as String),
      utf8.encode(expected.remove(f['name'])!),
    );
  }
  expect(expected, isEmpty);
}

void main() {
  late FilePickerPlatform previous;
  late _Picker picker;
  setUp(() {
    previous = FilePickerPlatform.instance;
    picker = _Picker();
    FilePickerPlatform.instance = picker;
  });
  tearDown(() => FilePickerPlatform.instance = previous);

  test(
    'versioned envelope roundtrips exactly three original UTF8 files',
    () async {
      final bundle = DiagnosticExportBundle.fromSnapshots([await _snapshot()]);
      final encoded = encodeDiagnosticSaveBundle(
        bundle,
        maxContentBytes: 1048576,
      );
      _exactFiles(encoded, bundle);
      expect(utf8.decode(encoded), isNot(contains('PRIVATE')));
      final dir = Directory.systemTemp.createTempSync(
        'recording-save-compare-',
      );
      try {
        final files = await prepareDiagnosticExportFiles(dir, bundle);
        final saved =
            (jsonDecode(utf8.decode(encoded)) as Map)['files'] as List;
        for (final file in files) {
          final name = file.uri.pathSegments.last;
          expect(
            await file.readAsBytes(),
            utf8.encode(
              (saved.cast<Map>().singleWhere(
                    (f) => f['name'] == name,
                  ))['content']
                  as String,
            ),
          );
        }
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'content and escaping overhead are bounded before picker invocation',
    () async {
      final snapshot = await _snapshot();
      final bundle = DiagnosticExportBundle.fromSnapshots([snapshot]);
      await expectLater(
        saveDiagnosticExport(bundle, maxContentBytes: 1),
        throwsA(isA<DiagnosticSaveCapacityException>()),
      );
      final large = DiagnosticExportBundle.fromSnapshots(
        List.filled(1000, snapshot),
      );
      final content =
          utf8.encode(large.recordsJsonl).length +
          utf8.encode(large.manifestJson).length +
          utf8.encode(large.summaryText).length;
      expect(
        () => encodeDiagnosticSaveBundle(large, maxContentBytes: content),
        throwsA(isA<DiagnosticSaveCapacityException>()),
      );
      expect(picker.calls, 0);
    },
  );

  for (final accepted in [true, false]) {
    test(
      'one system Save result ${accepted ? 'accepted' : 'cancelled'} without scratch',
      () async {
        picker.response = accepted ? Uri.parse('content://local/owned') : null;
        final bundle = DiagnosticExportBundle.fromSnapshots([
          await _snapshot(),
        ]);
        expect(
          await saveDiagnosticExport(bundle, maxContentBytes: 1048576),
          accepted,
        );
        expect(picker.calls, 1);
        _exactFiles(picker.bytes!, bundle);
      },
    );
  }

  test('helper propagates identical picker error without retry', () async {
    final error = StateError('PRIVATE destination');
    picker.error = error;
    final bundle = DiagnosticExportBundle.fromSnapshots([await _snapshot()]);
    await expectLater(
      saveDiagnosticExport(bundle, maxContentBytes: 1048576),
      throwsA(same(error)),
    );
    expect(picker.calls, 1);
  });

  for (final fails in [false, true]) {
    test(
      'controller ${fails ? 'save failure' : 'cancel'} releases busy lease and preserves spool',
      () async {
        final dir = Directory.systemTemp.createTempSync(
          'recording-save-owner-',
        );
        final c = createAppRecording(
          policy: recordingPolicy(),
          build: 68,
          platform: DiagnosticPlatform.android,
          supportPath: () async => dir.path,
          tempPath: () async => '${dir.path}/unused-temp',
        );
        try {
          await c.start();
          await c.stop();
          await recordingSettled();
          final before = (await c.export())!;
          if (fails) picker.error = StateError('PRIVATE_SAVE_ERROR/path');
          await c.save();
          expect(picker.calls, 1);
          expect(
            c.status.failure,
            fails ? AppRecordingFailure.saveFailed : AppRecordingFailure.none,
          );
          expect(c.canShare, isTrue);
          final after = (await c.export())!;
          expect(after.recordsJsonl, before.recordsJsonl);
          expect(after.manifestJson, before.manifestJson);
          expect(after.summaryText, isNot(contains('PRIVATE')));
          expect(Directory('${dir.path}/unused-temp').existsSync(), isFalse);
          expect(
            Directory('${dir.path}/technical-recordings').listSync(),
            hasLength(1),
          );
        } finally {
          c.dispose();
          await dir.delete(recursive: true);
        }
      },
    );
  }

  test(
    'pending Save fences concurrent actions until actual picker settlement',
    () async {
      final dir = Directory.systemTemp.createTempSync('recording-save-lease-');
      final c = createAppRecording(
        policy: recordingPolicy(),
        build: 68,
        platform: DiagnosticPlatform.android,
        supportPath: () async => dir.path,
      );
      picker.gate = Completer<Uri?>();
      try {
        await c.start();
        await c.stop();
        await recordingSettled();
        final sessions = c.status.sessions;
        final saving = c.save();
        await picker.entered.future;
        expect(c.canShare, isFalse);
        expect(c.canStart, isFalse);
        await c.start();
        await c.save();
        expect(await c.export(), isNull);
        expect(c.status.sessions, sessions);
        expect(picker.calls, 1);
        picker.gate!.complete(null);
        await saving;
        expect(c.canShare, isTrue);
        expect(c.canStart, isTrue);
      } finally {
        if (!picker.gate!.isCompleted) picker.gate!.complete(null);
        c.dispose();
        await dir.delete(recursive: true);
      }
    },
  );
}
