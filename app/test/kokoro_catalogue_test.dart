import 'package:cache/nav/voice/voice_catalogue.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Kokoro 82M is pinned to the files checked: size and SHA-256 of every file, at one Hugging Face commit of the sherpa-onnx export', () {
    final k = kKokoroVoice;
    expect((k.model.name, k.model.size, k.model.sha256), ('model.onnx', 325560556, 'b40f62b166ac8164b0627ef48a0b358eda0985e272fb03ef5252e7206305da11'));
    expect((k.voices.name, k.voices.size, k.voices.sha256), ('voices.bin', 28200960, '1c5a5b983d3d50d8586d437a51f3faa2da7919ce76a013c081e65671a3447c29'));
    expect((k.tokens.name, k.tokens.size, k.tokens.sha256), ('tokens.txt', 687, '6ebb6bb288f20f3ae8d004d3c2ca27697da27c037d75e81a60e2a6a663f95425'));
    expect((k.lexicon.name, k.lexicon.size, k.lexicon.sha256), ('lexicon-us-en.txt', 5956885, '7daaab53a181be9885b853a8582bf1838186317e5dadacbcef9c426d6fa0da14'));
    expect((k.licenceFile.name, k.licenceFile.size, k.licenceFile.sha256), ('LICENSE', 11358, 'cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30'));
    expect(k.totalBytes, 325560556 + 28200960 + 687 + 5956885 + 11358);
    expect(k.files.map((f) => f.name).toSet().length, 5);
    for (final f in k.files) {
      final u = Uri.parse(f.url);
      expect(u.scheme, 'https');
      expect(u.host, 'huggingface.co');
      expect(u.path, '/csukuangfj/kokoro-multi-lang-v1_0/resolve/8da34122463e59320677a45b8b86ff182ba07c82/${f.name}');
      expect(f.sha256, matches(RegExp(r'^[0-9a-f]{64}$')));
    }
    expect((k.speakerId, k.sampleRate, k.licence), (3, 24000, 'Apache-2.0'));
    expect(k.credit, allOf(contains('Apache-2.0'), contains('Kokoro'), contains('csukuangfj/kokoro-multi-lang-v1_0')));
    expect(k.id, matches(RegExp(r'^[A-Za-z0-9_.-]+$')));
    expect(k.id, isNot(kJoeVoice.id));
  });

  test('Joe is still the only voice of the Joe catalogue: Kokoro has its own entry and Joe stays the backup', () {
    expect(kVoiceCatalogue.map((v) => v.id), ['en_US-joe-medium']);
    expect(kDefaultVoice, same(kJoeVoice));
  });
}
