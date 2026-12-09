// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'piper_voice_config.dart';

class ModelPrepException implements Exception {
  ModelPrepException(this.message);
  final String message;
  @override
  String toString() => 'ModelPrepException: $message';
}

/// The bytes sherpa-onnx reads as the model's metadata: ONNX `ModelProto.metadata_props` (field 14), one entry per key, each a
/// `StringStringEntryProto` with key (field 1) and value (field 2). Appended to the end of a serialized ONNX model, protobuf
/// merges them into the model (repeated fields concatenate).
List<int> sherpaMetadataBytes(PiperVoiceConfig config) {
  final props = <String, String>{
    'model_type': 'vits',
    'comment': 'piper',
    'language': 'English',
    'voice': config.espeakVoice,
    'version': '1',
    'has_espeak': '1',
    'has_g2pw': '0',
    'n_speakers': '${config.numSpeakers}',
    'sample_rate': '${config.sampleRate}',
  };
  final out = <int>[];
  props.forEach((k, v) {
    final entry = [..._lengthField(0x0A, utf8.encode(k)), ..._lengthField(0x12, utf8.encode(v))];
    out.addAll(_lengthField(0x72, entry)); // field 14, wire type 2: (14 << 3) | 2
  });
  return out;
}

List<int> _lengthField(int tag, List<int> payload) => [tag, ..._varint(payload.length), ...payload];

List<int> _varint(int n) {
  final o = <int>[];
  while (n > 0x7f) {
    o.add((n & 0x7f) | 0x80);
    n >>= 7;
  }
  o.add(n);
  return o;
}

/// Writes the model sherpa-onnx loads: a copy of the voice's original `.onnx` at [sourcePath] with [sherpaMetadataBytes] appended.
///
/// The source is checked against [expectedSha256] (hex): nothing is left at [destPath] unless the bytes match. The copy
/// streams (a chunk at a time, the hash is taken on the way through), so the 63 MB model is never held in memory. It goes to
/// `<destPath>.part` and is renamed when complete, so a crash cannot leave a half-written model.
/// Returns the number of bytes written. Throws [ModelPrepException] on a hash mismatch.
Future<int> prepareSherpaModel({
  required String sourcePath,
  required String expectedSha256,
  required String destPath,
  required PiperVoiceConfig config,
}) async {
  if (File(sourcePath).absolute.path == File(destPath).absolute.path) {
    throw ArgumentError('the destination must not be the source');
  }
  final tmp = File('$destPath.part');
  if (tmp.existsSync()) tmp.deleteSync();
  final sink = tmp.openWrite();
  var written = 0;
  try {
    final digestOut = _DigestCapture();
    final hasher = sha256.startChunkedConversion(digestOut);
    await sink.addStream(File(sourcePath).openRead().map((chunk) {
      hasher.add(chunk);
      written += chunk.length;
      return chunk;
    }));
    hasher.close();
    final got = digestOut.digest.toString();
    if (got != expectedSha256.toLowerCase()) {
      throw ModelPrepException('the model at $sourcePath has SHA-256 $got, expected ${expectedSha256.toLowerCase()}');
    }
    final meta = sherpaMetadataBytes(config);
    sink.add(meta);
    written += meta.length;
    await sink.flush();
    await sink.close();
  } catch (_) {
    try {
      await sink.close();
    } catch (_) {}
    if (tmp.existsSync()) tmp.deleteSync();
    rethrow;
  }
  tmp.renameSync(destPath);
  return written;
}

class _DigestCapture implements Sink<Digest> {
  late Digest digest;
  @override
  void add(Digest data) => digest = data;
  @override
  void close() {}
}
