// The final try with the tool-call tokens suppressed: which request, which ids and prompt, and what happens when it fails.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cache/chat/litert_test_options.dart';
import 'package:cache/chat/model_backend.dart';
import 'package:cache/chat/tool_loop.dart';
import 'package:cache/litert/litert_runtime.dart';
import 'package:cache/litert/litert_vocab.dart';
import 'package:cache/litert/litertlm_header.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_fakes.dart';
import 'litert_runtime_test.dart' show FakeBridge, FakeTemplate, Run, chatRequest, doneEvent, pump;

/// A template that starts the prompt with the start token, as the LFM one does.
class BosTemplate extends FakeTemplate {
  @override
  RenderedPrompt render(Map<String, dynamic> request) {
    final r = super.render(request);
    return RenderedPrompt(prompt: '<|startoftext|>${r.prompt}', promptTokens: r.promptTokens, stopOnToolOpen: false);
  }
}

/// A backend that bans tokens and whose script can fail.
class _BanBackend implements CallBanBackend {
  _BanBackend(this.answers);

  final List<PartialMessage?> answers; // null: the request fails
  final List<Map<String, dynamic>> requests = [];

  @override
  int get bannedTokenCount => 2;

  @override
  Stream<PartialMessage> generate(Map<String, dynamic> request) async* {
    requests.add(request);
    final a = answers[requests.length - 1];
    if (a == null) throw StateError('engine said no');
    yield a;
  }

  @override
  void stop() {}
}

/// A vocabulary-only GGUF with [tokens].
Uint8List _gguf(List<String> tokens) {
  final b = BytesBuilder();
  void u32(int v) => b.add((ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List());
  void u64(int v) => b.add((ByteData(8)..setUint64(0, v, Endian.little)).buffer.asUint8List());
  void str(String s) {
    final bytes = utf8.encode(s);
    u64(bytes.length);
    b.add(bytes);
  }

  b.add('GGUF'.codeUnits);
  u32(3);
  u64(0);
  u64(2);
  str('general.architecture');
  u32(8);
  str('lfm2');
  str('tokenizer.ggml.tokens');
  u32(9);
  u32(8);
  u64(tokens.length);
  tokens.forEach(str);
  return b.takeBytes();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeBridge bridge;
  late LiteRtRuntime rt;

  Future<void> loaded({List<int> ids = const [7, 8]}) async {
    rt = LiteRtRuntime(
      loadTemplate: (v, template) => BosTemplate(),
      readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false, hasStartToken: true),
      findVocab: (p, g) => '$p.vocab',
      findBanIds: (_) => ids,
      unloadWait: const Duration(milliseconds: 100),
    );
    await rt.load('/m/lfm2.5.litertlm', nCtx: 8192, cacheDir: '/cache');
  }

  Future<Run> start({bool ban = true}) async {
    final run = Run(LiteRtBackend(rt, textTools: true).generate({...chatRequest(), if (ban) kBanCallsKey: true}));
    await pump();
    return run;
  }

  setUp(() => bridge = FakeBridge()..install());
  tearDown(() => bridge.remove());

  test('the token ids are looked up in the vocabulary', () {
    final file = _gguf(['a', '<|tool_call_start|>', 'bb', '<|tool_call_end|>']);
    Uint8List read(int s, int e) => Uint8List.sublistView(file, s, e > file.length ? file.length : e);
    expect(ggufTokenIdsFrom(read, {'<|tool_call_start|>', '<|tool_call_end|>', '<tool_call|>'}), [1, 3]);
    expect(ggufTokenIdsFrom(read, {'<tool_call|>'}), isEmpty);
    expect(ggufTokenIds('/no/such/file', {'a'}), isEmpty);
  });

  test('the final try goes to generateBanned with the ids and the prompt without its start token, and streams', () async {
    await loaded();
    expect(rt.bannedTokenCount, 2);
    final run = await start();
    expect(bridge.called('generate'), isFalse);
    final args = bridge.args('generateBanned');
    expect(args['banIds'], [7, 8]);
    expect(args['maxTokens'], 2048);
    expect(args['prompt'], startsWith('<|turn>system'));
    final id = args['id'] as int;
    bridge.emit({'id': id, 'chunk': 'Boil it.'});
    await pump();
    bridge.emit(doneEvent(id));
    await run.done;
    expect(run.msgs.first.content, 'Boil it.');
    expect(run.msgs.last.isFinal, isTrue);
    expect(run.error, isNull);
  });

  test('a model without the tokens, or a request that does not ask, uses generate', () async {
    await loaded(ids: const []);
    var run = await start();
    expect(bridge.called('generateBanned'), isFalse);
    bridge.emit(doneEvent(bridge.lastGenId));
    await run.done;
    await loaded();
    run = await start(ban: false);
    expect(bridge.called('generateBanned'), isFalse);
    bridge.emit(doneEvent(bridge.lastGenId));
    await run.done;
  });

  test('when the banned path fails, the plain request answers', () async {
    await loaded();
    bridge.onCall = (call) async {
      if (call.method == 'generateBanned') throw PlatformException(code: 'no', message: 'no conversation');
      return null;
    };
    final run = await start();
    await pump();
    bridge.emit({'id': bridge.lastGenId, 'chunk': 'Plain answer.'});
    await pump();
    bridge.emit(doneEvent(bridge.lastGenId));
    await run.done;
    expect(run.error, isNull);
    expect(run.msgs.last.isFinal, isTrue);
    expect(run.msgs.first.content, 'Plain answer.');
  });

  test('an error event of the banned path falls back too', () async {
    await loaded();
    final run = await start();
    bridge.emit({'id': bridge.args('generateBanned')['id'], 'error': 'boom'});
    await pump();
    bridge.emit(doneEvent(bridge.lastGenId));
    await run.done;
    expect(run.error, isNull);
    expect(bridge.of('generate'), hasLength(1));
  });

  test('the loop asks for the ban on the final try only, and a failed final try ends in the safety net', () async {
    const call = PartialMessage(isFinal: true, content: '<|tool_call_start|>[search(query="w")]<|tool_call_end|>');
    // Search three times (the cap), an empty capped answer, then the final try fails.
    PartialMessage search(int i) =>
        PartialMessage(isFinal: true, content: '<|tool_call_start|>[search(query="w$i")]<|tool_call_end|>');
    final backend = _BanBackend([search(1), search(2), search(3), call, null]);
    final loop = ToolLoop(
      backend: backend,
      tools: [
        BatchSearch([
          [hit('Water', 'Boil it.')],
        ]),
      ],
      toolsText: true,
      toolFamily: 'lfm2',
    );
    final last = (await loop.ask('water?').toList()).last;
    expect([for (final r in backend.requests) r[kBanCallsKey]], [null, null, null, null, true]);
    expect(last.error, isNull);
    expect(last.text, isEmpty);
    expect(last.cited.single.result.snippet, 'Boil it.');
  });
}
