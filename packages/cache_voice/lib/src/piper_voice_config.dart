// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
import 'dart:convert';

/// The parts of a Piper voice's `.onnx.json` that phonemizing and the sherpa-onnx model need.
class PiperVoiceConfig {
  PiperVoiceConfig({
    required this.espeakVoice,
    required this.phonemeIdMap,
    required this.vowelClusters,
    required this.sampleRate,
    required this.numSpeakers,
  });

  /// Reads the decoded JSON of a voice's `.onnx.json`. Only voices phonemized by espeak-ng (`phoneme_type` "espeak", the
  /// default) are supported.
  factory PiperVoiceConfig.fromJson(Map<String, dynamic> json) {
    final type = json['phoneme_type'] ?? 'espeak';
    if (type != 'espeak') throw UnsupportedError('phoneme_type "$type" is not supported (only espeak)');
    final espeak = json['espeak'] as Map<String, dynamic>?;
    final voice = espeak?['voice'];
    if (voice is! String || voice.isEmpty) throw const FormatException('the voice json has no espeak.voice');
    final rawMap = json['phoneme_id_map'];
    if (rawMap is! Map || rawMap.isEmpty) throw const FormatException('the voice json has no phoneme_id_map');
    final idMap = <String, List<int>>{
      for (final e in rawMap.entries) e.key as String: List<int>.unmodifiable((e.value as List).cast<int>()),
    };
    for (final k in const ['^', '_', r'$']) {
      if (!idMap.containsKey(k)) throw FormatException('the phoneme_id_map has no "$k"');
    }
    // piper: config.vowel_clusters, a set of tuples of phonemes (null when absent).
    final rawClusters = json['vowel_clusters'];
    final clusters = rawClusters is List ? VowelClusters([for (final c in rawClusters) (c as List).cast<String>()]) : null;
    final audio = json['audio'] as Map<String, dynamic>?;
    return PiperVoiceConfig(
      espeakVoice: voice,
      phonemeIdMap: Map<String, List<int>>.unmodifiable(idMap),
      vowelClusters: clusters,
      sampleRate: (audio?['sample_rate'] as num?)?.toInt() ?? 22050,
      numSpeakers: (json['num_speakers'] as num?)?.toInt() ?? 1,
    );
  }

  factory PiperVoiceConfig.fromJsonString(String source) => PiperVoiceConfig.fromJson(jsonDecode(source) as Map<String, dynamic>);

  final String espeakVoice;

  /// phoneme (one or more code points) -> ids.
  final Map<String, List<int>> phonemeIdMap;

  /// null when the voice has none.
  final VowelClusters? vowelClusters;
  final int sampleRate;
  final int numSpeakers;
}

/// A set of phoneme tuples that are merged into one phoneme (Python: `Set[Tuple[str, ...]]`).
class VowelClusters {
  VowelClusters(Iterable<List<String>> clusters)
      : _keys = {for (final c in clusters) _key(c)},
        maxLength = clusters.fold<int>(0, (m, c) => c.length > m ? c.length : m);

  final Set<String> _keys;

  /// `max(len(k) for k in clusters)`.
  final int maxLength;

  bool get isEmpty => _keys.isEmpty;

  /// `candidate in clusters`.
  bool contains(List<String> candidate) => _keys.contains(_key(candidate));

  // U+0000 cannot be part of a phoneme, so joining with it is unambiguous.
  static String _key(List<String> c) => c.join('\u0000');
}
