// A reopened chat shows the same tool steps as the live one, rebuilt from the stored calls and results.

import 'dart:convert';

import 'package:cache/actions/action_registry.dart';
import 'package:cache/chat/chat_controller.dart';
import 'package:cache/chat/progress_steps.dart';
import 'package:cache/chat/tool.dart';
import 'package:cache/history/conversation_store.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_fakes.dart';
import 'support/act_core_stand_in.dart';

class _Read extends TextTool {
  @override
  String get name => 'read';
  @override
  String get description => 'read';
  @override
  Map<String, dynamic> get parameters => {'type': 'object'};
  @override
  Future<String> runText(Map<String, dynamic> args, NumberedResult? Function(int n) lookup) async => 'The page text.';
}

class _Act extends TextTool {
  @override
  String get name => 'act';
  @override
  String get description => 'act';
  @override
  Map<String, dynamic> get parameters => {'type': 'object'};
  @override
  Future<String> runText(Map<String, dynamic> args, NumberedResult? Function(int n) lookup) async =>
      jsonEncode({'ok': true, 'status': 'done', 'action': args['action']});
}

PartialMessage _call(String name, Map<String, dynamic> arguments) =>
    PartialMessage(isFinal: true, toolCalls: [ToolCall(id: 'c1', name: name, arguments: jsonEncode(arguments))]);

List<Object?> _shape(List<ToolStep> steps) => [for (final s in steps) [s.tool, jsonEncode(s.arguments), s.title]];

void main() {
  late ConversationStore store;
  late ActionRegistry registry;
  setUp(() {
    store = ConversationStore.memory();
    registry = ActionRegistry()
      ..publish('places', [
        {
          'id': 'places.list',
          'module': 'places',
          'title': 'List saved places',
          'description': 'List the saved places.',
          'effect': 'read',
          'fields': <String, dynamic>{},
          'required': <String>[],
        },
      ], {
        'places.list': (f) async => {'places': []},
      });
  });
  tearDown(() => store.close());

  ChatController controller([ScriptedBackend? backend]) {
    final chat = ChatController(
      actCore: const ActCoreStandIn(),
      tools: [BatchSearch([[hit('Water guide', 'Boil it.')]]), _Read(), _Act()],
      actions: registry,
    )..attachStore(store);
    if (backend != null) chat.setBackend(backend);
    return chat;
  }

  for (final (label, answer) in [('an answered turn', 'Boil it [1].'), ('a turn with no answer', '')]) {
    test('$label: search, read and act reopen with the same steps as live', () async {
      final chat = controller(ScriptedBackend([
        (_) => _call('search', {'query': 'purify water'}),
        (_) => _call('read', {'n': 1}),
        (_) => _call('act', {'action': 'places.list'}),
        (_) => say(answer),
      ]));
      await chat.send('How do I purify water?');
      final live = chat.messages.last.steps;
      expect([for (final s in live) s.tool], ['search', 'read', 'act']);
      expect(live[1].title, 'Water guide');
      expect(live[2].title, 'List saved places');

      final reopened = controller()..openConversation(store.list().single.id);
      expect(reopened.messages, hasLength(2));
      final steps = reopened.messages.last.steps;
      expect(_shape(steps), _shape(live));
      expect(reopened.messages.first.steps, isEmpty);
      // With no answer the found passages are stored as the citations, so the source is known there too.
      expect(steps[1].source?.address, live[1].source!.address);
      chat.dispose();
      reopened.dispose();
    });
  }

  test('a malformed stored call is skipped and the chat opens', () async {
    final chat = controller(ScriptedBackend([(_) => say('Hello.')]));
    await chat.send('Hi');
    final id = store.list().single.id;
    void add(Map<String, dynamic> m) => store.addMessage(id, role: m['role'] as String, content: '${m['content'] ?? ''}', message: m);
    add({'role': 'user', 'content': 'Again'});
    add({'role': 'assistant', 'content': null, 'tool_calls': 'nonsense'});
    add({
      'role': 'assistant',
      'content': null,
      'tool_calls': [
        7,
        {'id': 'call_1'},
        {'id': 'call_2', 'function': {'name': 5, 'arguments': '{}'}},
        {'id': 'call_3', 'function': {'name': 'search', 'arguments': 'not json'}},
        {'id': 'call_4', 'function': {'name': 'read', 'arguments': '{"n":"x"}'}},
        {'id': 'call_5', 'function': {'name': 'search', 'arguments': '{"query":"no result stored"}'}},
      ],
    });
    for (var i = 1; i <= 4; i++) {
      add({'role': 'tool', 'tool_call_id': 'call_$i', 'content': 'No results.'});
    }
    add({'role': 'assistant', 'content': 'Done.'});

    final reopened = controller()..openConversation(id);
    expect(reopened.messages.last.text, 'Done.');
    // Unreadable arguments still give the step, without them, as live does.
    expect(_shape(reopened.messages.last.steps), [['search', '{}', null], ['read', '{"n":"x"}', null]]);
    chat.dispose();
    reopened.dispose();
  });
}
