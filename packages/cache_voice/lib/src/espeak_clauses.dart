// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
//
// The Dart side of the espeak-ng bridge (src/cache_voice.c), which is ported from piper1-gpl v1.9.0 (GPL-3.0)
// src/piper_tts/espeakbridge.c.
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// One clause as espeak-ng returns it: `(phonemes_str, terminator_str, end_of_sentence)`, the tuple of espeakbridge.get_phonemes.
class EspeakClause {
  const EspeakClause(this.phonemes, this.terminator, this.endOfSentence);

  /// IPA phonemes of the clause (with espeak-ng's "(lang)" switch marks).
  final String phonemes;

  /// "." "?" "!" "," ":" ";" or "".
  final String terminator;
  final bool endOfSentence;

  @override
  String toString() => 'EspeakClause($phonemes, "$terminator", $endOfSentence)';
}

/// What the phonemizer needs from espeak-ng: set the voice, then text in, clauses out.
/// (espeakbridge.set_voice + get_phonemes.) Tests can supply their own.
abstract interface class EspeakClauseSource {
  /// Clauses of [text] with espeak-ng voice [voice] (for example "en-us").
  List<EspeakClause> getPhonemes(String voice, String text);
}

class EspeakException implements Exception {
  EspeakException(this.message);
  final String message;
  @override
  String toString() => 'EspeakException: $message';
}

/// The C functions of libcache_voice.so.
final class CacheVoiceBindings {
  CacheVoiceBindings(DynamicLibrary lib)
      : init = lib.lookupFunction<Int32 Function(Pointer<Utf8>, Pointer<Utf8>), int Function(Pointer<Utf8>, Pointer<Utf8>)>('cv_init'),
        phonemize = lib.lookupFunction<Pointer<Void> Function(Pointer<Utf8>), Pointer<Void> Function(Pointer<Utf8>)>('cv_phonemize'),
        count = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('cv_clauses_count'),
        phonemes = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Int32), Pointer<Utf8> Function(Pointer<Void>, int)>('cv_clauses_phonemes'),
        terminator = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Int32), Pointer<Utf8> Function(Pointer<Void>, int)>('cv_clauses_terminator'),
        endOfSentence = lib.lookupFunction<Int32 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>('cv_clauses_end_of_sentence'),
        free = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('cv_clauses_free');

  /// Opens the library: [path] if given, else the CACHE_VOICE_LIB environment variable (tests), else the name the app bundles.
  factory CacheVoiceBindings.open([String? path]) {
    final p = path ?? Platform.environment['CACHE_VOICE_LIB'] ?? 'libcache_voice.so';
    return CacheVoiceBindings(DynamicLibrary.open(p));
  }

  final int Function(Pointer<Utf8>, Pointer<Utf8>) init;
  final Pointer<Void> Function(Pointer<Utf8>) phonemize;
  final int Function(Pointer<Void>) count;
  final Pointer<Utf8> Function(Pointer<Void>, int) phonemes;
  final Pointer<Utf8> Function(Pointer<Void>, int) terminator;
  final int Function(Pointer<Void>, int) endOfSentence;
  final void Function(Pointer<Void>) free;
}

/// espeak-ng through libcache_voice.so. [dataDir] must be a real folder holding the compiled espeak-ng data
/// (see EspeakDataInstaller). Calls block the calling isolate; they are short for a navigation sentence.
class NativeEspeak implements EspeakClauseSource {
  NativeEspeak(this.dataDir, {CacheVoiceBindings? bindings}) : _b = bindings ?? CacheVoiceBindings.open();

  final String dataDir;
  final CacheVoiceBindings _b;

  @override
  List<EspeakClause> getPhonemes(String voice, String text) {
    final d = dataDir.toNativeUtf8();
    final v = voice.toNativeUtf8();
    final t = text.toNativeUtf8();
    try {
      final rc = _b.init(d, v);
      if (rc == -1) throw EspeakException('espeak-ng could not start with the data folder $dataDir');
      if (rc == -2) throw EspeakException('espeak-ng has no voice "$voice"');
      if (rc != 0) throw EspeakException('espeak-ng init failed ($rc)');
      final c = _b.phonemize(t);
      if (c == nullptr) throw EspeakException('espeak-ng failed to phonemize');
      try {
        final n = _b.count(c);
        return [
          for (var i = 0; i < n; i++)
            EspeakClause(_b.phonemes(c, i).toDartString(), _b.terminator(c, i).toDartString(), _b.endOfSentence(c, i) != 0),
        ];
      } finally {
        _b.free(c);
      }
    } finally {
      calloc.free(d);
      calloc.free(v);
      calloc.free(t);
    }
  }
}
