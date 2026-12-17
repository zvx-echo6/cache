import 'dart:async';
import 'dart:convert';

import 'package:cache/chat/chat_controller.dart';
import 'package:cache/history/store_open_web.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/act_core_stand_in.dart';

void main() {
  testWidgets('a hung browser wipe times out and releases the send block', (tester) async {
    final hung = Completer<http.Response>();
    final client = MockClient((request) async {
      final op = (jsonDecode(request.body) as Map)['op'];
      if (op == 'history.deleteAll') return hung.future;
      return http.Response('{"ok":true,"result":{"rev":1,"full":true,"conversations":[],"held":[],"gone":[]}}', 200);
    });
    final store = await http.runWithClient(() => openHistoryStore(), () => client);
    try {
      final chat = ChatController(actCore: const ActCoreStandIn(), tools: const [])..attachStore(store);
      Object? failure;
      final wipe = chat.deleteAllConversations();
      unawaited(wipe.then<void>((_) {}, onError: (Object error) { failure = error; }));
      await tester.pump();
      expect(chat.deleteAllConversations(), same(wipe));
      await tester.pump(const Duration(seconds: 16));
      expect(failure, isNotNull);
      final retry = chat.deleteAllConversations();
      expect(retry, isNot(same(wipe)));
      hung.complete(http.Response('{"ok":true,"result":0}', 200));
      await retry;
    } finally {
      store.close();
    }
  });
}
