part of '../../diagnostics.dart';

/// Long-lived owners resolve the current recorder once per operation.
typedef DiagnosticRecorderGetter = DiagnosticRecorder? Function();
DiagnosticRecorder? diagnosticRecorder(DiagnosticRecorderGetter? diagnostics) {
  try {
    return diagnostics?.call();
  } catch (_) {
    return null;
  }
}

final Object _diagnosticZoneKey = Object();

class _DiagnosticScope {
  _DiagnosticScope(this.recorder, this.epoch, this.context);
  final DiagnosticRecorder recorder;
  final int epoch;
  final DiagnosticContext context;
  bool get current => recorder._active && recorder._epoch == epoch;
}

DiagnosticContext? get currentDiagnosticContext {
  final scope = Zone.current[_diagnosticZoneKey];
  return scope is _DiagnosticScope && scope.current ? scope.context : null;
}

DiagnosticContext? _inheritedContext(DiagnosticRecorder recorder) {
  final scope = Zone.current[_diagnosticZoneKey];
  return scope is _DiagnosticScope &&
          scope.current &&
          identical(scope.recorder, recorder)
      ? scope.context
      : null;
}

/// No new error zone, awaits, result wrapping or error handling. A disabled/stale
/// scope calls [body] directly, preserving the returned Future/object and error.
T runWithDiagnosticContext<T>(DiagnosticSpan? span, T Function() body) {
  final r = span?._recorder;
  final context = span?.context;
  if (r == null || context == null || !r._active || r._epoch != span!._epoch) {
    return body();
  }
  return runZoned(
    body,
    zoneValues: {_diagnosticZoneKey: _DiagnosticScope(r, r._epoch, context)},
  );
}

DiagnosticSpan? diagnosticBegin(
  DiagnosticRecorderGetter? diagnostics,
  DiagnosticOperation operation, {
  DiagnosticSuboperation suboperation = DiagnosticSuboperation.none,
  DiagnosticContext? parent,
  List<DiagnosticContext> links = const [],
}) {
  try {
    final span = diagnosticRecorder(diagnostics)?.begin(
      operation,
      suboperation: suboperation,
      parent: parent,
      links: links,
    );
    return span?.context == null ? null : span;
  } catch (_) {
    return null;
  }
}
