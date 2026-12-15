import 'dart:convert';
import 'dart:io';

import 'package:cache_voice/cache_voice.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

void main() {
  final fixture =
      jsonDecode(
            File(
              'test/fixtures/piper-joe-named-goldens.json',
            ).readAsStringSync(),
          )
          as Map;
  final cases = (fixture['cases'] as List).cast<Map<String, dynamic>>();
  late PiperPhonemizer joe;

  setUpAll(() {
    joe = PiperPhonemizer(
      joeConfig(),
      NativeEspeak(
        packageAssets,
        bindings: CacheVoiceBindings.open(linuxLibrary()),
      ),
    );
  });

  for (final c in cases) {
    test('Joe name golden: ${c['id']}', () {
      final missing = <String>[];
      final result = joe.sentences(
        c['text'] as String,
        overrides: [
          for (final range in (c['overrides'] as List).cast<Map>())
            PhoneOverride(
              range['start16'] as int,
              range['end16'] as int,
              range['ipa'] as String,
            ),
        ],
        onMissing: missing.add,
      );
      expect(missing, isEmpty);
      expect([
        for (final row in result)
          {'phones': row.phonemes, 'ids': row.ids, 'tokens': row.tokens.join()},
      ], c['sentences']);
    });
  }

  test(
    'reserved tokens, punctuation, controls, and malformed ranges never enter probes',
    () {
      const text = 'Drive toward Boise.';
      final source = _RecordingEspeak({text: 'dɹˈaɪv təwˈɔːɹd bˈɔɪsi'});
      final phonemizer = PiperPhonemizer(joeConfig(), source);
      final plain = phonemizer.phonemize(text);
      for (final ipa in [
        '',
        ' ',
        'ˈː',
        'bˈɔɪsi_',
        'bˈɔɪsi^',
        r'bˈɔɪsi$',
        'bˈɔɪsi,',
        'bˈɔɪsi!',
        'bˈɔɪsi2',
        'bˈɔɪsi\n',
        'bˈɔɪsi\u0000',
        'bˈɔɪsi\uE0A3',
        ' bˈɔɪsi',
        'bˈɔɪsi ',
        'b' * 257,
      ]) {
        expect(
          phonemizer
              .sentences(text, overrides: [PhoneOverride(13, 18, ipa)])
              .single
              .phonemes,
          plain.single,
        );
      }
      const invalidRanges = [
        PhoneOverride(-1, 18, 'bˈɔɪsi'),
        PhoneOverride(13, 20, 'bˈɔɪsi'),
        PhoneOverride(18, 13, 'bˈɔɪsi'),
      ];
      expect(
        phonemizer.sentences(text, overrides: invalidRanges).single.phonemes,
        plain.single,
      );
      expect(source.calls, everyElement(text));
    },
  );

  test('the second probe can veto a matching first probe', () {
    const text = 'Drive toward Boise.';
    final source = _RecordingEspeak({
      text: 'dɹˈaɪv təwˈɔːɹd bˈɔɪsi',
      'kumquat': 'kˈʌmkwæt',
      'pumpkin': 'pˈʌmpkɪn',
      'Drive toward kumquat.': 'dɹˈaɪv təwˈɔːɹd kˈʌmkwæt',
      'Drive toward pumpkin.': 'dɹˈaɪv tˈɔːɹd pˈʌmpkɪn',
    });
    final phonemizer = PiperPhonemizer(joeConfig(), source);
    final named = phonemizer.sentences(
      text,
      overrides: const [PhoneOverride(13, 18, 'bˌɔɪsi')],
    );
    expect(source.calls, [
      text,
      'kumquat',
      'pumpkin',
      'Drive toward kumquat.',
      'Drive toward pumpkin.',
    ]);
    expect(named.single.phonemes, phonemizer.phonemize(text).single);
  });

  test('a native probe error preserves the original speech', () {
    const text = 'Drive toward Boise.';
    final source = _RecordingEspeak({
      text: 'dɹˈaɪv təwˈɔːɹd bˈɔɪsi',
      'kumquat': 'kˈʌmkwæt',
      'pumpkin': 'pˈʌmpkɪn',
      'Drive toward kumquat.': 'dɹˈaɪv təwˈɔːɹd kˈʌmkwæt',
    });
    final phonemizer = PiperPhonemizer(joeConfig(), source);
    final named = phonemizer.sentences(
      text,
      overrides: const [PhoneOverride(13, 18, 'bˌɔɪsi')],
    );
    expect(source.calls.last, 'Drive toward pumpkin.');
    expect(named.single.phonemes, phonemizer.phonemize(text).single);
  });
}

class _RecordingEspeak implements EspeakClauseSource {
  _RecordingEspeak(this.output);

  final Map<String, String> output;
  final calls = <String>[];

  @override
  List<EspeakClause> getPhonemes(String voice, String text) {
    calls.add(text);
    final phones = output[text];
    if (phones == null) throw EspeakException('test probe failed');
    return [EspeakClause(phones, text.endsWith('.') ? '.' : '', true)];
  }
}
