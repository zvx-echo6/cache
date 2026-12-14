import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import '../bin/history_ops.dart';

void main() {
  test(
    'headless JSONL survives restart with actual prompts, schemas and every tool exchange',
    () {
      final dir = Directory.systemTemp.createTempSync('history-export');
      addTearDown(() => dir.deleteSync(recursive: true));
      final h = HistoryOps(dir);
      h.handle('history.create', {
        'conversation': {'id': 1, 'title': 'private-device-id'},
      });
      final tools = [
        {
          'type': 'function',
          'function': {
            'name': 'search',
            'parameters': {'type': 'object'},
          },
        },
      ];
      final messages = [
        {'role': 'system', 'content': 'Exact prompt for this turn.'},
        {'role': 'user', 'content': 'Water?'},
        {
          'role': 'assistant',
          'content': '',
          'tool_calls': [
            {
              'id': 'call_1',
              'type': 'function',
              'function': {'name': 'search', 'arguments': '{"q":"water"}'},
            },
          ],
        },
        {'role': 'tool', 'tool_call_id': 'call_1', 'content': '[1] Boil it.'},
      ];
      void add(
        int id,
        Map<String, dynamic> message, {
        bool transcript = true,
      }) => h.handle('history.addMessage', {
        'id': 1,
        'message': {
          'id': id,
          'role': message['role'] ?? 'system',
          'content': message['content'] ?? '',
          'message': message,
          'inTranscript': transcript,
        },
      });
      add(1, {
        'cache_training': [
          {'messages': messages, 'tools': tools},
        ],
      }, transcript: false);
      add(2, {'role': 'assistant', 'content': 'Boil it [1].'});
      final restored = HistoryOps(dir);
      final result = restored.handle('history.export', {}) as Map;
      expect(result['turns'], 1);
      final lines = (result['jsonl'] as String).trim().split('\n');
      final row = jsonDecode(lines.single) as Map;
      expect(row['system_prompt'], 'Exact prompt for this turn.');
      expect(row['tools'], tools);
      expect((row['messages'] as List).map((m) => m['role']), [
        'system',
        'user',
        'assistant',
        'tool',
        'assistant',
      ]);
      expect(
        row['messages'][2]['tool_calls'][0]['id'],
        row['messages'][3]['tool_call_id'],
      );
      expect(jsonEncode(row), isNot(contains('private-device-id')));
      expect(
        restored.handle('history.export', {'id': 99}),
        containsPair('turns', 0),
      );
      h.handle('history.update', {
        'id': 1,
        'fields': {'deleted': true},
      });
      expect(h.handle('history.export', {}), containsPair('turns', 0));
    },
  );
}
