import 'dart:convert';
import 'dart:io';
import 'package:cache_voice/cache_voice.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support.dart';

/// Batch runner: VOICE_NAMES_INPUT is the extractor JSONL; VOICE_NAMES_OUTPUT receives word/phrase -> Joe phones.
void main() {
  test('Idaho Joe baseline batch', () {
    final input = Platform.environment['VOICE_NAMES_INPUT'];
    final output = Platform.environment['VOICE_NAMES_OUTPUT'];
    if (input == null || output == null) return;
    final names = <String>{};
    for (final line in File(input).readAsLinesSync()) {
      final row = jsonDecode(line) as Map<String, dynamic>;
      final label = (row['label'] as String).trim();
      if (label.contains(RegExp(r'\s'))) names.add(label);
      for (final word in label.split(RegExp(r'\s+'))) {
        if (word.isNotEmpty) names.add(word);
      }
    }
    final joe = PiperPhonemizer(joeConfig(), NativeEspeak(packageAssets, bindings: CacheVoiceBindings.open(linuxLibrary())));
    final sorted = names.toList()..sort();
    final records = <String, dynamic>{};
    for (final text in sorted) {
      final missing = <String>[];
      final phones = joe.sentences(text, onMissing: missing.add).map((s) => s.phonemes).toList();
      records[text] = {'phones': phones, 'missing': missing};
    }
    File(output).writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(records)}\n');
  });
}
