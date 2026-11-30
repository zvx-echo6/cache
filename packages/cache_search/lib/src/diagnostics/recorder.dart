part of '../../diagnostics.dart';

class _WriterLease {
  Object? owner;
  bool pending = false;
}

final _writerLeases = Expando<_WriterLease>();

/// One explicit recording lifetime. Operation ingress never awaits or performs IO.
/// A timed-out writer remains leased until its real append and close settle.
final class DiagnosticRecorder {
  DiagnosticRecorder({
    required this.resource,
    required this.limits,
    required this.writer,
    DateTime Function()? wallClock,
    Duration Function()? monotonicClock,
  }) : _wall = wallClock ?? DateTime.now,
       _mono = monotonicClock {
    _lease = _writerLeases[writer] ??= _WriterLease();
  }
  final DiagnosticResource resource;
  final DiagnosticLimits limits;
  final DiagnosticRecordWriter writer;
  final DateTime Function() _wall;
  final Duration Function()? _mono;
  final Stopwatch _watch = Stopwatch()..start();
  late final _WriterLease _lease;
  final _retained = Queue<(DiagnosticRecord, int)>();
  final _queue = Queue<(DiagnosticRecord, int)>();
  final _open = <String, DiagnosticSpan>{};
  final _coverage = {
    for (final c in DiagnosticComponent.values)
      c: DiagnosticCoverage.notIntegrated,
  };
  final _loss = <DiagnosticLoss, int>{};
  final _externalSources = <int, _ExternalState>{};
  final _random = Random.secure();
  String? _recordingId, _streamId;
  int _started = 0,
      _sequence = 0,
      _retainedBytes = 0,
      _queuedBytes = 0,
      _epoch = 0,
      _writeEpoch = 0;
  int _pendingCount = 0, _unknownRecords = 0, _spoolEvicted = 0;
  int? _flushed, _firstSpool, _lastSpool;
  bool _active = false,
      _everStarted = false,
      _scheduled = false,
      _sealed = false,
      _closeRequested = false,
      _closing = false,
      _writerClosed = false;
  DiagnosticPersistence _persistence = DiagnosticPersistence.unknown;
  DiagnosticWriteFailure _writeFailure = DiagnosticWriteFailure.none;
  Future<DiagnosticWriteReceipt>? _pending;
  Completer<void>? _idle;
  Timer? _writeTimer;

  String _id(int bytes) => List.generate(
    bytes,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  int get _nowMono => (_mono?.call() ?? _watch.elapsed).inMicroseconds;
  DiagnosticContext _context({DiagnosticContext? parent}) => DiagnosticContext(
    recordingId: _recordingId!,
    streamId: _streamId!,
    generation: resource.generation,
    traceId: parent?.traceId ?? _id(16),
    spanId: _id(8),
  );
  void _lost(DiagnosticLoss kind, [int n = 1]) =>
      _loss[kind] = (_loss[kind] ?? 0) + n;

  void start({required Map<DiagnosticComponent, DiagnosticCoverage> coverage}) {
    if (_everStarted) {
      throw StateError('Use a new recorder for another recording');
    }
    _everStarted = true;
    _recordingId = _id(16);
    _streamId = _id(8);
    _started = _wall().toUtc().microsecondsSinceEpoch;
    _coverage.addAll(coverage);
    _active = true;
    _epoch++;
    _writeEpoch++;
    if (_lease.owner != null) {
      _sealed = true;
      _writeFailure = DiagnosticWriteFailure.closed;
      _persistence = DiagnosticPersistence.unknown;
      _lost(DiagnosticLoss.writeFailed);
    } else {
      _lease.owner = this;
    }
    _record(DiagnosticRecordKind.recordingStart, _context());
  }

  DiagnosticSpan begin(
    DiagnosticOperation operation, {
    DiagnosticSuboperation suboperation = DiagnosticSuboperation.none,
    DiagnosticContext? parent,
    List<DiagnosticContext> links = const [],
  }) {
    if (!_active) {
      return DiagnosticSpan._noop();
    }
    try {
      if (_open.length >= limits.maxInFlight || links.length > 8) {
        _sequence++;
        _lost(DiagnosticLoss.inFlightFull);
        return DiagnosticSpan._noop();
      }
      parent ??= _inheritedContext(this);
      if (parent != null &&
          (parent.recordingId != _recordingId ||
              parent.streamId != _streamId ||
              parent.generation != resource.generation)) {
        if (links.length >= 8) {
          _sequence++;
          _lost(DiagnosticLoss.invalidRecord);
          return DiagnosticSpan._noop();
        }
        links = [...links, parent];
        parent = null;
      }
      final context = _context(parent: parent);
      final span = DiagnosticSpan._(
        this,
        context,
        operation,
        suboperation,
        _nowMono,
        _wall().toUtc().microsecondsSinceEpoch,
        _epoch,
      );
      _open[context.spanId] = span;
      _record(
        DiagnosticRecordKind.spanStart,
        context,
        operation: operation,
        suboperation: suboperation,
        parent: parent,
        links: links,
      );
      return span;
    } catch (_) {
      _lost(DiagnosticLoss.invalidRecord);
      return DiagnosticSpan._noop();
    }
  }

  void mark(
    DiagnosticOperation operation,
    DiagnosticPhase phase, {
    DiagnosticSuboperation suboperation = DiagnosticSuboperation.none,
    DiagnosticContext? parent,
    DiagnosticReason reason = DiagnosticReason.none,
    Map<DiagnosticMeasure, num> measures = const {},
    Map<DiagnosticFlag, bool> flags = const {},
  }) {
    if (!_active) {
      return;
    }
    try {
      parent ??= _inheritedContext(this);
      final links = <DiagnosticContext>[];
      if (parent != null &&
          (parent.recordingId != _recordingId ||
              parent.streamId != _streamId ||
              parent.generation != resource.generation)) {
        links.add(parent);
        parent = null;
      }
      _record(
        DiagnosticRecordKind.spanEvent,
        _context(parent: parent),
        operation: operation,
        suboperation: suboperation,
        parent: parent,
        links: links,
        phase: phase,
        reason: reason,
        measures: measures,
        flags: flags,
      );
    } catch (_) {
      _lost(DiagnosticLoss.invalidRecord);
    }
  }

  void setCoverage(DiagnosticComponent component, DiagnosticCoverage state) {
    if (!_active) {
      return;
    }
    _coverage[component] = state;
    _record(
      DiagnosticRecordKind.coverage,
      _context(),
      component: component,
      coverage: state,
    );
  }

  bool _record(
    DiagnosticRecordKind kind,
    DiagnosticContext context, {
    DiagnosticOperation? operation,
    DiagnosticSuboperation suboperation = DiagnosticSuboperation.none,
    DiagnosticContext? parent,
    List<DiagnosticContext> links = const [],
    DiagnosticPhase? phase,
    DiagnosticOutcome? outcome,
    DiagnosticReason reason = DiagnosticReason.none,
    int? elapsedMicros,
    Map<DiagnosticMeasure, num> measures = const {},
    Map<DiagnosticFlag, bool> flags = const {},
    DiagnosticComponent? component,
    DiagnosticCoverage? coverage,
    DiagnosticExternalOrigin? external,
  }) {
    final sequence = ++_sequence;
    try {
      final r = DiagnosticRecord(
        sequence: sequence,
        kind: kind,
        context: context,
        utcMicros: _wall().toUtc().microsecondsSinceEpoch,
        monotonicMicros: _nowMono,
        operation: operation,
        suboperation: suboperation,
        parent: parent,
        links: links,
        phase: phase,
        outcome: outcome,
        reason: reason,
        elapsedMicros: elapsedMicros,
        measures: measures,
        flags: flags,
        component: component,
        coverage: coverage,
        external: external,
      );
      final size = r.encodedBytes;
      if (size > limits.maxRecordBytes) {
        _lost(DiagnosticLoss.recordTooLarge);
        return false;
      }
      _retained.add((r, size));
      _retainedBytes += size;
      while (_retained.length > limits.maxRecords ||
          _retainedBytes > limits.maxRetainedBytes) {
        _retainedBytes -= _retained.removeFirst().$2;
        _lost(DiagnosticLoss.bufferEvicted);
      }
      if (_sealed) {
        _lost(DiagnosticLoss.notSubmitted);
        return true;
      }
      if (_queuedBytes + size > limits.maxQueuedBytes) {
        _lost(DiagnosticLoss.queueFull);
        return true;
      }
      _queue.add((r, size));
      _queuedBytes += size;
      _schedule();
      return true;
    } catch (_) {
      _lost(DiagnosticLoss.invalidRecord);
      return false;
    }
  }

  DiagnosticExternalSource? createExternalSource({
    required DiagnosticClockDomain clockDomain,
  }) {
    if (!_active ||
        _externalSources.length >= limits.maxInFlight ||
        _externalGeneration >= _safeNativeMax) {
      return null;
    }
    int id;
    do {
      id = _random.nextInt(1 << 26) * (1 << 26) + _random.nextInt(1 << 26) + 1;
    } while (_externalSources.containsKey(id));
    final source = DiagnosticExternalSource._(
      this,
      _epoch,
      id,
      ++_externalGeneration,
      clockDomain,
    );
    _externalSources[id] = _ExternalState(source);
    return source;
  }

  DiagnosticExternalAdmission tryIngest(
    DiagnosticExternalBatch batch, {
    required DiagnosticExternalSource source,
  }) {
    try {
      if (!_active) {
        return const DiagnosticExternalAdmission(
          DiagnosticExternalAdmissionKind.disabled,
        );
      }
      final state = _externalSources[source.streamId];
      if (!identical(source._owner, this) ||
          source._epoch != _epoch ||
          state == null ||
          !identical(state.source, source)) {
        _lost(
          DiagnosticLoss.externalRejected,
          max(1, batch.sourceSequences.length),
        );
        return const DiagnosticExternalAdmission(
          DiagnosticExternalAdmissionKind.unknownSource,
        );
      }
      DiagnosticExternalAdmission reject(DiagnosticExternalAdmissionKind kind) {
        state.rejectedBatches++;
        _lost(
          DiagnosticLoss.externalRejected,
          max(1, batch.sourceSequences.length),
        );
        return DiagnosticExternalAdmission(
          kind,
          rejectedRecords: batch.sourceSequences.length,
        );
      }

      if (batch.streamId != source.streamId ||
          batch.generation != source.generation) {
        return reject(DiagnosticExternalAdmissionKind.staleGeneration);
      }
      if (batch.status == DiagnosticExternalStatus.staleGeneration) {
        return reject(DiagnosticExternalAdmissionKind.staleGeneration);
      }
      if (batch.status == DiagnosticExternalStatus.unavailable ||
          batch.status == DiagnosticExternalStatus.unsupported) {
        state.status = batch.status;
        state.coverage = batch.coverage;
        _record(DiagnosticRecordKind.externalCheckpoint, _context());
        return const DiagnosticExternalAdmission(
          DiagnosticExternalAdmissionKind.accepted,
        );
      }
      if (batch.clockDomain != source.clockDomain ||
          batch.wallAnchorMillis == null ||
          batch.monotonicAnchorNanos == null ||
          (state.wall != null &&
              (state.wall != batch.wallAnchorMillis ||
                  state.anchor != batch.monotonicAnchorNanos))) {
        return reject(DiagnosticExternalAdmissionKind.invalidBatch);
      }
      if (batch.sourceSequences.isNotEmpty &&
          batch.sourceSequences.every(state.seen.contains)) {
        return const DiagnosticExternalAdmission(
          DiagnosticExternalAdmissionKind.duplicate,
        );
      }
      if (batch.producedThrough < (state.produced ?? 0) ||
          batch.sourceSequences.any((n) => n <= (state.drained ?? 0)) ||
          batch.loss.entries.any((e) => e.value < (state.loss[e.key] ?? 0))) {
        return reject(DiagnosticExternalAdmissionKind.outOfOrder);
      }
      state.wall = batch.wallAnchorMillis;
      state.anchor = batch.monotonicAnchorNanos;
      state.status = batch.status;
      state.produced = batch.producedThrough;
      state.more = batch.more;
      state.coverage = batch.coverage;
      state.loss
        ..clear()
        ..addAll(batch.loss);
      state.unmapped += batch.unmappedRecords;
      _lost(DiagnosticLoss.externalUnknownCode, batch.unmappedRecords);
      var accepted = 0, rejected = batch.unmappedRecords;
      for (final record in batch.records) {
        final operation = record.operationCode == 15
            ? DiagnosticOperation.verify
            : record.operationCode == 16
            ? DiagnosticOperation.publish
            : record.operationCode == 17 || record.operationCode == 18
            ? DiagnosticOperation.sharing
            : DiagnosticOperation.nativeEvent;
        final ok = _record(
          DiagnosticRecordKind.external,
          _context(),
          operation: operation,
          suboperation: record.operation,
          outcome: record.outcome,
          reason: record.reason,
          external: DiagnosticExternalOrigin(
            source,
            batch.wallAnchorMillis!,
            batch.monotonicAnchorNanos!,
            record,
          ),
        );
        if (ok) {
          accepted++;
          state.retained = record.sequence;
        } else {
          rejected++;
          state.rejected++;
          _lost(DiagnosticLoss.externalRejected);
        }
      }
      for (final seq in batch.sourceSequences) {
        state.seen.add(seq);
        state.order.add(seq);
        while (state.order.length > limits.maxRecords) {
          state.seen.remove(state.order.removeFirst());
        }
      }
      if (batch.lastSequence != null) {
        state.drained = batch.lastSequence!;
      } else if (state.drained == null && batch.producedThrough == 0) {
        state.drained = 0;
      }
      _record(DiagnosticRecordKind.externalCheckpoint, _context());
      return DiagnosticExternalAdmission(
        rejected == 0
            ? DiagnosticExternalAdmissionKind.accepted
            : DiagnosticExternalAdmissionKind.partial,
        acceptedRecords: accepted,
        rejectedRecords: rejected,
      );
    } catch (_) {
      _lost(
        DiagnosticLoss.externalRejected,
        max(1, batch.sourceSequences.length),
      );
      return const DiagnosticExternalAdmission(
        DiagnosticExternalAdmissionKind.invalidBatch,
      );
    }
  }

  void _schedule() {
    if (_scheduled || _pending != null || _sealed || _queue.isEmpty) {
      return;
    }
    _scheduled = true;
    scheduleMicrotask(() {
      _scheduled = false;
      _drain();
    });
  }

  void _seal(DiagnosticWriteFailure reason, DiagnosticLoss loss) {
    if (_sealed) {
      return;
    }
    _sealed = true;
    _writeEpoch++;
    _writeTimer?.cancel();
    _writeTimer = null;
    _writeFailure = reason;
    _persistence = DiagnosticPersistence.unknown;
    _unknownRecords += _pendingCount;
    _lost(loss);
    _lost(DiagnosticLoss.notSubmitted, _queue.length);
    _queue.clear();
    _queuedBytes = 0;
    _idle?.complete();
    _idle = null;
  }

  void _drain() {
    if (_sealed ||
        _pending != null ||
        _queue.isEmpty ||
        !identical(_lease.owner, this)) {
      return;
    }
    final records = <DiagnosticRecord>[];
    var bytes = 0;
    while (_queue.isNotEmpty &&
        bytes + _queue.first.$2 <= limits.maxBatchBytes) {
      final next = _queue.removeFirst();
      records.add(next.$1);
      bytes += next.$2;
      _queuedBytes -= next.$2;
    }
    final epoch = _writeEpoch;
    final batch = DiagnosticBatch(records, snapshot().manifest);
    _pendingCount = records.length;
    _lease.pending = true;
    final actual = Future<DiagnosticWriteReceipt>.sync(
      () => writer.append(batch),
    );
    _pending = actual;
    final timeout = _writeTimer = Timer(
      limits.writeTimeout,
      () => _seal(DiagnosticWriteFailure.timeout, DiagnosticLoss.writeTimedOut),
    );
    unawaited(
      actual
          .then<void>(
            (receipt) {
              if (_writeEpoch != epoch || _sealed) {
                _lost(DiagnosticLoss.lateWrite);
                return;
              }
              if (receipt.persistence != DiagnosticPersistence.flushed) {
                _seal(
                  receipt.failure == DiagnosticWriteFailure.none
                      ? DiagnosticWriteFailure.unknown
                      : receipt.failure,
                  DiagnosticLoss.writeFailed,
                );
                return;
              }
              _persistence = receipt.persistence;
              _flushed = receipt.flushedThroughSequence;
              _firstSpool = receipt.firstRetainedSequence;
              _lastSpool = receipt.lastRetainedSequence;
              _spoolEvicted += receipt.evictedRecords;
            },
            onError: (Object _, StackTrace _) {
              if (_writeEpoch == epoch && !_sealed) {
                _seal(
                  DiagnosticWriteFailure.unknown,
                  DiagnosticLoss.writeFailed,
                );
              } else {
                _lost(DiagnosticLoss.lateWrite);
              }
            },
          )
          .whenComplete(() {
            timeout.cancel();
            _writeTimer = null;
            _pending = null;
            _pendingCount = 0;
            _lease.pending = false;
            if (_closeRequested) {
              _closeWriter();
            } else {
              _schedule();
            }
            if (_queue.isEmpty) {
              _idle?.complete();
              _idle = null;
            }
          }),
    );
  }

  DiagnosticSnapshot snapshot() {
    if (!_everStarted) {
      throw StateError('Recording has not started');
    }
    return DiagnosticSnapshot(
      DiagnosticManifest(
        resource: resource,
        recordingId: _recordingId!,
        streamId: _streamId!,
        startedUtcMicros: _started,
        attemptedSequence: _sequence,
        recording: _active,
        persistence: _persistence,
        writeFailure: _writeFailure,
        coverage: _coverage,
        loss: _loss,
        externalSources: _externalSources.values
            .map((s) => s.snapshot())
            .toList(),
        inFlight: [for (final s in _open.values) s._openSnapshot],
        firstRetainedSequence: _retained.isEmpty
            ? null
            : _retained.first.$1.sequence,
        lastRetainedSequence: _retained.isEmpty
            ? null
            : _retained.last.$1.sequence,
        flushedThroughSequence: _flushed,
        firstSpoolSequence: _firstSpool,
        lastSpoolSequence: _lastSpool,
        spoolEvictedRecords: _spoolEvicted,
        unacknowledgedRecords: _unknownRecords + (_sealed ? 0 : _pendingCount),
      ),
      _retained.map((r) => r.$1),
    );
  }

  Future<void> _flush(Duration budget) async {
    if (budget <= Duration.zero) {
      _seal(DiagnosticWriteFailure.timeout, DiagnosticLoss.writeTimedOut);
      return;
    }
    if (_sealed || (_pending == null && _queue.isEmpty)) {
      return;
    }
    final idle = _idle ??= Completer<void>();
    _schedule();
    try {
      await idle.future.timeout(budget);
    } on TimeoutException {
      _seal(DiagnosticWriteFailure.timeout, DiagnosticLoss.writeTimedOut);
    }
  }

  Future<DiagnosticSnapshot> exportSnapshot({
    required Duration drainBudget,
  }) async {
    await _flush(drainBudget);
    return snapshot();
  }

  Future<DiagnosticSnapshot> stop({required Duration drainBudget}) async {
    if (_active) {
      for (final span in _open.values.toList()) {
        span.end(
          DiagnosticOutcome.unfinished,
          reason: DiagnosticReason.recordingStopped,
        );
      }
      _record(DiagnosticRecordKind.recordingStop, _context());
      _active = false;
    }
    await _flush(drainBudget);
    _closeRequested = true;
    _closeWriter();
    return snapshot();
  }

  /// Release an evicted stopped recording's heavy buffers only after actual IO
  /// has settled. Previously returned snapshots own immutable copies. A stopped
  /// recorder cannot ingest again; late span callbacks remain generation fenced.
  bool releaseStoppedBuffers() {
    if (_active ||
        !_everStarted ||
        !_closeRequested ||
        !_writerClosed ||
        _pending != null ||
        _queue.isNotEmpty ||
        _lease.owner != null) {
      return false;
    }
    if (_retained.isNotEmpty) {
      _lost(DiagnosticLoss.bufferEvicted, _retained.length);
      _retained.clear();
      _retainedBytes = 0;
    }
    for (final source in _externalSources.values) {
      source.seen.clear();
      source.order.clear();
    }
    return true;
  }

  void _closeWriter() {
    if (_closing || _pending != null || !identical(_lease.owner, this)) {
      return;
    }
    _closing = true;
    unawaited(
      Future<void>.sync(writer.close)
          .then((_) {
            _writerClosed = true;
          })
          .catchError((Object _) {
            _writeFailure = DiagnosticWriteFailure.unknown;
          })
          .whenComplete(() {
            if (identical(_lease.owner, this)) {
              _lease.owner = null;
            }
          }),
    );
  }
}

final class DiagnosticSpan {
  DiagnosticSpan._(
    this._recorder,
    this.context,
    this._operation,
    this._suboperation,
    this._mono,
    this._utc,
    this._epoch,
  );
  DiagnosticSpan._noop()
    : _recorder = null,
      context = null,
      _operation = DiagnosticOperation.nativeEvent,
      _suboperation = DiagnosticSuboperation.none,
      _mono = 0,
      _utc = 0,
      _epoch = 0;
  final DiagnosticRecorder? _recorder;
  final DiagnosticContext? context;
  bool get isOpen {
    final r = _recorder;
    return r != null && !_ended && r._active && r._epoch == _epoch;
  }

  final DiagnosticOperation _operation;
  final DiagnosticSuboperation _suboperation;
  final int _mono, _utc, _epoch;
  bool _ended = false;
  DiagnosticOpenSpan get _openSnapshot => DiagnosticOpenSpan(
    context!,
    _operation,
    _utc,
    _mono,
    suboperation: _suboperation,
  );
  bool _valid() {
    final r = _recorder;
    if (r == null) {
      return false;
    }
    if (!r._active || r._epoch != _epoch) {
      r._lost(DiagnosticLoss.staleCallback);
      return false;
    }
    if (_ended) {
      r._lost(DiagnosticLoss.duplicateTerminal);
      return false;
    }
    return true;
  }

  void event(
    DiagnosticPhase phase, {
    DiagnosticReason reason = DiagnosticReason.none,
    Map<DiagnosticMeasure, num> measures = const {},
    Map<DiagnosticFlag, bool> flags = const {},
  }) {
    if (!_valid()) {
      return;
    }
    _recorder!._record(
      DiagnosticRecordKind.spanEvent,
      context!,
      operation: _operation,
      suboperation: _suboperation,
      phase: phase,
      reason: reason,
      measures: measures,
      flags: flags,
    );
  }

  void end(
    DiagnosticOutcome outcome, {
    DiagnosticReason reason = DiagnosticReason.none,
    Map<DiagnosticMeasure, num> measures = const {},
    Map<DiagnosticFlag, bool> flags = const {},
  }) {
    if (!_valid()) {
      return;
    }
    final r = _recorder!;
    try {
      final elapsed = max(0, r._nowMono - _mono);
      _ended = true;
      r._open.remove(context!.spanId);
      r._record(
        DiagnosticRecordKind.spanEnd,
        context!,
        operation: _operation,
        suboperation: _suboperation,
        outcome: outcome,
        reason: reason,
        elapsedMicros: elapsed,
        measures: measures,
        flags: flags,
      );
    } catch (_) {
      r._lost(DiagnosticLoss.invalidRecord);
    }
  }
}
