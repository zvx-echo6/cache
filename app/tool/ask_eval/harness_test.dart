import 'package:cache/chat/tool_loop.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../test/chat_fakes.dart';
import 'corpus.dart';
import 'round_profile.dart';
import 'run_http_test.dart' show asBackendError;
import 'run_test.dart' show measure;

void main() {
  test(
    'records each dispatched call once and measures through the final answer',
    () async {
      final model = ScriptedBackend([
        (_) => callSearch('alpha'),
        (_) => callSearch('beta'),
        (_) => say('Done'),
      ]);
      final loop = ToolLoop(
        backend: model,
        tools: [
          BatchSearch([[], []]),
        ],
      );
      final result = await measure(loop, 'the ORIGINAL wording?');
      expect(result['status'], 'completed');
      expect(result['tools'], ['search', 'search']);
      expect(result['library_attempted'], true);
      expect(result['live_attempted'], false);
      final calls = result['call_ms'] as List<int>;
      expect(calls, hasLength(2));
      expect(calls.first, lessThanOrEqualTo(calls.last));
      expect(result['latency_ms'], greaterThanOrEqualTo(calls.last));
      expect(
        model.requests.first['messages'].last['content'],
        'the ORIGINAL wording?',
      );
    },
  );

  test('groups two tool calls from one model request', () async {
    final model = ScriptedBackend([
      (_) => const PartialMessage(
        isFinal: true,
        promptTokens: 120,
        reusedTokens: 100,
        generatedTokens: 13,
        startMs: 65,
        prefillUs: 60000,
        totalMs: 83,
        toolCalls: [
          ToolCall(id: '1', name: 'search', arguments: '{"query":"alpha"}'),
          ToolCall(id: '2', name: 'search', arguments: '{"query":"beta"}'),
        ],
      ),
      (_) => say('Done'),
    ]);
    final loop = ToolLoop(
      backend: RoundProfile(model),
      tools: [BatchSearch([[], []])],
    );
    final row = await measure(loop, 'Question');
    expect(row['status'], 'completed');
    expect(row['tool_rounds'], 1);
    expect(row['rounds'], hasLength(2));
    final rounds = row['rounds'] as List<Row>;
    expect(rounds.first['evaluated_tokens'], 20);
    expect(rounds.first['prefill_us'], 60000);
    expect(rounds.first['generation_ms'], 18);
    expect(rounds.last['generation_ms'], isNull);
    expect(rounds.last['requested_tool_calls'], 0);
    final executions = row['tool_execution'] as List<Row>;
    expect(executions.map((e) => e['request']), [1, 1]);
    expect(executions.map((e) => e['elapsed_us']), everyElement(greaterThanOrEqualTo(0)));
    await loop.dispose();
  });

  test('schema token delta uses otherwise identical template inputs', () async {
    final model = ScriptedBackend([
      (request) => PartialMessage(
        isFinal: true,
        promptTokens: request.containsKey('tools') ? 600 : 100,
      ),
    ]);
    final warm = {
      'messages': [{'role': 'system', 'content': 'Use evidence.'}],
      'tools': [{'type': 'function'}],
      'max_tokens': 2048,
    };
    final cost = await renderedSchemaCost(model, warm);
    expect(cost['schema_tokens'], 500);
    expect(model.requests[1], {...model.requests[0]}..remove('tools'));
    expect(model.requests[0]['max_tokens'], 1);
    expect(warm['max_tokens'], 2048);
    expect(warm['messages'], hasLength(1));
  });

  test('a partly answerable mixed question can require both sources', () {
    final row = {'offline_answerable': 'partly', 'time_sensitive': 'yes'};
    expect(labelScore(row, library: true, live: true)['label_match'], true);
    expect(labelScore(row, library: false, live: false)['misses'], [
      'missed_library',
      'missed_live',
    ]);
    expect(
      labelScore(
        {'offline_answerable': 'no', 'time_sensitive': 'no'},
        library: false,
        live: true,
      )['misses'],
      ['unnecessary_live'],
    );
  });

  test('a backend HTTP error becomes a backend_error row; others stay', () {
    final long = 'HTTP 500: ${'x' * 800}';
    final row = asBackendError({'status': 'error', 'error': long, 'tools': []}, [
      {'role': 'user', 'content': 'q'},
    ]);
    expect(row['status'], 'backend_error');
    expect(row['http_code'], 500);
    expect((row['backend_error'] as String).length, 500);
    expect(row['partial_transcript'], hasLength(1));
    expect(row['tools'], isEmpty);
    final other = {'status': 'error', 'error': 'Something else'};
    expect(asBackendError(other, const []), same(other));
    final ok = {'status': 'completed'};
    expect(asBackendError(ok, const []), same(ok));
  });
}
