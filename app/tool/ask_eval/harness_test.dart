import 'package:cache/chat/tool_loop.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../test/chat_fakes.dart';
import 'corpus.dart';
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
}
