import 'dart:async';
import 'dart:isolate';

/// One background operation at a time. A large voice hash has its own queue so it
/// cannot delay the short directory reads that make installed items visible.
final inventoryFileWorker = FileWorker('Cache file inventory');
final voiceFileWorker = FileWorker('Cache voice verification');

class FileWorker {
  FileWorker(this.name);

  final String name;
  Future<void>? _tail;

  Future<R> run<A, R>(A argument, FutureOr<R> Function(A) work) =>
      Zone.root.run(() => _enqueue(argument, work));

  Future<R> _enqueue<A, R>(A argument, FutureOr<R> Function(A) work) {
    final previous = _tail;
    final result = previous == null
        ? _runFileWork(name, argument, work)
        : previous.then((_) => _runFileWork(name, argument, work));
    late final Future<void> tail;
    tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {}).whenComplete(() {
      if (identical(_tail, tail)) _tail = null;
    });
    _tail = tail;
    return result;
  }
}

Future<R> _runFileWork<A, R>(String name, A argument, FutureOr<R> Function(A) work) =>
    Isolate.run(() => work(argument), debugName: name);
