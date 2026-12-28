import 'package:cache_llama/cache_llama.dart';

/// What the LiteRT path needs of the template layer (the native cl_tmpl_* behind [ChatTemplate]): render a request into prompt text,
/// parse generated text back into a message, count tokens. An interface so tests can fake it without the native library.
///
/// One request at a time: [render] starts the parser that [feed] and [finish] then work on.
abstract class PromptTemplate {
  /// Renders [request] (OpenAI style) and starts its parser. Throws a [StateError] with the reason on failure.
  RenderedPrompt render(Map<String, dynamic> request);

  /// Feeds generated text; the message parsed so far.
  PartialMessage feed(String chunk);

  /// Finishes the parse with [rest]; the final message.
  PartialMessage finish([String rest = '']);

  /// Token count of [text] (special tokens parsed, no BOS).
  int count(String text);

  void dispose();
}

/// The native template layer: [ChatTemplate] over a vocabulary-only GGUF (or any GGUF with the right vocabulary).
class NativePromptTemplate implements PromptTemplate {
  NativePromptTemplate._(this._t);

  /// Loads the vocabulary of [vocabGguf] and the chat template ([template], or the GGUF's own when null or empty). Throws a
  /// [StateError] with the reason on failure.
  factory NativePromptTemplate.load(String vocabGguf, String? template) =>
      NativePromptTemplate._(ChatTemplate.load(vocabGguf, templateOverride: template));

  final ChatTemplate _t;

  @override
  RenderedPrompt render(Map<String, dynamic> request) => _t.render(request);

  @override
  PartialMessage feed(String chunk) => _t.feed(chunk);

  @override
  PartialMessage finish([String rest = '']) => _t.finish(rest);

  @override
  int count(String text) => _t.count(text);

  @override
  void dispose() => _t.dispose();
}
