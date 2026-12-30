// The Dart side of the LiteRT-LM path (lib/litert): the runtime over the `cache/litert` channels, with a fake bridge (the Kotlin side)
// and a fake template layer (no native library needed). The channel contract is in the doc comment of LiteRtRuntime.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache/chat/prompt_read_ahead.dart';
import 'package:cache/litert/litert_runtime.dart';
import 'package:cache/litert/litert_vocab.dart';
import 'package:cache/litert/litertlm_header.dart';
import 'package:cache/litert/prompt_template.dart';
import 'package:cache/litert/tool_stream_guard.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _gemmaCall = '<|tool_call>call:search{query:<|"|>water<|"|>}<tool_call|>';
const _lfmCall = '<|tool_call_start|>[search(query="water")]<|tool_call_end|>';

/// A template layer by hand: turns as `<|turn>role\ncontent<turn|>\n`, the model turn open at the end; control tokens are the two
/// markers; a token is a character. Parsing keeps the text as the content.
class FakeTemplate implements PromptTemplate {
  FakeTemplate({this.stopOnToolOpen = false, this.tokensOverride, this.endsWith = ''});

  final bool stopOnToolOpen;
  final int? tokensOverride;
  final String endsWith;
  final List<String> fed = [];
  final List<Map<String, dynamic>> rendered = [];
  bool disposed = false;
  String _text = '';

  @override
  RenderedPrompt render(Map<String, dynamic> request) {
    rendered.add(request);
    _text = '';
    final b = StringBuffer();
    for (final m in (request['messages'] as List)) {
      b.write('<|turn>${m['role']}\n${m['content']}<turn|>\n');
    }
    b.write('<|turn>model\n$endsWith');
    final p = b.toString();
    final bytes = utf8.encode(p);
    final controls = <int>[];
    for (final marker in ['<|turn>', '<turn|>']) {
      final mb = utf8.encode(marker);
      for (var i = 0; i + mb.length <= bytes.length; i++) {
        var ok = true;
        for (var k = 0; k < mb.length && ok; k++) {
          ok = bytes[i + k] == mb[k];
        }
        if (ok) controls.add(i);
      }
    }
    controls.sort();
    final split = utf8.encode(p.substring(0, p.lastIndexOf('<|turn>'))).length;
    return RenderedPrompt(
      prompt: p,
      promptTokens: tokensOverride ?? p.length,
      stopOnToolOpen: stopOnToolOpen,
      split: split,
      controls: controls,
    );
  }

  @override
  PartialMessage feed(String chunk) {
    fed.add(chunk);
    _text += chunk;
    return PartialMessage(content: _text);
  }

  @override
  PartialMessage finish([String rest = '']) {
    if (rest.isNotEmpty) fed.add(rest);
    _text += rest;
    return PartialMessage(content: _text, isFinal: true);
  }

  @override
  int count(String text) => text.length;

  @override
  void dispose() => disposed = true;
}

/// The Kotlin bridge by hand: records every call, answers from the callbacks, and sends events like the EventChannel does.
class FakeBridge {
  FakeBridge({String methodName = 'cache/litert', String eventName = 'cache/litert/stream'})
      : method = MethodChannel(methodName),
        events = EventChannel(eventName);

  final MethodChannel method;
  final EventChannel events;
  final List<MethodCall> calls = [];
  MockStreamHandlerEventSink? _sink;

  /// Answers one call; the default answers null (a queued generate, a stop, an unload) and a CPU load.
  Future<Object?> Function(MethodCall call)? onCall;

  void install({bool methods = true}) {
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    if (methods) {
      m.setMockMethodCallHandler(method, (call) async {
        calls.add(call);
        if (onCall != null) return onCall!(call);
        if (call.method == 'load') return {'backend': 'cpu', 'loadMs': 5};
        return null;
      });
    }
    m.setMockStreamHandler(events, MockStreamHandler.inline(onListen: (args, sink) => _sink = sink, onCancel: (args) => _sink = null));
  }

  void remove() {
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(method, null);
    m.setMockStreamHandler(events, null);
  }

  void emit(Map<String, Object?> event) => _sink!.success(event);

  List<MethodCall> of(String name) => [for (final c in calls) if (c.method == name) c];
  Map<Object?, Object?> args(String name) => of(name).last.arguments as Map<Object?, Object?>;
  int get lastGenId => args('generate')['id'] as int;
  bool called(String name) => of(name).isNotEmpty;
}

class Run {
  Run(Stream<PartialMessage> s) {
    s.listen(msgs.add, onError: (Object e) => error = e, onDone: () {
      finished = true;
      _done.complete();
    });
  }
  final List<PartialMessage> msgs = [];
  Object? error;
  bool finished = false;
  final Completer<void> _done = Completer();
  Future<void> get done => _done.future.timeout(const Duration(seconds: 5));
}

Future<void> pump() => Future<void>.delayed(const Duration(milliseconds: 15));

Map<String, Object?> doneEvent(int id, {int reusedChars = 0, String checkpoint = 'none', Map<String, Object?> more = const {}}) => {
      'id': id,
      'done': true,
      'prefillMs': 120,
      'firstTokenMs': 300,
      'totalMs': 900,
      'reusedChars': reusedChars,
      'checkpoint': checkpoint,
      'chunks': 3,
      ...more,
    };

Map<String, dynamic> chatRequest([String q = 'hi']) => {
      'messages': [
        {'role': 'system', 'content': 'SYS'},
        {'role': 'user', 'content': q},
      ],
      'max_tokens': 2048,
    };

Map<String, dynamic> warmRequest() => {
      'messages': [
        {'role': 'system', 'content': 'SYS'},
      ],
      'enable_thinking': false,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeBridge bridge;
  late FakeTemplate tmpl;
  late LiteRtRuntime rt;
  late List<(String, String?)> templateLoads;

  Future<LiteRtRuntime> loaded({FakeTemplate? t, int nCtx = 8192, LiteRtLmHeader? header}) async {
    tmpl = t ?? FakeTemplate();
    templateLoads = [];
    rt = LiteRtRuntime(
      loadTemplate: (v, template) {
        templateLoads.add((v, template));
        return tmpl;
      },
      readHeader: (_) => header ?? const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false),
      findVocab: (p, g) => '$p.vocab',
      unloadWait: const Duration(milliseconds: 100),
    );
    await rt.load('/m/gemma-4-E2B-it.litertlm', nCtx: nCtx, cacheDir: '/cache');
    return rt;
  }

  setUp(() {
    bridge = FakeBridge()..install();
  });
  tearDown(() => bridge.remove());

  group('load and unload', () {
    test('loads through the channel with the context size and cache folder; ModelInfo names the stem', () async {
      final info = await (await loaded(nCtx: 4096)).load('/m/LFM2.5-2.6B.litertlm', nCtx: 4096, cacheDir: '/cache');
      expect(info.description, 'LFM2.5-2.6B');
      expect(info.nCtx, 4096);
      expect(info.chatFormat, 'litert');
      expect(info.supportsTools, isTrue);
      expect(bridge.args('load'), {'path': '/m/LFM2.5-2.6B.litertlm', 'maxNumTokens': 4096, 'cacheDir': '/cache'});
      expect(rt.isLoaded, isTrue);
    });

    test('the .litertlm Jinja template is used, else the vocabulary file\'s own; preferVocabTemplate reverses', () async {
      await loaded(header: const LiteRtLmHeader(jinjaTemplate: 'JINJA', hasPromptTemplates: false));
      expect(templateLoads.single, ('/m/gemma-4-E2B-it.litertlm.vocab', 'JINJA'));
      await rt.load('/m/gemma-4-E2B-it.litertlm', nCtx: 8192, cacheDir: '/c', preferVocabTemplate: true);
      expect(templateLoads.last.$2, isNull);
      await loaded();
      expect(templateLoads.single.$2, isNull);
    });

    test('a file with prompt templates, or with no vocabulary, is refused with a reason', () async {
      await loaded();
      final r2 = LiteRtRuntime(
        loadTemplate: (v, t) => FakeTemplate(),
        readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: 'J', hasPromptTemplates: true),
      );
      await expectLater(r2.load('/m/x.litertlm', nCtx: 1, cacheDir: '/c'), throwsA(isA<StateError>().having((e) => e.message, 'message', contains('prompt templates'))));
      final r3 = LiteRtRuntime(
        loadTemplate: (v, t) => FakeTemplate(),
        readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false),
        findVocab: (p, g) => null,
      );
      await expectLater(r3.load('/m/x.litertlm', nCtx: 1, cacheDir: '/c'), throwsA(isA<StateError>().having((e) => e.message, 'message', contains('x.litertlm.vocab'))));
      expect(r3.isLoaded, isFalse);
    });

    test('a header that is not LiteRT-LM is a StateError', () async {
      final r = LiteRtRuntime(readHeader: (_) => throw const FormatException('Not a .litertlm file'));
      await expectLater(r.load('/m/x.litertlm', nCtx: 1, cacheDir: '/c'), throwsA(isA<StateError>().having((e) => e.message, 'message', contains('Not a .litertlm file'))));
    });

    test('a load the engine refuses frees the template and says why', () async {
      bridge.onCall = (c) async => c.method == 'load' ? throw PlatformException(code: 'load_failed', message: 'no GPU') : null;
      final t = FakeTemplate();
      final r = LiteRtRuntime(loadTemplate: (v, x) => t, readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false), findVocab: (p, g) => 'v');
      await expectLater(r.load('/m/x.litertlm', nCtx: 1, cacheDir: '/c'), throwsA(isA<StateError>().having((e) => e.message, 'message', 'no GPU')));
      expect(t.disposed, isTrue);
      expect(r.isLoaded, isFalse);
    });

    test('a build with no LiteRT engine (no plugin on the channel) says so', () async {
      bridge.remove();
      bridge.install(methods: false);
      final t = FakeTemplate();
      final r = LiteRtRuntime(loadTemplate: (v, x) => t, readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false), findVocab: (p, g) => 'v');
      await expectLater(r.load('/m/x.litertlm', nCtx: 1, cacheDir: '/c'), throwsA(isA<StateError>().having((e) => e.message, 'message', 'This build has no LiteRT engine')));
      expect(t.disposed, isTrue);
    });

    test('a generate the plugin does not answer is the same message', () async {
      await loaded();
      bridge.onCall = (c) async => c.method == 'generate' ? throw MissingPluginException() : null;
      final run = Run(rt.generate(chatRequest()));
      await run.done;
      expect(run.error, isA<StateError>().having((e) => e.message, 'message', 'This build has no LiteRT engine'));
    });

    test('unload stops, unloads the engine and frees the template; nothing is loaded after', () async {
      await loaded();
      await rt.unload();
      expect(bridge.called('stop'), isTrue);
      expect(bridge.called('unload'), isTrue);
      expect(tmpl.disposed, isTrue);
      expect(rt.isLoaded, isFalse);
      final run = Run(rt.generate(chatRequest()));
      await run.done;
      expect(run.error, isA<StateError>().having((e) => e.message, 'message', 'No model is loaded'));
    });

    test('unload waits for a stopped generation to end before it frees the template', () async {
      await loaded();
      final run = Run(rt.generate(chatRequest()));
      await pump();
      final id = bridge.lastGenId;
      final u = rt.unload();
      await pump();
      expect(tmpl.disposed, isFalse);
      bridge.emit(doneEvent(id, more: {'cancelled': true}));
      await u;
      await run.done;
      expect(tmpl.disposed, isTrue);
      expect(run.msgs.last.isFinal, isTrue);
    });
  });

  group('generate', () {
    test('streams the parsed message, then one final with every timing field of the round', () async {
      await loaded();
      final run = Run(rt.generate({...chatRequest(), 'temperature': 0.3}));
      await pump();
      final a = bridge.args('generate');
      final id = a['id'] as int;
      final prompt = tmpl.rendered.single;
      expect(a['prompt'], '<|turn>system\nSYS<turn|>\n<|turn>user\nhi<turn|>\n<|turn>model\n');
      expect(a['split'], (a['prompt'] as String).lastIndexOf('<|turn>'));
      expect(a['maxTokens'], 2048);
      expect(a['temperature'], 0.3);
      expect(prompt['messages'], hasLength(2));
      bridge.emit({'id': id, 'chunk': 'Hel'});
      bridge.emit({'id': id, 'chunk': 'lo'});
      bridge.emit(doneEvent(id, reusedChars: 10, checkpoint: 'warm'));
      await run.done;
      expect(run.error, isNull);
      expect([for (final m in run.msgs) m.content], ['Hel', 'Hello', 'Hello']);
      expect([for (final m in run.msgs) m.isFinal], [false, false, true]);
      final f = run.msgs.last;
      final total = (a['prompt'] as String).length;
      expect(f.promptTokens, total);
      expect(f.generatedTokens, 5);
      expect(f.reusedTokens, 10);
      expect(f.startMs, 120);
      expect(f.firstTokenMs, 300);
      expect(f.totalMs, 900);
      expect(f.prefixNote, 'LiteRT cpu reused 10 of $total tokens (checkpoint: warm)');
      expect(f.cutByContext, isFalse);
    });

    test('events of other requests are ignored; no first token (-1) is null; a context cut is reported', () async {
      await loaded();
      final run = Run(rt.generate(chatRequest()));
      await pump();
      final id = bridge.lastGenId;
      bridge.emit({'id': id + 99, 'chunk': 'not mine'});
      bridge.emit(doneEvent(id, more: {'firstTokenMs': -1, 'contextCut': true}));
      await run.done;
      expect(tmpl.fed, isEmpty);
      expect(run.msgs.single.firstTokenMs, isNull);
      expect(run.msgs.single.cutByContext, isTrue);
      expect(run.msgs.single.prefixNote, endsWith('(checkpoint: none)'));
    });

    test('a non-ASCII prompt: split goes to the bridge as a UTF-16 index, not a byte offset', () async {
      await loaded();
      final run = Run(rt.generate({
        'messages': [
          {'role': 'system', 'content': 'caf\u00e9 \u{1F600} \u2014 x'},
          {'role': 'user', 'content': 'hi'},
        ],
      }));
      await pump();
      final p = bridge.args('generate')['prompt'] as String;
      expect(bridge.args('generate')['split'], p.lastIndexOf('<|turn>'));
      expect(utf8.encode(p).length, greaterThan(p.length));
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
    });

    test('the model\'s max_tokens goes to the bridge, which counts chunks; none or zero is null', () async {
      await loaded();
      var run = Run(rt.generate({...chatRequest(), 'max_tokens': 0}));
      await pump();
      expect(bridge.args('generate')['maxTokens'], isNull);
      expect(bridge.args('generate')['temperature'], isNull);
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
      run = Run(rt.generate({...chatRequest(), 'max_tokens': 64}));
      await pump();
      expect(bridge.args('generate')['maxTokens'], 64);
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
    });

    test('a normal request takes a checkpoint; a side question (cache_side_request) does not', () async {
      await loaded();
      var run = Run(rt.generate(chatRequest()));
      await pump();
      expect(bridge.args('generate')['checkpoint'], isTrue);
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
      run = Run(rt.generate({...chatRequest(), 'cache_side_request': true}));
      await pump();
      expect(bridge.args('generate')['checkpoint'], isFalse);
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
    });

    test('a second generate while one answers is refused; after the first ends it is allowed', () async {
      await loaded();
      final first = Run(rt.generate(chatRequest()));
      await pump();
      final second = Run(rt.generate(chatRequest()));
      await second.done;
      expect(second.error, isA<StateError>().having((e) => e.message, 'message', 'The model is already answering'));
      bridge.emit(doneEvent(bridge.lastGenId));
      await first.done;
      final third = Run(rt.generate(chatRequest()));
      await pump();
      expect(bridge.of('generate'), hasLength(2));
      bridge.emit(doneEvent(bridge.lastGenId));
      await third.done;
    });

    test('an error event is a StateError with the engine\'s text; the token limit is a ContextFullException', () async {
      await loaded();
      var run = Run(rt.generate(chatRequest()));
      await pump();
      bridge.emit({'id': bridge.lastGenId, 'error': 'GPU lost'});
      await run.done;
      expect(run.error, isA<StateError>().having((e) => e.message, 'message', 'GPU lost'));
      run = Run(rt.generate(chatRequest()));
      await pump();
      bridge.emit({'id': bridge.lastGenId, 'error': 'max tokens reached', 'code': 'context_full'});
      await run.done;
      expect(run.error, isA<ContextFullException>());
    });

    test('a prompt that leaves less than the answer reserve in the context is refused before the engine is called', () async {
      await loaded(t: FakeTemplate(tokensOverride: 8192 - kLiteRtAnswerReserve + 1));
      var run = Run(rt.generate(chatRequest()));
      await run.done;
      expect(run.error, isA<ContextFullException>());
      expect(bridge.called('generate'), isFalse);
      // exactly the reserve left: allowed
      await loaded(t: FakeTemplate(tokensOverride: 8192 - kLiteRtAnswerReserve));
      run = Run(rt.generate(chatRequest()));
      await pump();
      expect(bridge.called('generate'), isTrue);
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
      expect(run.error, isNull);
    });

    test('a prompt that ends with an open <think> tells the parser the model\'s output follows its close', () async {
      await loaded(t: FakeTemplate(endsWith: '<think>'));
      final run = Run(rt.generate(chatRequest()));
      await pump();
      bridge.emit({'id': bridge.lastGenId, 'chunk': 'answer'});
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
      expect(tmpl.fed, ['</think>', 'answer']);
      // the lead is not model output: it is not counted
      expect(run.msgs.last.generatedTokens, 6);
    });

    test('the model\'s own leading </think> after a closed prompt never reaches the answer', () async {
      await loaded(t: FakeTemplate(endsWith: '<think>'));
      final run = Run(rt.generate(chatRequest()));
      await pump();
      bridge.emit({'id': bridge.lastGenId, 'chunk': '</th'});
      bridge.emit({'id': bridge.lastGenId, 'chunk': 'ink>Answer [1]'});
      bridge.emit(doneEvent(bridge.lastGenId));
      await run.done;
      expect(tmpl.fed.join(), '</think>Answer [1]');
      // the fake echoes what it is fed, including the runtime's own lead: the model's closer is not fed a second time
      expect(tmpl.fed.where((f) => f.contains('</think>')).length, 1);
    });

    test('Stop ends the generation with a final message of what was parsed', () async {
      await loaded();
      final run = Run(rt.generate(chatRequest()));
      await pump();
      final id = bridge.lastGenId;
      bridge.emit({'id': id, 'chunk': 'Half an ans'});
      await pump();
      rt.stop();
      await pump();
      expect(bridge.called('stop'), isTrue);
      expect(bridge.called('cancel'), isFalse);
      bridge.emit(doneEvent(id, more: {'cancelled': true, 'firstTokenMs': 200}));
      await run.done;
      expect(run.msgs.last.isFinal, isTrue);
      expect(run.msgs.last.content, 'Half an ans');
      expect(run.error, isNull);
    });

    test('cancelling the stream is a Stop', () async {
      await loaded();
      final sub = rt.generate(chatRequest()).listen((_) {});
      await pump();
      await sub.cancel();
      await pump();
      expect(bridge.called('stop'), isTrue);
      bridge.emit(doneEvent(bridge.lastGenId));
    });
  });

  group('tool-call cuts', () {
    Future<Run> start({bool none = false}) async {
      await loaded(t: FakeTemplate(stopOnToolOpen: none));
      final run = Run(rt.generate(chatRequest()));
      await pump();
      return run;
    }

    Future<void> send(int id, List<String> chunks) async {
      for (final c in chunks) {
        bridge.emit({'id': id, 'chunk': c});
        await pump();
      }
    }

    int cancels() => bridge.of('cancel').length;

    for (final (name, open, call) in [
      ('Gemma', '<|tool_call>', _gemmaCall),
      ('LFM', '<|tool_call_start|>', _lfmCall),
    ]) {
      test('tool_choice none, $name: text from the opening on is dropped and that request alone is cancelled', () async {
        final run = await start(none: true);
        final id = bridge.lastGenId;
        await send(id, ['Let me ', 'check. ', '$open${call.substring(open.length)}', ' more']);
        expect(tmpl.fed.join(), 'Let me check. ');
        expect(bridge.of('cancel'), hasLength(1));
        expect(bridge.args('cancel'), {'id': id});
        expect(bridge.called('stop'), isFalse);
        bridge.emit(doneEvent(id, more: {'cancelled': true}));
        await run.done;
        expect(run.msgs.last.content, 'Let me check. ');
        expect(run.msgs.last.isFinal, isTrue);
      });

      test('tool_choice none, $name: an opening split over chunks is still cut, and never fed in part', () async {
        final run = await start(none: true);
        final id = bridge.lastGenId;
        await send(id, ['Hi ', open.substring(0, 4), open.substring(4, 9), '${open.substring(9)}x']);
        expect(tmpl.fed.join(), 'Hi ');
        expect(cancels(), 1);
        bridge.emit(doneEvent(id, more: {'cancelled': true}));
        await run.done;
      });

      test('tool_choice none, $name: text that only starts like an opening is fed once it is clear it is not one', () async {
        final run = await start(none: true);
        final id = bridge.lastGenId;
        await send(id, ['a <', '|tool', 'box> b']);
        expect(cancels(), 0);
        bridge.emit(doneEvent(id));
        await run.done;
        expect(run.msgs.last.content, 'a <|toolbox> b');
      });

      test('$name: a closed call followed by more text is the end: cancelled, the text after the closing dropped', () async {
        final run = await start();
        final id = bridge.lastGenId;
        await send(id, [call, 'Sure, the answer is...']);
        expect(cancels(), 1);
        expect(bridge.args('cancel'), {'id': id});
        expect(tmpl.fed.join(), call);
        bridge.emit(doneEvent(id, more: {'cancelled': true}));
        await run.done;
        expect(run.msgs.last.content, call);
      });

      test('$name: the closing and the stray text in one chunk: the text after the closing is dropped', () async {
        final run = await start();
        final id = bridge.lastGenId;
        await send(id, ['$call and then some']);
        expect(cancels(), 1);
        expect(tmpl.fed.join(), call);
        bridge.emit(doneEvent(id, more: {'cancelled': true}));
        await run.done;
      });
    }

    test('Gemma: back-to-back calls survive (whitespace and a partial opening wait; the next call is read)', () async {
      final run = await start();
      final id = bridge.lastGenId;
      const second = '<|tool_call>call:read{n:1}<tool_call|>';
      await send(id, [_gemmaCall, '\n', '<|tool_', 'call>call:read{n:1}', '<tool_call|>']);
      expect(cancels(), 0);
      bridge.emit(doneEvent(id));
      await run.done;
      expect(run.msgs.last.content, '$_gemmaCall\n$second');
      expect(bridge.called('stop'), isFalse);
    });

    test('LFM: back-to-back calls survive', () async {
      final run = await start();
      final id = bridge.lastGenId;
      await send(id, [_lfmCall, '<|tool_call_start|>[read(n=1)]', '<|tool_call_end|>']);
      expect(cancels(), 0);
      bridge.emit(doneEvent(id));
      await run.done;
      expect(run.msgs.last.content, '$_lfmCall<|tool_call_start|>[read(n=1)]<|tool_call_end|>');
    });

    test('a closing split over chunks is not an end before it is whole; then the next call is checked', () async {
      final run = await start();
      final id = bridge.lastGenId;
      await send(id, ['<|tool_call>call:a{}<tool_', 'call|>', '<|tool_call>call:b{}<tool_call|>']);
      expect(cancels(), 0);
      await send(id, ['!']);
      expect(cancels(), 1);
      bridge.emit(doneEvent(id, more: {'cancelled': true}));
      await run.done;
    });

    test('an answer with no tool call is never cut, and a generation that ends holding a partial opening feeds it', () async {
      final run = await start();
      final id = bridge.lastGenId;
      await send(id, ['The <tool_call|> tag, then <|tool']);
      expect(cancels(), 0);
      bridge.emit(doneEvent(id));
      await run.done;
      expect(run.msgs.last.content, 'The <tool_call|> tag, then <|tool');
    });

    test('with tool_choice none a call a model writes anyway is dropped even if its closing came in the same chunk', () async {
      final run = await start(none: true);
      final id = bridge.lastGenId;
      await send(id, ['$_gemmaCall tail']);
      expect(tmpl.fed, isEmpty);
      expect(cancels(), 1);
      bridge.emit(doneEvent(id, more: {'cancelled': true}));
      await run.done;
    });
  });

  group('ToolStreamGuard', () {
    test('holds back a partial opening and releases it on flush', () {
      final g = ToolStreamGuard(cutAtOpen: true);
      expect(g.add('abc <|tool_ca').feed, 'abc ');
      expect(g.flush(), '<|tool_ca');
    });
    test('after the cut, later chunks are ignored', () {
      final g = ToolStreamGuard(cutAtOpen: true);
      final s = g.add('x<tool_call>y');
      expect((s.feed, s.cancel), ('x', true));
      final t = g.add('more');
      expect((t.feed, t.cancel), ('', false));
      expect(g.fedText, 'x');
      expect(g.stopped, isTrue);
    });
  });

  group('warm (the prompt start)', () {
    test('the prefix is the shared start of two probe renders, cut at the last control token inside it', () async {
      await loaded();
      bridge.onCall = (c) async => c.method == 'warm' ? {'outcome': 'read', 'tokens': 777} : null;
      final r = await rt.warm(warmRequest());
      expect(r.outcome, WarmOutcome.read);
      expect(r.tokens, 777);
      expect(r.joined, isFalse);
      final a = bridge.args('warm');
      expect(a['prefix'], '<|turn>system\nSYS<turn|>\n');
      expect(a['checkOnly'], isFalse);
      expect(a['temperature'], isNull);
      // two probes: one-word questions "a" and "b"
      expect([for (final m in tmpl.rendered) (m['messages'] as List).last['content']], ['a', 'b']);
    });

    test('a non-ASCII start is cut at the right byte and sent whole', () async {
      await loaded();
      bridge.onCall = (c) async => c.method == 'warm' ? {'outcome': 'covered'} : null;
      await rt.warm({
        'messages': [
          {'role': 'system', 'content': 'caf\u00e9 \u{1F600}'},
        ],
      });
      expect(bridge.args('warm')['prefix'], '<|turn>system\ncaf\u00e9 \u{1F600}<turn|>\n');
    });

    test('check only: covered says nothing to read; read says how many tokens still have to be', () async {
      await loaded();
      bridge.onCall = (c) async => c.method == 'warm' ? {'outcome': 'covered'} : null;
      var r = await rt.warm(warmRequest(), checkOnly: true);
      expect(r.outcome, WarmOutcome.covered);
      expect(bridge.args('warm')['checkOnly'], isTrue);
      bridge.onCall = (c) async => c.method == 'warm' ? {'outcome': 'read'} : null;
      r = await rt.warm(warmRequest(), checkOnly: true);
      expect(r.outcome, WarmOutcome.read);
      expect(r.tokens, '<|turn>system\nSYS<turn|>\n'.length);
    });

    test('a new chat\'s read says so to the engine; an ongoing chat\'s does not', () async {
      await loaded();
      bridge.onCall = (c) async => {'outcome': 'covered'};
      await rt.warm({...warmRequest(), 'cache_fresh_chat': true}, checkOnly: true);
      expect(bridge.args('warm')['fresh'], isTrue);
      await rt.warm(warmRequest(), checkOnly: true);
      expect(bridge.args('warm')['fresh'], isFalse);
    });

    test('the sampler goes with it: the request\'s temperature', () async {
      await loaded();
      bridge.onCall = (c) async => {'outcome': 'covered'};
      await rt.warm({...warmRequest(), 'temperature': 0});
      expect(bridge.args('warm')['temperature'], 0.0);
    });

    test('skipped with no model, with no token boundary, while a question answers, and while a read is running', () async {
      final none = LiteRtRuntime();
      expect((await none.warm(warmRequest())).outcome, WarmOutcome.skipped);
      await loaded();
      // a template that renders no control tokens has no boundary
      final plain = _NoControls();
      final other = FakeBridge(methodName: 'x/m', eventName: 'x/e')..install(); // one runtime per event channel
      addTearDown(other.remove);
      final r2 = LiteRtRuntime(
        channel: other.method,
        events: other.events,
        loadTemplate: (v, t) => plain,
        readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false),
        findVocab: (p, g) => 'v',
      );
      await r2.load('/m/x.litertlm', nCtx: 8192, cacheDir: '/c');
      expect((await r2.warm(warmRequest())).outcome, WarmOutcome.skipped);
      await r2.unload();
      final gen = Run(rt.generate(chatRequest()));
      await pump();
      final r = await rt.warm(warmRequest());
      expect(r.outcome, WarmOutcome.skipped);
      expect(r.error, contains('answering'));
      bridge.emit(doneEvent(bridge.lastGenId));
      await gen.done;
      final hold = Completer<Object?>();
      bridge.onCall = (c) => c.method == 'warm' ? hold.future : Future.value(null);
      final first = rt.warm(warmRequest());
      await pump();
      expect((await rt.warm(warmRequest())).error, contains('already running'));
      hold.complete({'outcome': 'read', 'tokens': 1});
      await first;
    });

    test('an engine error is a failed read with its text; a stopped read says how far it got', () async {
      await loaded();
      bridge.onCall = (c) async => c.method == 'warm' ? throw PlatformException(code: 'warm_failed', message: 'out of memory') : null;
      var r = await rt.warm(warmRequest());
      expect(r.outcome, WarmOutcome.failed);
      expect(r.error, 'out of memory');
      bridge.onCall = (c) async => c.method == 'warm' ? {'outcome': 'stopped', 'tokens': 12} : null;
      r = await rt.warm(warmRequest());
      expect(r.outcome, WarmOutcome.stopped);
      expect(r.tokens, 12);
    });

    test('a question sent while the read runs joins it: the read\'s result says so', () async {
      await loaded();
      final hold = Completer<Object?>();
      bridge.onCall = (c) => c.method == 'warm' ? hold.future : Future.value(null);
      final w = rt.warm(warmRequest());
      await pump();
      final q = Run(rt.generate(chatRequest()));
      await pump();
      hold.complete({'outcome': 'read', 'tokens': 40});
      final r = await w;
      expect(r.joined, isTrue);
      expect(r.tokens, 40);
      bridge.emit(doneEvent(bridge.lastGenId, reusedChars: 5, checkpoint: 'warm'));
      await q.done;
      expect(q.msgs.last.prefixNote, contains('checkpoint: warm'));
      // the next read starts clean
      bridge.onCall = (c) async => {'outcome': 'covered'};
      expect((await rt.warm(warmRequest())).joined, isFalse);
    });

    test('Stop on a question that joined a read cancels the question alone; the second Stop stops everything', () async {
      await loaded();
      final hold = Completer<Object?>();
      bridge.onCall = (c) => c.method == 'warm' ? hold.future : Future.value(null);
      final w = rt.warm(warmRequest());
      await pump();
      final q = Run(rt.generate(chatRequest()));
      await pump();
      final id = bridge.lastGenId;
      rt.stop();
      await q.done;
      expect(bridge.of('cancel'), hasLength(1));
      expect(bridge.args('cancel'), {'id': id});
      expect(bridge.called('stop'), isFalse);
      expect(q.msgs, hasLength(1));
      expect(q.msgs.single.isFinal, isTrue);
      expect(q.msgs.single.content, isEmpty);
      expect(q.error, isNull);
      // the bridge's late end for the cancelled question changes nothing
      bridge.emit(doneEvent(id, more: {'cancelled': true}));
      await pump();
      rt.stop();
      expect(bridge.called('stop'), isTrue);
      hold.complete({'outcome': 'stopped', 'tokens': 3});
      expect((await w).outcome, WarmOutcome.stopped);
    });

    test('Stop with no read running stops everything', () async {
      await loaded();
      final q = Run(rt.generate(chatRequest()));
      await pump();
      rt.stop();
      expect(bridge.called('stop'), isTrue);
      expect(bridge.called('cancel'), isFalse);
      bridge.emit(doneEvent(bridge.lastGenId, more: {'cancelled': true}));
      await q.done;
    });

    test('Stop after Cache went to the background is a full stop even with a question joined', () async {
      await loaded();
      final hold = Completer<Object?>();
      bridge.onCall = (c) => c.method == 'warm' ? hold.future : Future.value(null);
      final w = rt.warm(warmRequest());
      await pump();
      final q = Run(rt.generate(chatRequest()));
      await pump();
      rt.cancelWarm();
      expect(bridge.called('cancel'), isFalse); // a question waits behind the read
      rt.stop();
      expect(bridge.called('stop'), isTrue);
      bridge.emit(doneEvent(bridge.lastGenId, more: {'cancelled': true}));
      await q.done;
      hold.complete({'outcome': 'stopped'});
      await w;
    });

    test('cancelWarm with no question behind the read cancels the read by its id', () async {
      await loaded();
      final hold = Completer<Object?>();
      bridge.onCall = (c) => c.method == 'warm' ? hold.future : Future.value(null);
      final w = rt.warm(warmRequest());
      await pump();
      rt.cancelWarm();
      expect(bridge.of('cancel'), hasLength(1));
      expect(bridge.args('cancel'), {'id': bridge.args('warm')['id']});
      hold.complete({'outcome': 'stopped', 'tokens': 0});
      expect((await w).outcome, WarmOutcome.stopped);
      // nothing in flight any more: no cancel
      rt.cancelWarm();
      expect(bridge.of('cancel'), hasLength(1));
    });
  });

  group('LiteRtBackend and LiteRtReadAhead', () {
    test('the backend merges the model\'s own settings under the request\'s and forwards stop', () async {
      await loaded();
      final b = LiteRtBackend(rt, extras: () => {'temperature': 0.2, 'max_tokens': 5});
      final run = Run(b.generate(chatRequest()));
      await pump();
      expect(bridge.args('generate')['temperature'], 0.2);
      expect(bridge.args('generate')['maxTokens'], 2048); // the request's value wins
      b.stop();
      expect(bridge.called('stop'), isTrue);
      bridge.emit(doneEvent(bridge.lastGenId, more: {'cancelled': true}));
      await run.done;
    });

    test('the read ahead engine: loaded, question running, extras in the warm request, cancel', () async {
      await loaded();
      bridge.onCall = (c) async => {'outcome': 'covered'};
      var busy = false;
      final e = LiteRtReadAhead(rt, extras: () => {'temperature': 0.4}, busy: () => busy);
      expect(e, isA<ReadAheadEngine>());
      expect(e.isLoaded, isTrue);
      expect(e.questionRunning, isFalse);
      busy = true;
      expect(e.questionRunning, isTrue);
      await e.warm(warmRequest(), checkOnly: true);
      expect(bridge.args('warm')['temperature'], 0.4);
      e.cancelWarm(); // nothing in flight: no cancel
      expect(bridge.called('cancel'), isFalse);
      expect(LiteRtReadAhead(rt).questionRunning, isFalse);
    });
  });

  group('vocabulary discovery', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('litert_vocab_'));
    tearDown(() => dir.deleteSync(recursive: true));

    File gguf(String name, String arch, {bool arrayFirst = true}) {
      final b = BytesBuilder();
      void u32(int v) => b.add(Uint8List(4)..buffer.asByteData().setUint32(0, v, Endian.little));
      void u64(int v) => b.add(Uint8List(8)..buffer.asByteData().setUint64(0, v, Endian.little));
      void str(String s) {
        u64(utf8.encode(s).length);
        b.add(utf8.encode(s));
      }

      b.add(utf8.encode('GGUF'));
      u32(3);
      u64(0);
      u64(arrayFirst ? 4 : 1);
      if (arrayFirst) {
        str('general.file_type');
        u32(4);
        u32(7);
        str('tokenizer.ggml.tokens');
        u32(9); // array
        u32(8); // of strings
        u64(2);
        str('<pad>');
        str('hello');
        str('general.alignment');
        u32(10);
        u64(32);
      }
      str('general.architecture');
      u32(8);
      str(arch);
      final f = File('${dir.path}/$name')..writeAsBytesSync(b.toBytes());
      return f;
    }

    test('the architecture is read past arrays and other keys', () {
      expect(ggufArchitecture(gguf('a.gguf', 'gemma4').path), 'gemma4');
      expect(ggufArchitecture(gguf('b.gguf', 'lfm2', arrayFirst: false).path), 'lfm2');
    });

    test('not a GGUF, cut off, or missing: null', () {
      final junk = File('${dir.path}/j.gguf')..writeAsStringSync('hello');
      expect(ggufArchitecture(junk.path), isNull);
      final cut = File('${dir.path}/c.gguf')..writeAsBytesSync(gguf('c0.gguf', 'x').readAsBytesSync().sublist(0, 30));
      expect(ggufArchitecture(cut.path), isNull);
      expect(ggufArchitecture('${dir.path}/none.gguf'), isNull);
    });

    test('the sidecar <model>.litertlm.vocab comes first, even when a matching chat GGUF is there', () {
      final model = File('${dir.path}/gemma-4-E2B-it.litertlm')..writeAsBytesSync([1]);
      File('${model.path}.vocab').writeAsBytesSync([1]);
      gguf('chat.gguf', 'gemma4');
      expect(findLiteRtVocab(model.path), '${model.path}.vocab');
    });

    test('without a sidecar, the chat GGUF with the same architecture is used, not another family\'s', () {
      final gemma = File('${dir.path}/gemma-4-E2B-it.litertlm')..writeAsBytesSync([1]);
      final lfm = File('${dir.path}/LFM2.5-2.6B-int8.litertlm')..writeAsBytesSync([1]);
      gguf('a-lfm.gguf', 'lfm2');
      gguf('b-gemma.gguf', 'gemma4');
      File('${dir.path}/readme.txt').writeAsStringSync('x');
      expect(findLiteRtVocab(gemma.path), '${dir.path}/b-gemma.gguf');
      expect(findLiteRtVocab(lfm.path), '${dir.path}/a-lfm.gguf');
    });

    test('extra GGUFs outside the folder count; with none matching, or an unknown family, it is null', () {
      final other = Directory.systemTemp.createTempSync('litert_vocab_x_');
      addTearDown(() => other.deleteSync(recursive: true));
      final f = File('${other.path}/m.gguf')..writeAsBytesSync(gguf('tmp.gguf', 'gemma4').readAsBytesSync());
      final model = File('${dir.path}/gemma-4-E2B-it.litertlm')..writeAsBytesSync([1]);
      File('${dir.path}/tmp.gguf').deleteSync();
      expect(findLiteRtVocab(model.path), isNull);
      expect(findLiteRtVocab(model.path, extraGgufs: [f.path]), f.path);
      final unknown = File('${dir.path}/mystery.litertlm')..writeAsBytesSync([1]);
      expect(findLiteRtVocab(unknown.path, extraGgufs: [f.path]), isNull);
    });

    test('the runtime finds it by default and says what is missing otherwise', () async {
      final model = File('${dir.path}/gemma-4-E2B-it.litertlm')..writeAsBytesSync([1]);
      final vocabs = <String>[];
      final r = LiteRtRuntime(
        loadTemplate: (v, t) {
          vocabs.add(v);
          return FakeTemplate();
        },
        readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false),
      );
      await expectLater(r.load(model.path, nCtx: 8192, cacheDir: '/c'), throwsA(isA<StateError>().having((e) => e.message, 'message', contains('${model.path}.vocab'))));
      File('${model.path}.vocab').writeAsBytesSync([1]);
      await r.load(model.path, nCtx: 8192, cacheDir: '/c');
      expect(vocabs, ['${model.path}.vocab']);
      await r.load(model.path, nCtx: 8192, cacheDir: '/c', vocab: '/explicit.gguf');
      expect(vocabs.last, '/explicit.gguf');
    });
  });
}

/// A template that renders no control tokens (nothing to cut the shared start at).
class _NoControls extends FakeTemplate {
  @override
  RenderedPrompt render(Map<String, dynamic> request) {
    final r = super.render(request);
    return RenderedPrompt(prompt: r.prompt, promptTokens: r.promptTokens, stopOnToolOpen: false);
  }
}
