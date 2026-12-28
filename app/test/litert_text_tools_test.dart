import 'dart:convert';

import 'package:cache/chat/tools_text.dart';
import 'package:cache/litert/litert_runtime.dart';
import 'package:cache/litert/litertlm_header.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:flutter_test/flutter_test.dart';

import 'litert_runtime_test.dart' show FakeBridge, FakeTemplate, Run, chatRequest, doneEvent, pump;

/// A template layer that does what the native one may do with a request that has no tools: it takes a tool-call span out of the
/// content (here: everything from the first opening marker on is dropped, as an engine parse would consume it).
class StrippingTemplate extends FakeTemplate {
  String _all = '';

  String _strip(String t) {
    final i = t.indexOf('<|tool_call_start|>');
    return i < 0 ? t : t.substring(0, i);
  }

  @override
  PartialMessage feed(String chunk) {
    super.feed(chunk);
    _all += chunk;
    return PartialMessage(content: _strip(_all));
  }

  @override
  PartialMessage finish([String rest = '']) {
    super.finish(rest);
    _all += rest;
    return PartialMessage(content: _strip(_all), isFinal: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeBridge bridge;
  late LiteRtRuntime rt;

  Future<void> loaded(FakeTemplate t) async {
    rt = LiteRtRuntime(
      loadTemplate: (v, template) => t,
      readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false),
      findVocab: (p, g) => '$p.vocab',
      unloadWait: const Duration(milliseconds: 100),
    );
    await rt.load('/m/lfm2.5.litertlm', nCtx: 8192, cacheDir: '/cache');
  }

  Future<Run> start({bool textTools = true}) async {
    final run = Run(LiteRtBackend(rt, textTools: textTools).generate(chatRequest()));
    await pump();
    return run;
  }

  Future<void> send(List<String> chunks) async {
    final id = bridge.lastGenId;
    for (final c in chunks) {
      bridge.emit({'id': id, 'chunk': c});
      await pump();
    }
  }

  // What the Ask loop does with each message the backend gives.
  PartialMessage parsed(PartialMessage m) => withParsedToolCalls(m, ToolFamily.lfm);

  setUp(() => bridge = FakeBridge()..install());
  tearDown(() => bridge.remove());

  group('LiteRT with the text tools on', () {
    test('LFM call text split over chunks reaches the loop parser as a tool call; the answer text stays', () async {
      await loaded(FakeTemplate());
      final run = await start();
      await send(['Let me look. <|tool_', 'call_start|>[search(query="wa', 'ter")]<|tool_call_', 'end|>']);
      expect(bridge.of('cancel'), isEmpty); // nothing follows the call: the generation ends by itself
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
      final last = parsed(run.msgs.last);
      expect(last.isFinal, isTrue);
      expect(last.parseError, isNull);
      expect(last.content, 'Let me look. ');
      expect(last.toolCalls, hasLength(1));
      expect(last.toolCalls.single.name, 'search');
      expect(jsonDecode(last.toolCalls.single.arguments), {'query': 'water'});
      // A streamed partial with the call still open has no call yet and shows no marker text of a finished call.
      final partials = [for (final m in run.msgs.where((m) => !m.isFinal)) parsed(m)];
      expect(partials.first.toolCalls, isEmpty);
    });

    test('a list of calls gives every call in order', () async {
      await loaded(FakeTemplate());
      final run = await start();
      await send(['<|tool_call_start|>[search(query="a"), search(query="b")]<|tool_call_end|>']);
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
      final last = parsed(run.msgs.last);
      expect([for (final c in last.toolCalls) jsonDecode(c.arguments)['query']], ['a', 'b']);
      expect(last.parseError, isNull);
    });

    test('the engine stopping at the closing token (its text not returned): the closing is put back, the call still parses', () async {
      await loaded(FakeTemplate());
      final run = await start();
      await send(['<|tool_call_start|>[search(query="water")]']);
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
      final last = parsed(run.msgs.last);
      expect(last.toolCalls.single.name, 'search');
      expect(last.parseError, isNull);
    });

    test('a malformed call gives parseError and no call', () async {
      await loaded(FakeTemplate());
      final run = await start();
      await send(['<|tool_call_start|>[search(query=)]<|tool_call_end|>']);
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
      final last = parsed(run.msgs.last);
      expect(last.toolCalls, isEmpty);
      expect(last.parseError, isNotNull);
    });

    test('a call followed by more text: that request is cancelled and the text after the call dropped', () async {
      await loaded(FakeTemplate());
      final run = await start();
      const call = '<|tool_call_start|>[search(query="water")]<|tool_call_end|>';
      await send([call, 'Sure, the answer is...']);
      expect(bridge.of('cancel'), hasLength(1));
      bridge.emit(doneEvent(bridge.lastGenId, more: {'cancelled': true}));
      await run.done;
      final last = parsed(run.msgs.last);
      expect(last.content, '');
      expect(last.toolCalls.single.name, 'search');
    });

    test('a template layer that takes the call out of the content: the call text is put back for the parser', () async {
      await loaded(StrippingTemplate());
      final run = await start();
      await send(['Hi. <|tool_call_start|>[search(query="water")]<|tool_call_end|>']);
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
      final last = parsed(run.msgs.last);
      expect(last.content, 'Hi. ');
      expect(last.toolCalls.single.name, 'search');
      expect(last.toolCalls, hasLength(1));
    });

    test('a plain answer is unchanged', () async {
      await loaded(FakeTemplate());
      final run = await start();
      await send(['The answer ', 'is 4.']);
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
      expect(run.msgs.last.content, 'The answer is 4.');
      expect(parsed(run.msgs.last).toolCalls, isEmpty);
    });
  });

  group('LiteRT with the text tools off', () {
    test('the template layer\'s message is passed through as it was', () async {
      await loaded(StrippingTemplate());
      final run = await start(textTools: false);
      await send(['Hi. <|tool_call_start|>[search(query="water")]<|tool_call_end|>']);
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
      expect(run.msgs.last.content, 'Hi. ');
      expect(run.msgs.last.toolCalls, isEmpty);
    });
  });
}
