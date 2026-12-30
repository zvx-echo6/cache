import 'package:cache_llama/cache_llama.dart';

/// Where answers come from. A remote backend can be added later; the tool loop only sees this.
abstract class ModelBackend {
  /// [request] is OpenAI style: {messages: [...], tools: [...]}. Emits the assistant message parsed so
  /// far as it streams, then a final message (isFinal = true).
  Stream<PartialMessage> generate(Map<String, dynamic> request);

  /// Ends the running generation early (the final message still arrives).
  void stop();
}

/// A backend that can suppress the tool-call tokens of a request that asks for it (kBanCallsKey, litert_test_options).
abstract class CallBanBackend implements ModelBackend {
  /// How many tokens such a request suppresses; 0 when the model has no tool-call tokens.
  int get bannedTokenCount;
}
