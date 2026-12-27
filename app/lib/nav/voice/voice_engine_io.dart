import 'package:cache_voice/cache_voice.dart';

import '../../platform/app_log.dart';

/// The Piper voice (sherpa-onnx in a worker isolate, two threads), logging timings and counts to the app log.
SpeechEngine newSpeechEngine() => PiperEngine(threads: 2, log: logInfo);

/// The Kokoro voice (sherpa-onnx in a worker isolate, four threads), logging timings and counts to the app log.
SpeechEngine newKokoroEngine() => KokoroEngine(threads: 4, log: logInfo);

/// Android's AudioTrack player.
PcmPlayer newPcmPlayer() => AudioTrackPlayer();
