import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:cache_llama/cache_llama.dart';
import 'package:flutter/services.dart';

import '../chat/litert_test_options.dart';
import '../chat/model_backend.dart';
import '../chat/prompt_read_ahead.dart';
import '../platform/app_log.dart';
import 'litert_debug_log.dart';
import 'leading_close_think_stripper.dart';
import 'litert_vocab.dart';
import 'litertlm_header.dart';
import 'prompt_template.dart';
import 'tool_stream_guard.dart';

/// Tokens a request keeps free for the answer: a prompt that leaves less than this in the context is refused up front.
const int kLiteRtAnswerReserve = 512;

/// The engine itself refused a load (not the file or the prompt template before it).
class LiteRtEngineLoadError extends StateError {
  LiteRtEngineLoadError(super.message);
}

/// The LiteRT-LM chat path (Android and iOS, unless built with CACHE_LITERT=false; see litert_flag.dart). A .litertlm
/// model is rendered by the native template layer ([PromptTemplate], cl_tmpl_*, over a vocabulary-only GGUF), decoded by the LiteRT
/// engine behind the `cache/litert` channel (android/app/src/litert), and its output is parsed by the same layer, so the Ask loop
/// sees the same messages as with llama.cpp.
///
/// The channel contract (the Kotlin bridge implements exactly this; all offsets are UTF-16 string indexes):
///
/// MethodChannel `cache/litert`
/// - `load {path: String, maxNumTokens: int, cacheDir: String}` -> `{backend: 'cpu'|'gpu', loadMs: int}`; PlatformException on failure.
/// - `generate {id: int, prompt: String, split: int, maxTokens: int?, temperature: double?, checkpoint: bool?}` -> null at once (queued); the work
///   runs on the bridge's one worker thread, behind any warm in flight, and answers on the event channel. `split` is where the
///   last control token starts (0: none): the head before it is prefilled into a checkpoint, the tail is streamed.
///   `checkpoint` false (a side question; default true): an existing checkpoint is reused, the head is not kept as a new one.
/// - `generateBanned {id: int, prompt: String, banIds: List<int>, maxTokens: int?, temperature: double?}` -> as `generate`, for the
///   final try: the text goes whole through a Conversation whose template adds nothing, with those token ids suppressed. No
///   checkpoint is reused or kept.
/// - `warm {id: int, prefix: String, temperature: double?, checkOnly: bool, fresh: bool, chat: bool}` -> `{outcome: 'covered'|'read'|'stopped', tokens: int?}`
///   after the work is done (checkOnly: at once, in worker order). `prefix` is prefilled into the bridge's one checkpoint slot (later
///   question heads replace it). 'covered': the checkpoint holds it already, alone or extended. 'read': checkOnly says it still
///   has to be read, otherwise it was read. 'stopped': cancelled before it was whole.
///   `fresh` (a chat with no messages yet, the request's `cache_fresh_chat`): only the prefix itself counts as held, so another
///   chat's checkpoint is replaced.
///   `chat` (the request's `cache_chat_checkpoint`): the prefix is the chat's history, not the prompt start, so the checkpoint it
///   leaves is a chat one.
/// - `cancel {id: int}` -> null: ends that request alone (a running one stops and answers a done event; a queued one is dropped
///   and answers a done event with `cancelled: true`; a warm answers its method result 'stopped'). An unknown id is ignored.
/// - `stop` -> null: ends everything running or queued, the warm included.
/// - `unload` -> null.
///
/// EventChannel `cache/litert/stream`, one map per event, each with the request's `id`:
/// - `{id, chunk: String}`: text as the model writes it.
/// - `{id, done: true, prefillMs: int, firstTokenMs: int (-1: none), totalMs: int, reusedChars: int, checkpoint: 'warm'|'chat'|'none',
///   chunks: int, cancelled: bool?, contextCut: bool?}`: the end (also after a cancel or the token cap).
/// - `{id, error: String, code: String?}`: the end by failure; `code` 'context_full' when the model's token limit was reached.
/// - `{log: String, level: 'info'|'warning'}` (no id): a line of the bridge's own, for the app log.
class LiteRtRuntime {
  LiteRtRuntime({
    MethodChannel? channel,
    EventChannel? events,
    PromptTemplate Function(String vocabGguf, String? template)? loadTemplate,
    LiteRtLmHeader Function(String path)? readHeader,
    String? Function(String modelPath, Iterable<String> extraGgufs)? findVocab,
    List<int> Function(String vocabGguf)? findBanIds,
    this.unloadWait = const Duration(seconds: 3),
    LiteRtDebugLog? debugLog,
  })  : _dbg = debugLog ?? LiteRtDebugLog(),
        _channel = channel ?? const MethodChannel('cache/litert'),
        _events = events ?? const EventChannel('cache/litert/stream'),
        _loadTemplate = loadTemplate ?? NativePromptTemplate.load,
        _readHeader = readHeader ?? LiteRtLmHeader.fromFile,
        _findVocab = findVocab ?? ((p, g) => findLiteRtVocab(p, extraGgufs: g)),
        _findBanIds = findBanIds ?? ((v) => ggufTokenIds(v, _kToolCallTokens));

  final LiteRtDebugLog _dbg; // off unless CACHE_LITERT_DEBUG_LOG
  final MethodChannel _channel;
  final EventChannel _events;
  final PromptTemplate Function(String vocabGguf, String? template) _loadTemplate;
  final LiteRtLmHeader Function(String path) _readHeader;
  final String? Function(String modelPath, Iterable<String> extraGgufs) _findVocab;
  final List<int> Function(String vocabGguf) _findBanIds;

  /// The loaded model's tool-call start and end tokens (looked up in its vocabulary), and whether the engine puts a start token in
  /// front of the text it is given.
  List<int> _banIds = const [];
  bool _hasStartToken = false;
  static final Set<String> _kToolCallTokens = {...ToolStreamGuard.openMarkers, ...ToolStreamGuard.closeMarkers};

  /// How many tokens the final try suppresses for the loaded model.
  int get bannedTokenCount => _tmpl == null ? 0 : _banIds.length;

  /// How long an unload waits for a stopped generation to end before it frees the template anyway.
  final Duration unloadWait;

  final StreamController<Map<Object?, Object?>> _bus = StreamController.broadcast(sync: true);
  final WarmStopPolicy _policy = WarmStopPolicy(); // what Stop does while a read ahead runs
  StreamSubscription<dynamic>? _eventSub;
  PromptTemplate? _tmpl;
  String _backend = 'cpu';
  int _nCtx = 0;
  int _nextId = 1;
  _Gen? _gen;
  _Warm? _warm;

  bool get isLoaded => _tmpl != null;

  /// The backend the bridge said it loaded with ('cpu' or 'gpu').
  String get backend => _backend;

  /// A generation is running (or about to).
  bool get isGenerating => _gen != null;

  /// Loads [path] (a .litertlm file). The template layer's vocabulary is [vocab] when given, else found beside the model
  /// ([findLiteRtVocab]: the `.litertlm.vocab` sidecar, then a chat GGUF of the same architecture in the folder or in [extraGgufs]).
  /// The chat template is the .litertlm's own Jinja when it has one, else the vocabulary file's; [preferVocabTemplate] reverses
  /// that. [backend] ('cpu' or 'gpu', the bench's choice) is sent with the load when given; the bridge answers with the one it
  /// used. Returns what the app shows for a loaded model. Throws a [StateError] with the reason on failure.
  Future<ModelInfo> load(
    String path, {
    required int nCtx,
    required String cacheDir,
    String? vocab,
    Iterable<String> extraGgufs = const [],
    bool preferVocabTemplate = false,
    String? backend,
  }) async {
    await unload();
    final LiteRtLmHeader header;
    try {
      header = _readHeader(path);
    } on FormatException catch (e) {
      throw StateError('Cannot read the .litertlm file: ${e.message}');
    }
    if (header.hasPromptTemplates) {
      throw StateError('This .litertlm file has its own prompt templates (turn prefixes the engine adds), which Cache does not support yet');
    }
    final vocabFile = vocab ?? _findVocab(path, extraGgufs);
    if (vocabFile == null) {
      throw StateError('A .litertlm model needs its vocabulary beside it ($path.vocab), or a Gemma 4 or LFM2 chat .gguf model in the models folder');
    }
    final own = header.jinjaTemplate;
    final template = preferVocabTemplate || own == null || own.isEmpty ? null : own;
    final PromptTemplate tmpl;
    try {
      tmpl = _loadTemplate(vocabFile, template);
    } on StateError catch (e) {
      throw StateError('The prompt template could not be loaded: ${e.message}');
    }
    try {
      _eventSub ??= _events.receiveBroadcastStream().listen((e) {
        if (e is! Map) return;
        final line = e['log'];
        if (line is! String) return _bus.add(e);
        // The bridge's own lines (load, Metal steps, failures, requests): into the app log as they come, so a run that dies keeps them.
        e['level'] == 'warning' ? logWarning('LiteRT native: $line') : logInfo('LiteRT native: $line');
      });
      final r = await _channel.invokeMapMethod<String, dynamic>('load', {'path': path, 'maxNumTokens': nCtx, 'cacheDir': cacheDir, 'backend': ?backend});
      _backend = (r?['backend'] as String?) ?? 'cpu';
    } on PlatformException catch (e) {
      tmpl.dispose();
      throw LiteRtEngineLoadError(e.message ?? 'The LiteRT engine did not load the model');
    } on MissingPluginException {
      tmpl.dispose();
      throw StateError('This build has no LiteRT engine');
    }
    _tmpl = tmpl;
    _nCtx = nCtx;
    _banIds = _findBanIds(vocabFile);
    _hasStartToken = header.hasStartToken;
    final stem = path.split(RegExp(r'[\\/]')).last.replaceFirst(RegExp(r'\.litertlm$', caseSensitive: false), '');
    return ModelInfo(description: stem, nCtx: nCtx, chatFormat: 'litert', supportsTools: true);
  }

  /// Frees the engine: a running generation is stopped and waited for, a read in flight is ended.
  Future<void> unload() async {
    final t = _tmpl;
    _tmpl = null;
    if (t == null) return;
    final running = _gen?.finished.future;
    _call('stop');
    if (running != null) await running.timeout(unloadWait, onTimeout: () {});
    try {
      await _channel.invokeMethod<void>('unload');
    } catch (_) {
      // The engine is gone with the app's process anyway.
    }
    t.dispose();
  }

  void _call(String method, [Map<String, dynamic>? args]) {
    unawaited(_channel.invokeMethod<void>(method, args).then<void>((_) {}, onError: (Object _) {}));
  }

  /// Ends the running generation early (the final message still arrives). A question that joined a read ahead is cancelled alone,
  /// and the read goes on ([WarmStopPolicy]); any other Stop ends everything running, a read included.
  void stop() {
    if (_tmpl == null) return;
    final g = _gen;
    g?.stopped = true;
    if (_policy.onStop() == StopAction.cancelQuestion && g != null && g.joined) {
      _call('cancel', {'id': g.id});
      g.cancelAlone();
      return;
    }
    _call('stop');
  }

  /// Aborts a read ahead in flight, unless a question is waiting behind it (it needs what the read gives).
  void cancelWarm() {
    _policy.backgrounded(); // from now a Stop is a full stop again
    final w = _warm;
    if (w != null && _policy.canStopRead) _call('cancel', {'id': w.id});
  }

  /// Runs one generation: [request] is OpenAI style, as for the llama path. Emits the message parsed so far, then a final one.
  Stream<PartialMessage> generate(Map<String, dynamic> request, {bool textTools = false}) {
    final tmpl = _tmpl;
    if (tmpl == null) return Stream.error(StateError('No model is loaded'));
    if (_gen != null) return Stream.error(StateError('The model is already answering'));
    final gen = _gen = _Gen(_nextId++);
    _policy.questionQueued(); // behind a read ahead it waits and reuses it
    gen.joined = _warm != null;
    late StreamController<PartialMessage> c;
    var running = true;
    c = StreamController<PartialMessage>(onCancel: () {
      if (running) stop();
    });
    unawaited(() async {
      try {
        await _answer(tmpl, request, gen, c, textTools: textTools);
      } catch (e) {
        if (!c.isClosed) c.addError(e is StateError || e is ContextFullException ? e : StateError(e.toString()));
      } finally {
        running = false;
        _gen = null;
        gen.finished.complete();
        if (!c.isClosed) await c.close();
      }
    }());
    return c.stream;
  }

  /// The final try ([kBanCallsKey]) with the model's tool-call tokens suppressed; if the engine cannot do that, the plain request.
  Future<void> _answer(PromptTemplate tmpl, Map<String, dynamic> request, _Gen gen, StreamController<PartialMessage> c, {required bool textTools}) async {
    final ban = request[kBanCallsKey] == true ? _banIds : const <int>[];
    if (ban.isNotEmpty) {
      try {
        return await _run(tmpl, request, gen, c, textTools: textTools, banIds: ban);
      } on ContextFullException {
        rethrow;
      } catch (e) {
        logError('LiteRT: the final try with suppressed tokens failed, trying without: $e');
      }
      if (gen.stopped) {
        c.add(const PartialMessage(isFinal: true));
        return;
      }
      gen
        ..id = _nextId++
        ..done = Completer();
    }
    await _run(tmpl, request, gen, c, textTools: textTools);
  }

  Future<void> _run(PromptTemplate tmpl, Map<String, dynamic> request, _Gen gen, StreamController<PartialMessage> c, {bool textTools = false, List<int> banIds = const []}) async {
    final clock = Stopwatch()..start();
    final rendered = tmpl.render(request);
    if (rendered.promptTokens + kLiteRtAnswerReserve > _nCtx) {
      throw ContextFullException('the prompt is ${rendered.promptTokens} tokens, the context $_nCtx');
    }
    // The r3 LFM2.5 template ends the prompt with an open <think> even with thinking off: the parser takes text as reasoning until
    // it sees the close, so it is told the model's output follows it.
    final fedClose = rendered.prompt.trimRight().endsWith('<think>');
    if (fedClose) tmpl.feed('</think>');
    // The test-only final try: the closing marker goes into the prompt too, so the model starts in answer text.
    var prompt = fedClose && request[kCloseThinkKey] == true ? '${rendered.prompt}</think>' : rendered.prompt;
    // The engine adds its own start token: a second one from the template breaks the output.
    if (banIds.isNotEmpty && _hasStartToken) prompt = prompt.replaceFirst(RegExp(r'^(<\|startoftext\|>|<bos>)'), '');
    final id = gen.id;
    final max = request['max_tokens'];
    final temp = request['temperature'];
    // The model also writes the closer as its first output: it is dropped before the guard, raw and the parser see it.
    final stripper = fedClose ? LeadingCloseThinkStripper() : null;
    final guard = ToolStreamGuard(cutAtOpen: rendered.stopOnToolOpen);
    final raw = StringBuffer(); // the text the guard let through, as the engine wrote it (text tools only)
    final engineText = StringBuffer(); // debug log only: every chunk as received
    var chunkCount = 0;
    void process(String text, int ci) {
      if (text.isEmpty) return;
      final step = guard.add(text);
      _dbg.guard(id, ci, text, step.feed, step.cancel);
      if (step.feed.isNotEmpty) {
        raw.write(step.feed);
        final m = tmpl.feed(step.feed);
        c.add(textTools ? _asToolText(m, raw.toString(), done: false) : m);
      }
      if (step.cancel) _call('cancel', {'id': id});
    }

    final sub = _bus.stream.listen((e) {
      if (e['id'] != id || gen.done.isCompleted) return;
      if (e['error'] != null || e['done'] == true) {
        gen.done.complete(e);
        return;
      }
      final chunk = e['chunk'];
      if (chunk is! String || c.isClosed) return;
      final ci = chunkCount++;
      if (_dbg.enabled) {
        engineText.write(chunk);
        _dbg.chunk(id, ci, chunk);
      }
      process(stripper == null ? chunk : stripper.add(chunk), ci);
    });
    final split = banIds.isEmpty ? _chars(prompt, rendered.split) : 0;
    _dbg.request(id: id, prompt: prompt, split: split, maxTokens: max, temperature: temp, fedCloseThink: fedClose);
    try {
      try {
        await _channel.invokeMethod<void>(banIds.isEmpty ? 'generate' : 'generateBanned', {
          'id': id,
          'prompt': prompt,
          if (banIds.isEmpty) 'split': split else 'banIds': banIds,
          'maxTokens': max is int && max > 0 ? max : null,
          'temperature': temp is num ? temp.toDouble() : null,
          if (banIds.isEmpty) 'checkpoint': request['cache_side_request'] != true,
        });
      } on MissingPluginException {
        throw StateError('This build has no LiteRT engine');
      } on PlatformException catch (e) {
        throw StateError(e.message ?? 'The LiteRT engine did not start the answer');
      }
      final ev = await gen.done.future;
      if (ev['alone'] == true || ev['error'] != null) {
        _dbg.end(id, engineText: engineText.toString(), raw: raw.toString(), event: ev, chunks: chunkCount);
      }
      if (ev['alone'] == true) {
        c.add(const PartialMessage(isFinal: true)); // as a stop before the first token ends a question on the llama path
        return;
      }
      if (ev['error'] != null) {
        final msg = ev['error'].toString();
        throw ev['code'] == 'context_full' ? ContextFullException(msg) : StateError(msg);
      }
      final held = stripper?.flush() ?? '';
      if (held.isNotEmpty) process(held, chunkCount);
      final rest = guard.flush();
      raw.write(rest);
      _dbg.end(id, engineText: engineText.toString(), raw: raw.toString(), event: ev, chunks: chunkCount);
      final finMsg = tmpl.finish(rest);
      final fin = textTools ? _asToolText(finMsg, raw.toString(), done: true) : finMsg;
      final reusedChars = math.max(0, (ev['reusedChars'] as int?) ?? 0);
      final reused = reusedChars == 0
          ? 0
          : math.min(rendered.promptTokens, tmpl.count(prompt.substring(0, math.min(reusedChars, prompt.length))));
      final first = ev['firstTokenMs'] as int?;
      c.add(PartialMessage(
        content: fin.content,
        reasoning: fin.reasoning,
        toolCalls: fin.toolCalls,
        isFinal: true,
        parseError: fin.parseError,
        promptTokens: rendered.promptTokens,
        generatedTokens: tmpl.count(guard.fedText),
        reusedTokens: reused,
        startMs: ev['prefillMs'] as int?,
        firstTokenMs: first == null || first < 0 ? null : first,
        totalMs: (ev['totalMs'] as int?) ?? clock.elapsedMilliseconds,
        prefixNote: 'LiteRT $_backend reused $reused of ${rendered.promptTokens} tokens (checkpoint: ${ev['checkpoint'] ?? 'none'})',
        cutByContext: ev['contextCut'] == true,
      ));
    } finally {
      await sub.cancel();
    }
  }

  /// The UTF-16 index of the UTF-8 byte offset [bytes] in [text] (the template layer counts bytes, the bridge's strings are UTF-16).
  static int _chars(String text, int bytes) {
    if (bytes <= 0) return 0;
    final all = utf8.encode(text);
    return utf8.decode(Uint8List.sublistView(all, 0, math.min(bytes, all.length)), allowMalformed: true).length;
  }

  /// Reads the start of the prompt that every question shares (the system prompt and the tool schemas) into the engine's
  /// checkpoint slot ahead of the first question ([request]: the app's warm request, no user message). [checkOnly]: only says
  /// whether a
  /// read is needed ([WarmOutcome.covered], or [WarmOutcome.read] with the tokens to read). It queues behind a running read in the
  /// engine; a question sent while it reads waits behind it and reuses it ([WarmResult.joined]). Never loads the model.
  Future<WarmResult> warm(Map<String, dynamic> request, {bool checkOnly = false}) async {
    final tmpl = _tmpl;
    if (tmpl == null) return const WarmResult(WarmOutcome.skipped, error: 'no model is loaded');
    // Rendering restarts the parser a running generation feeds.
    if (_gen != null) return const WarmResult(WarmOutcome.skipped, error: 'a question is answering');
    if (!checkOnly && _warm != null) return const WarmResult(WarmOutcome.skipped, error: 'a read is already running');
    final String? prefix;
    final int tokens;
    try {
      prefix = _warmPrefix(tmpl, request);
      tokens = prefix == null ? 0 : tmpl.count(prefix);
    } on StateError catch (e) {
      return WarmResult(WarmOutcome.failed, error: e.message);
    }
    if (prefix == null || prefix.isEmpty) return const WarmResult(WarmOutcome.skipped, error: 'the prompt has no start to read');
    final id = _nextId++;
    if (!checkOnly) {
      _warm = _Warm(id);
      _policy.warmQueued();
    }
    final temp = request['temperature'];
    WarmOutcome outcome;
    var read = 0;
    String? error;
    try {
      final r = await _channel.invokeMapMethod<String, dynamic>('warm', {
        'id': id,
        'prefix': prefix,
        'temperature': temp is num ? temp.toDouble() : null,
        'checkOnly': checkOnly,
        'fresh': request['cache_fresh_chat'] == true,
        'chat': request['cache_chat_checkpoint'] == true,
      });
      switch (r?['outcome']) {
        case 'covered':
          outcome = WarmOutcome.covered;
        case 'read':
          outcome = WarmOutcome.read;
          read = (r?['tokens'] as int?) ?? tokens;
        case 'stopped':
          outcome = WarmOutcome.stopped;
          read = (r?['tokens'] as int?) ?? 0;
        default:
          outcome = WarmOutcome.failed;
          error = 'the engine gave no outcome';
      }
    } on MissingPluginException {
      outcome = WarmOutcome.skipped;
      error = 'this build has no LiteRT engine';
    } on PlatformException catch (e) {
      outcome = WarmOutcome.failed;
      error = e.message ?? e.code;
    }
    var joined = false;
    if (!checkOnly) {
      joined = _policy.joined;
      _policy.warmEnded();
      _warm = null;
    }
    return WarmResult(outcome, tokens: read, joined: joined, error: error);
  }

  /// The text of the prompt start that every question shares, cut where a control token starts (a token boundary, so the cut text
  /// tokenizes the same alone as inside the whole prompt). The request is rendered twice with different one-word questions; what the
  /// two prompts share, up to the last control token starting inside it, is the start. Null when there is none.
  static String? _warmPrefix(PromptTemplate tmpl, Map<String, dynamic> request) {
    RenderedPrompt render(String q) => tmpl.render({
          ...request,
          'messages': [
            for (final m in (request['messages'] as List? ?? const [])) m,
            {'role': 'user', 'content': q},
          ],
        });
    final a = render('a'), b = render('b');
    final ba = utf8.encode(a.prompt), bb = utf8.encode(b.prompt);
    var common = 0;
    while (common < ba.length && common < bb.length && ba[common] == bb[common]) {
      common++;
    }
    final inB = b.controls.toSet();
    var cut = 0;
    for (final c in a.controls) {
      if (c > cut && c <= common && inB.contains(c)) cut = c;
    }
    if (cut == 0) return null;
    return utf8.decode(Uint8List.sublistView(ba, 0, cut), allowMalformed: true);
  }
}

class _Gen {
  _Gen(this.id);
  int id;

  /// Stop was asked for.
  bool stopped = false;

  /// A question sent behind a read ahead in flight.
  bool joined = false;

  /// The bridge's end event, or the local end of a question cancelled alone.
  Completer<Map<Object?, Object?>> done = Completer();
  final Completer<void> finished = Completer();

  void cancelAlone() {
    if (!done.isCompleted) done.complete({'alone': true});
  }
}

class _Warm {
  _Warm(this.id);
  final int id;
}

/// The [ModelBackend] of a .litertlm model. [extras] are the loaded model's own request settings, as for the llama backend.
class LiteRtBackend implements CallBanBackend {
  LiteRtBackend(this.runtime, {this.extras, this.textTools = false});

  final LiteRtRuntime runtime;
  final Map<String, dynamic> Function()? extras;

  /// The text tools switch (CACHE_TOOLS_TEXT) is on for this model: the request carries no `tools`, the model writes its calls as text,
  /// and the runtime hands that text on whole (call spans in the content, none in toolCalls) for the loop's own parser
  /// ([withParsedToolCalls]).
  final bool textTools;

  @override
  Stream<PartialMessage> generate(Map<String, dynamic> request) {
    final e = extras?.call();
    return runtime.generate(e == null || e.isEmpty ? request : {...e, ...request}, textTools: textTools);
  }

  @override
  void stop() => runtime.stop();

  @override
  int get bannedTokenCount => runtime.bannedTokenCount;
}

/// The read ahead's engine for a .litertlm model: the runtime, with the loaded model's own request settings put into the request as a
/// question's are.
class LiteRtReadAhead implements ReadAheadEngine {
  LiteRtReadAhead(this.runtime, {this.extras, this.busy});

  final LiteRtRuntime runtime;
  final Map<String, dynamic> Function()? extras;

  /// The chat is answering a question now; null: the runtime's own generation.
  final bool Function()? busy;

  @override
  bool get isLoaded => runtime.isLoaded;

  @override
  bool get questionRunning => busy?.call() ?? runtime.isGenerating;

  @override
  Future<WarmResult> warm(Map<String, dynamic> request, {bool checkOnly = false}) {
    final e = extras?.call();
    return runtime.warm(e == null || e.isEmpty ? request : {...e, ...request}, checkOnly: checkOnly);
  }

  @override
  void cancelWarm() => runtime.cancelWarm();
}

/// Text tools: [m] (the template layer's message for the text so far) with the model's own tool-call text kept in the content and
/// no calls in it. The call text goes to the loop's parser ([withParsedToolCalls]) as the model wrote it. [raw] is everything the
/// guard let through. The template layer may take a call span out of the content (or read it into [PartialMessage.toolCalls]
/// itself); then the span is put back, from the first opening in [raw] on. A final text whose last call has no
/// closing gets it (an engine that stops at the closing token does not return it), as the template layer's own finish does.
PartialMessage _asToolText(PartialMessage m, String raw, {required bool done}) {
  const pairs = [('<|tool_call>', '<tool_call|>'), ('<|tool_call_start|>', '<|tool_call_end|>')];
  var content = m.content;
  if (!pairs.any((p) => content.contains(p.$1))) {
    var first = -1;
    for (final p in pairs) {
      final i = raw.indexOf(p.$1);
      if (i >= 0 && (first < 0 || i < first)) first = i;
    }
    if (first >= 0) content += raw.substring(first);
  }
  if (done) {
    var best = -1;
    String? close;
    for (final p in pairs) {
      final o = content.lastIndexOf(p.$1);
      if (o > best) {
        best = o;
        close = p.$2;
      }
    }
    if (close != null && !content.substring(best).contains(close)) content += close;
  }
  return PartialMessage(
    content: content,
    reasoning: m.reasoning,
    isFinal: m.isFinal,
    parseError: m.parseError,
    promptTokens: m.promptTokens,
    generatedTokens: m.generatedTokens,
    reusedTokens: m.reusedTokens,
    startMs: m.startMs,
    firstTokenMs: m.firstTokenMs,
    totalMs: m.totalMs,
    prefixNote: m.prefixNote,
    cutByContext: m.cutByContext,
  );
}
