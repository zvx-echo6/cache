import 'dart:convert';
import 'dart:io';

import 'package:cache_voice/cache_voice.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

/// Read selected item IDs and targets as JSONL and emit matching Joe readings.
void main() {
  final input = Platform.environment['VOICE_NAMES_NA_TARGETS'];
  final output = Platform.environment['VOICE_NAMES_NA_READINGS'];
  test('North America Joe baseline batch', () async {
    final joe = PiperPhonemizer(
      joeConfig(),
      NativeEspeak(
        packageAssets,
        bindings: CacheVoiceBindings.open(linuxLibrary()),
      ),
    );
    final records = File(
      input!,
    ).openRead().transform(utf8.decoder).transform(const LineSplitter());
    final writer = File(output!).openWrite();
    var count = 0;
    try {
      await for (final line in records) {
        final row = jsonDecode(line) as Map<String, dynamic>;
        final target = row['target'] as String;
        final missing = <String>[];
        final phones = joe
            .sentences(target, onMissing: missing.add)
            .map((sentence) => sentence.phonemes)
            .toList();
        writer.writeln(
          jsonEncode({...row, 'phones': phones, 'missing': missing}),
        );
        count++;
        if (count % 4096 == 0) await writer.flush();
      }
    } finally {
      await writer.close();
    }
    expect(count, greaterThan(0));
  }, skip: input == null || output == null);
}
