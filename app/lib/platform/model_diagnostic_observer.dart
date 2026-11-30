import 'package:cache_llama/llama_observation.dart';
import 'package:cache_search/diagnostics.dart';

/// The long-lived session resolves the current recording only at operation
/// ingress. Tickets hold weak spans, so stopped recordings cannot be kept alive
/// by a blocked model request. No SDK dependency on the app's schema is needed.
LlamaObservationFactory modelDiagnosticObservations(DiagnosticRecorderGetter? diagnostics) {
  return (operation, {parent}) {
    final parentSpan = parent is _ModelObservation ? parent.span.target : null;
    final span = diagnosticBegin(diagnostics, switch (operation) {
      LlamaOperation.workerStart || LlamaOperation.workerExit => DiagnosticOperation.coreWorker,
      LlamaOperation.load => DiagnosticOperation.modelLoad,
      LlamaOperation.unload => DiagnosticOperation.modelUnload,
      LlamaOperation.warm || LlamaOperation.warmCheck || LlamaOperation.generate || LlamaOperation.stop => DiagnosticOperation.modelGenerate,
    }, suboperation: switch (operation) {
      LlamaOperation.workerStart => DiagnosticSuboperation.modelWorkerStart,
      LlamaOperation.workerExit => DiagnosticSuboperation.modelWorkerExit,
      LlamaOperation.load => DiagnosticSuboperation.modelLoad,
      LlamaOperation.warm => DiagnosticSuboperation.modelWarm,
      LlamaOperation.warmCheck => DiagnosticSuboperation.modelWarmCheck,
      LlamaOperation.generate => DiagnosticSuboperation.modelGenerate,
      LlamaOperation.unload => DiagnosticSuboperation.modelUnload,
      LlamaOperation.stop => DiagnosticSuboperation.modelStop,
    }, parent: parentSpan?.context);
    return span == null ? null : _ModelObservation(WeakReference(span));
  };
}

class _ModelObservation implements LlamaObservation {
  _ModelObservation(this.span);
  final WeakReference<DiagnosticSpan> span;

  Map<DiagnosticMeasure, num> _measures(LlamaCounters c) => {
    if (c.workerGeneration != null) DiagnosticMeasure.generation: c.workerGeneration!,
    if (c.requestId != null) DiagnosticMeasure.requestId: c.requestId!,
    if (c.questionId != null) DiagnosticMeasure.questionId: c.questionId!,
    if (c.promptTokens != null) DiagnosticMeasure.promptTokens: c.promptTokens!,
    if (c.generatedTokens != null) DiagnosticMeasure.generatedTokens: c.generatedTokens!,
    if (c.reusedTokens != null) DiagnosticMeasure.reusedTokens: c.reusedTokens!,
    if (c.queuePosition != null) DiagnosticMeasure.queuePosition: c.queuePosition!,
    if (c.nativeCode != null) DiagnosticMeasure.nativeCode: c.nativeCode!,
    if (c.osCode != null) DiagnosticMeasure.osCode: c.osCode!,
  };

  @override
  void event(LlamaPhase phase, {LlamaCounters counters = const LlamaCounters()}) {
    final target = span.target;
    if (target == null || !target.isOpen) return;
    target.event(switch (phase) {
      LlamaPhase.queued => DiagnosticPhase.queued,
      LlamaPhase.sent => DiagnosticPhase.admitted,
      LlamaPhase.received => DiagnosticPhase.received,
      LlamaPhase.firstPartial => DiagnosticPhase.firstPartial,
      LlamaPhase.stopRequested => DiagnosticPhase.stopRequested,
    }, measures: _measures(counters));
  }

  @override
  void end(LlamaOutcome outcome, {LlamaReason reason = LlamaReason.none,
      LlamaCounters counters = const LlamaCounters()}) {
    final target = span.target;
    if (target == null || !target.isOpen) return;
    final mapped = switch (outcome) {
      LlamaOutcome.succeeded => DiagnosticOutcome.succeeded,
      LlamaOutcome.failed => DiagnosticOutcome.failed,
      LlamaOutcome.cancelled => DiagnosticOutcome.cancelled,
      LlamaOutcome.skipped => DiagnosticOutcome.skipped,
      LlamaOutcome.timedOut => DiagnosticOutcome.timedOut,
      LlamaOutcome.completedUnknown => DiagnosticOutcome.completedUnknown,
    };
    target.end(mapped, reason: switch (reason) {
      LlamaReason.none => outcome == LlamaOutcome.completedUnknown || outcome == LlamaOutcome.failed ? DiagnosticReason.unknown
          : outcome == LlamaOutcome.cancelled ? DiagnosticReason.cancelled : DiagnosticReason.none,
      LlamaReason.unknown => DiagnosticReason.unknown,
      LlamaReason.notLoaded => DiagnosticReason.unavailable,
      LlamaReason.workerExit => DiagnosticReason.workerExit,
      LlamaReason.contextFull => DiagnosticReason.budget,
      LlamaReason.exception => DiagnosticReason.exception,
      LlamaReason.transport => DiagnosticReason.transport,
      LlamaReason.timeout => DiagnosticReason.timeout,
      LlamaReason.decode => DiagnosticReason.decode,
      LlamaReason.lifecycle => DiagnosticReason.lifecycle,
      LlamaReason.unsupported => DiagnosticReason.unsupported,
    }, measures: _measures(counters));
  }
}
