import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache_voice/prepare.dart';
import 'package:cache/browse/zim_download.dart' show CancelToken, DownloadException;
import 'package:cache/nav/speaker.dart';
import 'package:cache/nav/voice/voice_catalogue.dart';
import 'package:cache/nav/voice/voice_fetcher.dart';
import 'package:crypto/crypto.dart';

/// A small voice for tests: a few hundred bytes for the model, a valid voice json, a model card.
class TestVoice {
  TestVoice._(this.entry, this.modelBytes, this.configBytes, this.cardBytes);

  factory TestVoice({int version = 1, int modelSize = 3000}) {
    final model = Uint8List.fromList([for (var i = 0; i < modelSize; i++) (i * 31 + 7) & 0xFF]);
    final config = utf8.encode(jsonEncode({
      'audio': {'sample_rate': 22050},
      'espeak': {'voice': 'en-us'},
      'phoneme_type': 'espeak',
      'num_speakers': 1,
      'inference': {'noise_scale': 0.5, 'length_scale': 1.0, 'noise_w': 0.333},
      'phoneme_id_map': {
        '_': [0],
        '^': [1],
        r'$': [2],
        ' ': [3],
        'a': [4],
      },
    }));
    final card = utf8.encode('A test voice.');
    String hex(List<int> b) => sha256.convert(b).toString();
    final entry = VoiceEntry(
      id: 'test-voice',
      name: 'Test',
      version: version,
      model: VoiceFile(name: 'test.onnx', url: 'https://voices.example/test.onnx', size: model.length, sha256: hex(model)),
      config: VoiceFile(name: 'test.onnx.json', url: 'https://voices.example/test.onnx.json', size: config.length, sha256: hex(config)),
      card: VoiceFile(name: 'MODEL_CARD', url: 'https://voices.example/MODEL_CARD', size: card.length, sha256: hex(card)),
      licence: 'CC0-1.0',
      credit: 'A test voice.',
      espeakVoice: 'en-us',
      sampleRate: 22050,
      noiseScale: 0.5,
      noiseScaleW: 0.333,
      lengthScale: 1.0,
    );
    return TestVoice._(entry, model, config, card);
  }

  final VoiceEntry entry;
  final Uint8List modelBytes;
  final List<int> configBytes;
  final List<int> cardBytes;
}

/// The espeak-ng data of the package, as a folder with one small file.
class FakeEspeakAssets implements EspeakAssetSource {
  static final List<int> _file = utf8.encode('data');

  @override
  Future<Uint8List> read(String relativePath) async {
    if (relativePath == 'manifest.json') {
      return Uint8List.fromList(utf8.encode(jsonEncode({
        'version': 'v1',
        'files': [
          {'path': 'en_dict', 'size': _file.length, 'sha256': sha256.convert(_file).toString()},
        ],
      })));
    }
    return Uint8List.fromList(_file);
  }
}

/// The network: serves a test voice's files. `big` behaves like the resumable downloader: it continues the part, checks the hash
/// and deletes a file that does not match ("checksum"), stops at the cancel token ("cancelled").
class FakeFetcher implements VoiceFetcher {
  FakeFetcher(this.voice);

  final TestVoice voice;
  final List<String> calls = [];

  /// What the next `big` serves instead of the model (a wrong file).
  List<int>? serve;

  /// The next `big` stops after this many bytes in all, as a dropped connection does.
  int? dropAfter;

  /// Held until completed, to stop a download part-way.
  Completer<void>? hold;

  /// What `big` found already in the part file.
  final List<int> partAtStart = [];

  /// The next small file served instead of the real one.
  List<int>? smallOverride;

  @override
  Future<List<int>> small(Uri url, {required int maxBytes}) async {
    calls.add('small ${url.pathSegments.last}');
    if (smallOverride != null) return smallOverride!;
    return url.path.endsWith('.json') ? voice.configBytes : voice.cardBytes;
  }

  @override
  Future<void> big({
    required Uri url,
    required File part,
    required String sha256,
    void Function(int done, int total)? onProgress,
    CancelToken? cancel,
  }) async {
    calls.add('big');
    final body = serve ?? voice.modelBytes;
    final have = part.existsSync() ? part.lengthSync() : 0;
    partAtStart.add(have);
    final end = dropAfter == null ? body.length : dropAfter!.clamp(0, body.length);
    final raf = part.openSync(mode: FileMode.append);
    try {
      raf.writeFromSync(body.sublist(have, end > have ? end : have));
    } finally {
      raf.closeSync();
    }
    onProgress?.call(part.lengthSync(), body.length);
    final h = hold;
    if (h != null) {
      // A download held part-way: the cancel token ends it, keeping the part.
      while (!h.isCompleted && cancel?.isCancelled != true) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      if (cancel?.isCancelled == true) throw const DownloadException('cancelled', code: 'cancelled');
    }
    if (dropAfter != null && end < body.length) {
      dropAfter = null;
      throw const DownloadException('The connection failed.', code: 'network');
    }
    if (crypto(part) != sha256) {
      part.deleteSync();
      serve = null;
      throw const DownloadException('The file did not match its published checksum, so it was thrown away. Try again.', code: 'checksum');
    }
  }

  String crypto(File f) => _hex(f.readAsBytesSync());
  static String _hex(List<int> b) => sha256.convert(b).toString();
}

/// A recording [Speaker] that says when it has said everything ([IdleSpeaker]), like the phone's voice.
class FakePhoneVoice implements Speaker, IdleSpeaker {
  final List<String> said = [];
  int stops = 0;

  /// When true, the prompt is "said" (onIdle fires) as soon as it is given.
  bool finishAtOnce = true;

  /// When set, speaking throws.
  bool failing = false;

  @override
  void Function()? onIdle;

  @override
  Future<void> speak(String text) async {
    if (failing) throw StateError('no voice');
    said.add(text);
    if (finishAtOnce) scheduleMicrotask(() => onIdle?.call());
  }

  @override
  Future<void> stop() async => stops++;
}

class FakeEngine implements SpeechEngine {
  bool loaded = false;
  final List<String> events = [];
  final List<String> spoken = [];
  Object? loadError;
  Object? synthError;
  Completer<void>? loadGate;
  Completer<void>? synthGate;
  PreparedVoice? voiceLoaded;

  @override
  bool get isLoaded => loaded;

  @override
  Future<void> load(PreparedVoice voice) async {
    events.add('load');
    final g = loadGate;
    if (g != null) await g.future;
    if (loadError != null) throw loadError!;
    voiceLoaded = voice;
    loaded = true;
  }

  @override
  Future<PcmAudio> synthesize(String text) async {
    events.add('synth');
    spoken.add(text);
    final g = synthGate;
    if (g != null) await g.future;
    if (synthError != null) throw synthError!;
    return PcmAudio(Int16List.fromList([1, 2, 3, 4]), 22050);
  }

  @override
  Future<void> unload() async {
    events.add('unload');
    loaded = false;
  }
}

class FakeNamedEngine extends FakeEngine implements NamedSpeechEngine {
  final List<SpeechPrompt> named = [];

  @override
  Future<PcmAudio> synthesizeNamed(String text, List<PhoneOverride> overrides) {
    named.add(SpeechPrompt(text, overrides));
    return synthesize(text);
  }
}

class FakePlayer implements PcmPlayer {
  final List<String> events = [];
  int played = 0;
  Completer<bool>? gate;
  Object? playError;

  @override
  Future<bool> play(PcmAudio audio) async {
    events.add('play');
    played++;
    if (playError != null) throw playError!;
    final g = gate;
    if (g != null) return g.future;
    return true;
  }

  @override
  Future<void> stop() async {
    events.add('stop');
    final g = gate;
    if (g != null && !g.isCompleted) g.complete(false);
  }

  @override
  Future<void> releaseFocus() async => events.add('release');
}

PreparedVoice testPrepared() => const PreparedVoice(
      id: 'test-voice',
      modelPath: '/none/model.onnx',
      tokensPath: '/none/tokens.txt',
      configPath: '/none/config.json',
      espeakDataDir: '/none/espeak',
      noiseScale: 0.5,
      noiseScaleW: 0.333,
      lengthScale: 1,
      sampleRate: 22050,
    );
