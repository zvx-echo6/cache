import 'dart:async';
import 'dart:convert';

import 'package:cache_search/diagnostics.dart';

/// Borrowed existing local engine only. The adapter must neither open nor close it.
abstract interface class DiagnosticNativeEndpoint {
  Future<Map<String, dynamic>> callDiagnostics(Map<String, Object?> args);
}

class DiagnosticNativeLimits {
  DiagnosticNativeLimits({
    required this.maxRecords,
    required this.maxBytes,
    required this.maxBatchBytes,
    required this.maxMappings,
  }) {
    if ([
      maxRecords,
      maxBytes,
      maxBatchBytes,
      maxMappings,
    ].any((n) => n <= 0 || n > 9007199254740991)) {
      throw ArgumentError('Invalid native diagnostic limits');
    }
  }
  final int maxRecords, maxBytes, maxBatchBytes, maxMappings;
}

enum DiagnosticNativeState {
  idle,
  recording,
  unsupported,
  unavailable,
  busy,
  retainedUnknown,
  invalidReply,
  callFailed,
  frozenAndDrained,
}

class DiagnosticNativeReport {
  const DiagnosticNativeReport({
    required this.state,
    required this.callInFlight,
    required this.retainedSource,
    required this.retiringSdkActive,
    required this.nativeFrozen,
    required this.fullyDrained,
  });
  final DiagnosticNativeState state;
  final bool callInFlight, retainedSource, retiringSdkActive;
  final bool nativeFrozen, fullyDrained;
}

class DiagnosticControllerResult {
  const DiagnosticControllerResult({
    required this.bundle,
    required this.fullyStopped,
    required this.native,
  });
  final DiagnosticExportBundle? bundle;
  final bool fullyStopped;
  final DiagnosticNativeReport native;
  bool get stillStopping => native.retiringSdkActive;
}

/// Caller-driven recording ownership. No timer, engine acquisition, history,
/// activation default, file path policy or shipped quota is chosen here.
class DiagnosticController {
  DiagnosticController({
    required this.limits,
    required this.nativeLimits,
    required this.writerFactory,
    required this.nativeSupported,
    this.nativeEndpoint,
  }) {
    if (nativeLimits.maxBatchBytes > limits.maxBatchBytes ||
        nativeLimits.maxRecords > limits.maxRecords) {
      throw ArgumentError('Native batches exceed recorder limits');
    }
  }
  final DiagnosticLimits limits;
  final DiagnosticNativeLimits nativeLimits;
  final DiagnosticRecordWriter Function(DiagnosticResource resource)
  writerFactory;
  final bool nativeSupported;
  final DiagnosticNativeEndpoint? Function()? nativeEndpoint;
  _Recording? _current, _retiring;
  _NativeOwner? _owner;
  Future<void>? _lane;
  int _actionEpoch = 0;
  Future<DiagnosticNativeReport>? _pumpAction;
  Future<DiagnosticControllerResult>? _stopAction;
  DiagnosticNativeState _state = DiagnosticNativeState.idle;

  DiagnosticRecorder? get currentRecorder => _current?.recorder;
  DiagnosticNativeReport get nativeReport => DiagnosticNativeReport(
    state: _state,
    callInFlight: _lane != null,
    retainedSource: _owner != null,
    retiringSdkActive: _retiring != null && !_retiring!.stopped,
    nativeFrozen: _owner?.frozen ?? false,
    fullyDrained:
        _owner?.drained ?? (_state == DiagnosticNativeState.frozenAndDrained),
  );

  void start({
    required DiagnosticResource resource,
    required Map<DiagnosticComponent, DiagnosticCoverage> coverage,
  }) {
    if (_current != null || _stopAction != null) {
      throw StateError('A current recording is active or stopping');
    }
    final recorder = DiagnosticRecorder(
      resource: resource,
      limits: limits,
      writer: writerFactory(resource),
    );
    recorder.start(coverage: coverage);
    final recording = _Recording(recorder);
    _current = recording;
    _actionEpoch++;
    _setCoverage(
      recording,
      !nativeSupported
          ? DiagnosticCoverage.unsupported
          : _owner != null
          ? DiagnosticCoverage.unavailable
          : DiagnosticCoverage.supportedDisabled,
    );
    if (!nativeSupported) {
      _state = DiagnosticNativeState.unsupported;
    } else if (_owner != null) {
      _state = DiagnosticNativeState.busy;
    } else {
      _state = DiagnosticNativeState.idle;
    }
  }

  Future<DiagnosticNativeReport> pumpNative({
    required Duration budget,
    required int maxBatches,
  }) {
    _checkBudget(budget, maxBatches);
    final deadline = _Deadline(budget);
    final owner = _owner;
    // Only an explicit later retirement pump may supply a fresh flush budget.
    // It must never extend a still-running stop action's overall deadline.
    if (_stopAction == null &&
        owner != null &&
        identical(owner.recording, _retiring)) {
      owner.retirementDeadline = deadline;
    }
    final existing = _pumpAction;
    if (existing != null) {
      return _joinedPump(existing, deadline);
    }
    final future = _pump(deadline, maxBatches);
    _pumpAction = future;
    unawaited(
      future.then<void>(
        (_) {
          if (identical(_pumpAction, future)) {
            _pumpAction = null;
          }
        },
        onError: (Object _, StackTrace _) {
          if (identical(_pumpAction, future)) {
            _pumpAction = null;
          }
        },
      ),
    );
    return future;
  }

  Future<DiagnosticNativeReport> _joinedPump(
    Future<DiagnosticNativeReport> existing,
    _Deadline deadline,
  ) async {
    await _within(existing, deadline);
    final finishing = _retiring?.finishing;
    if (finishing != null) {
      await _within(finishing, deadline);
    }
    return nativeReport;
  }

  Future<DiagnosticControllerResult> stop({
    required Duration budget,
    required int maxNativeBatches,
  }) {
    _checkBudget(budget, maxNativeBatches);
    final existing = _stopAction;
    if (existing != null) {
      return existing;
    }
    final recording = _current;
    // Repeated stop without a current owner never retries native retirement.
    // Only an explicit pump continues a previously retained native source.
    if (recording == null) {
      return export(budget: budget);
    }
    final deadline = _Deadline(budget);
    _actionEpoch++;
    _current = null;
    final ownsNative = identical(_owner?.recording, recording);
    if (ownsNative) {
      if (_retiring != null && !identical(_retiring, recording)) {
        throw StateError('Retirement ownership collision');
      }
      _retiring = recording;
      _owner!.retirementDeadline = deadline;
    }
    final future = _stop(recording, ownsNative, deadline, maxNativeBatches);
    _stopAction = future;
    unawaited(
      future.then<void>(
        (_) {
          if (identical(_stopAction, future)) {
            _stopAction = null;
          }
        },
        onError: (Object _, StackTrace _) {
          if (identical(_stopAction, future)) {
            _stopAction = null;
          }
        },
      ),
    );
    return future;
  }

  Future<DiagnosticControllerResult> _stop(
    _Recording recording,
    bool ownsNative,
    _Deadline deadline,
    int maxBatches,
  ) async {
    if (ownsNative) {
      await _pump(deadline, maxBatches);
    } else {
      await _finish(recording, deadline.remaining);
    }
    return _result(deadline, extra: recording);
  }

  Future<DiagnosticControllerResult> export({required Duration budget}) {
    if (budget.isNegative) {
      throw ArgumentError('Negative diagnostic budget');
    }
    return _result(_Deadline(budget));
  }

  Future<DiagnosticControllerResult> _result(
    _Deadline deadline, {
    _Recording? extra,
  }) async {
    final recordings = <_Recording>{?_current, ?_retiring, ?extra};
    final snapshots = <DiagnosticSnapshot>[];
    for (final recording in recordings) {
      if (recording.finishing != null) {
        await _within(recording.finishing!, deadline);
      } else if (!recording.stopped) {
        final remaining = deadline.remaining;
        if (remaining > Duration.zero) {
          await _within(
            recording.recorder.exportSnapshot(drainBudget: remaining),
            deadline,
          );
        }
      }
      snapshots.add(recording.recorder.snapshot());
    }
    return DiagnosticControllerResult(
      bundle: snapshots.isEmpty
          ? null
          : DiagnosticExportBundle.fromSnapshots(snapshots),
      fullyStopped:
          _current == null &&
          _retiring == null &&
          _lane == null &&
          _owner == null,
      native: nativeReport,
    );
  }

  Future<DiagnosticNativeReport> _pump(
    _Deadline deadline,
    int maxBatches,
  ) async {
    final actionEpoch = _actionEpoch;
    var batches = 0;
    // At most start + stop + the explicitly bounded number of drain pages.
    var actions = 0;
    while (!deadline.expired &&
        actions < maxBatches + 2 &&
        actionEpoch == _actionEpoch) {
      final pending = _lane;
      if (pending != null) {
        if (!await _within(pending, deadline)) {
          break;
        }
        if (_state == DiagnosticNativeState.frozenAndDrained) {
          break;
        }
        continue;
      }
      final retiring = _retiring;
      if (retiring?.finishing != null) {
        if (!await _within(retiring!.finishing!, deadline)) {
          break;
        }
        continue;
      }
      if (!nativeSupported) {
        _state = DiagnosticNativeState.unsupported;
        break;
      }
      DiagnosticNativeEndpoint? endpoint;
      try {
        endpoint = nativeEndpoint?.call();
      } catch (_) {
        endpoint = null;
      }
      if (endpoint == null) {
        _state = _owner == null
            ? DiagnosticNativeState.unavailable
            : DiagnosticNativeState.retainedUnknown;
        final recording = _current ?? _retiring;
        if (recording != null) {
          _setCoverage(recording, DiagnosticCoverage.unavailable);
        }
        break;
      }
      var owner = _owner;
      if (owner == null) {
        final recording = _current;
        if (recording == null) {
          break;
        }
        final source = recording.source ??= recording.recorder
            .createExternalSource(
              clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
            );
        if (source == null) {
          _state = DiagnosticNativeState.unavailable;
          break;
        }
        owner = _owner = _NativeOwner(recording, source);
      }
      String action;
      if (identical(owner.recording, _retiring) && !owner.frozen) {
        // Stop is safe even if an earlier start failed with unknown admission.
        action = 'stop';
      } else if (!owner.started && !owner.frozen) {
        action = 'start';
      } else {
        if (batches >= maxBatches) {
          break;
        }
        action = 'drain';
        batches++;
      }
      actions++;
      final call = _admit(owner, endpoint, action);
      if (!await _within(call, deadline)) {
        break;
      }
      if (_state == DiagnosticNativeState.frozenAndDrained) {
        break;
      }
      if (_state == DiagnosticNativeState.callFailed ||
          _state == DiagnosticNativeState.invalidReply ||
          _state == DiagnosticNativeState.retainedUnknown ||
          _state == DiagnosticNativeState.unsupported) {
        break;
      }
    }
    final finishing = _retiring?.finishing;
    if (finishing != null) {
      await _within(finishing, deadline);
    }
    return nativeReport;
  }

  Future<void> _admit(
    _NativeOwner owner,
    DiagnosticNativeEndpoint endpoint,
    String action,
  ) {
    final done = Completer<void>();
    _lane = done.future; // Lease established BEFORE invoking caller code.
    final args = <String, Object?>{
      'action': action,
      'schemaVersion': 1,
      'streamId': owner.source.streamId,
      if (action == 'start')
        'generation': owner.source.generation
      else
        'expectedGeneration': owner.source.generation,
      if (action == 'start') ...{
        'maxRecords': nativeLimits.maxRecords,
        'maxBytes': nativeLimits.maxBytes,
        'maxBatchBytes': nativeLimits.maxBatchBytes,
        'maxMappings': nativeLimits.maxMappings,
      },
      if (action == 'drain') ...{
        'maxRecords': nativeLimits.maxRecords,
        'maxBatchBytes': nativeLimits.maxBatchBytes,
      },
    };
    unawaited(
      Future<Map<String, dynamic>>.sync(() => endpoint.callDiagnostics(args))
          .then<void>(
            (reply) {
              try {
                _reply(owner, action, reply);
              } catch (_) {
                _state = DiagnosticNativeState.invalidReply;
              }
            },
            onError: (Object _, StackTrace _) {
              _state = DiagnosticNativeState.callFailed;
            },
          )
          .whenComplete(() {
            // Timeout of any caller cannot clear this lease. Only the real future can.
            _lane = null;
            if (owner.frozen && owner.drained && identical(_owner, owner)) {
              _owner = null;
              _state = DiagnosticNativeState.frozenAndDrained;
              if (identical(_retiring, owner.recording)) {
                unawaited(
                  _finish(
                    owner.recording,
                    owner.retirementDeadline?.remaining ?? Duration.zero,
                  ),
                );
              }
            }
            done.complete();
          }),
    );
    return done.future;
  }

  void _reply(_NativeOwner owner, String action, Map<String, dynamic> reply) {
    if (!identical(_owner, owner) || owner.recording.stopped) {
      throw const FormatException('Retired native owner');
    }
    if (utf8.encode(jsonEncode(reply)).length > nativeLimits.maxBatchBytes) {
      throw const FormatException('Native reply exceeds cap');
    }
    // Only drained records use the extended native schema; control ACKs remain v1.
    final version = reply['schemaVersion'];
    if ((version != 1 && (action != 'drain' || version != 2)) ||
        reply['streamId'] != owner.source.streamId ||
        reply['generation'] != owner.source.generation) {
      throw const FormatException('Native source mismatch');
    }
    final status = DiagnosticExternalStatus.values.byName(
      reply['status'] as String,
    );
    if (action == 'drain' ||
        status == DiagnosticExternalStatus.staleGeneration ||
        status == DiagnosticExternalStatus.unavailable ||
        status == DiagnosticExternalStatus.unsupported) {
      final batch = DiagnosticExternalBatch.fromNativeJson(
        reply,
        limits: limits,
      );
      if (batch.status == DiagnosticExternalStatus.recording ||
          batch.status == DiagnosticExternalStatus.stopped) {
        _anchors(owner, batch.wallAnchorMillis!, batch.monotonicAnchorNanos!);
        if (owner.frozen &&
            batch.status == DiagnosticExternalStatus.recording) {
          throw const FormatException('Frozen native source resumed');
        }
      }
      final admitted = owner.recording.recorder.tryIngest(
        batch,
        source: owner.source,
      );
      if (admitted.kind != DiagnosticExternalAdmissionKind.accepted &&
          admitted.kind != DiagnosticExternalAdmissionKind.partial &&
          admitted.kind != DiagnosticExternalAdmissionKind.duplicate) {
        _state = DiagnosticNativeState.retainedUnknown;
        return;
      }
      if (admitted.kind == DiagnosticExternalAdmissionKind.duplicate) {
        // The SDK rejected replay metadata too; replayed `more/status` cannot
        // certify retirement or freeze a source that is still producing.
        _state = DiagnosticNativeState.recording;
        return;
      }
      if (batch.status == DiagnosticExternalStatus.unavailable ||
          batch.status == DiagnosticExternalStatus.unsupported) {
        _state = batch.status == DiagnosticExternalStatus.unsupported
            ? DiagnosticNativeState.unsupported
            : DiagnosticNativeState.retainedUnknown;
        _setCoverage(
          owner.recording,
          batch.status == DiagnosticExternalStatus.unsupported
              ? DiagnosticCoverage.unsupported
              : DiagnosticCoverage.unavailable,
        );
        return;
      }
      owner.frozen =
          owner.frozen || batch.status == DiagnosticExternalStatus.stopped;
      owner.drained = owner.frozen && !batch.more;
      _state = DiagnosticNativeState.recording;
      _setCoverage(owner.recording, DiagnosticCoverage.recording);
      return;
    }
    // Validate the closed ACK through the same numeric catalog parser, without
    // ingesting synthetic sequences/loss. ACKs carry NO such source statistics.
    const keys = {
      'schemaVersion',
      'streamId',
      'generation',
      'status',
      'coverage',
      'clockDomain',
      'wallAnchorMillis',
      'monotonicAnchorNanos',
    };
    if (reply.keys.any((k) => !keys.contains(k))) {
      throw const FormatException('Unknown native ACK field');
    }
    DiagnosticExternalBatch.fromNativeJson({
      ...reply,
      'firstSequence': null,
      'lastSequence': null,
      'producedThrough': 0,
      'loss': {
        for (final name in [
          'bufferFull',
          'contended',
          'oversize',
          'evicted',
          'mappingExhausted',
          'coalesced',
        ])
          name: 0,
      },
      'records': <Object>[],
      'more': false,
    }, limits: limits);
    _anchors(
      owner,
      reply['wallAnchorMillis'] as int,
      reply['monotonicAnchorNanos'] as int,
    );
    if (action == 'start' && status == DiagnosticExternalStatus.recording) {
      owner.started = true;
      _state = DiagnosticNativeState.recording;
      _setCoverage(owner.recording, DiagnosticCoverage.recording);
    } else if (status == DiagnosticExternalStatus.stopped) {
      owner.frozen = true;
      owner.drained = false; // A stop ACK is not a final drain receipt.
      _state = DiagnosticNativeState.recording;
    } else {
      throw const FormatException('Native stop did not freeze source');
    }
  }

  void _anchors(_NativeOwner owner, int wall, int anchor) {
    if (anchor != 0 ||
        (owner.wall != null &&
            (owner.wall != wall || owner.anchor != anchor))) {
      throw const FormatException('Native clock reset');
    }
    owner.wall = wall;
    owner.anchor = anchor;
  }

  Future<DiagnosticSnapshot> _finish(_Recording recording, Duration budget) {
    final existing = recording.finishing;
    if (existing != null) {
      return existing;
    }
    recording.stopped = true;
    final future = recording.recorder.stop(drainBudget: budget);
    recording.finishing = future;
    unawaited(
      future.then<void>((_) {
        if (identical(_retiring, recording)) {
          _retiring = null;
        }
      }),
    );
    return future;
  }

  void _setCoverage(_Recording recording, DiagnosticCoverage coverage) {
    if (recording.stopped || recording.nativeCoverage == coverage) {
      return;
    }
    recording.nativeCoverage = coverage;
    recording.recorder.setCoverage(DiagnosticComponent.native, coverage);
  }

  static void _checkBudget(Duration budget, int batches) {
    if (budget.isNegative || batches < 1 || batches > 9007199254740991) {
      throw ArgumentError('Invalid diagnostic action budget');
    }
  }

  static Future<bool> _within<T>(Future<T> future, _Deadline deadline) async {
    if (deadline.expired) {
      return false;
    }
    try {
      await future.timeout(deadline.remaining);
      return true;
    } on TimeoutException {
      return false;
    }
  }
}

class _Recording {
  _Recording(this.recorder);
  final DiagnosticRecorder recorder;
  DiagnosticExternalSource? source;
  DiagnosticCoverage? nativeCoverage;
  Future<DiagnosticSnapshot>? finishing;
  bool stopped = false;
}

class _NativeOwner {
  _NativeOwner(this.recording, this.source);
  final _Recording recording;
  final DiagnosticExternalSource source;
  bool started = false, frozen = false, drained = false;
  int? wall, anchor;
  _Deadline? retirementDeadline;
}

class _Deadline {
  _Deadline(this.budget);
  final Duration budget;
  final Stopwatch watch = Stopwatch()..start();
  Duration get remaining =>
      budget > watch.elapsed ? budget - watch.elapsed : Duration.zero;
  bool get expired => remaining == Duration.zero;
}
