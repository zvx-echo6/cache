// A turn that ends with no answer text shows what its searches and reads found (the safety net).

import 'dart:io';

import 'package:cache/app_state.dart';
import 'package:cache/chat/chat_controller.dart';
import 'package:cache/chat/tool.dart';
import 'package:cache/chat/tool_loop.dart';
import 'package:cache/history/conversation_store.dart';
import 'package:cache/screens/ask_screen.dart';
import 'package:cache/theme.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:flutter/material.dart';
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
  Future<String> runText(Map<String, dynamic> args, NumberedResult? Function(int n) lookup) async =>
      '[${args['n']}] ${lookup(args['n'] as int)!.result.title}\nPage: 4\n\nThe whole page about filters.\n[truncated]';
}

PartialMessage _read(int n) => PartialMessage(isFinal: true, toolCalls: [ToolCall(id: 'c2', name: 'read', arguments: '{"n":$n}')]);

Future<void> _screen(WidgetTester tester, ChatController chat, List<String> opened) async {
  final dir = Directory.systemTemp.createTempSync('safety-net-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final app = AppState(settingsDirOverride: dir, modelsDirOverride: dir);
  await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: AskScreen(app: app, chat: chat, onOpenSource: opened.add)));
  await tester.pump(const Duration(milliseconds: 100));
}

ChatController _chat(List<PartialMessage> script, {ConversationStore? store}) {
  final chat = ChatController(
    actCore: const ActCoreStandIn(),
    tools: [
      BatchSearch([
        [hit('Boiling - a guide', 'Boil it for a minute.', address: 'lib:boil'), hit('Filters', 'Use a filter.', address: 'lib:filter')],
      ]),
      _Read(),
    ],
  )..setBackend(ScriptedBackend([for (final m in script) (_) => m]));
  if (store != null) chat.attachStore(store);
  return chat;
}

void main() {
  test('passages: search lines and a read, a title with a dash kept whole, text cut at the limit', () {
    final titles = {1: 'A — B', 2: 'C'};
    String? title(int n) => titles[n];
    expect(passagesOf('[1] A — B — first\n[2] C\n[9] unknown — x', titleOf: title), {1: 'first', 2: ''});
    expect(passagesOf('[2] C\nAuthor: Me\nPage: 3\n\nline one\n\nline two\n[truncated]', readNumber: 2, titleOf: title), {2: 'line one line two'});
    expect(passagesOf('Error: no result [2] in this conversation', readNumber: 2, titleOf: title), isEmpty);
    expect(passagesOf('[2] C — ${'x' * 500}', titleOf: title)[2], '${'x' * kSafetyNetChars}…');
  });

  test('at most $kSafetyNetPassages passages, the read one first, then by number', () async {
    final loop = ToolLoop(
      backend: ScriptedBackend([(_) => callSearch('water'), (_) => _read(6), (_) => say('')]),
      tools: [
        BatchSearch([
          [for (var i = 1; i <= 8; i++) hit('T$i', 's$i')],
        ]),
        _Read(),
      ],
    );
    final last = (await loop.ask('water?').toList()).last;
    expect(last.text, isEmpty);
    expect([for (final r in last.cited) r.id], [6, 1, 2, 3, 4]);
    expect(last.cited.first.result.snippet, 'The whole page about filters.');
    expect(last.cited[1].result.snippet, 's1');
  });

  testWidgets('no answer after a search shows the line and the passages, their citations open, and a reopen shows the same', (tester) async {
    final store = ConversationStore.memory();
    addTearDown(store.close);
    final chat = _chat([callSearch('water'), _read(2), say('')], store: store);
    final opened = <String>[];
    await _screen(tester, chat, opened);
    await chat.send('How do I make water safe?');
    await tester.pump(const Duration(milliseconds: 100));

    Future<void> check() async {
      expect(find.text(kNoAnswerPassagesLine), findsOneWidget);
      expect(find.text('No answer was produced.'), findsNothing);
      expect(find.text('[2] Filters'), findsOneWidget);
      expect(find.text('The whole page about filters.'), findsOneWidget);
      expect(find.text('[1] Boiling - a guide'), findsOneWidget);
      expect(find.text('Boil it for a minute.'), findsOneWidget);
      expect(tester.getTopLeft(find.text('[2] Filters')).dy, lessThan(tester.getTopLeft(find.text('[1] Boiling - a guide')).dy));
      opened.clear();
      await tester.tap(find.text('[1] Boiling - a guide'));
      expect(opened, ['lib:boil']);
    }

    await check();
    final id = store.list().single.id;
    chat.newChat();
    await tester.pump(const Duration(milliseconds: 100));
    chat.openConversation(id);
    await tester.pump(const Duration(milliseconds: 100));
    await check();
  });

  testWidgets('no answer and nothing found keeps "No answer was produced."', (tester) async {
    final chat = _chat([say('')]);
    await _screen(tester, chat, []);
    await chat.send('How do I make water safe?');
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('No answer was produced.'), findsOneWidget);
    expect(find.text(kNoAnswerPassagesLine), findsNothing);
  });

  testWidgets('a normal answer is unchanged', (tester) async {
    final chat = _chat([callSearch('water'), say('Boil it [1].')]);
    await _screen(tester, chat, []);
    await chat.send('How do I make water safe?');
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text(kNoAnswerPassagesLine), findsNothing);
    expect(find.text('No answer was produced.'), findsNothing);
    expect(find.text('1 source'), findsOneWidget);
    expect(chat.messages.last.sources.single.result.snippet, 'Boil it for a minute.');
  });
}
