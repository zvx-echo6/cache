import 'package:cache_llama/cache_llama.dart';

/// Where answers come from; tools and citation checks stay in the tool loop.
abstract class ModelBackend {
  /// [request] is OpenAI style: {messages: [...], tools: [...]}. Emits the assistant message parsed so
  /// far as it streams, then a final message (isFinal = true).
  Stream<PartialMessage> generate(Map<String, dynamic> request);

  /// Ends the running generation early (the final message still arrives).
  void stop();
}

/// Optional per-turn state. Side requests such as a generated chat title belong
/// to the preceding turn and do not start another one.
abstract interface class TurnModelBackend {
  void beginTurn();
}
