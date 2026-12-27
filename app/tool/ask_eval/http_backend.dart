import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/chat/model_backend.dart';
import 'package:cache_llama/cache_llama.dart';

/// Bake-off round 2 only. Sends the Ask tool loop's request to an
/// OpenAI-compatible llama-server on this machine (a reverse tunnel to the GPU
/// host) instead of the in-process native engine. Same messages, same tools,
/// same max_tokens, same non-thinking switch. Sampling comes from the model
/// card and is the same for every question.
class HttpBackend implements ModelBackend {
  HttpBackend(this.base, {this.sampling = const {}});

  final Uri base;
  final Map<String, dynamic> sampling;
  HttpClient? _running;
  bool _stopped = false;

  Future<Map<String, dynamic>> props() async {
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    try {
      final request = await client.getUrl(base.resolve('/props'));
      final response = await request.close();
      return jsonDecode(await utf8.decoder.bind(response).join())
          as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }
  }

  @override
  Stream<PartialMessage> generate(Map<String, dynamic> request) async* {
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    _running = client;
    _stopped = false;
    final thinking = request['enable_thinking'] == true;
    final maxTokens = request['max_tokens'] as int?;
    final body = <String, dynamic>{
      'messages': request['messages'],
      if (request['tools'] != null) 'tools': request['tools'],
      if (request['tool_choice'] != null) 'tool_choice': request['tool_choice'],
      if (maxTokens != null) 'max_tokens': maxTokens,
      ...sampling,
      'chat_template_kwargs': {'enable_thinking': thinking},
      'stream': true,
      'stream_options': {'include_usage': true},
    };
    var content = '';
    var reasoning = '';
    final calls = <int, Map<String, String>>{};
    int prompt = 0, generated = 0, cached = 0;
    double promptMs = 0, predictedMs = 0;
    String? finish;
    List<ToolCall> toolCalls() => [
      for (final i in calls.keys.toList()..sort())
        ToolCall(
          id: calls[i]!['id']!.isEmpty ? 'call_$i' : calls[i]!['id']!,
          name: calls[i]!['name']!,
          arguments: calls[i]!['arguments']!.isEmpty
              ? '{}'
              : calls[i]!['arguments']!,
        ),
    ];
    try {
      final http = await client.postUrl(base.resolve('/v1/chat/completions'));
      http.headers.contentType = ContentType.json;
      http.add(utf8.encode(jsonEncode(body)));
      final response = await http.close();
      if (response.statusCode != 200) {
        final text = await utf8.decoder.bind(response).join();
        if (response.statusCode == 400 && text.contains('exceed_context')) {
          throw const ContextFullException('server: exceed_context_size');
        }
        throw StateError('HTTP ${response.statusCode}: ${text.length > 400 ? text.substring(0, 400) : text}');
      }
      await for (final line in response
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
        if (_stopped) break;
        if (!line.startsWith('data:')) continue;
        final data = line.substring(5).trim();
        if (data == '[DONE]') break;
        final j = jsonDecode(data) as Map<String, dynamic>;
        final usage = j['usage'];
        if (usage is Map) {
          prompt = (usage['prompt_tokens'] as num?)?.toInt() ?? prompt;
          generated = (usage['completion_tokens'] as num?)?.toInt() ?? generated;
        }
        final timings = j['timings'];
        if (timings is Map) {
          prompt = (timings['prompt_n'] as num?)?.toInt() == null
              ? prompt
              : (timings['prompt_n'] as num).toInt() +
                    ((timings['cache_n'] as num?)?.toInt() ?? 0);
          cached = (timings['cache_n'] as num?)?.toInt() ?? cached;
          generated = (timings['predicted_n'] as num?)?.toInt() ?? generated;
          promptMs = (timings['prompt_ms'] as num?)?.toDouble() ?? promptMs;
          predictedMs = (timings['predicted_ms'] as num?)?.toDouble() ?? predictedMs;
        }
        final choices = j['choices'] as List? ?? const [];
        if (choices.isEmpty) continue;
        final choice = choices.first as Map;
        final delta = (choice['delta'] as Map?) ?? const {};
        if (delta['content'] is String) content += delta['content'] as String;
        if (delta['reasoning_content'] is String) {
          reasoning += delta['reasoning_content'] as String;
        }
        for (final t in (delta['tool_calls'] as List? ?? const [])) {
          final i = ((t['index'] as num?) ?? 0).toInt();
          final call = calls.putIfAbsent(
            i,
            () => {'id': '', 'name': '', 'arguments': ''},
          );
          if (t['id'] is String) call['id'] = '${call['id']}${t['id']}';
          final f = t['function'];
          if (f is Map) {
            if (f['name'] is String) call['name'] = '${call['name']}${f['name']}';
            if (f['arguments'] is String) {
              call['arguments'] = '${call['arguments']}${f['arguments']}';
            }
          }
        }
        if (choice['finish_reason'] != null) finish = choice['finish_reason'] as String;
        if (finish == null) {
          yield PartialMessage(
            content: content,
            reasoning: reasoning,
            toolCalls: toolCalls(),
          );
        }
      }
      final startMs = promptMs.round();
      yield PartialMessage(
        content: content,
        reasoning: reasoning,
        toolCalls: toolCalls(),
        isFinal: true,
        promptTokens: prompt,
        generatedTokens: generated,
        reusedTokens: cached,
        startMs: startMs,
        totalMs: (promptMs + predictedMs).round(),
        cutByContext: finish == 'length' && maxTokens != null && generated < maxTokens,
      );
    } on ContextFullException {
      rethrow;
    } catch (error) {
      if (!_stopped) rethrow;
      yield PartialMessage(
        content: content,
        reasoning: reasoning,
        toolCalls: toolCalls(),
        isFinal: true,
      );
    } finally {
      client.close(force: true);
      if (identical(_running, client)) _running = null;
    }
  }

  @override
  void stop() {
    _stopped = true;
    _running?.close(force: true);
  }
}
