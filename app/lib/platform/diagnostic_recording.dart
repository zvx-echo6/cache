import 'dart:io';

import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/diagnostic_save.dart';
import 'package:cache_search/temporary_file.dart';
import 'package:flutter/widgets.dart';
import 'package:file_picker/file_picker.dart';
import 'package:share_plus/share_plus.dart';

import '../files.dart' as files;

export 'package:cache_search/diagnostic_save.dart';

/// No live activation or module hooks: the app owner supplies the recorder and limits.
class AppDiagnosticRecording {
  AppDiagnosticRecording({required this.recorder});
  final DiagnosticRecorder recorder;
  void start({
    required Map<DiagnosticComponent, DiagnosticCoverage> coverage,
  }) => recorder.start(coverage: coverage);
  Future<DiagnosticExportBundle> stop({required Duration drainBudget}) async =>
      DiagnosticExportBundle.fromSnapshots([
        await recorder.stop(drainBudget: drainBudget),
      ]);
  Future<DiagnosticExportBundle> export({
    required Duration drainBudget,
  }) async => DiagnosticExportBundle.fromSnapshots([
    await recorder.exportSnapshot(drainBudget: drainBudget),
  ]);
}

/// Three schema-only files in one existing share invocation. Caller supplies the
/// scratch parent; only this function's newly-created child is removed afterward.
Future<void> sharePreparedDiagnosticExport(
  BuildContext context,
  DiagnosticExportBundle bundle, {
  required Directory directory,
}) async {
  if (!context.mounted) return;
  await directory.create(recursive: true);
  final owner = await TemporaryDirectory.create(directory, 'diagnostic-export-');
  final scratch = owner.directory;
  try {
    final prepared = await prepareDiagnosticExportFiles(scratch, bundle);
    if (!context.mounted) return;
    final render = context.findRenderObject();
    if (render is! RenderBox || !render.hasSize || render.size.isEmpty) {
      throw StateError('Share anchor unavailable');
    }
    final origin = render.localToGlobal(Offset.zero) & render.size;
    if (!origin.isFinite || origin.isEmpty) {
      throw StateError('Share anchor unavailable');
    }
    await SharePlus.instance.share(
      ShareParams(
        files: [
          for (final f in prepared)
            XFile(
              f.path,
              mimeType: f.path.endsWith('.txt')
                  ? 'text/plain'
                  : 'application/json',
            ),
        ],
        subject: 'Cache technical recording',
        sharePositionOrigin: origin,
      ),
    );
  } finally {
    await owner.close();
  }
}

/// Uses existing atomic file utilities; never includes raw AppLog files.
Future<List<File>> prepareDiagnosticExportFiles(
  Directory directory,
  DiagnosticExportBundle bundle,
) async {
  await directory.create(recursive: true);
  final records = File('${directory.path}/diagnostic-records.jsonl');
  final manifest = File('${directory.path}/diagnostic-manifest.json');
  final summary = File('${directory.path}/diagnostic-summary.txt');
  await files.writeStringAtomic(records, bundle.recordsJsonl);
  await files.writeStringAtomic(manifest, bundle.manifestJson);
  await files.writeStringAtomic(summary, bundle.summaryText);
  return [records, manifest, summary];
}

/// One system Save dialog; cancellation is a normal false result. No scratch
/// file, temporary provider, or destination-path assumption is required.
Future<bool> saveDiagnosticExport(
  DiagnosticExportBundle bundle, {
  required int maxContentBytes,
}) async {
  final bytes = encodeDiagnosticSaveBundle(
    bundle,
    maxContentBytes: maxContentBytes,
  );
  return await FilePicker.saveFile(
        fileName: 'cache-technical-recording.json',
        bytes: bytes,
        mimeType: 'application/json',
      ) !=
      null;
}
