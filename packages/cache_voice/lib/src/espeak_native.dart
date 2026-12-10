// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
//
// The Dart side of the espeak-ng bridge (src/cache_voice.c), which is ported from piper1-gpl v1.9.0 (GPL-3.0)
// src/piper_tts/espeakbridge.c.
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'espeak_clauses.dart';

/// The C functions of libcache_voice.so (on iPhone, of the static library linked into the app).
final class CacheVoiceBindings {
  CacheVoiceBindings(DynamicLibrary lib)
      : init = lib.lookupFunction<Int32 Function(Pointer<Utf8>, Pointer<Utf8>), int Function(Pointer<Utf8>, Pointer<Utf8>)>('cv_init'),
        phonemize = lib.lookupFunction<Pointer<Void> Function(Pointer<Utf8>), Pointer<Void> Function(Pointer<Utf8>)>('cv_phonemize'),
        count = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('cv_clauses_count'),
        phonemes = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Int32), Pointer<Utf8> Function(Pointer<Void>, int)>('cv_clauses_phonemes'),
        terminator = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Int32), Pointer<Utf8> Function(Pointer<Void>, int)>('cv_clauses_terminator'),
        endOfSentence = lib.lookupFunction<Int32 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>('cv_clauses_end_of_sentence'),
        free = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('cv_clauses_free'),
        releaseMemory = lib.lookupFunction<Int32 Function(Pointer<Int32>, Pointer<Int32>), int Function(Pointer<Int32>, Pointer<Int32>)>(
            'cv_release_memory'),
        heapAllocated = lib.lookupFunction<Int64 Function(), int Function()>('cv_heap_allocated');

  /// Opens the library: [path] if given, else the CACHE_VOICE_LIB environment variable (tests), else on iPhone the app itself (the
  /// static library is linked into it, see ios/cache_voice.podspec), else the name the app bundles.
  factory CacheVoiceBindings.open([String? path]) {
    if (path == null && Platform.environment['CACHE_VOICE_LIB'] == null && Platform.isIOS) return CacheVoiceBindings(DynamicLibrary.process());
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

  /// Asks the C allocator to return freed memory to the operating system; the two pointers get the return codes of the purge
  /// calls (1 done, 0 refused, -1 not attempted). 1 when it did something, else 0.
  final int Function(Pointer<Int32> purgeAll, Pointer<Int32> purge) releaseMemory;

  /// Bytes the C allocator has allocated, or -1 when unknown.
  final int Function() heapAllocated;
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
