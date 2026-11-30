import 'dart:async';
import 'dart:isolate';

import '../diagnostics.dart';
import 'core_dispatch.dart';
import 'core_transport.dart';
import 'errors.dart';

/// The phone's transport: a long-lived background isolate owns the handle and runs the [CoreDispatcher] (a handle is used
/// from one thread at a time, and open, search, read and the jobs can take time).
class IsolateTransport implements CoreTransport {
  IsolateTransport._(this._isolate, this._toWorker, this._fromWorker, this.diagnostics);

  /// Starts the worker. [native] must be a top-level or static function because it runs inside the worker isolate.
  static Future<IsolateTransport> spawn(CsNativeFactory native, {DiagnosticRecorderGetter? diagnostics}) async {
    final rp = ReceivePort();
    final errors = ReceivePort();
    final isolate = await Isolate.spawn(_workerMain, [rp.sendPort, native], debugName: 'cache_search', onError: errors.sendPort);
    final events = StreamIterator<dynamic>(rp);
    await events.moveNext();
    final t = IsolateTransport._(isolate, events.current as SendPort, rp, diagnostics);
    errors.listen((dynamic e) => t._failAll(CacheSearchException('internal', 'The search core crashed: ${(e as List).first}')));
    t._errors = errors;
    // The rest of the worker's messages are replies.
    unawaited(() async {
      while (await events.moveNext()) {
        t._onReply(events.current as Map);
      }
    }());
    return t;
  }

  final DiagnosticRecorderGetter? diagnostics;
  final Map<int, DiagnosticSpan> _calls = {};

  /// Diagnostic-only test seam; never reports or changes the real pending calls.
  int get debugDiagnosticTrackingCount => _calls.length;

  final Isolate _isolate;
  final SendPort _toWorker;
  final ReceivePort _fromWorker;
  ReceivePort? _errors;
  int _nextId = 1;
  final Map<int, Completer<dynamic>> _pending = {};

  /// Each pending call's op and the clock started when it was sent ([CoreCallTimes]).
  final Map<int, (String, Stopwatch)> _sent = {};

  void _onReply(Map m) {
    final id = m['id'] as int;
    final sent = _sent.remove(id);
    if (sent != null) {
      final (op, clock) = sent;
      CoreCallTimes.answered(op, clock.elapsed, Duration(microseconds: (m['runUs'] as int?) ?? 0));
    }
    final span = _calls.remove(id);
    if (sent != null) {
      final total = sent.$2.elapsedMicroseconds;
      final ran = (m['runUs'] as int?) ?? 0;
      span?.event(DiagnosticPhase.received, measures: {
        DiagnosticMeasure.runMicros: ran,
        DiagnosticMeasure.queuedMicros: total > ran ? total - ran : 0,
      });
    }
    final c = _pending.remove(id);
    if (c == null) return;
    final err = m['error'];
    if (err is List) {
      final error = CacheSearchException(err[0] as String, err[1] as String);
      span?.end(diagnosticCoreFailureIsCancellation(error.code) ? DiagnosticOutcome.cancelled : DiagnosticOutcome.failed,
          reason: diagnosticCoreFailureReason(error.code));
      c.completeError(error);
    } else {
      span?.end(DiagnosticOutcome.succeeded);
      c.complete(m['result']);
    }
  }

  void _failAll(CacheSearchException e, {DiagnosticReason reason = DiagnosticReason.workerExit}) {
    for (final span in _calls.values) {
      span.end(DiagnosticOutcome.failed, reason: reason);
    }
    _calls.clear();
    for (final c in _pending.values) {
      c.completeError(e);
    }
    _pending.clear();
    _sent.clear();
  }

  @override
  Future<dynamic> call(String op, Map<String, dynamic> args) {
    final id = _nextId++;
    final c = Completer<dynamic>();
    _pending[id] = c;
    _sent[id] = (CoreCallTimes.name(op, args), Stopwatch()..start());
    // Recording stop/session replacement closes observer spans independently of
    // the actual calls. Retire only observer references; replies still resolve
    // every original pending completer.
    _calls.removeWhere((_, span) => !span.isOpen);
    final span = diagnosticBegin(diagnostics, DiagnosticOperation.coreCall, suboperation: diagnosticCoreSuboperation(op));
    if (span != null) _calls[id] = span;
    span?.event(DiagnosticPhase.queued, measures: {DiagnosticMeasure.requestId: id});
    try {
      _toWorker.send({'id': id, 'op': op, 'args': args});
    } catch (_) {
      _calls.remove(id)?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.transport);
      rethrow;
    }
    return c.future;
  }

  @override
  Future<void> close() async {
    _failAll(const CacheSearchException('internal', 'The search core is closed'), reason: DiagnosticReason.lifecycle);
    _isolate.kill(priority: Isolate.beforeNextEvent);
    _fromWorker.close();
    _errors?.close();
  }
}

void _workerMain(List<dynamic> init) {
  final toMain = init[0] as SendPort;
  final dispatcher = CoreDispatcher(init[1] as CsNativeFactory);
  final rp = ReceivePort();
  toMain.send(rp.sendPort);

  rp.listen((dynamic m) {
    final msg = m as Map;
    final id = msg['id'] as int;
    final a = (msg['args'] as Map).cast<String, dynamic>();
    // How long the call ran here; the rest of its time on the main side was the wait in this queue.
    final ran = Stopwatch()..start();
    try {
      final result = dispatcher.handle(msg['op'] as String, a);
      toMain.send({'id': id, 'result': result, 'runUs': ran.elapsedMicroseconds});
    } on CacheSearchException catch (e) {
      toMain.send({'id': id, 'error': [e.code, e.message], 'runUs': ran.elapsedMicroseconds});
    } catch (e) {
      toMain.send({'id': id, 'error': ['internal', e.toString()], 'runUs': ran.elapsedMicroseconds});
    }
  });
}
