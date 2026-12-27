// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as so;

import 'espeak_native.dart';
import 'kokoro_text.dart';
import 'speech.dart';

/// The Kokoro 82M voice (fp32), run by sherpa-onnx 2.0.4 in a worker isolate: the user interface isolate is never blocked by a
/// prompt being made. One prompt at a time, one worker, [threads] threads for the model (4 is the one setting faster than real
/// time on the Pixel 8; it holds about 840 MiB while loaded).
///
/// Text goes through [KokoroPhonemizer] in the worker (the lexicon for the words it has, espeak-ng for every other word) and
/// reaches sherpa-onnx as phonemes, never as text, so no word is skipped. silenceScale is 1, as the Piper voice has it.
///
/// Nothing here logs or keeps the words of a prompt: [log] gets timings, counts and sizes.
class KokoroEngine implements SpeechEngine {
  KokoroEngine({this.threads = 4, this.log, this.requestTimeout = const Duration(seconds: 45), this.sherpaLibraryDir, this.espeakLibraryPath});

  final int threads;
  final void Function(String line)? log;
  final Duration requestTimeout;

  /// Tests on Linux: where libsherpa-onnx-c-api.so is, and the path of libcache_voice.so. On Android both are found by name.
  final String? sherpaLibraryDir;
  final String? espeakLibraryPath;

  Isolate? _isolate;
  ReceivePort? _exited;
  SendPort? _worker;
  ReceivePort? _inbox;
  int _next = 0;
  final Map<int, Completer<List<Object?>>> _pending = {};
  bool _loaded = false;
  int _made = 0;
  Future<void> _chain = Future.value();

  @override
  bool get isLoaded => _loaded;

  Future<T> _serial<T>(Future<T> Function() job) {
    final done = Completer<T>();
    _chain = _chain.catchError((_) {}).then((_) async {
      try {
        done.complete(await job());
      } catch (e, s) {
        done.completeError(e, s);
      }
    });
    return done.future;
  }

  @override
  Future<void> load(PreparedVoice voice) => _serial(() async {
        final k = voice.kokoro;
        if (k == null) throw SpeechException('this is not a Kokoro voice');
        if (_loaded) await _unload();
        _made = 0;
        final sw = Stopwatch()..start();
        final inbox = ReceivePort();
        final ready = Completer<SendPort>();
        inbox.listen((Object? m) {
          if (m is SendPort && !ready.isCompleted) {
            ready.complete(m);
          } else if (m is List) {
            _pending.remove(m[0] as int)?.complete(m);
          }
        });
        _inbox = inbox;
        try {
          final exited = _exited = ReceivePort();
          _isolate = await Isolate.spawn(_workerMain, inbox.sendPort, debugName: 'cache-kokoro', onExit: exited.sendPort);
          _worker = await ready.future.timeout(requestTimeout);
          final reply = await _ask([
            'load',
            voice.modelPath,
            voice.tokensPath,
            k.voicesPath,
            k.lexiconPaths,
            voice.espeakDataDir,
            k.speakerId,
            threads,
            sherpaLibraryDir,
            espeakLibraryPath,
            voice.lengthScale,
          ], timeout: const Duration(seconds: 120));
          if (reply[1] != 'ok') throw SpeechException('${reply[2]}');
          _loaded = true;
          log?.call('Voice: ${voice.id} loaded in ${sw.elapsedMilliseconds} ms ($threads threads, ${reply[2]} lexicon words)');
          _heap('after load');
          // Loading reads and copies the model (hundreds of MB, freed again when the session is made); the allocator may keep what
          // was freed, so it is given back now, not at unload.
          _releaseMemory();
        } catch (e) {
          await _unload();
          if (e is SpeechException) rethrow;
          throw SpeechException('the voice could not be loaded (${e.runtimeType})');
        }
      });

  Future<List<Object?>> _ask(List<Object?> request, {Duration? timeout}) {
    final id = _next++;
    final c = Completer<List<Object?>>();
    _pending[id] = c;
    _worker!.send([id, ...request]);
    final limit = timeout ?? requestTimeout;
    return c.future.timeout(limit, onTimeout: () {
      _pending.remove(id);
      throw SpeechException('the voice took longer than ${limit.inSeconds} s');
    });
  }

  @override
  Future<PcmAudio> synthesize(String text) => _serial(() async {
        if (!_loaded) throw SpeechException('no voice is loaded');
        final sw = Stopwatch()..start();
        final List<Object?> reply;
        try {
          reply = await _ask(['say', text]);
        } on SpeechException {
          await _unload();
          rethrow;
        }
        if (reply[1] != 'ok') throw SpeechException('${reply[2]}');
        final bytes = (reply[2] as TransferableTypedData).materialize().asUint8List();
        final samples = Int16List.sublistView(bytes);
        final audio = PcmAudio(samples, reply[3] as int);
        log?.call('Voice: ${reply[4]} sentence(s), ${samples.length} samples (${(audio.duration.inMilliseconds / 1000).toStringAsFixed(1)} s) '
            'in ${sw.elapsedMilliseconds} ms (phonemes ${reply[5]} ms, synthesis ${reply[6]} ms, ${reply[7]} words from espeak-ng, '
            '${reply[8]} words with no phonemes, ${reply[9]} symbols dropped)');
        if (++_made % 10 == 0) _heap('after $_made pieces');
        return audio;
      });

  @override
  Future<void> unload() => _serial(_unload);

  Future<void> _unload() async {
    final worker = _worker;
    if (_isolate != null) _heap('before unload');
    if (worker != null && _loaded) {
      try {
        await _ask(['free']).timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    _loaded = false;
    final isolate = _isolate;
    final exited = _exited;
    isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _exited = null;
    _worker = null;
    _inbox?.close();
    _inbox = null;
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(SpeechException('the voice was unloaded'));
    }
    _pending.clear();
    if (isolate != null) {
      if (exited != null) await exited.first.timeout(const Duration(seconds: 2), onTimeout: () => null);
      exited?.close();
      _heap('after free');
      _releaseMemory();
    }
  }

  CacheVoiceBindings? _bindings;

  /// Logs the bytes the C allocator has in use (numbers only; the model, its buffers and what sherpa-onnx holds are all in it).
  /// Never throws: a heap that cannot be read is simply not logged.
  void _heap(String when, [String extra = '']) {
    try {
      final b = _bindings ??= CacheVoiceBindings.open(espeakLibraryPath);
      final bytes = b.heapAllocated();
      if (bytes >= 0) log?.call('Voice: heap ${(bytes / 1048576).toStringAsFixed(1)} MB in use $when$extra');
    } catch (_) {}
  }

  void _releaseMemory() {
    try {
      final b = _bindings ??= CacheVoiceBindings.open(espeakLibraryPath);
      final all = calloc<Int32>();
      final purge = calloc<Int32>();
      try {
        b.releaseMemory(all, purge);
        log?.call('Voice: memory released');
        _heap('after release', ' (purge_all=${all.value} purge=${purge.value})');
      } finally {
        calloc.free(all);
        calloc.free(purge);
      }
    } catch (e) {
      log?.call('Voice: memory could not be released (${e.runtimeType})');
    }
  }
}

void _workerMain(SendPort main) {
  final port = ReceivePort();
  main.send(port.sendPort);
  so.OfflineTts? tts;
  KokoroPhonemizer? phonemizer;
  var sid = 3;

  port.listen((Object? m) {
    final msg = m as List;
    final id = msg[0] as int;
    try {
      switch (msg[1] as String) {
        case 'load':
          so.initBindings(msg[9] as String?);
          final tokens = KokoroTokens.parse(File(msg[3] as String).readAsStringSync());
          final lexicon = KokoroLexicon();
          for (final path in (msg[5] as List).cast<String>()) {
            lexicon.addFile(File(path).readAsStringSync());
          }
          phonemizer = KokoroPhonemizer(
            lexicon: lexicon,
            tokens: tokens,
            espeak: NativeEspeak(msg[6] as String, bindings: CacheVoiceBindings.open(msg[10] as String?)),
          );
          sid = msg[7] as int;
          tts = so.OfflineTts(so.OfflineTtsConfig(
            model: so.OfflineTtsModelConfig(
              kokoro: so.OfflineTtsKokoroModelConfig(model: msg[2] as String, tokens: msg[3] as String, voices: msg[4] as String, lengthScale: msg[11] as double),
              numThreads: msg[8] as int,
              provider: 'cpu',
            ),
            maxNumSentences: 1,
            silenceScale: 1.0,
          ));
          main.send([id, 'ok', lexicon.length]);
        case 'say':
          final t = tts;
          final p = phonemizer;
          if (t == null || p == null) throw StateError('no voice is loaded');
          final sw = Stopwatch()..start();
          final ph = p.phonemize(msg[2] as String);
          final phonemeMs = sw.elapsedMilliseconds;
          if (ph.sentences.isEmpty) {
            main.send([id, 'ok', TransferableTypedData.fromList([Uint8List(0)]), 24000, 0, phonemeMs, 0, ph.fromEspeak, ph.silent, ph.droppedSymbols]);
            break;
          }
          sw.reset();
          final audio = t.generateWithConfig(
            text: '',
            config: so.OfflineTtsGenerationConfig(sid: sid, speed: 1.0, silenceScale: 1.0, phonemeCodepoints: ph.sentences),
          );
          final synthMs = sw.elapsedMilliseconds;
          if (audio.samples.isEmpty) throw StateError('the engine made no audio');
          final pcm = Int16List(audio.samples.length);
          for (var i = 0; i < pcm.length; i++) {
            final v = (audio.samples[i] * 32767.0).round();
            pcm[i] = v > 32767 ? 32767 : (v < -32768 ? -32768 : v);
          }
          main.send([
            id,
            'ok',
            TransferableTypedData.fromList([pcm.buffer.asUint8List()]),
            audio.sampleRate,
            ph.sentences.length,
            phonemeMs,
            synthMs,
            ph.fromEspeak,
            ph.silent,
            ph.droppedSymbols,
          ]);
        case 'free':
          tts?.free();
          tts = null;
          phonemizer = null;
          main.send([id, 'ok']);
        default:
          throw StateError('unknown request');
      }
    } catch (e) {
      // Only the kind of failure goes back: an exception's text can hold what was being said.
      main.send([id, 'error', '${e.runtimeType}']);
    }
  });
}
