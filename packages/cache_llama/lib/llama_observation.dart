/// SDK-only observation: no application, Flutter, IO or diagnostic sink imports.
/// Callbacks must do bounded synchronous work. They are never awaited; a thrown
/// observer error cannot affect model work. No request bodies, model identifiers,
/// text or error messages are accepted.
enum LlamaOperation { workerStart, workerExit, load, warm, warmCheck, generate, unload, stop }
enum LlamaPhase { queued, sent, received, firstPartial, stopRequested }
enum LlamaOutcome { succeeded, failed, cancelled, skipped, timedOut, completedUnknown }
enum LlamaReason { none, unknown, notLoaded, workerExit, contextFull, exception, transport, timeout, decode, lifecycle, unsupported }

class LlamaCounters {
  const LlamaCounters({this.workerGeneration, this.requestId, this.questionId,
    this.promptTokens, this.generatedTokens, this.reusedTokens, this.queuePosition,
    this.nativeCode, this.osCode});
  final int? workerGeneration, requestId, questionId;
  final int? promptTokens, generatedTokens, reusedTokens, queuePosition;
  final int? nativeCode, osCode;
}

abstract interface class LlamaObservation {
  void event(LlamaPhase phase, {LlamaCounters counters = const LlamaCounters()});
  void end(LlamaOutcome outcome, {LlamaReason reason = LlamaReason.none,
      LlamaCounters counters = const LlamaCounters()});
}

/// Parent is a local observer reference only. It is never sent to a worker or
/// server. The application decides whether its recording context is still valid.
typedef LlamaObservationFactory = LlamaObservation? Function(LlamaOperation operation,
    {LlamaObservation? parent});

LlamaObservationTicket? beginLlamaObservation(LlamaObservationFactory? factory,
    LlamaOperation operation, {LlamaObservationTicket? parent}) {
  try {
    final observer = factory?.call(operation, parent: parent?._observer);
    return observer == null ? null : LlamaObservationTicket._(observer);
  } catch (_) {
    return null;
  }
}

/// A ticket has no queue or sink. It releases its observer on the first terminal
/// event, including when that callback throws, so a later callback cannot finish
/// the operation twice or affect a replacement recording.
class LlamaObservationTicket {
  LlamaObservationTicket._(this._observer);
  LlamaObservation? _observer;
  void event(LlamaPhase phase, {LlamaCounters counters = const LlamaCounters()}) {
    try { _observer?.event(phase, counters: counters); } catch (_) {}
  }
  void end(LlamaOutcome outcome, {LlamaReason reason = LlamaReason.none,
      LlamaCounters counters = const LlamaCounters()}) {
    final observer = _observer;
    _observer = null;
    try { observer?.end(outcome, reason: reason, counters: counters); } catch (_) {}
  }
}
