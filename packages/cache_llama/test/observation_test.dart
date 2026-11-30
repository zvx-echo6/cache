import 'dart:isolate';

import 'package:cache_llama/cache_llama.dart';
import 'package:cache_llama/llama_observation.dart';
import 'package:flutter_test/flutter_test.dart';

class _Spy implements LlamaObservation {
  final events = <({LlamaPhase phase, LlamaCounters counters})>[];
  final ends = <({LlamaOutcome outcome, LlamaReason reason, LlamaCounters counters})>[];
  bool throwing = false;
  @override
  void event(LlamaPhase phase, {LlamaCounters counters = const LlamaCounters()}) {
    events.add((phase: phase, counters: counters));
    if (throwing) throw StateError('private-observer-error');
  }
  @override
  void end(LlamaOutcome outcome, {LlamaReason reason = LlamaReason.none, LlamaCounters counters = const LlamaCounters()}) {
    ends.add((outcome: outcome, reason: reason, counters: counters));
    if (throwing) throw StateError('private-observer-error');
  }
}

void _worker(SendPort main) async {
  final port = ReceivePort();
  await Future<void>.delayed(const Duration(milliseconds: 20));
  main.send(port.sendPort);
  port.listen((dynamic message) async {
    final m = message as Map;
    if (m['type'] == 'load') {
      main.send({'type': 'loaded', 'id': m['id'], 'error': 'private-load-${m['id']}'});
    }
    if (m['type'] == 'free' && m['id'] != null) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      main.send({'type': 'freed', 'id': m['id'], 'purge': 'private-purge-report'});
    }
  });
}
void _silent(SendPort main) {
  final port = ReceivePort(); main.send(port.sendPort); port.listen((_) {});
}

void main() {
  test('SDK ticket guards factory/callback faults and terminal delivery once', () {
    expect(beginLlamaObservation((_, {parent}) => throw StateError('private'), LlamaOperation.load), null);
    final spy = _Spy()..throwing = true;
    LlamaObservation? receivedParent;
    LlamaObservation? factory(LlamaOperation op, {LlamaObservation? parent}) {
      receivedParent = parent;
      return spy;
    }
    final parent = beginLlamaObservation(factory, LlamaOperation.load)!;
    final child = beginLlamaObservation(factory, LlamaOperation.workerStart, parent: parent)!;
    expect(receivedParent, same(spy));
    child.event(LlamaPhase.sent, counters: const LlamaCounters(requestId: 7));
    child.end(LlamaOutcome.failed);
    child.end(LlamaOutcome.succeeded);
    child.event(LlamaPhase.received);
    expect(spy.events, hasLength(1));
    expect(spy.ends, hasLength(1));
    parent.end(LlamaOutcome.completedUnknown);
  });

  test('existing worker IDs and load errors are unchanged with observation off/on', () async {
    for (final enabled in [false, true]) {
      final operations = <LlamaOperation>[], spies = <_Spy>[];
      final parents = <LlamaObservation?>[];
      LlamaObservation? observe(LlamaOperation op, {LlamaObservation? parent}) {
        operations.add(op); parents.add(parent);
        final spy = _Spy(); spies.add(spy); return spy;
      }
      final session = LlamaSession(observe: enabled ? observe : null)..workerEntry = _worker;
      final a = session.load('/private/model-a.gguf'), b = session.load('/private/model-b.gguf');
      Future<String> message(Future<ModelInfo> result) => result.then<String>((_) => throw StateError('unexpected success'),
          onError: (Object error) { expect(error, isA<StateError>()); return (error as StateError).message.toString(); });
      final messages = await Future.wait([message(a), message(b)]);
      expect(messages.toSet(), {'private-load-1', 'private-load-2'});
      if (enabled) {
        expect(operations, [LlamaOperation.load, LlamaOperation.workerStart, LlamaOperation.load]);
        expect(parents[1], same(spies[0]));
        final sent = spies.expand((s) => s.events).where((e) => e.phase == LlamaPhase.sent);
        expect(sent.map((e) => e.counters.requestId).toSet(), {1, 2});
        expect(messages[0], 'private-load-${spies[0].events.singleWhere((e) => e.phase == LlamaPhase.sent).counters.requestId}');
        expect(messages[1], 'private-load-${spies[2].events.singleWhere((e) => e.phase == LlamaPhase.sent).counters.requestId}');
        expect(spies[0].ends.single.outcome, LlamaOutcome.failed);
        expect(spies[1].ends.single.outcome, LlamaOutcome.succeeded);
      }
      await session.dispose();
    }
  });

  test('free acknowledgement and timeout keep their original caller values', () async {
    for (final silent in [false, true]) {
      final observed = <(LlamaOperation, _Spy)>[];
      final session = LlamaSession(observe: (op, {parent}) {
        final spy = _Spy(); observed.add((op, spy)); return spy;
      })..workerEntry = silent ? _silent : _worker;
      session.freeTimeout = const Duration(milliseconds: 50);
      await session.startWorker();
      await session.unload();
      expect(session.lastFreeReport, silent ? null : 'private-purge-report');
      final unload = observed.singleWhere((e) => e.$1 == LlamaOperation.unload).$2;
      expect(unload.ends.single.outcome, silent ? LlamaOutcome.timedOut : LlamaOutcome.succeeded);
      expect(unload.events.single.counters.requestId, 1);
      await session.dispose();
    }
  });

  test('throwing observer cannot change worker/free or no-model caller results', () async {
    final session = LlamaSession(observe: (_, {parent}) => _Spy()..throwing = true)..workerEntry = _worker;
    await session.startWorker(); await session.unload();
    expect(session.lastFreeReport, 'private-purge-report');
    expect((await session.warm({'private': 'prompt'}, checkOnly: true)).outcome, WarmOutcome.skipped);
    await expectLater(session.generate({'private': 'prompt'}).toList(), throwsA(isA<StateError>()));
    session.stop(); await session.dispose();
  });

  test('warm checks and stop with no model have distinct closed outcomes', () async {
    final seen = <(LlamaOperation, _Spy)>[];
    final session = LlamaSession(observe: (op, {parent}) {
      final spy = _Spy(); seen.add((op, spy)); return spy;
    });
    expect((await session.warm({}, checkOnly: true)).outcome, WarmOutcome.skipped);
    expect((await session.warm({})).outcome, WarmOutcome.skipped);
    session.stop();
    expect(seen.map((e) => e.$1), [LlamaOperation.warmCheck, LlamaOperation.warm, LlamaOperation.stop]);
    expect(seen.every((e) => e.$2.ends.single.outcome == LlamaOutcome.skipped), true);
    await session.dispose();
  });
}
