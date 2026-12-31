import 'dart:convert';

import 'package:cache/chat/model_backend.dart';
import 'package:cache/chat/tool.dart';
import 'package:cache/chat/tool_loop.dart';
import 'package:cache/chat/tools_text.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> argsOf(ParsedToolText p, int i) => jsonDecode(p.calls[i].arguments) as Map<String, dynamic>;

class ScriptBackend implements ModelBackend {
  ScriptBackend(this.replies);

  final List<String> replies;
  final List<Map<String, dynamic>> requests = [];

  @override
  Stream<PartialMessage> generate(Map<String, dynamic> request) async* {
    requests.add(request);
    final text = replies[requests.length - 1 < replies.length ? requests.length - 1 : replies.length - 1];
    yield PartialMessage(content: text.substring(0, text.length ~/ 2));
    yield PartialMessage(content: text, isFinal: true);
  }

  @override
  void stop() {}
}

class SearchTool extends Tool {
  final List<Map<String, dynamic>> seen = [];

  @override
  String get name => 'search';
  @override
  String get description => 'search(query) -> numbered results.';
  @override
  Map<String, dynamic> get parameters => {
        'type': 'object',
        'properties': {'query': {'type': 'string'}, 'area': {'type': 'string', 'enum': ['a', 'b']}},
        'required': ['query'],
      };
  @override
  Future<List<SourceResult>> run(Map<String, dynamic> args) async {
    seen.add(args);
    return [SourceResult(title: 'Water', snippet: 'Boil it.', address: 'local:water')];
  }
}

void main() {
  group('LFM call text', () {
    test('one call with string, number, bool, null and list arguments', () {
      final p = parseToolCallText(
        "<|tool_call_start|>[nearby(category='fuel', limit=3, ok=True, off=False, none=None, ids=[1, 2.5, 'x'])]<|tool_call_end|>",
        ToolFamily.lfm,
      );
      expect(p.malformed, isFalse);
      expect(p.content, '');
      expect(p.calls.single.name, 'nearby');
      expect(argsOf(p, 0), {
        'category': 'fuel',
        'limit': 3,
        'ok': true,
        'off': false,
        'none': null,
        'ids': [1, 2.5, 'x'],
      });
    });

    test('several calls in one list and text around the span', () {
      final p = parseToolCallText(
        "Looking.<|tool_call_start|>[search(query='a'), calculate(expression='3 * 8')]<|tool_call_end|>",
        ToolFamily.lfm,
      );
      expect(p.content, 'Looking.');
      expect([for (final c in p.calls) c.name], ['search', 'calculate']);
      expect(argsOf(p, 1), {'expression': '3 * 8'});
    });

    test('a call with no arguments and two separate spans', () {
      final p = parseToolCallText(
        '<|tool_call_start|>[locate()]<|tool_call_end|><|tool_call_start|>[read(n=2)]<|tool_call_end|>',
        ToolFamily.lfm,
      );
      expect(p.calls.map((c) => c.name), ['locate', 'read']);
      expect(argsOf(p, 0), isEmpty);
      expect(argsOf(p, 1), {'n': 2});
    });

    test('nested and escaped quotes, commas and brackets inside strings, a mapping argument', () {
      final p = parseToolCallText(
        "<|tool_call_start|>[search(query='it\\'s \"cold\", (really) [1]\\nline'), act(action='places.save', fields={'name': \"O'Hare\", 'n': -3})]<|tool_call_end|>",
        ToolFamily.lfm,
      );
      expect(p.malformed, isFalse);
      expect(argsOf(p, 0)['query'], "it's \"cold\", (really) [1]\nline");
      expect(argsOf(p, 1), {'action': 'places.save', 'fields': {'name': "O'Hare", 'n': -3}});
    });

    test('malformed text gives no call and is flagged; the text is kept out of the answer', () {
      for (final bad in [
        "<|tool_call_start|>[search(query='x'<|tool_call_end|>",
        "<|tool_call_start|>[search(query=)]<|tool_call_end|>",
        "<|tool_call_start|>search(query='x')<|tool_call_end|>",
        "<|tool_call_start|>[search(query='x')] extra<|tool_call_end|>",
        "<|tool_call_start|>[search(query='unterminated)]<|tool_call_end|>",
        "<|tool_call_start|>[search(query='x')]",
        '<|tool_call_start|>',
      ]) {
        final p = parseToolCallText('Hi $bad', ToolFamily.lfm);
        expect(p.malformed, isTrue, reason: bad);
        expect(p.calls, isEmpty, reason: bad);
        expect(p.content, 'Hi ', reason: bad);
      }
    });

    test('plain text is untouched', () {
      final p = parseToolCallText('Boil it for one minute [1].', ToolFamily.lfm);
      expect(p.content, 'Boil it for one minute [1].');
      expect(p.calls, isEmpty);
      expect(p.malformed, isFalse);
    });
  });

  group('Gemma call text', () {
    test('one call with string, number, bool, null and list arguments', () {
      final p = parseToolCallText(
        '<|tool_call>call:nearby{category:<|"|>fuel<|"|>,limit:3,ok:true,off:false,none:null,ids:[1,2.5,<|"|>x<|"|>]}<tool_call|>',
        ToolFamily.gemma,
      );
      expect(p.malformed, isFalse);
      expect(p.calls.single.name, 'nearby');
      expect(argsOf(p, 0), {'category': 'fuel', 'limit': 3, 'ok': true, 'off': false, 'none': null, 'ids': [1, 2.5, 'x']});
    });

    test('several calls back to back, with text before', () {
      final p = parseToolCallText(
        'Sure.<|tool_call>call:search{query:<|"|>a<|"|>}<tool_call|><|tool_call>call:read{n:2}<tool_call|>',
        ToolFamily.gemma,
      );
      expect(p.content, 'Sure.');
      expect(p.calls.map((c) => c.name), ['search', 'read']);
      expect(argsOf(p, 1), {'n': 2});
    });

    test('quotes, commas and braces inside strings, a nested mapping, an empty call', () {
      final p = parseToolCallText(
        '<|tool_call>call:act{action:<|"|>places.save<|"|>,fields:{name:<|"|>O\'Hare, "Gate" {1}<|"|>,<|"|>n<|"|>:-3}}<tool_call|><|tool_call>call:locate{}<tool_call|>',
        ToolFamily.gemma,
      );
      expect(p.malformed, isFalse);
      expect(argsOf(p, 0), {'action': 'places.save', 'fields': {'name': 'O\'Hare, "Gate" {1}', 'n': -3}});
      expect(argsOf(p, 1), isEmpty);
    });

    test('malformed text gives no call and is flagged', () {
      for (final bad in [
        '<|tool_call>call:search{query:<|"|>x<|"|>}',
        '<|tool_call>call:search("x")<tool_call|>',
        '<|tool_call>call:search{query:<|"|>x}<tool_call|>',
        '<|tool_call>call:search{query}<tool_call|>',
        '<|tool_call>search{query:1}<tool_call|>',
        '<|tool_call>',
      ]) {
        final p = parseToolCallText('Hi $bad', ToolFamily.gemma);
        expect(p.malformed, isTrue, reason: bad);
        expect(p.calls, isEmpty, reason: bad);
        expect(p.content, 'Hi ', reason: bad);
      }
    });
  });

  group('withParsedToolCalls', () {
    test('a final message gets its calls and a clean text; a partial with an open span waits quietly', () {
      const text = "ok<|tool_call_start|>[search(query='x')]<|tool_call_end|>";
      final done = withParsedToolCalls(const PartialMessage(content: text, isFinal: true, promptTokens: 7), ToolFamily.lfm);
      expect(done.content, 'ok');
      expect(done.toolCalls.single.name, 'search');
      expect(done.parseError, isNull);
      expect(done.promptTokens, 7);
      final open = withParsedToolCalls(const PartialMessage(content: 'ok<|tool_call_start|>[search(que'), ToolFamily.lfm);
      expect(open.content, 'ok');
      expect(open.toolCalls, isEmpty);
      expect(open.parseError, isNull);
      final bad = withParsedToolCalls(const PartialMessage(content: 'ok<|tool_call_start|>[search(que', isFinal: true), ToolFamily.lfm);
      expect(bad.parseError, isNotNull);
      expect(bad.toolCalls, isEmpty);
    });
  });

  group('rendering', () {
    final schemas = [
      {
        'type': 'function',
        'function': {
          'name': 'search',
          'description': 'search(query) -> numbered results. Use first.',
          'parameters': {'type': 'object', 'properties': {'query': {'type': 'string'}}, 'required': ['query']},
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'nearby',
          'description': 'Nearest places of one kind.',
          'parameters': {
            'type': 'object',
            'properties': {'category': {'type': 'string', 'enum': ['fuel', 'water']}, 'limit': {'type': 'integer'}},
            'required': ['category'],
          },
        },
      },
    ];

    test('one line per tool, built from the schemas', () {
      expect(
        renderToolSignatures(schemas),
        'Tools:\n'
        'search(query) -> numbered results. Use first.\n'
        'nearby(category, limit?) -> Nearest places of one kind. Values: category=fuel|water.',
      );
    });
  });

  group('the loop', () {
    const call = "<|tool_call_start|>[search(query='water')]<|tool_call_end|>";

    test('switch off: the tools field is sent and the system prompt has no tool lines', () async {
      final backend = ScriptBackend(['Boil it [1].']);
      final loop = ToolLoop(backend: backend, tools: [SearchTool()], toolsText: false, toolFamily: 'lfm2');
      await loop.ask('water?').toList();
      final r = backend.requests.single;
      expect(r['tools'], isA<List>());
      expect(((r['messages'] as List).first as Map)['content'], isNot(contains('Tools:')));
    });

    test('switch on: signatures in the system prompt, no tools field, the call text becomes a tool call', () async {
      final backend = ScriptBackend([call, 'Boil it [1].']);
      final tool = SearchTool();
      final loop = ToolLoop(backend: backend, tools: [tool], toolsText: true, toolFamily: 'lfm2');
      final updates = await loop.ask('water?').toList();
      expect(tool.seen, [
        {'query': 'water'}
      ]);
      expect(updates.last.text, 'Boil it [1].');
      for (final r in backend.requests) {
        expect(r.containsKey('tools'), isFalse);
        expect(r.containsKey('tool_choice'), isFalse);
        final system = ((r['messages'] as List).first as Map)['content'] as String;
        expect(system, contains('\nTools:\nsearch(query) -> numbered results. Values: area=a|b.'));
      }
      // the second request carries the call in the structured form the template renders back
      final assistant = (backend.requests[1]['messages'] as List).whereType<Map>().firstWhere((m) => m['role'] == 'assistant');
      expect((assistant['tool_calls'] as List).single['function']['name'], 'search');
    });

    test('switch on with an unknown family falls back to the structured tools field', () async {
      final backend = ScriptBackend(['Boil it [1].']);
      final loop = ToolLoop(backend: backend, tools: [SearchTool()], toolsText: true, toolFamily: 'llama');
      await loop.ask('water?').toList();
      final r = backend.requests.single;
      expect(r['tools'], isA<List>());
      expect(((r['messages'] as List).first as Map)['content'], isNot(contains('Tools:')));
    });

    test('malformed call text is the answer text with the marker span removed, as for an engine parse failure', () async {
      final backend = ScriptBackend(["Hmm.<|tool_call_start|>[search(query=]<|tool_call_end|>"]);
      final loop = ToolLoop(backend: backend, tools: [SearchTool()], toolsText: true, toolFamily: 'lfm2');
      final updates = await loop.ask('water?').toList();
      expect(backend.requests, hasLength(1));
      expect(updates.last.text, 'Hmm.');
    });
  });
}
