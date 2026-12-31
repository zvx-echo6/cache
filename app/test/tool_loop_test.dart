import 'dart:async';
import 'dart:convert';

import 'package:cache/chat/citations.dart';
import 'package:cache/chat/model_backend.dart';
import 'package:cache/chat/tool.dart';
import 'package:cache/chat/tool_call_text.dart';
import 'package:cache/chat/system_prompt.dart';
import 'package:cache/chat/tool_loop.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:flutter_test/flutter_test.dart';

/// Answers each generate() call from a script and records the requests it got.
class FakeBackend implements ModelBackend {
  FakeBackend(this.script);

  final List<PartialMessage Function(Map<String, dynamic> request)> script;
  final List<Map<String, dynamic>> requests = [];
  int stops = 0;

  @override
  Stream<PartialMessage> generate(Map<String, dynamic> request) async* {
    requests.add(request);
    final i = requests.length - 1;
    final msg = script[i < script.length ? i : script.length - 1](request);
    yield PartialMessage(content: msg.content.isEmpty ? '' : msg.content.substring(0, msg.content.length ~/ 2));
    yield msg;
  }

  @override
  void stop() => stops++;
}

PartialMessage toolCall(String query, {String id = 'c1'}) => PartialMessage(
      isFinal: true,
      toolCalls: [ToolCall(id: id, name: 'search', arguments: '{"query":"$query"}')],
    );

PartialMessage answer(String text) => PartialMessage(isFinal: true, content: text);

class FakeSearch extends Tool {
  FakeSearch(this.batches);

  final List<List<SourceResult>> batches;
  int calls = 0;

  @override
  String get name => 'search';
  @override
  String get description => 'search';
  @override
  Map<String, dynamic> get parameters => {'type': 'object'};
  @override
  Future<List<SourceResult>> run(Map<String, dynamic> args) async =>
      batches[calls++ < batches.length ? calls - 1 : batches.length - 1];
}

SourceResult r(String t, String s) => SourceResult(title: t, snippet: s, address: 'local:$t');

class FakeRead extends Tool {
  int calls = 0;

  @override
  String get name => 'read';
  @override
  String get description => 'read';
  @override
  Map<String, dynamic> get parameters => {'type': 'object'};
  @override
  Future<List<SourceResult>> run(Map<String, dynamic> args) async {
    calls++;
    return [r('Page', 'Text.')];
  }
}

/// A search that waits for [release] before it returns, so a test can stop the turn while the tool runs.
class GatedSearch extends Tool {
  final entered = Completer<void>();
  final release = Completer<void>();
  int finished = 0;

  @override
  String get name => 'search';
  @override
  String get description => 'search';
  @override
  Map<String, dynamic> get parameters => {'type': 'object'};
  @override
  Future<List<SourceResult>> run(Map<String, dynamic> args) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    finished++;
    return [r('Compass', 'It points north.')];
  }
}

/// Writes the start of an answer, then waits for stop() and ends with what it had written, as the engine does.
class StoppableBackend implements ModelBackend {
  final List<Map<String, dynamic>> requests = [];
  final started = Completer<void>();
  final _stop = Completer<void>();

  @override
  Stream<PartialMessage> generate(Map<String, dynamic> request) async* {
    requests.add(request);
    yield const PartialMessage(content: 'Boil the');
    if (!started.isCompleted) started.complete();
    await _stop.future;
    yield const PartialMessage(isFinal: true, content: 'Boil the');
  }

  @override
  void stop() {
    if (!_stop.isCompleted) _stop.complete();
  }
}

/// The retry after a capped request: the same system prompt, earlier messages, `tools` and `tool_choice`, still a side
/// request; only the trailing nudge is the firmer one.
void expectSameShape(Map<String, dynamic> capped, Map<String, dynamic> retry) {
  final before = capped['messages'] as List, after = retry['messages'] as List;
  expect(after, hasLength(before.length));
  expect((after.first as Map)['content'], (before.first as Map)['content']);
  expect(jsonEncode(after.sublist(0, after.length - 1)), jsonEncode(before.sublist(0, before.length - 1)));
  expect(jsonEncode(retry['tools']), jsonEncode(capped['tools']));
  expect(retry['tool_choice'], capped['tool_choice']);
  expect(retry['cache_side_request'], isTrue);
  expect((before.last as Map)['content'], 'Answer now from the tool results above. No more tools are available.');
  expect(after.last, {
    'role': 'user',
    'content': 'Answer the question now in plain text, using only the tool results above. No tools are available: do not call any tool.',
  });
}

void main() {
  group('citation check', () {
    test('keeps known markers, removes unknown ones', () {
      final c = checkCitations('Cool it [1]. Then see a doctor [2] or [7].', {1, 2});
      expect(c.text, 'Cool it [1]. Then see a doctor [2] or.');
      expect(c.kept, [1, 2]);
    });

    test('duplicates count once and kept is sorted', () {
      final c = checkCitations('A [2] B [1] C [2]', {1, 2});
      expect(c.kept, [1, 2]);
      expect(c.text, 'A [2] B [1] C [2]');
    });

    test('no markers or no valid ids', () {
      expect(checkCitations('Plain text.', {1}).kept, isEmpty);
      final c = checkCitations('Made up [3].', <int>{});
      expect(c.kept, isEmpty);
      expect(c.text, 'Made up.');
    });

    test('other brackets are left alone', () {
      final c = checkCitations('Use [a] and [] and [1x].', {1});
      expect(c.text, 'Use [a] and [] and [1x].');
    });

    test('a list of valid numbers is kept as written', () {
      final c = checkCitations('Boil it [1, 2]. Or filter [1,3].', {1, 2, 3});
      expect(c.text, 'Boil it [1, 2]. Or filter [1,3].');
      expect(c.kept, [1, 2, 3]);
    });

    test('a range of valid numbers is kept as written', () {
      final c = checkCitations('See [1-3] and [4\u20135].', {1, 2, 3, 4, 5});
      expect(c.text, 'See [1-3] and [4\u20135].');
      expect(c.kept, [1, 2, 3, 4, 5]);
    });

    test('a list with some unknown numbers keeps only the valid ones', () {
      final c = checkCitations('Boil it [2, 7, 1].', {1, 2});
      expect(c.text, 'Boil it [1, 2].');
      expect(c.kept, [1, 2]);
    });

    test('a range reaching past the results keeps the valid ones inside it', () {
      final c = checkCitations('See [4-9].', {1, 2, 3, 4, 5});
      expect(c.text, 'See [4, 5].');
      expect(c.kept, [4, 5]);
    });

    test('a list or range with no valid number is removed', () {
      final c = checkCitations('Made up [6, 7] and [8-9].', {1, 2});
      expect(c.text, 'Made up and.');
      expect(c.kept, isEmpty);
    });

    test('a list or range with a 0 is not a citation and stays', () {
      final c = checkCitations('Pairs [0, 1] and [0-2].', {1, 2});
      expect(c.text, 'Pairs [0, 1] and [0-2].');
      expect(c.kept, isEmpty);
    });

    test('an answer citing only by list now has sources', () {
      expect(checkCitations('Store water in sealed containers [1, 2].', {1, 2}).kept, [1, 2]);
    });
  });

  group('tool loop', () {
    test('replayed history omits navigate calls and replies while preserving stored routes', () async {
      final navigate = ToolCall(id: 'call_9', name: 'navigate', arguments: '{"to":"Boise"}').toJson();
      final search = ToolCall(id: 'call_8', name: 'search', arguments: '{"query":"Boise"}').toJson();
      final routeReply = {'role': 'tool', 'tool_call_id': 'call_9', 'content': '{"route_id":"old-route"}'};
      final searchReply = {'role': 'tool', 'tool_call_id': 'call_8', 'content': '{"results":[]}'};
      final history = <Map<String, dynamic>>[
        {'role': 'user', 'content': 'Boise?'},
        {'role': 'assistant', 'content': null, 'tool_calls': [search, navigate]},
        searchReply,
        routeReply,
        {'role': 'assistant', 'content': null, 'tool_calls': [
          ToolCall(id: 'call_10', name: 'navigate', arguments: '{"to":"Stanley"}').toJson(),
        ]},
        {'role': 'tool', 'tool_call_id': 'call_10', 'content': '{"route_id":"second-route"}'},
        {'role': 'assistant', 'content': 'The route card is ready.'},
      ];
      final original = jsonEncode(history);
      final backend = FakeBackend([(_) => answer('Boise.')]);
      final loop = ToolLoop(backend: backend, tools: [], history: history);
      await loop.ask('What is the town called?').toList();
      final messages = backend.requests.single['messages'] as List;
      expect(messages.where((m) => m['tool_calls'] != null).single['tool_calls'], [search]);
      expect(messages.where((m) => m['role'] == 'tool'), [searchReply]);
      expect(messages.any((m) => m['content'] == 'The route card is ready.'), isTrue);
      expect(jsonEncode(history), original);
    });

    test('tool preambles become retained work without changing model messages', () async {
      const preamble = 'I will look that up.';
      final backend = FakeBackend([
        (_) => const PartialMessage(isFinal: true, content: preamble, toolCalls: [ToolCall(id: 'c1', name: 'search', arguments: '{"query":"compass"}')]),
        (_) => answer('The answer [1].'),
      ]);
      final loop = ToolLoop(backend: backend, tools: [FakeSearch([[r('Compass', 'It points north.')]])]);
      final updates = await loop.ask('compass?').toList();
      final work = updates.singleWhere((u) => u.completedToolText != null);
      expect(work.completedToolText, preamble);
      expect(work.activeTool, 'search');
      expect(work.phase, TurnPhase.searching);
      expect(updates.last.text, 'The answer [1].');
      final assistant = (backend.requests[1]['messages'] as List)[2] as Map;
      expect(assistant['content'], preamble, reason: 'progress changes only presentation');
      expect(assistant['tool_calls'], hasLength(1));
    });

    test('numbers results conversation-wide and formats the tool message', () async {
      final search = FakeSearch([
        [r('WikiMed: Burn', 'Cool the burn.'), r('Manual p.142', 'Seek help.')],
        [r('Water', 'Boil it.')],
      ]);
      final backend = FakeBackend([
        (_) => toolCall('burn'),
        (_) => answer('Cool it [1], get help [2].'),
        (_) => toolCall('water'),
        (_) => answer('Boil [3]. Also [1]. Bogus [9].'),
      ]);
      final loop = ToolLoop(backend: backend, tools: [search]);

      final first = await loop.ask('burn?').toList();
      expect(first.last.phase, TurnPhase.done);
      expect(first.last.text, 'Cool it [1], get help [2].');
      expect([for (final c in first.last.cited) c.id], [1, 2]);

      // The second request carried the tool message in the agreed form.
      final toolMsg = (backend.requests[1]['messages'] as List).last as Map;
      expect(toolMsg['role'], 'tool');
      expect(toolMsg['tool_call_id'], 'call_1', reason: 'the loop numbers calls per conversation');
      expect(toolMsg['content'], '[1] WikiMed: Burn — Cool the burn.\n[2] Manual p.142 — Seek help.');
      expect(backend.requests[0]['tools'], isNotNull);
      expect((backend.requests[0]['messages'] as List).first['role'], 'system');
      expect((backend.requests[0]['messages'] as List).first['content'], kSystemPrompt);

      // A later question continues the numbering and may cite earlier results.
      final second = await loop.ask('water?').toList();
      final toolMsg2 = (backend.requests[3]['messages'] as List).last as Map;
      expect(toolMsg2['content'], '[3] Water — Boil it.');
      expect(second.last.text, 'Boil [3]. Also [1]. Bogus.');
      expect([for (final c in second.last.cited) c.id], [1, 3]);
      expect(loop.results.keys, [1, 2, 3]);
    });

    test('every request caps what it generates at the eval\'s 2048 tokens', () async {
      final backend = FakeBackend([(_) => toolCall('x'), (_) => answer('Done.')]);
      final loop = ToolLoop(backend: backend, tools: [FakeSearch([[]])]);
      await loop.ask('x?').toList();
      expect(backend.requests, hasLength(2));
      for (final r in backend.requests) {
        expect(r['max_tokens'], 1200);
      }
    });

    test('only a side question\'s request is marked cache_side_request', () async {
      final backend = FakeBackend([(_) => answer('Done.')]);
      final loop = ToolLoop(backend: backend, tools: [FakeSearch([[]])]);
      await loop.ask('x?').toList();
      expect(backend.requests.single.containsKey('cache_side_request'), isFalse);
      final side = loop.requestWith({'role': 'user', 'content': 'Title?'}, withTools: true);
      expect(side['cache_side_request'], isTrue);
      expect((side['messages'] as List).last, {'role': 'user', 'content': 'Title?'});
    });

    test('empty search gives No results and no sources', () async {
      final backend = FakeBackend([(_) => toolCall('x'), (_) => answer('Not in your sources.')]);
      final loop = ToolLoop(backend: backend, tools: [FakeSearch([[]])]);
      final updates = await loop.ask('x?').toList();
      final toolMsg = (backend.requests[1]['messages'] as List).last as Map;
      expect(toolMsg['content'], 'No results.');
      expect(updates.last.cited, isEmpty);
      expect(updates.last.text, 'Not in your sources.');
    });

    test('at most 3 tool rounds, then the same tools with tool calls off and the answer-now nudge', () async {
      final backend = FakeBackend([
        (_) => toolCall('a'),
        (_) => toolCall('b'),
        (_) => toolCall('c'),
        (_) => answer('Final [1].'),
      ]);
      final search = FakeSearch([[r('T', 'S')]]);
      final loop = ToolLoop(backend: backend, tools: [search]);
      final updates = await loop.ask('q').toList();
      expect(search.calls, 3);
      expect(backend.requests.length, 4);
      for (final req in backend.requests.take(3)) {
        expect(req['tools'], isNotNull);
        expect(req.containsKey('tool_choice'), isFalse);
      }
      // The capped round keeps the schemas byte for byte (the prompt start is unchanged) and stops tool calls another way.
      expect(jsonEncode(backend.requests[3]['tools']), jsonEncode(backend.requests[2]['tools']));
      expect(backend.requests[3]['tool_choice'], 'none');
      final last = backend.requests[3]['messages'] as List;
      expect((last.last as Map)['content'], 'Answer now from the tool results above. No more tools are available.');
      // Everything before the nudge is the previous request's messages plus the round's call and result: a pure extension.
      final before = backend.requests[2]['messages'] as List;
      expect(jsonEncode(last.sublist(0, before.length)), jsonEncode(before));
      expect(loop.messages.where((m) => m['role'] == 'user').length, 1, reason: 'the nudge is not kept');
      expect(updates.last.text, 'Final [1].');
    });

    test('the cap is enforced at dispatch: a tool call after the cap is ignored and its text is the answer', () async {
      final backend = FakeBackend([
        (_) => toolCall('a'),
        (_) => toolCall('b'),
        (_) => toolCall('c'),
        (_) => PartialMessage(
              isFinal: true,
              content: 'Answer from what I have [1].',
              toolCalls: [ToolCall(id: 'c9', name: 'search', arguments: '{"query":"d"}')],
            ),
      ]);
      final search = FakeSearch([[r('T', 'S')]]);
      final loop = ToolLoop(backend: backend, tools: [search]);
      final updates = await loop.ask('q').toList();
      expect(search.calls, 3); // the fourth call was not run
      expect(backend.requests.length, 4);
      expect(updates.last.phase, TurnPhase.done);
      expect(updates.last.text, 'Answer from what I have [1].');
      expect([for (final m in loop.messages) m['role']], ['user', 'assistant', 'tool', 'assistant', 'tool', 'assistant', 'tool', 'assistant']);
      expect(loop.messages.last.containsKey('tool_calls'), isFalse);
    });

    test('two questions on different days and location states: the same system prompt and tools; each keeps its own time line', () async {
      final backend = FakeBackend([(_) => answer('One.'), (_) => answer('Two.')]);
      final times = [DateTime(2026, 11, 8, 6, 5), DateTime(2026, 11, 9, 21, 40)];
      var i = 0;
      late DateTime now;
      var known = true;
      final loop = ToolLoop(
        backend: backend,
        tools: [FakeSearch([[]])],
        systemPrompt: () => buildSystemPrompt(),
        timeLine: () => buildTimeLine(now: now, locationKnown: known),
      );
      now = times[i++];
      await loop.ask('first?').toList();
      now = times[i++];
      known = false;
      await loop.ask('second?').toList();
      final r0 = backend.requests[0], r1 = backend.requests[1];
      final m0 = r0['messages'] as List, m1 = r1['messages'] as List;
      // The prompt start the engine keeps: the system prompt and the tool schemas, byte for byte.
      expect((m1[0] as Map)['content'], (m0[0] as Map)['content']);
      expect(jsonEncode(r1['tools']), jsonEncode(r0['tools']));
      expect((m0[0] as Map)['content'], isNot(contains('06:05')));
      // The second request extends the first: the earlier question keeps the time it was asked at.
      expect(jsonEncode(m1.sublist(0, m0.length)), jsonEncode(m0));
      expect((m0[1] as Map)['content'], '${buildTimeLine(now: times[0], locationKnown: true)}\n\nfirst?');
      expect((m1.last as Map)['content'], '${buildTimeLine(now: times[1], locationKnown: false)}\n\nsecond?');
      expect((m0[1] as Map)['content'], contains('Sunday, 8 November 2026, 06:05'));
      expect((m0[1] as Map)['content'], contains('location is known'));
      expect((m1.last as Map)['content'], contains('Monday, 9 November 2026, 21:40'));
      expect((m1.last as Map)['content'], contains('location is not known'));
      expect(loop.messages.first, {'role': 'user', 'content': '${buildTimeLine(now: times[0], locationKnown: true)}\n\nfirst?'});
    });

    test('after the cap, a tool call with no text is not re-sent identically: one retry in the same shape with a firmer nudge follows', () async {
      final backend = FakeBackend([
        (_) => toolCall('a'),
        (_) => toolCall('b'),
        (_) => toolCall('c'),
        (_) => toolCall('d'),
        (_) => answer('Done [1].'),
      ]);
      final search = FakeSearch([[r('T', 'S')]]);
      final loop = ToolLoop(backend: backend, tools: [search]);
      final updates = await loop.ask('q').toList();
      expect(search.calls, 3);
      expect(backend.requests.length, 5);
      expect(backend.requests[3]['tool_choice'], 'none');
      expectSameShape(backend.requests[3], backend.requests[4]);
      // The nudge is sent but not kept in the conversation.
      expect((backend.requests[4]['messages'] as List).last['role'], 'user');
      expect(loop.messages.where((m) => m['role'] == 'user').length, 1);
      expect(updates.last.text, 'Done [1].');
    });

    test('a tool call from the retry is ignored too: no further request', () async {
      final backend = FakeBackend([(_) => toolCall('a'), (_) => toolCall('b'), (_) => toolCall('c'), (_) => toolCall('d')]);
      final search = FakeSearch([[r('T', 'S')]]);
      final loop = ToolLoop(backend: backend, tools: [search]);
      final updates = await loop.ask('q').toList();
      expect(search.calls, 3);
      expect(backend.requests, hasLength(5));
      expect(updates.last.phase, TurnPhase.done);
      expect(updates.last.text, isEmpty);
    });

    test('the capped request and the retry are side requests; normal rounds are not', () async {
      final backend = FakeBackend([
        (_) => toolCall('a'),
        (_) => toolCall('b'),
        (_) => toolCall('c'),
        (_) => answer(''),
        (_) => answer('Done.'),
      ]);
      final loop = ToolLoop(backend: backend, tools: [FakeSearch([[r('T', 'S')]])]);
      await loop.ask('q').toList();
      expect([for (final q in backend.requests) q['cache_side_request']], [null, null, null, true, true]);
    });

    test('a repeated identical call is not run again: the capped request goes out and its text is the answer', () async {
      PartialMessage read(String arguments) => PartialMessage(isFinal: true, toolCalls: [ToolCall(id: 'c2', name: 'read', arguments: arguments)]);
      final backend = FakeBackend([
        (_) => toolCall('a'),
        (_) => read('{"n":1,"part":2}'),
        (_) => read('{ "part": 2, "n": 1 }'),
        (_) => answer('From the page [1].'),
      ]);
      final search = FakeSearch([[r('T', 'S')]]), reader = FakeRead();
      final loop = ToolLoop(backend: backend, tools: [search, reader]);
      final updates = await loop.ask('q').toList();
      expect(search.calls, 1);
      expect(reader.calls, 1);
      expect(backend.requests, hasLength(4));
      expect(backend.requests[2].containsKey('cache_side_request'), isFalse);
      final capped = backend.requests[3];
      expect(capped['tool_choice'], 'none');
      expect(capped['cache_side_request'], isTrue);
      expect(((capped['messages'] as List).last as Map)['content'], 'Answer now from the tool results above. No more tools are available.');
      expect([for (final m in loop.messages) m['role']], ['user', 'assistant', 'tool', 'assistant', 'tool', 'assistant']);
      expect(updates.last.text, 'From the page [1].');
    });

    test('a capped request after a repeat that returns a call gets the retry, not another round', () async {
      final backend = FakeBackend([(_) => toolCall('a'), (_) => toolCall('a'), (_) => toolCall('b'), (_) => answer('Done.')]);
      final search = FakeSearch([[r('T', 'S')]]);
      final loop = ToolLoop(backend: backend, tools: [search]);
      final updates = await loop.ask('q').toList();
      expect(search.calls, 1);
      expect(backend.requests, hasLength(4));
      expect(backend.requests[2]['tool_choice'], 'none');
      expectSameShape(backend.requests[2], backend.requests[3]);
      expect(updates.last.text, 'Done.');
    });

    group('malformed tool arguments', () {
      const badArguments = '{"query":"truncated"';
      const bad = ToolCall(id: 'bad', name: 'search', arguments: badArguments);

      test('a bad call after a successful search is dropped and Ask answers from the results', () async {
        final backend = FakeBackend([
          (_) => toolCall('a'),
          (_) => const PartialMessage(isFinal: true, toolCalls: [bad]),
          (_) => answer('From the page [1].'),
        ]);
        final search = FakeSearch([[r('T', 'S')]]);
        final loop = ToolLoop(backend: backend, tools: [search]);
        final updates = await loop.ask('q').toList();
        expect(search.calls, 1);
        expect(backend.requests, hasLength(3));
        expect(backend.requests[2]['tool_choice'], 'none');
        expect(jsonEncode(backend.requests[2]), isNot(contains('truncated')));
        expect(jsonEncode(loop.messages), isNot(contains('truncated')));
        expect(updates.last.text, 'From the page [1].');
        expect(updates.last.cited.map((r) => r.id), [1]);
      });

      test('a valid sibling in the same batch is still run', () async {
        final backend = FakeBackend([
          (_) => PartialMessage(isFinal: true, toolCalls: [bad, ...toolCall('a').toolCalls]),
          (_) => answer('From the page [1].'),
        ]);
        final search = FakeSearch([[r('T', 'S')]]);
        final loop = ToolLoop(backend: backend, tools: [search]);
        final updates = await loop.ask('q').toList();
        expect(search.calls, 1);
        expect(backend.requests[1].containsKey('tool_choice'), isFalse);
        expect(jsonEncode(loop.messages), isNot(contains('truncated')));
        expect(updates.last.cited.map((r) => r.id), [1]);
      });

      test('another bad call on the recovery rounds falls back to the passages', () async {
        final backend = FakeBackend([
          (_) => toolCall('a'),
          for (var i = 0; i < 3; i++) (_) => const PartialMessage(isFinal: true, toolCalls: [bad]),
        ]);
        final search = FakeSearch([[r('T', 'S')]]);
        final loop = ToolLoop(backend: backend, tools: [search]);
        final updates = await loop.ask('q').toList();
        expect(backend.requests, hasLength(4));
        expect(search.calls, 1);
        expect(updates.last.error, isNull);
        expect(updates.last.text, isEmpty);
        expect(updates.last.cited.map((r) => r.id), [1]);
        expect(updates.last.cited.single.result.snippet, contains('S'));
      });

      test('reopened history keeps good calls and removes old invalid calls and their replies', () async {
        final backend = FakeBackend([(_) => answer('Done.')]);
        final loop = ToolLoop(
          backend: backend,
          tools: [FakeSearch([[]])],
          history: [
            {'role': 'user', 'content': 'Earlier question'},
            {
              'role': 'assistant',
              'content': 'I searched.',
              'tool_calls': [bad.toJson(), toolCall('a').toolCalls.single.toJson()],
            },
            {'role': 'tool', 'tool_call_id': 'bad', 'content': 'Bad result.'},
            {'role': 'tool', 'tool_call_id': 'c1', 'content': 'Good result.'},
          ],
        );
        await loop.ask('New question').toList();
        final request = jsonEncode(backend.requests.single);
        expect(request, isNot(contains('truncated')));
        expect(request, isNot(contains('Bad result.')));
        expect(request, contains('Good result.'));
        expect(request, contains('I searched.'));
      });
    });

    test('the same tool with other arguments still runs', () async {
      final backend = FakeBackend([(_) => toolCall('a'), (_) => toolCall('b'), (_) => answer('Done.')]);
      final search = FakeSearch([[r('T', 'S')]]);
      final loop = ToolLoop(backend: backend, tools: [search]);
      await loop.ask('q').toList();
      expect(search.calls, 2);
      expect(backend.requests[2].containsKey('tool_choice'), isFalse);
    });

    group('after the cap with no answer', () {
      List<PartialMessage Function(Map<String, dynamic>)> threeRoundsThen(PartialMessage Function(Map<String, dynamic>) capped,
              [PartialMessage Function(Map<String, dynamic>)? extra]) =>
          [(_) => toolCall('a'), (_) => toolCall('b'), (_) => toolCall('c'), capped, ?extra];

      test('an empty capped answer gets one more request with the same tools and the firmer nudge', () async {
        final backend = FakeBackend(threeRoundsThen((_) => answer(''), (_) => answer('Final [1].')));
        final loop = ToolLoop(backend: backend, tools: [FakeSearch([[r('T', 'S')]])]);
        final updates = await loop.ask('q').toList();
        expect(backend.requests, hasLength(5));
        expect(backend.requests[3]['tool_choice'], 'none');
        expect(backend.requests[3]['tools'], isNotNull);
        expectSameShape(backend.requests[3], backend.requests[4]);
        expect(loop.messages.where((m) => m['role'] == 'user').length, 1, reason: 'the nudge is not kept');
        expect(updates.last.text, 'Final [1].');
      });

      test('a capped answer that is only a tool-call marker gets the extra request, and no marker is shown or saved', () async {
        for (final marker in ['<|tool_call_start|>', '<|tool_call_start|>[search(query="x")]<|tool_call_end|>', '  <|tool_call>call:search{}<tool_call|> ']) {
          final backend = FakeBackend(threeRoundsThen((_) => answer(marker), (_) => answer('Final [1].')));
          final loop = ToolLoop(backend: backend, tools: [FakeSearch([[r('T', 'S')]])]);
          final updates = await loop.ask('q').toList();
          expect(backend.requests, hasLength(5), reason: marker);
          expectSameShape(backend.requests[3], backend.requests[4]);
          expect(updates.last.text, 'Final [1].');
          for (final u in updates) {
            expect(u.text, isNot(contains('tool_call')));
          }
          expect(jsonEncode(loop.messages), isNot(contains('tool_call_start')));
        }
      });

      test('a normal capped answer does not trigger the extra request', () async {
        final backend = FakeBackend(threeRoundsThen((_) => answer('Final [1].')));
        final loop = ToolLoop(backend: backend, tools: [FakeSearch([[r('T', 'S')]])]);
        final updates = await loop.ask('q').toList();
        expect(backend.requests, hasLength(4));
        expect(updates.last.text, 'Final [1].');
      });

      test('if the extra request gives nothing too, there is no further retry and the answer is empty', () async {
        final backend = FakeBackend(threeRoundsThen((_) => answer('<|tool_call_start|>'), (_) => answer('')));
        final loop = ToolLoop(backend: backend, tools: [FakeSearch([[r('T', 'S')]])]);
        final updates = await loop.ask('q').toList();
        expect(backend.requests, hasLength(5));
        expect(updates.last.phase, TurnPhase.done);
        expect(updates.last.text, isEmpty);
        expect(updates.last.error, isNull);
      });
    });

    group('the one-time read allowance after the cap', () {
      PartialMessage reads(List<String> arguments) => PartialMessage(
            isFinal: true,
            toolCalls: [for (final a in arguments) ToolCall(id: 'c2', name: 'read', arguments: a)],
          );
      PartialMessage read(int n) => reads(['{"n":$n}']);
      // Three rounds of one search each: results 1, 2 and 3 are offered.
      final rounds = <PartialMessage Function(Map<String, dynamic>)>[(_) => toolCall('a'), (_) => toolCall('b'), (_) => toolCall('c')];
      Future<(FakeBackend, FakeRead, ToolLoop, List<TurnUpdate>)> run(List<PartialMessage> after,
          {List<PartialMessage Function(Map<String, dynamic>)>? before}) async {
        final backend = FakeBackend([...before ?? rounds, for (final m in after) (_) => m]);
        final reader = FakeRead();
        final loop = ToolLoop(backend: backend, tools: [FakeSearch([[r('T', 'S')]]), reader]);
        final updates = await loop.ask('q').toList();
        return (backend, reader, loop, updates);
      }

      test('an offered, unread result is read and the capped request is sent once more', () async {
        final (backend, reader, loop, updates) = await run([read(2), answer('From the page [2].')]);
        expect(reader.calls, 1);
        expect(backend.requests, hasLength(5));
        final capped = backend.requests[3], again = backend.requests[4];
        expect(again['tool_choice'], 'none');
        expect(jsonEncode(again['tools']), jsonEncode(capped['tools']));
        expect(again['cache_side_request'], isTrue);
        expect((again['messages'] as List).first, (capped['messages'] as List).first);
        expect((again['messages'] as List).last, (capped['messages'] as List).last);
        expect(updates.any((u) => u.finishedStep?.tool == 'read'), isTrue);
        expect(updates.last.text, 'From the page [2].');
        expect(loop.messages.where((m) => m['role'] == 'tool'), hasLength(4));
      });

      test('a second read request gets no allowance', () async {
        final (backend, reader, _, updates) = await run([read(1), read(2), answer('Done.')]);
        expect(reader.calls, 1);
        expect(backend.requests, hasLength(6));
        expectSameShape(backend.requests[4], backend.requests[5]);
        expect(updates.last.text, 'Done.');
      });

      test('at most two reads are run', () async {
        final (backend, reader, _, _) = await run([reads(['{"n":1}', '{"n":2}', '{"n":3}']), answer('Done.')]);
        expect(reader.calls, 2);
        expect(backend.requests, hasLength(5));
      });

      test('a search from the capped request gets none', () async {
        final (backend, reader, _, _) = await run([toolCall('d'), answer('Done.')]);
        expect(reader.calls, 0);
        expect(backend.requests, hasLength(5));
        expectSameShape(backend.requests[3], backend.requests[4]);
      });

      test('a read of a number this turn did not offer gets none', () async {
        final (backend, reader, _, _) = await run([read(9), answer('Done.')]);
        expect(reader.calls, 0);
        expect(backend.requests, hasLength(5));
        expectSameShape(backend.requests[3], backend.requests[4]);
      });

      test('a read of a result already read gets none', () async {
        final (backend, reader, _, _) = await run([reads(['{"n":1,"part":2}']), answer('Done.')],
            before: [(_) => toolCall('a'), (_) => read(1), (_) => toolCall('b')]);
        expect(reader.calls, 1);
        expect(backend.requests, hasLength(5));
        expectSameShape(backend.requests[3], backend.requests[4]);
      });
    });

    group('with text tools after the cap', () {
      PartialMessage call(String q) => answer('<|tool_call_start|>[search(query="$q")]<|tool_call_end|>');
      const fromSources = 'Answer the question now in plain text, using only the sources above, and cite them by their numbers in square '
          'brackets, like [1]. No tools are available: do not call any tool.';
      String system(Map<String, dynamic> request) => ((request['messages'] as List).first as Map)['content'] as String;
      ToolLoop textLoop(FakeBackend backend, FakeSearch search) =>
          ToolLoop(backend: backend, tools: [search], toolsText: true, toolFamily: 'lfm2');

      test('the capped request keeps the tool signatures; the retry is flattened, with none, as a side request', () async {
        final backend = FakeBackend([(_) => call('a'), (_) => call('b'), (_) => call('c'), (_) => call('d'), (_) => answer('Final [1].')]);
        final search = FakeSearch([[r('T', 'S')], [r('U', 'V')], [r('W', 'X')]]);
        final updates = await textLoop(backend, search).ask('how, then?').toList();
        expect(backend.requests, hasLength(5));
        final first = backend.requests[0], capped = backend.requests[3], retry = backend.requests[4];
        expect(system(first), startsWith(kSystemPrompt));
        expect(system(first).length, greaterThan(kSystemPrompt.length));
        expect(system(capped), system(first));
        expect(system(retry), kSystemPrompt);
        expect(retry.containsKey('tools'), isFalse);
        expect(retry.containsKey('tool_choice'), isFalse);
        expect(retry['cache_side_request'], isTrue);
        // The system prompt and one user message: the results as the tools wrote them, the question, the request.
        final after = retry['messages'] as List;
        expect(after, hasLength(2));
        expect(after.last, {
          'role': 'user',
          'content': 'Sources:\n\n[1] T — S\n\n[2] U — V\n\n[3] W — X\n\nQuestion: how, then?\n\n$fromSources',
        });
        expect(updates.last.text, 'Final [1].');
      });

      test('the flattened retry keeps earlier answers and drops every call and result turn', () async {
        final backend = FakeBackend([
          (_) => call('a'),
          (_) => answer('First [1].'),
          (_) => call('b'),
          (_) => call('c'),
          (_) => call('d'),
          (_) => call('e'),
          (_) => answer('Second [2].'),
        ]);
        final loop = textLoop(backend, FakeSearch([[r('T', 'S')], [r('U', 'V')], [r('W', 'X')], [r('Y', 'Z')]]));
        await loop.ask('one?').toList();
        await loop.ask('two?').toList();
        expect(backend.requests, hasLength(7));
        final after = backend.requests.last['messages'] as List;
        expect([for (final m in after) (m as Map)['role']], ['system', 'user', 'assistant', 'user']);
        expect(after.any((m) => (m as Map).containsKey('tool_calls')), isFalse);
        expect(system(backend.requests.last), kSystemPrompt);
        expect((after[1] as Map)['content'], 'one?');
        expect((after[2] as Map)['content'], 'First [1].');
        expect((after[3] as Map)['content'], 'Sources:\n\n[2] U — V\n\n[3] W — X\n\n[4] Y — Z\n\nQuestion: two?\n\n$fromSources');
        expect(backend.requests.last['cache_side_request'], isTrue);
        // The conversation itself keeps every turn.
        expect(loop.messages.where((m) => m['role'] == 'tool'), hasLength(4));
      });

      test('the capped request asking to read an offered result gets the read, then goes out again', () async {
        PartialMessage readCall(int n) => answer('<|tool_call_start|>[read(n=$n)]<|tool_call_end|>');
        final backend = FakeBackend([(_) => call('a'), (_) => call('b'), (_) => call('c'), (_) => readCall(2), (_) => answer('Final [2].')]);
        final reader = FakeRead();
        final loop = ToolLoop(backend: backend, tools: [FakeSearch([[r('T', 'S')]]), reader], toolsText: true, toolFamily: 'lfm2');
        final updates = await loop.ask('q').toList();
        expect(reader.calls, 1);
        expect(backend.requests, hasLength(5));
        expect(system(backend.requests[4]), system(backend.requests[3]));
        expect((backend.requests[4]['messages'] as List).last, (backend.requests[3]['messages'] as List).last);
        expect(updates.last.text, 'Final [2].');
      });

      test('a retry that returns a call again runs no tool and ends with no answer', () async {
        final backend = FakeBackend([(_) => call('a'), (_) => call('b'), (_) => call('c'), (_) => call('d'), (_) => call('e')]);
        final search = FakeSearch([[r('T', 'S')]]);
        final updates = await textLoop(backend, search).ask('q').toList();
        expect(search.calls, 3);
        expect(backend.requests, hasLength(5));
        expect(updates.last.phase, TurnPhase.done);
        expect(updates.last.text, isEmpty);
        expect(updates.last.error, isNull);
      });
    });

    test('the LFM markers are stripped like the Gemma ones', () {
      expect(stripToolCalls('Boil it.<|tool_call_start|>[search(query="w")]<|tool_call_end|> Cool it.'), 'Boil it. Cool it.');
      expect(stripToolCalls('Answer.<|tool_call_start|>[search(q'), 'Answer.');
    });

    test('streams phases: thinking/searching/answering then done', () async {
      final backend = FakeBackend([(_) => toolCall('a'), (_) => answer('Hello there')]);
      final loop = ToolLoop(backend: backend, tools: [FakeSearch([[]])]);
      final phases = [for (final u in await loop.ask('q').toList()) u.phase];
      expect(phases.contains(TurnPhase.searching), isTrue);
      expect(phases.contains(TurnPhase.answering), isTrue);
      expect(phases.last, TurnPhase.done);
    });

    test('text tools requested with no family (a GGUF model): structured tools are sent and a native call is run', () async {
      final backend = FakeBackend([(_) => toolCall('a'), (_) => answer('Final [1].')]);
      final search = FakeSearch([[r('T', 'S')]]);
      final loop = ToolLoop(backend: backend, tools: [search], toolsText: true);
      final updates = await loop.ask('q').toList();
      for (final request in backend.requests) {
        expect(request['tools'], isA<List>());
        expect(((request['messages'] as List).first as Map)['content'], isNot(contains('Tools:')));
      }
      expect(search.calls, 1);
      expect(updates.last.text, 'Final [1].');
    });

    test('unknown tool name is reported to the model, not thrown', () async {
      final backend = FakeBackend([
        (_) => const PartialMessage(isFinal: true, toolCalls: [ToolCall(id: 'z', name: 'nope', arguments: '{}')]),
        (_) => answer('Ok'),
      ]);
      final loop = ToolLoop(backend: backend, tools: [FakeSearch([[]])]);
      final updates = await loop.ask('q').toList();
      final toolMsg = (backend.requests[1]['messages'] as List).last as Map;
      expect(toolMsg['content'], contains('no tool called nope'));
      expect(updates.last.error, isNull);
    });

    test('Stop while a tool runs: the tool finishes, no further generation starts, and the turn ends as a stopped answer does', () async {
      final search = GatedSearch();
      final backend = FakeBackend([(_) => toolCall('compass'), (_) => answer('The next answer.')]);
      final loop = ToolLoop(backend: backend, tools: [search]);
      final turn = loop.ask('compass?').toList();
      await search.entered.future;
      loop.stop();
      search.release.complete();
      final updates = await turn;
      expect(search.finished, 1, reason: 'the running tool finishes');
      expect(backend.requests, hasLength(1), reason: 'its result does not start another generation');
      expect(updates.where((u) => u.phase == TurnPhase.done), hasLength(1));
      expect(updates.last.phase, TurnPhase.done);
      expect(updates.last.text, isEmpty);
      expect(updates.last.error, isNull);
      // The conversation keeps the call, its result and an empty answer: what Stop before the model's first word leaves.
      expect([for (final m in loop.messages) m['role']], ['user', 'assistant', 'tool', 'assistant']);
      expect(loop.messages[2]['content'], '[1] Compass — It points north.');
      expect(loop.messages.last, {'role': 'assistant', 'content': ''});

      // The next question is asked and answered as usual.
      final next = await loop.ask('again?').toList();
      expect(backend.requests, hasLength(2));
      expect(next.last.phase, TurnPhase.done);
      expect(next.last.text, 'The next answer.');
    });

    test('Stop while the answer is written ends the turn with the text so far', () async {
      final backend = StoppableBackend();
      final loop = ToolLoop(backend: backend, tools: const []);
      final turn = loop.ask('water?').toList();
      await backend.started.future;
      loop.stop();
      final updates = await turn;
      expect(backend.requests, hasLength(1));
      expect(updates.last.phase, TurnPhase.done);
      expect(updates.last.text, 'Boil the');
      expect(updates.last.error, isNull);
      expect(loop.messages.last, {'role': 'assistant', 'content': 'Boil the'});
    });
  });

  group('tool calls written as text', () {
    const call = '<|tool_call>call:search{query:<|"|>water<|"|>}<tool_call|>';
    test('a complete call is taken out of the shown text', () {
      expect(stripToolCalls('Boil it.$call Then cool it.'), 'Boil it. Then cool it.');
    });
    test('back to back calls go too', () {
      expect(stripToolCalls('$call$call Answer.'), ' Answer.');
    });
    test('an opening marker with no closing one takes the rest of the text', () {
      expect(stripToolCalls('Answer. <|tool_call>call:search{query:<|"|>wat'), 'Answer. ');
    });
    test('text with no call is unchanged', () {
      expect(stripToolCalls('Plain <b> answer.'), 'Plain <b> answer.');
    });
    test('the shown answer is stripped; the conversation keeps what the model wrote', () async {
      final backend = FakeBackend([(_) => answer('Boil it.$call')]);
      final loop = ToolLoop(backend: backend, tools: [FakeSearch([[]])]);
      final updates = await loop.ask('water?').toList();
      expect(updates.last.text, 'Boil it.');
      expect(loop.messages.last['content'], 'Boil it.$call');
    });
    test('an answer that is only calls shows nothing (the screen says "No answer was produced.")', () async {
      final backend = FakeBackend([(_) => answer('  $call\n$call  ')]);
      final loop = ToolLoop(backend: backend, tools: [FakeSearch([[]])]);
      final updates = await loop.ask('water?').toList();
      expect(updates.last.text, isEmpty);
      expect(updates.last.error, isNull);
      expect(loop.messages.last['content'], '  $call\n$call  ');
    });
  });
}
