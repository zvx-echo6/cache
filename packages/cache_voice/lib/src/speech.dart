// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
import 'dart:typed_data';

/// Speech as 16-bit mono PCM.
class PcmAudio {
  const PcmAudio(this.samples, this.sampleRate);

  final Int16List samples;
  final int sampleRate;

  bool get isEmpty => samples.isEmpty;
  Duration get duration => Duration(microseconds: sampleRate <= 0 ? 0 : samples.length * 1000000 ~/ sampleRate);
}

/// A voice that is ready to load: the files [PiperEngine] needs and the settings it runs them with (all of them from the voice's
/// own catalogue entry; none are chosen at the call).
class PreparedVoice {
  const PreparedVoice({
    required this.id,
    required this.modelPath,
    required this.tokensPath,
    required this.configPath,
    required this.espeakDataDir,
    required this.noiseScale,
    required this.noiseScaleW,
    required this.lengthScale,
    required this.sampleRate,
  });

  final String id;

  /// The model with sherpa-onnx's metadata appended (prepareSherpaModel).
  final String modelPath;
  final String tokensPath;

  /// The voice's `.onnx.json` (the phoneme map and vowel clusters the phonemizer reads).
  final String configPath;

  /// The folder of espeak-ng's compiled data (EspeakDataInstaller).
  final String espeakDataDir;
  final double noiseScale;
  final double noiseScaleW;
  final double lengthScale;
  final int sampleRate;
}

/// Why speech could not be made or played. [message] never holds the words of a prompt: it goes to the log.
class SpeechException implements Exception {
  SpeechException(this.message);
  final String message;
  @override
  String toString() => 'SpeechException: $message';
}

/// Turns text into speech on the phone.
abstract interface class SpeechEngine {
  /// A voice is loaded and [synthesize] may be called.
  bool get isLoaded;

  /// Loads [voice]. Throws [SpeechException] when it cannot.
  Future<void> load(PreparedVoice voice);

  /// One prompt (possibly several sentences) as PCM. Throws [SpeechException] when there is no voice or it fails.
  Future<PcmAudio> synthesize(String text);

  /// Lets the voice go (its memory and its worker).
  Future<void> unload();
}

/// A pronunciation for a half-open range of UTF-16 code units in the original prompt.
final class PhoneOverride {
  const PhoneOverride(this.start16, this.end16, this.ipa);

  final int start16;
  final int end16;
  final String ipa;
}

/// Optional speech capability for engines that accept name pronunciations.
abstract interface class NamedSpeechEngine implements SpeechEngine {
  /// Speaks [text], applying each pronunciation that can be validated and aligned.
  Future<PcmAudio> synthesizeNamed(String text, List<PhoneOverride> overrides);
}

/// Plays speech.
abstract interface class PcmPlayer {
  /// Plays [audio] and completes when it has played to the end (true) or was stopped (false). Takes the audio focus for the prompt
  /// if it does not hold it; [releaseFocus] lets it go.
  Future<bool> play(PcmAudio audio);

  /// Stops at once and lets the audio focus go.
  Future<void> stop();

  /// Lets the audio focus go (the queue of prompts is empty).
  Future<void> releaseFocus();
}
