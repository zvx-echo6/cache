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
import 'piper_phonemizer.dart';
import 'piper_voice_config.dart';
import 'speech.dart';

/// The Piper voice, run by sherpa-onnx 2.0.4 in a worker isolate: the user interface isolate is never blocked by a prompt being
/// made. One prompt at a time, one worker, two threads for the model.
///
/// Text goes through the Dart port of Piper's phonemizer (espeak-ng in C) and reaches sherpa-onnx as tokens per sentence, never as
/// text (2.0.4 no longer contains espeak-ng). silenceScale is 1: sherpa-onnx's default 0.2 shrinks the pauses and made the speech
/// choppy. Noise, noise_w and length are the voice's own defaults ([PreparedVoice]).
///
/// Nothing here logs or keeps the words of a prompt: [log] gets timings, counts and sizes.
class PiperEngine implements NamedSpeechEngine {
  PiperEngine({this.threads = 2, this.log, this.requestTimeout = const Duration(seconds: 30), this.sherpaLibraryDir, this.espeakLibraryPath});

  /// Threads sherpa-onnx's model runs on.
  final int threads;
  final void Function(String line)? log;

  /// A prompt that takes longer than this is given up: the worker is stopped and the engine is unloaded.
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
  Future<void> _chain = Future.value();

  @override
  bool get isLoaded => _loaded;

  /// Runs [job] after the earlier ones, so a load, a prompt and an unload never overlap.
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
        if (_loaded) await _unload();
        final sw = Stopwatch()..start();
        _heap('before load');
        final inbox = ReceivePort();
        final ready = Completer<SendPort>();
        inbox.listen((Object? m) {
          if (m is SendPort && !ready.isCompleted) {
            ready.complete(m);
          } else if (m is List) {
            final c = _pending.remove(m[0] as int);
            c?.complete(m);
          }
        });
        _inbox = inbox;
        try {
          final exited = _exited = ReceivePort();
          _isolate = await Isolate.spawn(_workerMain, inbox.sendPort, debugName: 'cache-voice', onExit: exited.sendPort);
          _worker = await ready.future.timeout(requestTimeout);
          final reply = await _ask([
            'load',
            voice.modelPath,
            voice.tokensPath,
            voice.configPath,
            voice.espeakDataDir,
            voice.noiseScale,
            voice.noiseScaleW,
            voice.lengthScale,
            threads,
            sherpaLibraryDir,
            espeakLibraryPath,
          ]);
          if (reply[1] != 'ok') throw SpeechException('${reply[2]}');
          _loaded = true;
          _heap('after load');
          log?.call('Voice: ${voice.id} loaded in ${sw.elapsedMilliseconds} ms ($threads threads)');
        } catch (e) {
          await _unload();
          if (e is SpeechException) rethrow;
          throw SpeechException('the voice could not be loaded (${e.runtimeType})');
        }
      });

  /// Sends one request to the worker and waits for its answer: `[id, 'ok'|'error', ...]`.
  Future<List<Object?>> _ask(List<Object?> request) {
    final id = _next++;
    final c = Completer<List<Object?>>();
    _pending[id] = c;
    _worker!.send([id, ...request]);
    return c.future.timeout(requestTimeout, onTimeout: () {
      _pending.remove(id);
      throw SpeechException('the voice took longer than ${requestTimeout.inSeconds} s');
    });
  }

  @override
  Future<PcmAudio> synthesize(String text) => _synthesize(text, const []);

  @override
  Future<PcmAudio> synthesizeNamed(String text, List<PhoneOverride> overrides) =>
      overrides.isEmpty ? synthesize(text) : _synthesize(text, List.of(overrides));

  Future<PcmAudio> _synthesize(String text, List<PhoneOverride> overrides) => _serial(() async {
        if (!_loaded) throw SpeechException('no voice is loaded');
        final sw = Stopwatch()..start();
        final List<Object?> reply;
        try {
          reply = await _ask(['say', text, if (overrides.isNotEmpty) overrides]);
        } on SpeechException {
          // A worker that did not answer in time is stopped: the next prompt is the phone's voice.
          await _unload();
          rethrow;
        }
        if (reply[1] != 'ok') throw SpeechException('${reply[2]}');
        final bytes = (reply[2] as TransferableTypedData).materialize().asUint8List();
        final samples = Int16List.sublistView(bytes);
        final rate = reply[3] as int;
        final sentences = reply[4] as int;
        final phonemeMs = reply[5] as int;
        final synthMs = reply[6] as int;
        final missing = reply[7] as int;
        final audio = PcmAudio(samples, rate);
        log?.call('Voice: $sentences sentence${sentences == 1 ? '' : 's'}, ${samples.length} samples '
            '(${(audio.duration.inMilliseconds / 1000).toStringAsFixed(1)} s) in ${sw.elapsedMilliseconds} ms '
            '(phonemes $phonemeMs ms, synthesis $synthMs ms${missing > 0 ? ', $missing phonemes the voice does not have' : ''})');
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
      // Once the worker has exited, freed native memory (hundreds of MB) is given back to the system: the allocator would keep it.
      if (exited != null) await exited.first.timeout(const Duration(seconds: 2), onTimeout: () => null);
      exited?.close();
      _heap('after free');
      _releaseMemory();
    }
  }

  CacheVoiceBindings? _bindings;

  /// Logs the C heap now (numbers only). Never throws: a heap that cannot be read is simply not logged.
  void _heap(String when, [String extra = '']) {
    try {
      final b = _bindings ??= CacheVoiceBindings.open(espeakLibraryPath);
      final bytes = b.heapAllocated();
      if (bytes >= 0) log?.call('Voice: heap ${(bytes / 1048576).toStringAsFixed(1)} MB $when$extra');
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

// ---- the worker isolate --------------------------------------------------------------------------------------------------

void _workerMain(SendPort main) {
  final port = ReceivePort();
  main.send(port.sendPort);
  so.OfflineTts? tts;
  PiperPhonemizer? phonemizer;
  var sampleRate = 22050;

  port.listen((Object? m) {
    final msg = m as List;
    final id = msg[0] as int;
    try {
      switch (msg[1] as String) {
        case 'load':
          final libDir = msg[10] as String?;
          so.initBindings(libDir);
          final config = PiperVoiceConfig.fromJsonString(File(msg[4] as String).readAsStringSync());
          sampleRate = config.sampleRate;
          phonemizer = PiperPhonemizer(config, NativeEspeak(msg[5] as String, bindings: CacheVoiceBindings.open(msg[11] as String?)));
          tts = so.OfflineTts(so.OfflineTtsConfig(
            model: so.OfflineTtsModelConfig(
              vits: so.OfflineTtsVitsModelConfig(
                model: msg[2] as String,
                tokens: msg[3] as String,
                noiseScale: msg[6] as double,
                noiseScaleW: msg[7] as double,
                lengthScale: msg[8] as double,
              ),
              numThreads: msg[9] as int,
              provider: 'cpu',
            ),
          ));
          main.send([id, 'ok']);
        case 'say':
          final t = tts;
          final p = phonemizer;
          if (t == null || p == null) throw StateError('no voice is loaded');
          final sw = Stopwatch()..start();
          var missing = 0;
          final sentences = p.sentences(
            msg[2] as String,
            overrides: msg.length > 3 ? msg[3] as List<PhoneOverride> : const [],
            onMissing: (_) => missing++,
          );
          final tokens = [for (final s in sentences) if (s.tokens.isNotEmpty) s.tokens];
          final phonemeMs = sw.elapsedMilliseconds;
          if (tokens.isEmpty) {
            main.send([id, 'ok', TransferableTypedData.fromList([Uint8List(0)]), sampleRate, 0, phonemeMs, 0, missing]);
            break;
          }
          sw.reset();
          final audio = t.generateWithConfig(text: '', config: so.OfflineTtsGenerationConfig(tokens: tokens, silenceScale: 1.0));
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
            tokens.length,
            phonemeMs,
            synthMs,
            missing,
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
