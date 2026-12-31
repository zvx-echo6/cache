/// Cache native LLM layer: llama.cpp with its chat engine, behind a small Dart API.
library;

export 'llama_session.dart' show LlamaSession;
export 'partial_message.dart' show PartialMessage, ModelInfo, ToolCall, ContextFullException;
export 'embedder.dart' show CacheEmbedder;
export 'embed_remote.dart' show EmbedHttp, EmbedRemoteException, ServerEmbedderState, ServerEmbedderStatus, embedRemote;
export 'load_options.dart' show llamaLoadOptions, kDefaultPrereadMbps;
export 'warm_result.dart' show WarmResult, WarmOutcome;
export 'warm_stop.dart' show WarmStopPolicy, StopAction;
export 'chat_template_io.dart' if (dart.library.js_interop) 'chat_template_web.dart';

export 'llama_observation.dart' show LlamaOperation, LlamaPhase, LlamaOutcome, LlamaReason, LlamaCounters, LlamaObservation, LlamaObservationFactory;
