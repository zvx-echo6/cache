import 'package:cache_voice/prepare.dart';

/// A browser has no navigation voice of its own: the phone's voice speaks (this is never called).
SpeechEngine newSpeechEngine() => throw UnsupportedError('the navigation voice is not available in a browser');

SpeechEngine newKokoroEngine() => throw UnsupportedError('the navigation voice is not available in a browser');

PcmPlayer newPcmPlayer() => throw UnsupportedError('the navigation voice is not available in a browser');
