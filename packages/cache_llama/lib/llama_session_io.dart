import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'cache_llama_bindings.dart';
import 'llama_observation.dart';
import 'load_options.dart';
import 'partial_message.dart';
import 'warm_result.dart';
import 'warm_stop.dart';

/// Owns one loaded model. All native calls that can take time (load, start, token loop, parse) run
/// in a long-lived background isolate; [stop] calls cl_stop directly (it is thread-safe).
class LlamaSession {
  LlamaSession({this.observe});

  final LlamaObservationFactory? observe;
  int _workerGeneration = 0;

  Isolate? _isolate;
  SendPort? _toWorker;
  ReceivePort? _fromWorker;
  _Observed<Completer<void>>? _ready;
  int _nextId = 1;
  final Map<int, _Observed<Completer<Map<String, dynamic>>>> _loads = {};
  final Map<int, _Generation> _gens = {};
  final Map<int, _Observed<Completer<WarmResult>>> _warms = {};
  int? _warmId; // the read ahead in flight (not a check)
  final WarmStopPolicy _policy = WarmStopPolicy(); // what Stop does while a read ahead runs
  int _qid = 0; // the unique number of each question sent (cl_start_q / cl_cancel_question)
  int? _joinedGenId; // the question sent behind the read in flight, and its number
  int _joinedQid = 0;
  CacheLlamaBindings? _mainBindings; // only used for cl_stop
  int _handleAddress = 0;
  final Map<int, _Observed<Completer<String?>>> _frees = {};

  /// What the allocator gave back after the last [unload] (cl_release_free_memory's JSON), or null (not known, older library).
  String? lastFreeReport;

  /// The worker's entry point; tests give a stand-in.
  @visibleForTesting
  void Function(SendPort toMain) workerEntry = _workerMain;

  /// How long [unload] waits for the worker to say the model is freed.
  @visibleForTesting
  Duration freeTimeout = const Duration(seconds: 10);

  /// Starts the background isolate (tests: a stand-in worker without loading a model).
  @visibleForTesting
  Future<void> startWorker() => _ensureWorker();

  bool get isLoaded => _handleAddress != 0;

  /// A browser's call (the model there is the server's); a device loads its own model, so nothing to take.
  void adopt(String id) {}

  /// Where a generation waits on a server; the phone runs the model itself, so it never waits: always null.
  Stream<int?> get queuePosition => const Stream<int?>.empty();

  Future<void> _ensureWorker({LlamaObservationTicket? parent}) async {
    if (_ready != null) return _ready!.value.future;
    final observation = beginLlamaObservation(observe, LlamaOperation.workerStart, parent: parent);
    try {
      final generation = ++_workerGeneration;
      _ready = _Observed(Completer<void>(), observation, generation);
      final rp = ReceivePort();
      _fromWorker = rp;
      rp.listen(_onMessage);
      final errors = ReceivePort();
      errors.listen((dynamic e) {
        observation?.end(LlamaOutcome.failed, reason: LlamaReason.workerExit);
        beginLlamaObservation(observe, LlamaOperation.workerExit)?.end(LlamaOutcome.failed,
            reason: LlamaReason.workerExit, counters: LlamaCounters(workerGeneration: generation));
        _failAll('The model engine crashed: ${(e as List).first}');
      });
      observation?.event(LlamaPhase.queued, counters: LlamaCounters(workerGeneration: generation));
      _isolate = await Isolate.spawn(workerEntry, rp.sendPort, debugName: 'cache_llama', onError: errors.sendPort);
      return _ready!.value.future;
    } catch (_) {
      observation?.end(LlamaOutcome.failed, reason: LlamaReason.exception);
      rethrow;
    }
  }

  void _onMessage(dynamic m) {
    if (m is SendPort) {
      _toWorker = m;
      _ready!.value.complete();
      _ready!.observation?.end(LlamaOutcome.succeeded, counters: LlamaCounters(workerGeneration: _ready!.generation));
      return;
    }
    final msg = m as Map;
    final id = msg['id'] as int;
    switch (msg['type']) {
      case 'freed':
        final pending = _frees.remove(id);
        pending?.observation?.end(LlamaOutcome.succeeded,
            counters: LlamaCounters(requestId: id, workerGeneration: pending.generation));
        pending?.value.complete(msg['purge'] as String?);
      case 'loaded':
        final pending = _loads.remove(id);
        pending?.observation?.event(LlamaPhase.received,
            counters: LlamaCounters(requestId: id, workerGeneration: pending.generation));
        pending?.value.complete(msg.cast<String, dynamic>());
      case 'partial':
        final pending = _gens[id];
        if (pending != null) {
          pending.value.add(PartialMessage.fromJson(jsonDecode(msg['json'] as String) as Map<String, dynamic>));
          if (!pending.firstOutput) {
            pending.firstOutput = true;
            pending.observation?.event(LlamaPhase.firstPartial,
                counters: LlamaCounters(requestId: id, questionId: pending.questionId, workerGeneration: pending.generation));
          }
        }
      case 'final':
        final pending = _gens.remove(id);
        if (pending != null) {
          final result = PartialMessage.fromJson(jsonDecode(msg['json'] as String) as Map<String, dynamic>,
              isFinal: true,
              promptTokens: msg['promptTokens'] as int,
              generatedTokens: msg['generatedTokens'] as int,
              reusedTokens: msg['reusedTokens'] as int?,
              startMs: msg['startMs'] as int?,
              firstTokenMs: msg['firstTokenMs'] as int?,
              totalMs: msg['totalMs'] as int?,
              prefixNote: msg['prefixNote'] as String?);
          pending.value.add(result);
          pending.observation?.end(result.parseError == null ? LlamaOutcome.completedUnknown : LlamaOutcome.failed,
              reason: result.parseError == null ? LlamaReason.unknown : LlamaReason.decode,
              counters: LlamaCounters(requestId: id, questionId: pending.questionId, workerGeneration: pending.generation,
                  promptTokens: result.promptTokens, generatedTokens: result.generatedTokens, reusedTokens: result.reusedTokens));
        }
        pending?.value.close();
      case 'warmed':
        final pending = _warms.remove(id);
        var joined = false;
        if (id == _warmId) {
          joined = _policy.joined;
          _warmId = null;
          _policy.warmEnded();
        }
        pending?.value.complete(WarmResult(
          switch (msg['rc'] as int) {
            0 => WarmOutcome.covered,
            1 => WarmOutcome.read,
            2 => WarmOutcome.stopped,
            3 => WarmOutcome.skipped,
            _ => WarmOutcome.failed,
          },
          tokens: msg['tokens'] as int,
          joined: joined,
          error: msg['error'] as String?,
        ));
        pending?.observation?.end(switch (msg['rc'] as int) {
          0 || 1 => LlamaOutcome.succeeded,
          2 => LlamaOutcome.cancelled,
          3 => LlamaOutcome.skipped,
          _ => LlamaOutcome.failed,
        }, counters: LlamaCounters(requestId: id, workerGeneration: pending.generation,
            nativeCode: msg['rc'] as int, promptTokens: msg['tokens'] as int));
      case 'error':
        final pending = _gens.remove(id);
        pending?.value.addError(msg['contextFull'] == true
            ? ContextFullException(msg['error'] as String)
            : StateError(msg['error'] as String));
        pending?.observation?.end(LlamaOutcome.failed,
            reason: msg['contextFull'] == true ? LlamaReason.contextFull : LlamaReason.exception,
            counters: LlamaCounters(requestId: id, questionId: pending.questionId, workerGeneration: pending.generation));
        pending?.value.close();
    }
  }

  void _failAll(String why) {
    for (final pending in _loads.values) {
      pending.observation?.end(LlamaOutcome.failed, reason: LlamaReason.workerExit);
      pending.value.complete({'error': why});
    }
    _loads.clear();
    for (final pending in _gens.values) {
      pending.value.addError(StateError(why));
      pending.observation?.end(LlamaOutcome.failed, reason: LlamaReason.workerExit);
      pending.value.close();
    }
    _gens.clear();
    for (final pending in _warms.values) {
      pending.observation?.end(LlamaOutcome.failed, reason: LlamaReason.workerExit);
    }
    _endWarms(why);
    for (final pending in _frees.values) {
      pending.observation?.end(LlamaOutcome.failed, reason: LlamaReason.workerExit);
      pending.value.complete(null);
    }
    _frees.clear();
    _handleAddress = 0;
  }

  /// Loads the model (replacing a model loaded before). Throws a [StateError] with the reason on failure.
  /// On Android the CPU weights stay file-backed in the mmap; [repackWeights] repacks them instead, for measurement only (see
  /// cl_configure). [prefixDir]: where the fixed prompt start (system prompt and tools) is saved between runs; null: not saved.
  /// [prereadMbps]: the gentle pre-read rate in MB/s after the load (default [kDefaultPrereadMbps]; 0: off). [nUbatch]: test builds
  /// only, the context's n_ubatch (0: llama.cpp's default).
  Future<ModelInfo> load(String path, {int nCtx = 8192, bool repackWeights = false, String? prefixDir, int prereadMbps = kDefaultPrereadMbps, int nUbatch = 0}) async {
    final observation = beginLlamaObservation(observe, LlamaOperation.load);
    try {
    await _ensureWorker(parent: observation);
    final id = _nextId++;
    final c = Completer<Map<String, dynamic>>();
    final generation = _workerGeneration;
    _loads[id] = _Observed(c, observation, generation);
    _handleAddress = 0;
    _toWorker!.send({
      'type': 'load',
      'id': id,
      'path': path,
      'nCtx': nCtx,
      'options': llamaLoadOptions(prefixDir: prefixDir, repackWeights: repackWeights, prereadMbps: prereadMbps, nUbatch: nUbatch),
    });
    observation?.event(LlamaPhase.sent, counters: LlamaCounters(requestId: id, workerGeneration: generation));
    final r = await c.future;
    if (r['error'] != null) {
      observation?.end(LlamaOutcome.failed, reason: LlamaReason.unknown);
      throw StateError(r['error'] as String);
    }
    _handleAddress = r['handle'] as int;
    _mainBindings ??= CacheLlamaBindings.open();
    final info = ModelInfo.fromJson(jsonDecode(r['info'] as String) as Map<String, dynamic>);
    observation?.end(LlamaOutcome.succeeded, counters: LlamaCounters(requestId: id, workerGeneration: generation));
    return info;
    } catch (error) {
      observation?.end(LlamaOutcome.failed, reason: error is FormatException ? LlamaReason.decode : LlamaReason.exception);
      rethrow;
    }
  }

  /// Runs one generation. [request] is OpenAI style: {messages: [...], tools: [...]}.
  /// Emits the message parsed so far as tokens arrive, then a final message (isFinal = true).
  /// Cancelling the subscription stops the generation.
  Stream<PartialMessage> generate(Map<String, dynamic> request) {
    final observation = beginLlamaObservation(observe, LlamaOperation.generate);
    if (!isLoaded) {
      observation?.end(LlamaOutcome.failed, reason: LlamaReason.notLoaded);
      return Stream.error(StateError('No model is loaded'));
    }
    final id = _nextId++;
    final qid = ++_qid;
    _policy.questionQueued(); // behind a read ahead it waits and reuses it
    if (_warmId != null) {
      _joinedGenId = id;
      _joinedQid = qid;
    }
    late StreamController<PartialMessage> c;
    c = StreamController<PartialMessage>(onCancel: () {
      if (_gens.containsKey(id)) stop();
    });
    _gens[id] = _Generation(c, observation, _workerGeneration, qid);
    // "max_tokens" caps what one request generates; the worker counts the tokens (the native request ignores the key).
    final max = request['max_tokens'];
    // The stop epoch as of now (the question is queued): a stop that comes before the worker starts it, behind a read ahead for
    // example, ends it at once; a stop from before it was queued does not.
    final epoch = _handleAddress == 0 ? 0 : (_mainBindings?.clStopEpoch?.call(Pointer<Void>.fromAddress(_handleAddress)) ?? 0);
    try {
    _toWorker!.send({'type': 'generate', 'id': id, 'request': jsonEncode(request), 'maxTokens': max is int && max > 0 ? max : null, 'epoch': epoch, 'qid': qid});
      observation?.event(LlamaPhase.sent, counters: LlamaCounters(requestId: id, questionId: qid, workerGeneration: _workerGeneration));
    } catch (_) {
      observation?.end(LlamaOutcome.failed, reason: LlamaReason.exception);
      rethrow;
    }
    return c.stream;
  }

  /// Reads the prompt start of [request] (a request with no user message, as the app's tool loop builds it for the read ahead) into
  /// the model's cache ahead of the first question, and saves it as a prefix file (cl_warm). [checkOnly]: renders and tokenizes but
  /// decodes nothing, and says whether a read is needed ([WarmOutcome.covered] or [WarmOutcome.read] with the tokens to read).
  /// It runs in the worker isolate in order with the generations: a question sent while it reads waits behind it and then reuses
  /// what it read. It never loads the model: with none, or an older library, it is [WarmOutcome.skipped].
  Future<WarmResult> warm(Map<String, dynamic> request, {bool checkOnly = false}) {
    final observation = beginLlamaObservation(observe, checkOnly ? LlamaOperation.warmCheck : LlamaOperation.warm);
    if (!isLoaded || _toWorker == null) {
      observation?.end(LlamaOutcome.skipped, reason: LlamaReason.notLoaded);
      return Future.value(const WarmResult(WarmOutcome.skipped, error: 'no model is loaded'));
    }
    final id = _nextId++;
    final c = Completer<WarmResult>();
    _warms[id] = _Observed(c, observation, _workerGeneration);
    if (!checkOnly) {
      _warmId = id;
      _policy.warmQueued();
    }
    // The stop epoch as of now, read here on the main isolate as cl_stop is called from here: a stop between this send and the
    // worker's cl_warm (the worker may be busy) is then seen by cl_warm, which reads nothing.
    final epoch = _handleAddress == 0 ? 0 : (_mainBindings?.clStopEpoch?.call(Pointer<Void>.fromAddress(_handleAddress)) ?? 0);
    try {
    _toWorker!.send({'type': 'warm', 'id': id, 'request': jsonEncode(request), 'checkOnly': checkOnly, 'epoch': epoch});
      observation?.event(LlamaPhase.sent, counters: LlamaCounters(requestId: id, workerGeneration: _workerGeneration));
    } catch (_) {
      observation?.end(LlamaOutcome.failed, reason: LlamaReason.exception);
      rethrow;
    }
    return c.future;
  }

  /// Aborts a read ahead in flight (cl_stop: llama.cpp's abort hook and the check between batches). Not when a question was sent
  /// behind it: the question needs what the read gives, and cl_stop would reach it too. Thread-safe.
  void cancelWarm() {
    _policy.backgrounded(); // from now a Stop is a full stop again
    if (_warmId != null && _policy.canStopRead && _handleAddress != 0) {
      _warms[_warmId]?.observation?.event(LlamaPhase.stopRequested);
      _mainBindings?.clStop(Pointer<Void>.fromAddress(_handleAddress));
    }
  }

  void _endWarms(String why) {
    for (final c in _warms.values) {
      c.value.complete(WarmResult(WarmOutcome.skipped, error: why));
      c.observation?.end(LlamaOutcome.skipped, reason: LlamaReason.lifecycle);
    }
    _warms.clear();
    _warmId = null;
  }

  /// Ends the running generation early (the final message still arrives). Thread-safe.
  ///
  /// A question that joined a running read ahead is cancelled alone: the read goes on to the end and saves its prefix (cl_cancel_question;
  /// the question's stream ends at once, empty, as a stop before the first token does). A second Stop, a Stop with Cache in the
  /// background, and a Stop with no question joined are the native stop as always ([WarmStopPolicy]).
  void stop() {
    final observation = beginLlamaObservation(observe, LlamaOperation.stop);
    try {
    if (_handleAddress == 0) {
      observation?.end(LlamaOutcome.skipped, reason: LlamaReason.notLoaded);
      return;
    }
    observation?.event(LlamaPhase.stopRequested);
    final handle = Pointer<Void>.fromAddress(_handleAddress);
    final gen = _joinedGenId;
    if (_policy.onStop() == StopAction.cancelQuestion && _mainBindings?.clCancelQuestion != null && gen != null && _gens.containsKey(gen)) {
      _mainBindings!.clCancelQuestion!(handle, _joinedQid);
      final c = _gens.remove(gen);
      c?.value.add(const PartialMessage(isFinal: true));
      c?.observation?.end(LlamaOutcome.cancelled, reason: LlamaReason.lifecycle);
      c?.value.close();
      observation?.end(LlamaOutcome.completedUnknown);
      return;
    }
    _mainBindings?.clStop(handle);
    observation?.end(LlamaOutcome.completedUnknown);
    } catch (_) {
      observation?.end(LlamaOutcome.failed, reason: LlamaReason.exception);
      rethrow;
    }
  }

  void _stopNative() {
    if (_handleAddress != 0) _mainBindings?.clStop(Pointer<Void>.fromAddress(_handleAddress));
  }

  /// Frees the model's memory; the background isolate stays for the next [load]. A running generation is stopped first. Completes
  /// once the worker has freed the handle and asked the allocator to give the memory back ([lastFreeReport]), or after
  /// [freeTimeout]: what follows (a memory reading, the next load) sees the memory free.
  Future<void> unload() async {
    final observation = beginLlamaObservation(observe, LlamaOperation.unload);
    try {
    if (_toWorker == null) {
      observation?.end(LlamaOutcome.skipped, reason: LlamaReason.notLoaded);
      return;
    }
    _stopNative();
    _handleAddress = 0;
    for (final c in _gens.values) {
      c.value.close();
      c.observation?.end(LlamaOutcome.cancelled, reason: LlamaReason.lifecycle);
    }
    _gens.clear();
    _endWarms('the model was unloaded');
    // The worker frees the handle once the stopped generation has ended, then answers.
    final id = _nextId++;
    final done = Completer<String?>();
    _frees[id] = _Observed(done, observation, _workerGeneration);
    _toWorker!.send({'type': 'free', 'id': id});
    observation?.event(LlamaPhase.sent, counters: LlamaCounters(requestId: id, workerGeneration: _workerGeneration));
    lastFreeReport = await done.future.timeout(freeTimeout, onTimeout: () {
      _frees.remove(id);
      observation?.end(LlamaOutcome.timedOut, reason: LlamaReason.timeout);
      return null;
    });
    } catch (_) {
      observation?.end(LlamaOutcome.failed, reason: LlamaReason.exception);
      rethrow;
    }
  }

  /// Frees the model and ends the background isolate.
  Future<void> dispose() async {
    _stopNative();
    _toWorker?.send({'type': 'free'});
    _handleAddress = 0;
    for (final c in _gens.values) {
      c.value.close();
      c.observation?.end(LlamaOutcome.cancelled, reason: LlamaReason.lifecycle);
    }
    _gens.clear();
    _endWarms('the model was unloaded');
    // Let the worker free the handle before it is killed.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    _isolate?.kill(priority: Isolate.beforeNextEvent);
    _fromWorker?.close();
    _isolate = null;
    _toWorker = null;
    _fromWorker = null;
    _ready = null;
  }
}

// Observer metadata shares the original pending entry lifetime; no observer map,
// queue, transport message or native call is added.
class _Observed<T> {
  _Observed(this.value, this.observation, this.generation);
  final T value;
  final LlamaObservationTicket? observation;
  final int generation;
}
class _Generation extends _Observed<StreamController<PartialMessage>> {
  _Generation(super.value, super.observation, super.generation, this.questionId);
  final int questionId;
  bool firstOutput = false;
}

// ---------------------------------------------------------------- worker isolate

const int _kErrLen = 512;
const int _kTokenBuf = 1024;
const int _kJsonBuf = 4 * 1024 * 1024;

void _workerMain(SendPort toMain) {
  final rp = ReceivePort();
  toMain.send(rp.sendPort);
  final b = CacheLlamaBindings.open();
  Pointer<Void> handle = nullptr;
  final err = malloc<Uint8>(_kErrLen).cast<Utf8>();
  final tok = malloc<Uint8>(_kTokenBuf).cast<Utf8>();
  final json = malloc<Uint8>(_kJsonBuf).cast<Utf8>();

  String readJson(int n) => n < 0 ? '{"role":"assistant","content":""}' : json.toDartString();

  rp.listen((dynamic m) {
    final msg = m as Map;
    final id = msg['id'];
    switch (msg['type']) {
      case 'load':
        if (handle != nullptr) {
          b.clFree(handle);
          handle = nullptr;
        }
        // The app has one chat model at a time. A model an earlier Flutter engine of this process loaded (Android destroyed
        // the window and made a new one, the process lived on) was never freed: free it before loading, or both stay in
        // memory and Android kills the app.
        final left = b.clFreeAll();
        // ignore: avoid_print
        if (left > 0) print('cache_llama: freed $left model(s) an earlier engine of this process left loaded');
        final options = msg['options'] as String?;
        if (options != null && b.clConfigure != null) {
          final o = options.toNativeUtf8();
          b.clConfigure!(o);
          malloc.free(o);
        }
        final p = (msg['path'] as String).toNativeUtf8();
        // 0 threads: the native layer picks the fast cores itself.
        handle = b.clLoad(p, msg['nCtx'] as int, 0, err, _kErrLen);
        malloc.free(p);
        if (handle == nullptr) {
          toMain.send({'type': 'loaded', 'id': id, 'error': err.toDartString()});
        } else {
          final n = b.clInfo(handle, json, _kJsonBuf);
          toMain.send({'type': 'loaded', 'id': id, 'handle': handle.address, 'info': n < 0 ? '{}' : json.toDartString()});
        }
      case 'generate':
        if (handle == nullptr) {
          toMain.send({'type': 'error', 'id': id, 'error': 'No model is loaded'});
          break;
        }
        final clock = Stopwatch()..start();
        final req = (msg['request'] as String).toNativeUtf8();
        final rc = b.clStartQ != null
            ? b.clStartQ!(handle, req, msg['epoch'] as int, msg['qid'] as int, err, _kErrLen)
            : b.clStartE != null
                ? b.clStartE!(handle, req, msg['epoch'] as int, err, _kErrLen)
                : b.clStart(handle, req, err, _kErrLen);
        final startMs = clock.elapsedMilliseconds;
        malloc.free(req);
        if (rc != 0) {
          // -3: the prompt does not fit the context (the chat is full); any other code is a plain failure.
          toMain.send({'type': 'error', 'id': id, 'error': err.toDartString(), 'contextFull': rc == -3});
          break;
        }
        final maxTokens = msg['maxTokens'] as int?;
        var n = 0;
        int? firstTokenMs;
        while ((n = b.clNext(handle, tok, _kTokenBuf)) >= 0) {
          firstTokenMs ??= clock.elapsedMilliseconds;
          // The cap: the answer is what was generated up to it (cl_finish parses it as after a stop).
          final capped = maxTokens != null && b.clGeneratedTokens(handle) >= maxTokens;
          if (n > 0) {
            final pn = b.clPartial(handle, json, _kJsonBuf);
            if (pn >= 0) toMain.send({'type': 'partial', 'id': id, 'json': json.toDartString()});
          }
          if (capped) break;
        }
        if (n == -2) {
          toMain.send({'type': 'error', 'id': id, 'error': 'The model stopped with an error while answering'});
          break;
        }
        String? prefixNote;
        if (b.clPrefixNote != null && b.clPrefixNote!(handle, json, _kJsonBuf) > 0) prefixNote = json.toDartString();
        final fn = b.clFinish(handle, json, _kJsonBuf);
        toMain.send({
          'type': 'final',
          'id': id,
          'json': readJson(fn),
          'promptTokens': b.clPromptTokens(handle),
          'generatedTokens': b.clGeneratedTokens(handle),
          'reusedTokens': b.clReusedTokens?.call(handle),
          'startMs': startMs,
          'firstTokenMs': firstTokenMs,
          'totalMs': clock.elapsedMilliseconds,
          'prefixNote': prefixNote,
        });
      case 'warm':
        final checkOnly = msg['checkOnly'] == true;
        if (handle == nullptr || b.clWarm == null) {
          toMain.send({'type': 'warmed', 'id': id, 'rc': 3, 'tokens': 0, 'checkOnly': checkOnly});
          break;
        }
        final req = (msg['request'] as String).toNativeUtf8();
        final n = malloc<Int32>();
        n.value = 0;
        final rc = b.clWarm!(handle, req, checkOnly ? 1 : 0, msg['epoch'] as int, n, err, _kErrLen);
        final tokens = n.value;
        malloc.free(req);
        malloc.free(n);
        toMain.send({'type': 'warmed', 'id': id, 'rc': rc, 'tokens': tokens, 'checkOnly': checkOnly, 'error': rc < 0 ? err.toDartString() : null});
      case 'free':
        if (handle != nullptr) {
          b.clFree(handle);
          handle = nullptr;
        }
        // the freed memory back to the system, and what it changed (the app logs it)
        String? purge;
        final release = b.clReleaseFreeMemory;
        if (release != null && release(json, _kJsonBuf) >= 0) purge = json.toDartString();
        if (id != null) toMain.send({'type': 'freed', 'id': id, 'purge': purge});
    }
  });
}
