import 'dart:convert';
import 'dart:io';

import 'package:cache/nav/voice/voice_catalogue.dart';
import 'package:cache_voice/prepare.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Joe is the only voice and is pinned to the files checked: size and SHA-256 of all three, at one Hugging Face commit', () {
    expect(kVoiceCatalogue.map((v) => v.id), ['en_US-joe-medium']);
    expect(kDefaultVoice, same(kJoeVoice));
    expect(voiceEntry('en_US-joe-medium'), same(kJoeVoice));
    expect(voiceEntry('nobody'), isNull);
    expect((kJoeVoice.model.size, kJoeVoice.model.sha256),
        (63221984, 'abf4b998e34045cbd00eaf050de2de620f81ded6eb8b85a24b022a1c2b3f08d2'));
    expect((kJoeVoice.config.size, kJoeVoice.config.sha256),
        (6284, '9b91a652090ffa8a49e36569afa9acc8ead2b3a22a950e8e6ca11914f3e85d56'));
    expect((kJoeVoice.card.size, kJoeVoice.card.sha256),
        (423, '4b319248135916e8f5433ce7a9fe5271026b05cb598bab05807b22cb17fd129b'));
    expect(kJoeVoice.totalBytes, 63221984 + 6284 + 423);
    for (final f in kJoeVoice.files) {
      final u = Uri.parse(f.url);
      expect(u.scheme, 'https');
      expect(u.host, 'huggingface.co');
      expect(u.path, startsWith('/rhasspy/piper-voices/resolve/3aa81dc90fa03bbac332095ba85e1f705d495d13/en/en_US/joe/medium/'));
      expect(u.pathSegments.last, f.name);
      expect(f.sha256, matches(RegExp(r'^[0-9a-f]{64}$')));
    }
    expect(kJoeVoice.licence, 'CC0-1.0');
    expect(kJoeVoice.credit, allOf(contains('CC0'), contains('Piper'), contains('huggingface.co/rhasspy/piper-voices')));
  });

  test('the catalogue has unique ids and folder-safe names', () {
    final ids = kVoiceCatalogue.map((v) => v.id).toList();
    expect(ids.toSet().length, ids.length);
    for (final v in kVoiceCatalogue) {
      expect(v.id, matches(RegExp(r'^[A-Za-z0-9_.-]+$')));
      expect(v.files.map((f) => f.name).toSet().length, 3);
    }
  });

  test("Joe's settings are the voice's own defaults from its .onnx.json (the file the catalogue pins)", () {
    final file = File('../packages/cache_voice/test/fixtures/en_US-joe-medium.onnx.json');
    final bytes = file.readAsBytesSync();
    expect(bytes.length, kJoeVoice.config.size);
    expect(sha256.convert(bytes).toString(), kJoeVoice.config.sha256);
    final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final inf = json['inference'] as Map<String, dynamic>;
    expect(kJoeVoice.noiseScale, (inf['noise_scale'] as num).toDouble());
    expect(kJoeVoice.noiseScaleW, (inf['noise_w'] as num).toDouble());
    expect(kJoeVoice.lengthScale, (inf['length_scale'] as num).toDouble());
    expect(kJoeVoice.espeakVoice, (json['espeak'] as Map)['voice']);
    expect(kJoeVoice.sampleRate, (json['audio'] as Map)['sample_rate']);
    final config = PiperVoiceConfig.fromJson(json);
    expect((config.espeakVoice, config.sampleRate), ('en-us', 22050));
    // The catalogue's numbers are the ones the task fixed: noise 0.5, noise_w 0.333, length 1.
    expect((kJoeVoice.noiseScale, kJoeVoice.noiseScaleW, kJoeVoice.lengthScale), (0.5, 0.333, 1.0));
  });
}
