// Web build: there is no llama.cpp in a browser. The model runs on the Cache server and this session talks to it over /api/llm v1
// (server/docs/llm-protocol.md), same origin, with the page's cookies. Same public API as llama_session_io.dart. On the web the
// `path` of [load] is the model id the server lists (GET /api/llm/models).
import 'load_options.dart' show kDefaultPrereadMbps;
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:web/web.dart' as web;

import 'llm_remote_events.dart';
import 'llama_observation.dart';
import 'llm_remote_unload.dart';
import 'partial_message.dart';
import 'warm_result.dart';

class LlamaSession {
  LlamaSession({this.observe});

  final LlamaObservationFactory? observe;

  /// The browser request boundary; tests can hold a response across disposal
  /// without touching a real server or the shared model.
  @visibleForTesting
  Future<web.Response> Function(String path, Map<String, dynamic> body, {web.AbortSignal? signal}) sendRequest = _post;

  String? _modelId;
  _Run? _run;
  _Run? _warm;
  final StreamController<int?> _queue = StreamController<int?>.broadcast();

  bool get isLoaded => _modelId != null;

  /// Takes [id] as the loaded model without asking the server to load anything: another tab loaded it there.
  void adopt(String id) {
    if (_modelId != id) cancelWarm();
    _modelId = id;
  }

  /// Where this session's generation waits: how many are ahead of it (1 is next), null when it is running or none waits.
  Stream<int?> get queuePosition => _queue.stream;

  void _queuePosition(int? position) {
    if (!_queue.isClosed) _queue.add(position);
  }

  /// Loads the model with this id on the server (replacing the one loaded before; the server has one for all browsers).
  /// Throws a [StateError] with the reason on failure.
  /// [repackWeights], [prefixDir] and [prereadMbps] are the phone's (the server decides for its own model): not used here.
  Future<ModelInfo> load(String path, {int nCtx = 8192, bool repackWeights = false, String? prefixDir, int prereadMbps = kDefaultPrereadMbps, int nUbatch = 0}) async {
    final observation = beginLlamaObservation(observe, LlamaOperation.load);
    var reason = LlamaReason.exception;
    try {
    cancelWarm();
    _modelId = null;
    final r = await sendRequest('/api/llm/load', {'v': 1, 'model': path, 'n_ctx': nCtx});
    observation?.event(LlamaPhase.received, counters: LlamaCounters(osCode: r.status));
    final body = await _text(r);
    if (!r.ok) reason = LlamaReason.transport;
    if (!r.ok) throw StateError(llmErrorMessage(body, 'The server could not load the model (HTTP ${r.status})'));
    final j = jsonDecode(body) as Map<String, dynamic>;
    final result = j['result'];
    if (j['ok'] != true || result is! Map) throw StateError(llmErrorMessage(body, 'The server sent no model information'));
    _modelId = path;
    final info = ModelInfo.fromJson(result.cast<String, dynamic>());
    observation?.end(LlamaOutcome.succeeded);
    return info;
    } catch (error) {
      observation?.end(LlamaOutcome.failed, reason: error is FormatException ? LlamaReason.decode : reason);
      rethrow;
    }
  }

  /// Runs one generation. [request] is OpenAI style: {messages: [...], tools: [...]}.
  /// Emits the message parsed so far as tokens arrive, then a final message (isFinal = true).
  /// Cancelling the subscription stops the generation.
  Stream<PartialMessage> generate(Map<String, dynamic> request) {
    final observation = beginLlamaObservation(observe, LlamaOperation.generate);
    final id = _modelId;
    if (id == null) {
      observation?.end(LlamaOutcome.failed, reason: LlamaReason.notLoaded);
      return Stream.error(StateError('No model is loaded'));
    }
    final run = _Run(observation);
    _run = run;
    late StreamController<PartialMessage> c;
    c = StreamController<PartialMessage>(onCancel: () {
      if (!run.finished) _abort(run);
    });
    unawaited(_pump(run, id, request, c));
    return c.stream;
  }

  /// Reads the stable prompt prefix on the host. It shares the host's model
  /// queue; cancellation closes only this warm request, never another tab's work.
  Future<WarmResult> warm(Map<String, dynamic> request, {bool checkOnly = false}) async {
    final observation = beginLlamaObservation(observe, checkOnly ? LlamaOperation.warmCheck : LlamaOperation.warm);
    final model = _modelId;
    if (model == null) {
      observation?.end(LlamaOutcome.skipped, reason: LlamaReason.notLoaded);
      return const WarmResult(WarmOutcome.skipped);
    }
    cancelWarm();
    final run = _Run(observation);
    _warm = run;
    try {
      final response = await sendRequest('/api/llm/warm', {'v': 1, 'model': model, 'request': request, 'check_only': checkOnly}, signal: run.abort.signal);
      if (run.aborted) {
        observation?.end(LlamaOutcome.cancelled, reason: LlamaReason.lifecycle);
        return const WarmResult(WarmOutcome.stopped);
      }
      observation?.event(LlamaPhase.received, counters: LlamaCounters(osCode: response.status));
      if (response.status == 404) {
        observation?.end(LlamaOutcome.skipped, reason: LlamaReason.unsupported);
        return const WarmResult(WarmOutcome.skipped);
      }
      if (!response.ok) throw StateError(llmErrorMessage(await _text(response), 'The server could not read the prompt'));
      final body = response.body;
      if (body == null) throw const FormatException('The server sent no warm result');
      await for (final line in _chunks(body).transform(utf8.decoder).transform(const LineSplitter())) {
        if (run.aborted) {
          observation?.end(LlamaOutcome.cancelled, reason: LlamaReason.lifecycle);
          return const WarmResult(WarmOutcome.stopped);
        }
        if (line.trim().isEmpty) continue;
        final result = parseLlmWarmEventLine(line);
        if (result == null) continue;
        observation?.end(switch (result.outcome) {
          WarmOutcome.covered || WarmOutcome.read => LlamaOutcome.succeeded,
          WarmOutcome.stopped => LlamaOutcome.cancelled,
          WarmOutcome.skipped => LlamaOutcome.skipped,
          WarmOutcome.failed => LlamaOutcome.failed,
        }, counters: LlamaCounters(promptTokens: result.tokens));
        return result;
      }
      throw StateError('The connection ended before the prompt read completed');
    } catch (error) {
      observation?.end(run.aborted ? LlamaOutcome.cancelled : LlamaOutcome.failed,
          reason: run.aborted ? LlamaReason.lifecycle : error is FormatException ? LlamaReason.decode : LlamaReason.transport);
      return run.aborted ? const WarmResult(WarmOutcome.stopped) : WarmResult(WarmOutcome.failed, error: '$error');
    } finally {
      run.finished = true;
      if (identical(_warm, run)) _warm = null;
    }
  }

  /// The receiver closing cancels this queue turn, including native prefill.
  void cancelWarm() {
    final run = _warm;
    if (run != null && !run.finished) _abort(run);
  }

  Future<void> _pump(_Run run, String id, Map<String, dynamic> request, StreamController<PartialMessage> c) async {
    void fail(Object e, {LlamaReason reason = LlamaReason.exception}) {
      run.observation?.end(LlamaOutcome.failed, reason: reason);
      if (!c.isClosed) c.addError(e);
    }

    try {
      final r = await sendRequest('/api/llm/generate', {'v': 1, 'model': id, 'request': request}, signal: run.abort.signal);
      if (run.aborted) return;
      run.observation?.event(LlamaPhase.received, counters: LlamaCounters(osCode: r.status));
      if (!r.ok) {
        fail(StateError(llmErrorMessage(await _text(r), 'The server could not start the answer (HTTP ${r.status})')), reason: LlamaReason.transport);
        return;
      }
      final body = r.body;
      if (body == null) {
        fail(StateError('The server sent no answer'), reason: LlamaReason.decode);
        return;
      }
      var ended = false;
      await for (final e in parseLlmEvents(_chunks(body))) {
        if (c.isClosed || run.aborted) return;
        run.state.see(e);
        switch (e) {
          case LlmStarted():
            _queuePosition(null);
            run.observation?.event(LlamaPhase.sent);
          case LlmQueued(:final position):
            _queuePosition(position);
            run.observation?.event(LlamaPhase.queued, counters: LlamaCounters(queuePosition: position));
          case LlmPartial(:final message):
            _queuePosition(null);
            c.add(message);
            if (!run.firstPartial) {
              run.firstPartial = true;
              run.observation?.event(LlamaPhase.firstPartial);
            }
          case LlmDone(:final message):
            _queuePosition(null);
            c.add(message);
            run.observation?.end(message.parseError == null ? LlamaOutcome.completedUnknown : LlamaOutcome.failed,
                reason: message.parseError == null ? LlamaReason.unknown : LlamaReason.decode,
                counters: LlamaCounters(promptTokens: message.promptTokens, generatedTokens: message.generatedTokens, reusedTokens: message.reusedTokens));
            ended = true;
          case LlmError():
            _queuePosition(null);
            fail(e.toException(), reason: e.code == 'context_full' ? LlamaReason.contextFull : LlamaReason.unknown);
            ended = true;
        }
        if (ended) break;
      }
      if (!ended && !run.aborted) fail(StateError('The connection to the model was cut off'), reason: LlamaReason.transport);
    } catch (e) {
      // Our own abort (stop or cancel) is not an error.
      if (!run.aborted) {
        fail(e is StateError ? e : StateError('The connection to the model failed: $e'),
            reason: e is FormatException ? LlamaReason.decode : LlamaReason.transport);
      }
    } finally {
      run.finished = true;
      if (identical(_run, run)) _run = null;
      _queuePosition(null);
      if (!c.isClosed) await c.close();
      run.observation?.end(run.aborted ? LlamaOutcome.cancelled : LlamaOutcome.completedUnknown,
          reason: run.aborted ? LlamaReason.lifecycle : LlamaReason.unknown);
    }
  }

  /// Ends the running generation early; the final message still arrives, as on the phone. Once the server has said the generation
  /// started, this asks it to stop that generation (by its id, so nobody else's) and goes on reading. Before that (still waiting in
  /// the queue, or being prepared) there is no id to stop, so the request is closed and the stream ends with no message.
  void stop() {
    final observation = beginLlamaObservation(observe, LlamaOperation.stop);
    final run = _run;
    if (run == null || run.aborted || run.stopping) {
      observation?.end(LlamaOutcome.skipped, reason: LlamaReason.unknown);
      return;
    }
    observation?.event(LlamaPhase.stopRequested);
    switch (run.state.stopAction) {
      case LlmStopAction.abort:
        _abort(run);
        observation?.end(LlamaOutcome.completedUnknown);
      case LlmStopAction.requestStop:
        run.stopping = true;
        unawaited(_requestStop(run, observation));
    }
  }

  Future<void> _requestStop(_Run run, LlamaObservationTicket? observation) async {
    try {
      final r = await sendRequest('/api/llm/stop', {'v': 1, 'id': run.state.id});
      observation?.event(LlamaPhase.received, counters: LlamaCounters(osCode: r.status));
      if (r.ok) {
        observation?.end(LlamaOutcome.completedUnknown);
        return;
      }
      observation?.end(LlamaOutcome.failed, reason: LlamaReason.transport);
    } catch (_) {
      observation?.end(LlamaOutcome.failed, reason: LlamaReason.transport);
    }
    // The server could not be told: close the request, which frees the server's turn all the same.
    _abort(run);
  }

  /// Closes the request. The server takes this generation out of the queue or stops it, and nobody else's is touched.
  void _abort(_Run run) {
    if (run.aborted) return;
    run.aborted = true;
    run.observation?.event(LlamaPhase.stopRequested);
    run.abort.abort();
  }

  /// Nothing is freed here (the server frees its own model): always null.
  String? get lastFreeReport => null;

  /// Frees the model on the server (it is shared by every browser, so for all of them), then forgets it here. Throws a [StateError]
  /// with the reason when the server could not do it; the model is then still loaded there, and this session keeps it.
  Future<void> unload() async {
    final observation = beginLlamaObservation(observe, LlamaOperation.unload);
    var reason = LlamaReason.exception;
    try {
    cancelWarm();
    stop();
    await unloadOnServer((path, body) async {
      final r = await sendRequest(path, body);
      observation?.event(LlamaPhase.received, counters: LlamaCounters(osCode: r.status));
      if (!r.ok) reason = LlamaReason.transport;
      return LlmHttpReply(r.status, await _text(r));
    });
    _modelId = null;
    observation?.end(LlamaOutcome.succeeded);
    } catch (_) {
      observation?.end(LlamaOutcome.failed, reason: reason);
      rethrow;
    }
  }

  Future<void> dispose() async {
    cancelWarm();
    final run = _run;
    if (run != null && !run.finished) _abort(run);
    _modelId = null;
    if (!_queue.isClosed) await _queue.close();
  }
}

class _Run {
  _Run(this.observation);
  final LlamaObservationTicket? observation;
  bool firstPartial = false;
  final web.AbortController abort = web.AbortController();
  final LlmRunState state = LlmRunState();
  bool stopping = false;
  bool aborted = false;
  bool finished = false;
}

Future<web.Response> _post(String path, Map<String, dynamic> body, {web.AbortSignal? signal}) {
  final init = web.RequestInit(
    method: 'POST',
    headers: {'Content-Type': 'application/json'}.jsify() as JSObject,
    body: jsonEncode(body).toJS,
    credentials: 'same-origin',
    signal: signal,
  );
  return web.window.fetch(path.toJS, init).toDart;
}

Future<String> _text(web.Response r) async => (await r.text().toDart).toDart;

/// The response body as it arrives (fetch's ReadableStream; package:http's browser client would hold the whole body back).
Stream<List<int>> _chunks(web.ReadableStream body) async* {
  final reader = body.getReader() as web.ReadableStreamDefaultReader;
  try {
    while (true) {
      final r = await reader.read().toDart;
      if (r.done) break;
      yield (r.value as JSUint8Array).toDart;
    }
  } finally {
    try {
      unawaited(reader.cancel().toDart.then((_) {}, onError: (Object _) {}));
    } catch (_) {}
  }
}
