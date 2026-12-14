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

class RecordingSearchHost implements ToolHost {
  final arguments = <Map<String, dynamic>>[];
  @override
  Future<List<Map<String, dynamic>>> schemas() async => [FakeSearch([]).toSchema()];
  @override
  Future<HostToolResult> call(String name, Map<String, dynamic> args, DateTime now) async {
    expect(name, 'search');
    arguments.add(args);
    return const HostToolResult(content: '[1] Source — Evidence', ids: [NumberedAddress(n: 1, address: 'lib:fixture/1', title: 'Source')]);
  }
  @override
  Future<void> dispose() async {}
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

void main() {
  group('fetch-first', () {
    test('native host gets the larger passage budget without leaking it into the template', () async {
      final host = RecordingSearchHost();
      final backend = FakeBackend([(_) => toolCall('follow-up'), (_) => answer('Evidence [1].')]);
      final loop = ToolLoop(backend: backend, tools: const [], host: host, fetchFirst: true);
      final updates = await loop.ask('question').toList();
      expect(host.arguments, [{'query': 'question', '_fetch_first': true}, {'query': 'follow-up'}]);
      final firstMessages = backend.requests.first['messages'] as List;
      expect(firstMessages[2]['tool_calls'][0]['function']['arguments'], '{"query":"question"}');
      expect(updates.last.cited.single.id, 1);
    });

    test('is off by default', () async {
      final search = FakeSearch([[r('Source', 'Evidence')]]);
      final loop = ToolLoop(backend: FakeBackend([(_) => answer('Hello')]), tools: [search]);
      await loop.ask('hello').toList();
      expect(search.calls, 0);
    });

    test('supplies ordinary numbered evidence before generation and preserves tools', () async {
      const question = 'How do I use this source?';
      final search = FakeSearch([[r('Source', 'Evidence')]]);
      final backend = FakeBackend([(request) {
        final messages = request['messages'] as List;
        expect(messages[1]['content'], question);
        expect(messages[2]['tool_calls'][0]['function']['arguments'], jsonEncode({'query': question}));
        expect(messages[3]['role'], 'tool');
        expect(messages[3]['content'], '[1] Source — Evidence');
        expect(request['tools'], isNotEmpty);
        expect(request['enable_thinking'], isFalse);
        return answer('Evidence [1].');
      }]);
      final loop = ToolLoop(backend: backend, tools: [search], fetchFirst: true);
      final updates = await loop.ask(question).toList();
      expect(search.calls, 1);
      expect(updates.last.text, 'Evidence [1].');
      expect(updates.last.cited.single.id, 1);
      expect(updates.last.searchedSources, isTrue);
    });

    test('keeps all three model-selected rounds after the seeded search', () async {
      final search = FakeSearch([[r('Source', 'Evidence')]]);
      final backend = FakeBackend([(_) => toolCall('more'), (_) => toolCall('more'), (_) => toolCall('more'), (_) => answer('Done')]);
      final loop = ToolLoop(backend: backend, tools: [search], fetchFirst: true);
      await loop.ask('question').toList();
      expect(search.calls, 4);
      expect(backend.requests.last['tool_choice'], 'none');
    });

    test('explicit seeds take precedence and resume does not fetch again', () async {
      final search = FakeSearch([[r('Source', 'Evidence')]]);
      final loop = ToolLoop(backend: FakeBackend([(_) => answer('Done')]), tools: [search], fetchFirst: true);
      await loop.ask('question', seed: (name: 'search', arguments: '{"query":"explicit"}')).toList();
      expect((loop.messages[1]['tool_calls'] as List).single['function']['arguments'], '{"query":"explicit"}');
      await loop.resume().toList();
      expect(search.calls, 1);
    });

    test('stopping during initial retrieval prevents generation', () async {
      final search = GatedSearch();
      final backend = FakeBackend([(_) => answer('Unexpected')]);
      final loop = ToolLoop(backend: backend, tools: [search], fetchFirst: true);
      final turn = loop.ask('question').toList();
      await search.entered.future;
      loop.stop();
      search.release.complete();
      await turn;
      expect(backend.requests, isEmpty);
      expect(search.finished, 1);
    });
  });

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
        expect(r['max_tokens'], 2048);
      }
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

    test('two questions on the same day: the same system prompt and tools; each question keeps its own time line', () async {
      final backend = FakeBackend([(_) => answer('One.'), (_) => answer('Two.')]);
      final times = [DateTime(2026, 11, 8, 6, 5), DateTime(2026, 11, 8, 21, 40)];
      var i = 0;
      late DateTime now;
      final loop = ToolLoop(
        backend: backend,
        tools: [FakeSearch([[]])],
        systemPrompt: () => buildSystemPrompt(now: now, locationKnown: true),
        timeLine: () => buildTimeLine(now),
      );
      now = times[i++];
      await loop.ask('first?').toList();
      now = times[i++];
      await loop.ask('second?').toList();
      final r0 = backend.requests[0], r1 = backend.requests[1];
      final m0 = r0['messages'] as List, m1 = r1['messages'] as List;
      // The prompt start the engine keeps: the system prompt and the tool schemas, byte for byte.
      expect((m1[0] as Map)['content'], (m0[0] as Map)['content']);
      expect(jsonEncode(r1['tools']), jsonEncode(r0['tools']));
      expect((m0[0] as Map)['content'], isNot(contains('06:05')));
      // The second request extends the first: the earlier question keeps the time it was asked at.
      expect(jsonEncode(m1.sublist(0, m0.length)), jsonEncode(m0));
      expect((m0[1] as Map)['content'], 'Local time: 06:05\n\nfirst?');
      expect((m1.last as Map)['content'], 'Local time: 21:40\n\nsecond?');
      expect(loop.messages.first, {'role': 'user', 'content': 'Local time: 06:05\n\nfirst?'});
    });

    test('after the cap, a tool call with no text gets one more request with tool calls off', () async {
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
      expect(backend.requests[4]['tool_choice'], 'none');
      expect(backend.requests[4]['tools'], isNotNull);
      // The nudge is sent but not kept in the conversation.
      expect((backend.requests[4]['messages'] as List).last['role'], 'user');
      expect(loop.messages.where((m) => m['role'] == 'user').length, 1);
      expect(updates.last.text, 'Done [1].');
    });

    test('streams phases: thinking/searching/answering then done', () async {
      final backend = FakeBackend([(_) => toolCall('a'), (_) => answer('Hello there')]);
      final loop = ToolLoop(backend: backend, tools: [FakeSearch([[]])]);
      final phases = [for (final u in await loop.ask('q').toList()) u.phase];
      expect(phases.contains(TurnPhase.searching), isTrue);
      expect(phases.contains(TurnPhase.answering), isTrue);
      expect(phases.last, TurnPhase.done);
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
