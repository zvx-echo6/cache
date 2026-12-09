import 'dart:convert';
import 'dart:io';

import 'package:cache_voice/cache_voice.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('cache_voice_model_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('the metadata is nine metadata_props entries (field 14) with the values sherpa-onnx reads', () {
    final b = sherpaMetadataBytes(joeConfig());
    expect(b.length, 160);
    // Decode: repeated 0x72 <len> { 0x0A <len> key 0x12 <len> value }
    final props = <String, String>{};
    var i = 0;
    while (i < b.length) {
      expect(b[i++], 0x72);
      final end = i + 1 + b[i];
      i++;
      expect(b[i++], 0x0A);
      final k = utf8.decode(b.sublist(i + 1, i + 1 + b[i]));
      i += 1 + b[i];
      expect(b[i++], 0x12);
      final v = utf8.decode(b.sublist(i + 1, i + 1 + b[i]));
      i += 1 + b[i];
      expect(i, end);
      props[k] = v;
    }
    expect(props, {
      'model_type': 'vits',
      'comment': 'piper',
      'language': 'English',
      'voice': 'en-us',
      'version': '1',
      'has_espeak': '1',
      'has_g2pw': '0',
      'n_speakers': '1',
      'sample_rate': '22050',
    });
  });

  test('prepareSherpaModel copies the model, appends the metadata and leaves no .part file', () async {
    final src = File('${tmp.path}/in.onnx')..writeAsBytesSync(List.generate(300000, (i) => i % 251));
    final want = sha256.convert(src.readAsBytesSync()).toString();
    final dest = '${tmp.path}/out.onnx';
    final n = await prepareSherpaModel(sourcePath: src.path, expectedSha256: want.toUpperCase(), destPath: dest, config: joeConfig());
    final out = File(dest).readAsBytesSync();
    expect(n, out.length);
    expect(out.sublist(0, 300000), src.readAsBytesSync());
    expect(out.sublist(300000), sherpaMetadataBytes(joeConfig()));
    expect(File('$dest.part').existsSync(), isFalse);
  });

  test('a wrong SHA-256 writes nothing', () async {
    final src = File('${tmp.path}/in.onnx')..writeAsBytesSync([1, 2, 3]);
    final dest = '${tmp.path}/out.onnx';
    await expectLater(
      prepareSherpaModel(sourcePath: src.path, expectedSha256: '0' * 64, destPath: dest, config: joeConfig()),
      throwsA(isA<ModelPrepException>()),
    );
    expect(File(dest).existsSync(), isFalse);
    expect(File('$dest.part').existsSync(), isFalse);
  });
}
