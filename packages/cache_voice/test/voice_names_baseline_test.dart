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
    String key(String value) => value
        .replaceAll(RegExp('[’‘ʼ＇]'), "'")
        .toLowerCase()
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ');
    final words = <String, String>{};
    final phrases = <String, String>{};
    final wordContexts = <String, Set<String>>{};
    final phraseContexts = <String, Set<String>>{};
    for (final line in File(input).readAsLinesSync()) {
      final row = jsonDecode(line) as Map<String, dynamic>;
      final label = (row['label'] as String).trim();
      final phraseKey = row['label_key'] as String;
      if (label.contains(RegExp(r'\s'))) {
        phrases.putIfAbsent(phraseKey, () => label);
        phraseContexts.putIfAbsent(phraseKey, () => <String>{}).add(label);
      }
      for (final word in label.split(RegExp(r'\s+'))) {
        if (word.isEmpty) continue;
        final wordKey = key(word);
        words.putIfAbsent(wordKey, () => word);
        final examples = wordContexts.putIfAbsent(wordKey, () => <String>{});
        if (examples.length < 3) examples.add(label);
      }
    }
    final joe = PiperPhonemizer(joeConfig(), NativeEspeak(packageAssets, bindings: CacheVoiceBindings.open(linuxLibrary())));
    Map<String, dynamic> phonemize(String text) {
      final missing = <String>[];
      final phones = joe.sentences(text, onMissing: missing.add).map((s) => s.phonemes).toList();
      return {'phones': phones, 'missing': missing};
    }
    final prompts = <String>{};
    for (final labels in wordContexts.values) {
      prompts.addAll(labels.map((label) => 'Turn right onto $label.'));
    }
    for (final labels in phraseContexts.values) {
      prompts.addAll(labels.map((label) => 'Turn right onto $label.'));
    }
    final contexts = <String, dynamic>{};
    for (final prompt in prompts.toList()..sort()) {
      contexts[prompt] = phonemize(prompt);
    }
    Map<String, dynamic> candidates(Map<String, String> labels, Map<String, Set<String>> examples) {
      final sorted = labels.keys.toList()..sort();
      return {
        for (final candidateKey in sorted)
          candidateKey: {
            'label': labels[candidateKey],
            'baseline': phonemize(labels[candidateKey]!),
            'context_prompts': (examples[candidateKey] ?? <String>{})
                .map((label) => 'Turn right onto $label.')
                .toList()
              ..sort(),
          },
      };
    }
    final records = {
      'words': candidates(words, wordContexts),
      'phrases': candidates(phrases, phraseContexts),
      'contexts': contexts,
    };
    File(output).writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(records)}\n');
  });
}
