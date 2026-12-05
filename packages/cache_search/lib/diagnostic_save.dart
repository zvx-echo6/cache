import 'dart:convert';
import 'dart:typed_data';

import 'diagnostics.dart';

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
