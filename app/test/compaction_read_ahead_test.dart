// The read ahead of a compacted history (LiteRT): after an answer whose next question will find the history compacted, the app
// reads that history into the engine's checkpoint, exactly the text the next request starts with.
import 'dart:async';

import 'package:cache/chat/chat_controller.dart';
import 'package:cache/chat/prompt_read_ahead.dart';
import 'package:cache/litert/litert_runtime.dart';
import 'package:cache/litert/litertlm_header.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_fakes.dart';
import 'litert_runtime_test.dart' show FakeBridge, FakeTemplate;
import 'support/act_core_stand_in.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeBridge bridge;
  late LiteRtRuntime rt;
  late ScriptedBackend backend;
  late ChatController chat;
  late PromptReadAhead ahead;
  late bool hot;
  late List<Future<void>> reads;
  Completer<Object?>? held;

  /// The warm calls that read (not the checks).
  List<Map<Object?, Object?>> warms() => [
        for (final c in bridge.of('warm'))
          if ((c.arguments as Map)['checkOnly'] != true) c.arguments as Map<Object?, Object?>,
      ];

  Future<void> start({required int resultChars}) async {
    bridge = FakeBridge()..install();
    bridge.onCall = (call) async {
      if (call.method == 'load') return {'backend': 'cpu', 'loadMs': 5};
      if (call.method != 'warm') return null;
      if ((call.arguments as Map)['checkOnly'] != true && held != null) return held!.future;
      return {'outcome': 'read', 'tokens': 10};
    };
    rt = LiteRtRuntime(
      loadTemplate: (v, t) => FakeTemplate(),
      readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false),
      findVocab: (p, g) => '$p.vocab',
    );
    await rt.load('/m/gemma-4-E2B-it.litertlm', nCtx: 8192, cacheDir: '/cache');
    backend = ScriptedBackend([
      (_) => callSearch('one'),
      (_) => say('First answer.'),
      (_) => callSearch('two'),
      (_) => say('Second answer.'),
      (_) => say('Third answer.'),
    ]);
    chat = ChatController(
      actCore: const ActCoreStandIn(),
      tools: [BatchSearch([[hit('Compass', 'n' * resultChars)]])],
    )..setBackend(backend);
    ahead = PromptReadAhead(
      label: 'Compaction read ahead',
      engine: LiteRtReadAhead(rt, busy: () => chat.busy),
      request: (cancelled) => chat.compactedWarmRequest(isCancelled: cancelled),
      isHot: () async => hot,
    );
    chat.onAnswered = () => reads.add(ahead.start());
    chat.onInterrupted = () => ahead.cancel('the chat moved on');
  }

  setUp(() {
    hot = false;
    reads = [];
    held = null;
  });
  tearDown(() => bridge.remove());

  Future<void> ask(String q) async {
    await chat.send(q);
    await chat.whenIdle();
  }

  test('a history that will be compacted is read ahead, exactly the text the next request starts with', () async {
    await start(resultChars: 10000);
    await ask('first question');
    await Future.wait(reads);
    expect(warms(), isEmpty, reason: 'the second question keeps the history as it is');
    await ask('second question');
    await Future.wait(reads);
    expect(warms(), hasLength(1));
    final sent = warms().single;
    expect(sent['chat'], isTrue);
    expect(sent['fresh'], isFalse);
    final prefix = sent['prefix'] as String;
    expect(prefix, contains('(earlier result text not repeated)'));

    await ask('third question');
    final next = FakeTemplate().render(backend.requests[4]).prompt;
    expect(prefix, next.substring(0, next.lastIndexOf('<|turn>user\n')));
  });

  test('a history that stays under the limit is not read ahead', () async {
    await start(resultChars: 100);
    await ask('first question');
    await ask('second question');
    await Future.wait(reads);
    expect(bridge.of('warm'), isEmpty);
  });

  test('a question sent while it reads cancels the read', () async {
    await start(resultChars: 10000);
    await ask('first question');
    await Future.wait(reads);
    held = Completer();
    await ask('second question');
    await Future<void>.delayed(const Duration(milliseconds: 15));
    expect(warms(), hasLength(1));
    final id = warms().single['id'];
    expect(bridge.of('cancel'), isEmpty);
    final third = chat.send('third question');
    expect(bridge.args('cancel')['id'], id);
    held!.complete({'outcome': 'stopped'});
    await third;
    await Future.wait(reads);
  });

  test('nothing is read while a turn runs, or on a hot device', () async {
    await start(resultChars: 10000);
    hot = true;
    await ask('first question');
    await ask('second question');
    await Future.wait(reads);
    expect(bridge.of('warm'), isEmpty, reason: 'hot');
    hot = false;
    final third = chat.send('third question');
    expect(await chat.compactedWarmRequest(), isNull);
    await ahead.start();
    expect(bridge.of('warm'), isEmpty, reason: 'a turn is running');
    await third;
    await Future.wait(reads);
  });
}
