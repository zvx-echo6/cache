import 'package:cache/chat/model_backend.dart';
import 'package:cache_llama/cache_llama.dart';

import 'corpus.dart';

/// One instance per measured turn. Requests and generated text stay out of
/// the phase ledger. The native profiling option is never part of the prompt.
class RoundProfile implements ModelBackend {
  RoundProfile(this.backend);

  final ModelBackend backend;
  final rounds = <Row>[];

  @override
  Stream<PartialMessage> generate(Map<String, dynamic> request) {
    final stream = backend.generate({...request, 'cache_profile_prefill': true});
    return stream.map((part) {
      if (part.isFinal) {
        final start = part.startMs;
        final total = part.totalMs;
        rounds.add({
          'request': rounds.length + 1,
          'prompt_tokens': part.promptTokens,
          'reused_tokens': part.reusedTokens,
          'evaluated_tokens': part.evaluatedPromptTokens,
          'start_ms': start,
          'prefill_us': part.prefillUs,
          'generated_tokens': part.generatedTokens,
          'generation_ms': start == null || total == null ? null : total - start,
          'requested_tool_calls': part.toolCalls.length,
        });
      }
      return part;
    });
  }

  @override
  void stop() => backend.stop();
}

/// Measure the cost of installing schemas after all timed turns have ended.
/// Same model, chat template, system text, user message and generation limit.
/// No tools execute and the generated token is discarded.
Future<Row> renderedSchemaCost(ModelBackend backend, Row warmRequest) async {
  final request = {
    ...warmRequest,
    'messages': [
      ...(warmRequest['messages'] as List),
      {'role': 'user', 'content': '.'},
    ],
    'max_tokens': 1,
  };
  Future<int> count(Row input) async {
    final part = await backend.generate(input).last;
    if (!part.isFinal) throw StateError('Schema token measurement incomplete');
    return part.promptTokens;
  }

  final withTools = await count(request);
  final withoutTools = await count({...request}..remove('tools'));
  return {
    'with_tools_tokens': withTools,
    'without_tools_tokens': withoutTools,
    'schema_tokens': withTools - withoutTools,
  };
}
