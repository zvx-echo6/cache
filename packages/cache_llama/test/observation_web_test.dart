@TestOn('browser')
library;

import 'package:cache_llama/cache_llama.dart';
import 'package:flutter_test/flutter_test.dart';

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
    expect(ends, [(LlamaOutcome.skipped, LlamaReason.unsupported), (LlamaOutcome.failed, LlamaReason.notLoaded)]);
    await session.dispose();
  });

  test('browser observer faults cannot alter adopt/stop/dispose and unsupported warm', () async {
    final session = LlamaSession(observe: (_, {parent}) => throw StateError('private-observer'));
    session.adopt('private-model');
    expect(session.isLoaded, true);
    session.stop();
    expect((await session.warm({})).outcome, WarmOutcome.skipped);
    await session.dispose(); expect(session.isLoaded, false);
  });
}
