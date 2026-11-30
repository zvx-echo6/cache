import 'dart:isolate';

import 'package:cache/platform/model_diagnostic_observer.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:cache_llama/llama_observation.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../packages/cache_search/test/component_recording_fixture.dart';

void _worker(SendPort main) async {
  final port = ReceivePort();
  await Future<void>.delayed(const Duration(milliseconds: 20));
  main.send(port.sendPort);
  port.listen((dynamic message) {
    final m = message as Map;
    if (m['type'] == 'load') main.send({'type': 'loaded', 'id': m['id'], 'error': 'private-model/path'});
    if (m['type'] == 'free' && m['id'] != null) main.send({'type': 'freed', 'id': m['id'], 'purge': 'private-purge'});
  });
}

void main() {
  test('parent ticket links same recording and maps bounded typed counters only', () async {
    final r = componentRecording();
    final factory = modelDiagnosticObservations(() => r);
    final load = beginLlamaObservation(factory, LlamaOperation.load)!;
    final worker = beginLlamaObservation(factory, LlamaOperation.workerStart, parent: load)!;
    worker.end(LlamaOutcome.succeeded, counters: const LlamaCounters(workerGeneration: 1));
    final gen = beginLlamaObservation(factory, LlamaOperation.generate, parent: load)!;
    gen.event(LlamaPhase.firstPartial, counters: const LlamaCounters(requestId: 2, questionId: 1));
    gen.end(LlamaOutcome.completedUnknown, counters: const LlamaCounters(promptTokens: 7, generatedTokens: 9, reusedTokens: 3));
    load.end(LlamaOutcome.failed, reason: LlamaReason.contextFull);
    final starts = r.snapshot().records.where((e) => e.kind == DiagnosticRecordKind.spanStart).toList();
    expect(starts[1].parent?.spanId, starts[0].context.spanId);
    expect(starts[2].parent?.spanId, starts[0].context.spanId);
    final ended = componentEnds(r);
    expect(ended[1].outcome, DiagnosticOutcome.completedUnknown);
    expect(ended[1].measures[DiagnosticMeasure.generatedTokens], 9);
    expect(ended.last.reason, DiagnosticReason.budget);
    expect(componentExport(r), contains('"generatedTokens":9'));
    await r.stop(drainBudget: const Duration(seconds: 1));
  });

  test('foreign parent is explicit link only, never a successor parent or shared trace', () async {
    final first = componentRecording(), second = componentRecording(generation: 2);
    var current = first;
    final factory = modelDiagnosticObservations(() => current);
    final parent = beginLlamaObservation(factory, LlamaOperation.load)!;
    final source = first.snapshot().records.last.context;
    current = second;
    final child = beginLlamaObservation(factory, LlamaOperation.workerStart, parent: parent)!;
    final record = second.snapshot().records.last;
    expect(record.parent, null);
    expect(record.links.single.spanId, source.spanId);
    expect(record.context.traceId, isNot(source.traceId));
    child.end(LlamaOutcome.succeeded); parent.end(LlamaOutcome.completedUnknown);
    await first.stop(drainBudget: const Duration(seconds: 1));
    await second.stop(drainBudget: const Duration(seconds: 1));
  });

  test('cap refusal returns no SDK ticket and late completions cannot enter successor', () async {
    final first = componentRecording(maxInFlight: 1), second = componentRecording(generation: 2);
    var current = first;
    var reads = 0;
    final factory = modelDiagnosticObservations(() { reads++; return current; });
    final tickets = [for (var i = 0; i < 64; i++) beginLlamaObservation(factory, LlamaOperation.generate)];
    expect(tickets.whereType<LlamaObservationTicket>(), hasLength(1));
    await first.stop(drainBudget: const Duration(seconds: 1));
    current = second;
    tickets.first!.event(LlamaPhase.received);
    tickets.first!.end(LlamaOutcome.completedUnknown);
    expect(reads, 64, reason: 'late callbacks never reread the live getter');
    expect(second.snapshot().records.where((e) => e.operation != null), isEmpty);
    await second.stop(drainBudget: const Duration(seconds: 1));
  });

  test('real worker wait/load failure uses ingress recording and exports no source fields', () async {
    final first = componentRecording(), second = componentRecording(generation: 2);
    var current = first;
    final session = LlamaSession(observe: modelDiagnosticObservations(() => current))..workerEntry = _worker;
    final load = session.load('/private/model.gguf', prefixDir: '/private/prefix');
    final assertion = expectLater(load, throwsA(isA<StateError>().having((e) => e.message, 'caller error', 'private-model/path')));
    await first.stop(drainBudget: const Duration(seconds: 1));
    current = second;
    await assertion;
    expect(second.snapshot().records.where((e) => e.operation != null), isEmpty);
    await session.unload();
    expect(componentEnds(second).single.suboperation, DiagnosticSuboperation.modelUnload);
    expect(session.lastFreeReport, 'private-purge');
    expect(componentExport(first) + componentExport(second), isNot(contains('private')));
    await session.dispose(); await second.stop(drainBudget: const Duration(seconds: 1));
  });
}
