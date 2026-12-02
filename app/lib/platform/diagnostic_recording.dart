import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache_search/diagnostics.dart';
import 'package:flutter/widgets.dart';
import 'package:file_picker/file_picker.dart';
import 'package:share_plus/share_plus.dart';

import '../files.dart' as files;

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
  final scratch = await directory.createTemp('diagnostic-export-');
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
    if (await scratch.exists()) {
      await scratch.delete(recursive: true);
    }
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

/// A versioned transport envelope for the existing three schema-only files.
/// File contents stay verbatim UTF-8 strings; no app logs or filesystem walk.
class DiagnosticSaveCapacityException implements Exception {
  const DiagnosticSaveCapacityException();
}

Uint8List encodeDiagnosticSaveBundle(
  DiagnosticExportBundle bundle, {
  required int maxContentBytes,
}) {
  if (maxContentBytes <= 0) throw const DiagnosticSaveCapacityException();
  final contents = [
    bundle.recordsJsonl,
    bundle.manifestJson,
    bundle.summaryText,
  ];
  var contentBytes = 0;
  for (final content in contents) {
    contentBytes += utf8.encode(content).length;
    if (contentBytes > maxContentBytes) {
      throw const DiagnosticSaveCapacityException();
    }
  }
  // Escaping overhead is explicitly capped; never truncate an export to fit.
  final output = _DiagnosticSaveSink(maxContentBytes + 65536);
  final encoder = JsonUtf8Encoder().startChunkedConversion(output);
  encoder.add({
    'format': 'cache-technical-recording',
    'version': 1,
    'files': [
      {'name': 'diagnostic-records.jsonl', 'content': contents[0]},
      {'name': 'diagnostic-manifest.json', 'content': contents[1]},
      {'name': 'diagnostic-summary.txt', 'content': contents[2]},
    ],
  });
  encoder.close();
  return output.bytes.takeBytes();
}

class _DiagnosticSaveSink implements Sink<List<int>> {
  _DiagnosticSaveSink(this.limit);
  final int limit;
  final bytes = BytesBuilder(copy: false);
  @override
  void add(List<int> data) {
    if (bytes.length + data.length > limit) {
      throw const DiagnosticSaveCapacityException();
    }
    bytes.add(data);
  }

  @override
  void close() {}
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
