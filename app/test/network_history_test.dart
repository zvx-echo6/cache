import 'dart:convert';

import 'package:cache/chat/chat_controller.dart';
import 'package:cache/history/server_conversation_store.dart';
import 'package:cache/models/network_models.dart';
import 'package:cache/models/network_protocol.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'chat_fakes.dart';
import 'server_conversation_store_test.dart' show FakeServer;
import 'support/act_core_stand_in.dart';

void main() {
  test(
    'network Ask keeps tool calls, results and final answer plus exact training requests',
    () async {
      final server = FakeServer();
      final store = await ServerConversationStore.open(server, poll: null);
      final search = BatchSearch([
        [hit('Water', 'Boil it for a minute.')],
      ]);
      final backend = NetworkModelBackend(
        model: const NetworkModel(
          address: 'https://host/v1/',
          id: 'm',
          supportsTools: true,
        ),
        client: NetworkClient(
          client: () => MockClient((r) async {
            final request = jsonDecode(r.body) as Map;
            final messages = request['messages'] as List;
            final reply = messages.any((m) => m['role'] == 'tool')
                ? {'role': 'assistant', 'content': 'Boil it for a minute [1].'}
                : {
                    'role': 'assistant',
                    'content': null,
                    'tool_calls': [
                      {
                        'id': 'remote-call',
                        'type': 'function',
                        'function': {
                          'name': 'search',
                          'arguments': '{"query":"water"}',
                        },
                      },
                    ],
                  };
            return http.Response(
              jsonEncode({
                'choices': [
                  {'message': reply},
                ],
              }),
              200,
            );
          }),
        ),
        readKey: () async => 'history-test-secret',
        fallback: () async => null,
        say: (_) {},
      );
      final chat =
          ChatController(actCore: const ActCoreStandIn(), tools: [search])
            ..attachStore(store)
            ..setBackend(backend, modelName: 'm');
      await chat.send('How do I make water safe?');
      await store.flush();
      final id = chat.activeId!;
      final transcript = store.transcript(id);
      expect(transcript.map((m) => m['role']), [
        'user',
        'assistant',
        'tool',
        'assistant',
      ]);
      expect(transcript[1]['tool_calls'], isNotEmpty);
      expect(transcript[2]['content'], contains('Boil it'));
      expect(transcript.last['content'], 'Boil it for a minute [1].');
      expect(search.calls, 1);
      final capture = store
          .messages(id)
          .singleWhere((m) => m.message.containsKey('cache_training'));
      expect(capture.inTranscript, false);
      expect(
        capture.shown,
        false,
        reason:
            'training metadata must not create a blank chat bubble or Markdown section',
      );
      final requests = capture.message['cache_training'] as List;
      expect(requests.length, 2);
      expect(requests.last['messages'].first['role'], 'system');
      expect(requests.last['tools'], isNotEmpty);
      expect(
        jsonEncode(server.convs.values.toList()),
        isNot(contains('history-test-secret')),
      );
      chat.newChat();
      chat.openConversation(id);
      expect(
        chat.messages.length,
        2,
        reason: 'reopened history shows only the question and answer',
      );
      chat.dispose();
      store.close();
    },
  );
}
