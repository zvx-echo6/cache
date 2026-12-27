/// The parts of cache_voice with no native code, so every build can read them (the web build cannot import dart:ffi): the voice
/// files' preparation, the espeak-ng data folder, and the speech interfaces. The engine is `package:cache_voice/cache_voice.dart`.
library;

export 'src/audio_track_player.dart' show AudioTrackPlayer;
export 'src/espeak_data.dart' show EspeakAssetSource, FlutterEspeakAssets, DirectoryEspeakAssets, EspeakDataInstaller;
export 'src/piper_phonemizer.dart' show sherpaTokensTxt;
export 'src/piper_voice_config.dart' show PiperVoiceConfig, VowelClusters;
export 'src/sherpa_model.dart' show ModelPrepException, prepareSherpaModel, sherpaMetadataBytes;
export 'src/speech.dart' show PcmAudio, PreparedVoice, KokoroFiles, SpeechEngine, SpeechException, PcmPlayer;
export 'src/kokoro_text.dart';
export 'src/road_refs.dart';
export 'src/espeak_clauses.dart' show EspeakClause, EspeakClauseSource, EspeakException;
