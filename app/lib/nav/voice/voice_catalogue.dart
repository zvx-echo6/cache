// The navigation voices Cache can download. A voice is data: a new one is another entry here (its files with their sizes and
// SHA-256, its licence and credit, its speech settings), not new code. Only Joe is in the catalogue today.

/// One file of a voice, pinned: the bytes at [url] must be [size] long and have SHA-256 [sha256] (hex, lower case).
class VoiceFile {
  const VoiceFile({required this.name, required this.url, required this.size, required this.sha256});

  /// The file's name on the phone, inside the voice's folder.
  final String name;
  final String url;
  final int size;
  final String sha256;
}

/// A voice in the catalogue.
class VoiceEntry {
  const VoiceEntry({
    required this.id,
    required this.name,
    required this.version,
    required this.model,
    required this.config,
    required this.card,
    required this.licence,
    required this.credit,
    required this.espeakVoice,
    required this.sampleRate,
    required this.noiseScale,
    required this.noiseScaleW,
    required this.lengthScale,
  });

  /// The folder name under `voices/` on the phone.
  final String id;
  final String name;

  /// Changes whenever anything about the voice's files or settings does: a voice prepared at another version is prepared again.
  final int version;

  /// The Piper voice (`.onnx`).
  final VoiceFile model;

  /// The voice's `.onnx.json`.
  final VoiceFile config;

  /// The voice's model card (`MODEL_CARD`).
  final VoiceFile card;

  /// The licence of the voice's data (an SPDX-style name).
  final String licence;

  /// The credit the voice asks for, in words for the Credits page.
  final String credit;

  /// espeak-ng's voice for this one (the language of the text it reads).
  final String espeakVoice;
  final int sampleRate;

  /// The voice's own defaults from its `.onnx.json` (inference: noise_scale, noise_w, length_scale).
  final double noiseScale;
  final double noiseScaleW;
  final double lengthScale;

  List<VoiceFile> get files => [model, config, card];

  /// What the three files weigh together.
  int get totalBytes => model.size + config.size + card.size;
}

/// The Hugging Face repository the Piper voices are published in, at the commit these files were checked at.
const String _piperVoices = 'https://huggingface.co/rhasspy/piper-voices/resolve/3aa81dc90fa03bbac332095ba85e1f705d495d13';

/// Immutable source of the English pronunciation files listed in cache_voice's
/// manifest. Existing phones can reuse the files unpacked by earlier app builds.
const String kPronunciationFilesUrl =
    'https://raw.githubusercontent.com/zvx-echo6/cache/23ea04343aee566d61f797b6eaad1b0a10310f47/packages/cache_voice/assets/espeak-ng-data';

/// Joe, the retrained US English voice (Piper 1.5): CC0 dataset, trained by the Piper project.
const VoiceEntry kJoeVoice = VoiceEntry(
  id: 'en_US-joe-medium',
  name: 'Joe',
  version: 1,
  model: VoiceFile(
    name: 'en_US-joe-medium.onnx',
    url: '$_piperVoices/en/en_US/joe/medium/en_US-joe-medium.onnx',
    size: 63221984,
    sha256: 'abf4b998e34045cbd00eaf050de2de620f81ded6eb8b85a24b022a1c2b3f08d2',
  ),
  config: VoiceFile(
    name: 'en_US-joe-medium.onnx.json',
    url: '$_piperVoices/en/en_US/joe/medium/en_US-joe-medium.onnx.json',
    size: 6284,
    sha256: '9b91a652090ffa8a49e36569afa9acc8ead2b3a22a950e8e6ca11914f3e85d56',
  ),
  card: VoiceFile(
    name: 'MODEL_CARD',
    url: '$_piperVoices/en/en_US/joe/medium/MODEL_CARD',
    size: 423,
    sha256: '4b319248135916e8f5433ce7a9fe5271026b05cb598bab05807b22cb17fd129b',
  ),
  licence: 'CC0-1.0',
  credit: 'Joe (US English), the navigation voice. Trained by the Piper project (https://github.com/OHF-Voice/piper1-gpl, voices at '
      'https://huggingface.co/rhasspy/piper-voices) on the Joe dataset, CC0 (https://github.com/OHF-Voice/voice-datasets). '
      'Finetuned from the rdh base model (medium quality; nl_BE, one Flemish speaker, CC0), with MRD and SDP.',
  espeakVoice: 'en-us',
  sampleRate: 22050,
  noiseScale: 0.5,
  noiseScaleW: 0.333,
  lengthScale: 1.0,
);

/// A Kokoro voice: files downloaded as they are (no preparing), read by the Kokoro engine.
class KokoroEntry {
  const KokoroEntry({
    required this.id,
    required this.name,
    required this.version,
    required this.model,
    required this.voices,
    required this.tokens,
    required this.lexicon,
    required this.licenceFile,
    required this.licence,
    required this.credit,
    required this.speakerId,
    required this.sampleRate,
    required this.extraLexiconAsset,
  });

  /// The folder name under `voices/` on the phone.
  final String id;
  final String name;

  /// Changes whenever anything about the voice's files or settings does.
  final int version;
  final VoiceFile model;
  final VoiceFile voices;
  final VoiceFile tokens;

  /// The official US English lexicon.
  final VoiceFile lexicon;
  final VoiceFile licenceFile;
  final String licence;
  final String credit;

  /// The speaker in `voices.bin` (3 is af_heart).
  final int speakerId;
  final int sampleRate;

  /// The app's own lexicon additions (an asset of cache_voice, written next to the official lexicon).
  final String extraLexiconAsset;

  List<VoiceFile> get files => [model, voices, tokens, lexicon, licenceFile];

  /// The files the voice comes down as.
  int get totalBytes => files.fold(0, (n, f) => n + f.size);
}

/// The sherpa-onnx export of Kokoro 82M v1.0 (Hugging Face csukuangfj/kokoro-multi-lang-v1_0, the sherpa-onnx author's), at the
/// commit these files were checked at. Each file is the same bytes as in the official `kokoro-multi-lang-v1_0.tar.bz2` release.
const String _kokoroRepo = 'https://huggingface.co/csukuangfj/kokoro-multi-lang-v1_0/resolve/8da34122463e59320677a45b8b86ff182ba07c82';

/// Kokoro 82M v1.0, fp32, speaker af_heart: the navigation voice. Joe stays as the backup.
const KokoroEntry kKokoroVoice = KokoroEntry(
  id: 'kokoro-82m-v1.0-fp32-af_heart',
  name: 'Kokoro 82M',
  version: 1,
  model: VoiceFile(
    name: 'model.onnx',
    url: '$_kokoroRepo/model.onnx',
    size: 325560556,
    sha256: 'b40f62b166ac8164b0627ef48a0b358eda0985e272fb03ef5252e7206305da11',
  ),
  voices: VoiceFile(
    name: 'voices.bin',
    url: '$_kokoroRepo/voices.bin',
    size: 28200960,
    sha256: '1c5a5b983d3d50d8586d437a51f3faa2da7919ce76a013c081e65671a3447c29',
  ),
  tokens: VoiceFile(
    name: 'tokens.txt',
    url: '$_kokoroRepo/tokens.txt',
    size: 687,
    sha256: '6ebb6bb288f20f3ae8d004d3c2ca27697da27c037d75e81a60e2a6a663f95425',
  ),
  lexicon: VoiceFile(
    name: 'lexicon-us-en.txt',
    url: '$_kokoroRepo/lexicon-us-en.txt',
    size: 5956885,
    sha256: '7daaab53a181be9885b853a8582bf1838186317e5dadacbcef9c426d6fa0da14',
  ),
  licenceFile: VoiceFile(
    name: 'LICENSE',
    url: '$_kokoroRepo/LICENSE',
    size: 11358,
    sha256: 'cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30',
  ),
  licence: 'Apache-2.0',
  credit: 'Kokoro 82M v1.0 (US English, af_heart), the navigation voice. Weights Apache-2.0 (https://huggingface.co/hexgrad/Kokoro-82M), '
      'the sherpa-onnx export at https://huggingface.co/csukuangfj/kokoro-multi-lang-v1_0. Training data credited by the model card '
      'includes Koniwa tnc (CC BY 3.0) and SIWIS (CC BY 4.0).',
  speakerId: 3,
  sampleRate: 24000,
  extraLexiconAsset: 'packages/cache_voice/assets/kokoro/nav-lexicon.txt',
);

/// Every voice Cache can download.
const List<VoiceEntry> kVoiceCatalogue = [kJoeVoice];

/// The voice the navigation guidance speaks with (the first of the catalogue: there is no choosing yet).
const VoiceEntry kDefaultVoice = kJoeVoice;

VoiceEntry? voiceEntry(String id) {
  for (final v in kVoiceCatalogue) {
    if (v.id == id) return v;
  }
  return null;
}
