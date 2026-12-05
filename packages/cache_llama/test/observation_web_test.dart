@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';

import 'package:cache_llama/cache_llama.dart' hide LlamaSession;
import 'package:cache_llama/llama_session_web.dart' show LlamaSession;
import 'package:flutter_test/flutter_test.dart';
import 'package:web/web.dart' as web;

class _Spy implements LlamaObservation {
  _Spy(this.ends);
  final List<(LlamaOutcome, LlamaReason)> ends;
  @override
  void event(LlamaPhase phase, {LlamaCounters counters = const LlamaCounters()}) {}
  @override
  void end(LlamaOutcome outcome, {LlamaReason reason = LlamaReason.none, LlamaCounters counters = const LlamaCounters()}) {
    ends.add((outcome, reason));
  }
}

void main() {
  test('browser warm check and no-model generation keep exact caller outcomes without HTTP', () async {
    final operations = <LlamaOperation>[], ends = <(LlamaOutcome, LlamaReason)>[];
    final session = LlamaSession(observe: (op, {parent}) {
      operations.add(op); return _Spy(ends);
    });
    expect((await session.warm({'private': 'prompt'}, checkOnly: true)).outcome, WarmOutcome.skipped);
    await expectLater(session.generate({'private': 'prompt'}).toList(), throwsA(isA<StateError>()));
    expect(operations, [LlamaOperation.warmCheck, LlamaOperation.generate]);
    expect(ends, [(LlamaOutcome.skipped, LlamaReason.notLoaded), (LlamaOutcome.failed, LlamaReason.notLoaded)]);
    await session.dispose();
  });

  test('browser observer faults cannot alter adopt/stop/dispose and no-model warm', () async {
    final session = LlamaSession(observe: (_, {parent}) => throw StateError('private-observer'));
    session.adopt('private-model');
    expect(session.isLoaded, true);
    session.stop();
    await session.dispose(); expect(session.isLoaded, false);
    expect((await session.warm({})).outcome, WarmOutcome.skipped);
  });

  test('disposing aborts the owned generation and tolerates a late fetch response', () async {
    final session = LlamaSession()..adopt('one.gguf');
    final response = Completer<web.Response>();
    final calls = <String>[];
    web.AbortSignal? generationSignal;
    session.sendRequest = (path, body, {signal}) {
      calls.add(path);
      generationSignal = signal;
      return response.future;
    };
    final received = <PartialMessage>[], errors = <Object>[];
    final finished = Completer<void>();
    session.generate({'messages': <Object>[]}).listen(received.add,
      onError: (Object error) => errors.add(error), onDone: finished.complete);
    await session.dispose();
    expect(generationSignal?.aborted, isTrue);
    expect(calls, ['/api/llm/generate']);
    response.complete(web.Response(
      '{"type":"started","id":"one"}\n{"type":"done","role":"assistant","content":"late"}\n'.toJS,
      web.ResponseInit(status: 200),
    ));
    await finished.future.timeout(const Duration(seconds: 2));
    expect(received, isEmpty);
    expect(errors, isEmpty);
  });

  test('warm cancellation aborts only that request and a subsequent warm still completes', () async {
    final session = LlamaSession()..adopt('one.gguf');
    final pending = Completer<web.Response>();
    final calls = <String>[];
    web.AbortSignal? warmSignal;
    session.sendRequest = (path, body, {signal}) {
      calls.add(path);
      expect(body['model'], 'one.gguf');
      if (calls.length == 1) {
        warmSignal = signal;
        return pending.future;
      }
      return Future.value(web.Response('{"type":"warm","outcome":"covered","tokens":0}\n'.toJS, web.ResponseInit(status: 200)));
    };
    final first = session.warm({'messages': <Object>[]});
    session.cancelWarm();
    expect(warmSignal?.aborted, isTrue);
    pending.complete(web.Response('{"type":"warm","outcome":"read","tokens":7}\n'.toJS, web.ResponseInit(status: 200)));
    expect((await first).outcome, WarmOutcome.stopped);
    expect((await session.warm({'messages': <Object>[]}, checkOnly: true)).outcome, WarmOutcome.covered);
    expect(calls, ['/api/llm/warm', '/api/llm/warm']);
    await session.dispose();
  });
}
