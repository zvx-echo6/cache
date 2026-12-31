import 'package:cache_llama/cache_llama.dart' show WarmResult;

import '../app_state.dart';
import '../chat/local_llama_backend.dart';
import '../chat/model_backend.dart';
import '../chat/prompt_read_ahead.dart';
import '../chat/tools_text.dart';
import 'litert_runtime.dart';
import 'litert_vocab.dart';

/// True when the active model of [app] is one the LiteRT engine answers with (LiteRT on, and a `.litertlm` file).
bool activeModelIsLiteRt(AppState app) => app.liteRtEnabled && app.active != null && AppState.isLiteRtModel(app.active!.path);

/// What the chat is wired to for the active model of [app]: no backend with no active model, the LiteRT backend for a `.litertlm`
/// model, the llama.cpp backend for every other. [queuePosition] is the server queue of the llama.cpp session; LiteRT has none, so
/// its position stream is null.
({ModelBackend? backend, Stream<int?>? queuePosition}) chatBackendFor(AppState app) {
  if (app.active == null) return (backend: null, queuePosition: null);
  Map<String, dynamic> extras() => app.activeSettings.requestExtras;
  if (activeModelIsLiteRt(app)) {
    return (backend: LiteRtBackend(app.liteRt, extras: extras, textTools: liteRtTextTools(app)), queuePosition: null);
  }
  return (backend: LocalLlamaBackend(app.session, extras: extras), queuePosition: app.session.queuePosition);
}

/// The architecture of the active model (`lfm2`, `gemma4`), from its file name or its GGUF header, as the LiteRT layer reads it; null
/// when there is no model or it is another family. Only the text tools switch (CACHE_TOOLS_TEXT) uses it.
String? toolFamilyFor(AppState app) {
  final a = app.active;
  return a == null ? null : (architectureOf(a.path) ?? ggufArchitecture(a.path));
}

/// The family the chat uses for text tools. Gemma LiteRT uses the structured tool definitions rendered by its chat template.
String? chatToolFamilyFor(AppState app) {
  if (!activeModelIsLiteRt(app)) return null;
  final family = toolFamilyFor(app);
  return family == 'gemma4' ? null : family;
}

/// The prompt read ahead's engine: the LiteRT runtime's while the active model is a `.litertlm` file, else [llama] (the engine
/// as it was). The choice is made at each call, so a model change takes effect at once.
class ChoosingReadAhead implements ReadAheadEngine {
  ChoosingReadAhead({required this.llama, required this.liteRt, required this.useLiteRt});

  final ReadAheadEngine llama;
  final ReadAheadEngine Function() liteRt;
  final bool Function() useLiteRt;

  ReadAheadEngine get _now => useLiteRt() ? liteRt() : llama;

  @override
  bool get isLoaded => _now.isLoaded;

  @override
  bool get questionRunning => _now.questionRunning;

  @override
  Future<WarmResult> warm(Map<String, dynamic> request, {bool checkOnly = false}) => _now.warm(request, checkOnly: checkOnly);

  @override
  void cancelWarm() => _now.cancelWarm();
}

/// The read ahead engine for [app]: [llama] unless the active model is a `.litertlm` file ([activeModelIsLiteRt]).
ReadAheadEngine readAheadEngineFor(AppState app, {required ReadAheadEngine llama, required bool Function() busy}) => ChoosingReadAhead(
      llama: llama,
      liteRt: () => LiteRtReadAhead(app.liteRt, extras: () => app.activeSettings.requestExtras, busy: busy),
      useLiteRt: () => activeModelIsLiteRt(app),
    );

/// The text tools switch (CACHE_TOOLS_TEXT) is on and the active model's call syntax is known: the same condition the Ask loop uses
/// to leave `tools` out of its requests, so the LiteRT backend hands the model's call text on for the loop's parser.
bool liteRtTextTools(AppState app) => toolsTextOn && ToolFamily.ofArchitecture(chatToolFamilyFor(app) ?? forcedToolFamily) != null;

/// Starts the prompt read ahead as soon as a LiteRT model is loaded (app start, a model change, a reload after the model was let go),
/// without waiting for Ask to open. [check] is called whenever the app's model state changes.
class LoadedReadAhead {
  LoadedReadAhead({required this.generation, required this.loadedModel, required this.start});

  /// [AppState.modelGeneration].
  final int Function() generation;

  /// The file name of the LiteRT model in memory now; null: none (or one is loading).
  final String? Function() loadedModel;

  /// Starts a read ([PromptReadAhead.start], which sits out a running question); [why] is for the log.
  final void Function(String why) start;

  int? _seen;
  String? _model;

  void check() {
    final model = loadedModel();
    final g = generation();
    if (model == null || g == _seen) return;
    final why = _model == null ? 'app start' : (_model == model ? 'model reload' : 'model change');
    _seen = g;
    _model = model;
    start(why);
  }
}

/// The LiteRT model in memory now ([LoadedReadAhead.loadedModel]).
String? loadedLiteRtModel(AppState app) =>
    app.loading == null && activeModelIsLiteRt(app) && app.liteRt.isLoaded ? app.active!.fileName : null;
