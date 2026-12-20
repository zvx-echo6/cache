// Offline renderer and unprompted recognizer for na_listen.py.
import 'dart:convert';
import 'dart:io';

import 'package:sherpa_onnx/sherpa_onnx.dart' as so;

import '../../packages/cache_voice/lib/src/espeak_clauses.dart';
import '../../packages/cache_voice/lib/src/espeak_native.dart';
import '../../packages/cache_voice/lib/src/piper_phonemizer.dart';
import '../../packages/cache_voice/lib/src/piper_voice_config.dart';
import '../../packages/cache_voice/lib/src/speech.dart';

typedef Row = Map<String, dynamic>;

void emit(Row row) => stdout.writeln(jsonEncode(row));

List<String> points(String text) =>
    text.runes.map(String.fromCharCode).toList();

List<String> piperPhones(String ipa, PiperVoiceConfig config) {
  final clusters = config.vowelClusters;
  return clusters == null
      ? points(ipa)
      : mergeKnownVowelClusters(points(ipa), clusters);
}

bool same(List<String> first, List<String> second) {
  return first.length == second.length &&
      first.indexed.every((pair) => pair.$2 == second[pair.$1]);
}

// Sherpa Kokoro v1.0 uses Misaki's vowel and affricate tokens. Preserve
// length, stress, word boundaries and any glyph already in its vocabulary.
List<String> kokoroTokens(List<String> phones, Set<String> symbols) {
  var ipa = phones.join();
  const equivalents = {
    'aɪ': 'I',
    'aʊ': 'W',
    'eɪ': 'A',
    'oʊ': 'O',
    'ɔɪ': 'Y',
    'dʒ': 'ʤ',
    'tʃ': 'ʧ',
  };
  for (final pair in equivalents.entries) {
    ipa = ipa.replaceAll(pair.key, pair.value);
  }
  ipa = ipa.replaceAllMapped(RegExp(r'ɝ(ː?)'), (match) => 'ɜ${match[1]}ɹ');
  final tokens = points(ipa);
  final missing = tokens.where((token) => !symbols.contains(token)).toSet();
  if (missing.isNotEmpty)
    throw FormatException('Unsupported Kokoro tokens: $missing');
  return tokens;
}

({PiperSentence plain, PiperSentence candidate, List<int>? window}) prepare(
  Row row,
  PiperPhonemizer piper,
) {
  final text = row['text'] as String;
  final start = row['start16'] as int;
  final end = row['end16'] as int;
  final ipa = row['candidate_ipa'] as String?;
  if (text.substring(start, end) != row['span']) {
    throw const FormatException(
      'The supplied UTF-16 offsets do not match the name span',
    );
  }
  PiperSentence sentence([String? textOverride]) {
    final missing = <String>{};
    final lines = piper.sentences(
      text,
      overrides: textOverride == null
          ? []
          : [PhoneOverride(start, end, textOverride)],
      onMissing: missing.add,
    );
    if (lines.length != 1 || missing.isNotEmpty) {
      throw FormatException(
        'Expected one Joe sentence with supported tokens: $missing',
      );
    }
    return lines.single;
  }

  final plain = sentence();
  if (ipa == null) return (plain: plain, candidate: plain, window: null);
  final candidate = sentence(ipa);

  // The production phonemizer aligns and applies spans in context. Mark the
  // same span in a separate probe to measure its phoneme boundaries, even if
  // the stored IPA happens to sound like this contextual baseline.
  const marker = 'zˈɛbzəb';
  final markerPhones = piperPhones(marker, piper.config);
  final probe = sentence(marker).phonemes;
  final matches = [
    for (int i = 0; i + markerPhones.length <= probe.length; i++)
      if (same(probe.sublist(i, i + markerPhones.length), markerPhones)) i,
  ];
  if (matches.length != 1)
    throw const FormatException('Name span did not align in the carrier');
  final left = matches.single;
  final suffix = probe.sublist(left + markerPhones.length);
  final right = plain.phonemes.length - suffix.length;
  final expected = piperPhones(ipa, piper.config);
  if (left >= right ||
      !same(plain.phonemes.sublist(0, left), probe.sublist(0, left)) ||
      !same(plain.phonemes.sublist(right), suffix) ||
      !same(candidate.phonemes, [
        ...probe.sublist(0, left),
        ...expected,
        ...suffix,
      ])) {
    throw const FormatException(
      'Stored IPA did not replace exactly the name phones',
    );
  }
  return (plain: plain, candidate: candidate, window: [left, right]);
}

void render(Row configuration, List<Row> rows) {
  final root = configuration['tts'];
  final config = PiperVoiceConfig.fromJsonString(
    File(configuration['joe_config'] as String).readAsStringSync(),
  );
  final piper = PiperPhonemizer(
    config,
    NativeEspeak(
      configuration['espeak_data'] as String,
      bindings: CacheVoiceBindings.open(configuration['espeak_lib'] as String),
    ),
  );
  final joeTokens = File('$root/joe/tokens.txt').readAsStringSync();
  if (joeTokens != sherpaTokensTxt(config))
    throw StateError('Pinned Joe config and tokens disagree');
  final kokoroVocabulary = {
    for (final line in File('$root/kokoro-v1/tokens.txt').readAsLinesSync())
      line.substring(0, line.lastIndexOf(' ')),
  };
  void renderVoice(String voice, so.OfflineTtsModelConfig model, int speaker) {
    final tts = so.OfflineTts(
      so.OfflineTtsConfig(model: model, silenceScale: 1),
    );
    try {
      for (final row in rows) {
        final pair = (row['clips'] as Row)[voice] as Row;
        try {
          final result = prepare(row, piper);
          for (final (arm, sentence) in [
            ('baseline', result.plain),
            ('candidate', result.candidate),
          ]) {
            final file = pair[arm] as String;
            final tokens = voice == 'joe'
                ? sentence.tokens
                : kokoroTokens(sentence.phonemes, kokoroVocabulary);
            if (arm == 'candidate' &&
                identical(result.plain, result.candidate)) {
              File(pair['baseline'] as String).copySync(file);
            } else {
              final audio = tts.generateWithConfig(
                text: '',
                config: so.OfflineTtsGenerationConfig(
                  sid: speaker,
                  tokens: [tokens],
                  silenceScale: 1,
                ),
              );
              final expectedRate = voice == 'joe' ? 22050 : 24000;
              if (audio.samples.isEmpty ||
                  audio.sampleRate != expectedRate ||
                  audio.samples.any((sample) => !sample.isFinite)) {
                throw const FormatException('Invalid synthesized PCM');
              }
              if (!so.writeWave(
                filename: file,
                samples: audio.samples,
                sampleRate: audio.sampleRate,
              )) {
                throw StateError('Could not write $file');
              }
            }
            emit({
              'id': row['sample_id'],
              'voice': voice,
              'arm': arm,
              'tokens': tokens,
              'piper_phones': sentence.phonemes,
              'name_phone_window': result.window,
            });
          }
        } on FormatException catch (error) {
          emit({
            'id': row['sample_id'],
            'voice': voice,
            'error': error.message,
          });
        } on EspeakException catch (error) {
          emit({
            'id': row['sample_id'],
            'voice': voice,
            'error': error.message,
          });
        }
      }
    } finally {
      tts.free();
    }
  }

  renderVoice(
    'joe',
    so.OfflineTtsModelConfig(
      vits: so.OfflineTtsVitsModelConfig(
        model: '$root/joe/model.onnx',
        tokens: '$root/joe/tokens.txt',
        lengthScale: 1,
        noiseScale: 0.5,
        noiseScaleW: 0.333,
      ),
      provider: 'cpu',
      numThreads: 2,
    ),
    0,
  );
  renderVoice(
    'kokoro',
    so.OfflineTtsModelConfig(
      kokoro: so.OfflineTtsKokoroModelConfig(
        model: '$root/kokoro-v1/model.onnx',
        tokens: '$root/kokoro-v1/tokens.txt',
        voices: '$root/kokoro-v1/voices.bin',
        lexicon: '$root/kokoro-v1/lexicon.txt',
      ),
      provider: 'cpu',
      numThreads: 2,
    ),
    3,
  ); // Kokoro v1.0 af_heart
}

void transcribe(Row configuration, List<Row> rows) {
  final root = configuration['whisper'];
  final recognizer = so.OfflineRecognizer(
    so.OfflineRecognizerConfig(
      model: so.OfflineModelConfig(
        whisper: so.OfflineWhisperModelConfig(
          encoder: '$root/small.en-encoder.onnx',
          decoder: '$root/small.en-decoder.onnx',
          language: 'en',
          task: 'transcribe',
        ),
        tokens: '$root/small.en-tokens.txt',
        modelType: 'whisper',
        numThreads: 2,
      ),
      decodingMethod: 'greedy_search',
    ),
  );
  try {
    for (final row in rows) {
      final wave = so.readWave(row['file'] as String);
      if (wave.samples.isEmpty || wave.sampleRate <= 0)
        throw StateError('Bad WAV ${row['file']}');
      final stream = recognizer.createStream();
      try {
        stream.acceptWaveform(
          samples: wave.samples,
          sampleRate: wave.sampleRate,
        );
        recognizer.decode(stream);
        emit({
          'id': row['id'],
          'voice': row['voice'],
          'arm': row['arm'],
          'transcript': recognizer.getResult(stream).text,
        });
      } finally {
        stream.free();
      }
    }
  } finally {
    recognizer.free();
  }
}

void main(List<String> args) {
  if (args.length != 3)
    throw ArgumentError(
      'Usage: render_na_listen.dart render|transcribe SETTINGS INPUT',
    );
  final configuration = jsonDecode(File(args[1]).readAsStringSync()) as Row;
  final rows = (jsonDecode(File(args[2]).readAsStringSync()) as List)
      .cast<Row>();
  so.initBindings(configuration['sherpa_lib'] as String);
  switch (args[0]) {
    case 'render':
      render(configuration, rows);
    case 'transcribe':
      transcribe(configuration, rows);
    default:
      throw ArgumentError('Unknown mode ${args[0]}');
  }
}
