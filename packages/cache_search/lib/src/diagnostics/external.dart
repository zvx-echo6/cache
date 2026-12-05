part of '../../diagnostics.dart';

const _safeNativeMax = 9007199254740991;
int _nativeInt(Object? value, {bool positive = false}) {
  if (value is! int || value < (positive ? 1 : 0) || value > _safeNativeMax) {
    throw const FormatException('Invalid native diagnostic integer');
  }
  return value;
}

enum DiagnosticClockDomain { rustProcessMonotonic }

enum DiagnosticExternalStatus {
  recording,
  stopped,
  unavailable,
  unsupported,
  staleGeneration,
}

enum DiagnosticExternalPhase {
  begin,
  queued,
  admitted,
  progress,
  decision,
  terminal,
  knownLocalLink,
  coverage,
}

enum DiagnosticExternalLoss {
  bufferFull,
  contended,
  oversize,
  evicted,
  mappingExhausted,
  coalesced,
}

enum DiagnosticExternalComponent { prns, reticulum, cacheSync, platformBle }

enum DiagnosticExternalAdmissionKind {
  accepted,
  partial,
  disabled,
  staleGeneration,
  unknownSource,
  duplicate,
  outOfOrder,
  invalidBatch,
  overLimit,
}

class _UnknownNativeCode implements Exception {
  const _UnknownNativeCode();
}

final _nativeOps = <int, DiagnosticSuboperation>{
  1: DiagnosticSuboperation.nativeBleSession,
  2: DiagnosticSuboperation.nativeBleDiscovery,
  3: DiagnosticSuboperation.nativeBleConnection,
  4: DiagnosticSuboperation.nativeBleGreeting,
  5: DiagnosticSuboperation.nativeBleAdmission,
  6: DiagnosticSuboperation.nativeBleIo,
  7: DiagnosticSuboperation.nativeBleClose,
  8: DiagnosticSuboperation.nativeRnsPath,
  9: DiagnosticSuboperation.nativeRnsLink,
  10: DiagnosticSuboperation.nativeRnsIdentify,
  11: DiagnosticSuboperation.nativeCacheHello,
  12: DiagnosticSuboperation.nativeSyncRequest,
  13: DiagnosticSuboperation.nativeRnsResource,
  14: DiagnosticSuboperation.nativeBlobWindow,
  15: DiagnosticSuboperation.nativeBlobVerify,
  16: DiagnosticSuboperation.nativeFilePublish,
  17: DiagnosticSuboperation.nativeSyncRound,
  18: DiagnosticSuboperation.nativeSyncPolicy,
};
final _nativeReasons = <int, DiagnosticReason>{
  0: DiagnosticReason.nativeNone,
  1: DiagnosticReason.nativeUnknown,
  2: DiagnosticReason.nativeUnsupported,
  3: DiagnosticReason.nativeFeatureNotCompiled,
  4: DiagnosticReason.nativeForeignSubscriber,
  5: DiagnosticReason.nativeOwnerUnknown,
  6: DiagnosticReason.nativeStaleGeneration,
  10: DiagnosticReason.nativePermissionDenied,
  11: DiagnosticReason.nativeRadioDisabled,
  20: DiagnosticReason.nativeControlMalformed,
  21: DiagnosticReason.nativeControlChannelClosed,
  22: DiagnosticReason.nativeInitialControlSendFailed,
  23: DiagnosticReason.nativeReplyControlSendFailed,
  24: DiagnosticReason.nativeHandshakeTimedOut,
  25: DiagnosticReason.nativeSelfConnection,
  26: DiagnosticReason.nativeDiscoveryGroupMismatch,
  27: DiagnosticReason.nativeWrongGreetingPhase,
  28: DiagnosticReason.nativeRemoteControlClose,
  30: DiagnosticReason.nativeHandshakeCapacity,
  31: DiagnosticReason.nativePeerCapacity,
  32: DiagnosticReason.nativeDuplicateRetained,
  33: DiagnosticReason.nativeKeeperEviction,
  34: DiagnosticReason.nativeRoleRedial,
  35: DiagnosticReason.nativeLocalTeardown,
  40: DiagnosticReason.nativeAttRadioDisabled,
  41: DiagnosticReason.nativeAttSessionCapacity,
  42: DiagnosticReason.nativeAttInboundQueue,
  43: DiagnosticReason.nativeAttControlQueue,
  44: DiagnosticReason.nativeAttDataBudget,
  45: DiagnosticReason.nativeAttOffset,
  46: DiagnosticReason.nativeAttValueLength,
  47: DiagnosticReason.nativeAttProfile,
  50: DiagnosticReason.nativeReceiveClosed,
  51: DiagnosticReason.nativeSendFailed,
  52: DiagnosticReason.nativeInvalidFrame,
  53: DiagnosticReason.nativeOsDisconnect,
  60: DiagnosticReason.nativeNodeUnavailable,
  61: DiagnosticReason.nativeNodeIneligible,
  62: DiagnosticReason.nativeBindingAbsent,
  63: DiagnosticReason.nativePeerNotAllowed,
  64: DiagnosticReason.nativePathNotFound,
  65: DiagnosticReason.nativeLinkEstablishFailed,
  66: DiagnosticReason.nativeIdentifyFailed,
  67: DiagnosticReason.nativeHelloRefused,
  68: DiagnosticReason.nativeRequestDeadline,
  69: DiagnosticReason.nativeNativeRequestFailed,
  70: DiagnosticReason.nativeClassRefused,
  71: DiagnosticReason.nativeFileCap,
  72: DiagnosticReason.nativeWindowRateBudget,
  73: DiagnosticReason.nativeWindowElapsedBudget,
  74: DiagnosticReason.nativeProofInvalid,
  75: DiagnosticReason.nativeStoreIo,
  76: DiagnosticReason.nativePublishIo,
  80: DiagnosticReason.nativeBufferFull,
  81: DiagnosticReason.nativeIngressContended,
  82: DiagnosticReason.nativeMappingExhausted,
  90: DiagnosticReason.nativeMalformedReply,
  91: DiagnosticReason.nativeProviderMissing,
  92: DiagnosticReason.nativeProviderNotReady,
  93: DiagnosticReason.nativeProviderRefused,
  94: DiagnosticReason.nativeStoreNotReady,
  95: DiagnosticReason.nativeNetworkDisallowed,
  96: DiagnosticReason.nativeWinnerSelected,

  7: DiagnosticReason.nativeNotRunning,
};
final _nativePhases = <int, DiagnosticExternalPhase>{
  1: DiagnosticExternalPhase.begin,
  2: DiagnosticExternalPhase.queued,
  3: DiagnosticExternalPhase.admitted,
  4: DiagnosticExternalPhase.progress,
  5: DiagnosticExternalPhase.decision,
  6: DiagnosticExternalPhase.terminal,
  7: DiagnosticExternalPhase.knownLocalLink,
  8: DiagnosticExternalPhase.coverage,
};
final _nativeOutcomes = <int, DiagnosticOutcome?>{
  0: null,
  1: DiagnosticOutcome.succeeded,
  2: DiagnosticOutcome.failed,
  3: DiagnosticOutcome.timedOut,
  4: DiagnosticOutcome.cancelled,
  5: DiagnosticOutcome.skipped,
  6: DiagnosticOutcome.held,
  7: DiagnosticOutcome.staleResult,
  8: DiagnosticOutcome.unfinished,
  9: DiagnosticOutcome.completedUnknown,
};
final _nativeMeasures = <String, DiagnosticMeasure>{
  'elapsedNs': DiagnosticMeasure.nativeElapsedNs,
  'queuedNs': DiagnosticMeasure.nativeQueuedNs,
  'runNs': DiagnosticMeasure.nativeRunNs,
  'bytes': DiagnosticMeasure.nativeBytes,
  'verifiedBytes': DiagnosticMeasure.nativeVerifiedBytes,
  'publishedBytes': DiagnosticMeasure.nativePublishedBytes,
  'requestedStartChunk': DiagnosticMeasure.nativeRequestedStartChunk,
  'requestedEndChunk': DiagnosticMeasure.nativeRequestedEndChunk,
  'windowCount': DiagnosticMeasure.nativeWindowCount,
  'skippedWindowCount': DiagnosticMeasure.nativeSkippedWindowCount,
  'attemptCount': DiagnosticMeasure.nativeAttemptCount,
  'nativeMemberCount': DiagnosticMeasure.nativeNativeMemberCount,
  'queueItems': DiagnosticMeasure.nativeQueueItems,
  'queueBytes': DiagnosticMeasure.nativeQueueBytes,
  'retainedBytes': DiagnosticMeasure.nativeRetainedBytes,
  'rttMs': DiagnosticMeasure.nativeRttMs,
  'rateBytesPerSecond': DiagnosticMeasure.nativeRateBytesPerSecond,
  'nativeStatusCode': DiagnosticMeasure.nativeNativeStatusCode,
  'controlKindCode': DiagnosticMeasure.nativeControlKindCode,
  'transportKindCode': DiagnosticMeasure.nativeTransportKindCode,
  'requestKindCode': DiagnosticMeasure.nativeRequestKindCode,
  'interfaceKindCode': DiagnosticMeasure.nativeInterfaceKindCode,
  'localSpeedClassCode': DiagnosticMeasure.nativeLocalSpeedClassCode,
  'remoteSpeedClassCode': DiagnosticMeasure.nativeRemoteSpeedClassCode,
  'droppedRecords': DiagnosticMeasure.nativeDroppedRecords,
  'suppressedRecords': DiagnosticMeasure.nativeSuppressedRecords,
  'coalescedEvents': DiagnosticMeasure.nativeCoalescedEvents,
  'requestFailureCode': DiagnosticMeasure.nativeRequestFailureCode,
  'providerVerdictCode': DiagnosticMeasure.nativeProviderVerdictCode,
  'responseSubmissionCode': DiagnosticMeasure.nativeResponseSubmissionCode,
  'rnsLinkAlias': DiagnosticMeasure.nativeRnsLinkAlias,
  'requestSubscriptionId': DiagnosticMeasure.nativeRequestSubscriptionId,
  'selectedSessionId': DiagnosticMeasure.nativeSelectedSessionId,
  'sessionSubscriptionId': DiagnosticMeasure.nativeSessionSubscriptionId,
};
// Native diagnostic schema 2 catalogs. Existing reason codes retain their meaning.
// An alias is recording-local; it is never a peer identity or an address.
const _nativeClosedRequestMeasures = <String, Set<int>>{
  'requestFailureCode': {
    0,
    1,
    2,
    3,
    10,
    11,
    12,
    13,
    14,
    15,
    16,
    17,
    20,
    21,
    22,
    23,
    24,
    25,
    26,
    27,
    28,
    29,
    30,
    40,
    41,
    42,
    43,
    44,
    45,
    50,
    51,
    52,
    53,
    54,
    55,
  },
  'providerVerdictCode': {0, 1, 2, 3, 4, 5, 6, 7, 8},
  'responseSubmissionCode': {0, 1, 2},
};
final _nativeFlags = <String, DiagnosticFlag>{
  'eligibleNode': DiagnosticFlag.nativeEligibleNode,
  'runtimeBindingPresent': DiagnosticFlag.nativeRuntimeBindingPresent,
  'pathKnown': DiagnosticFlag.nativePathKnown,
  'nativeMembersKnown': DiagnosticFlag.nativeNativeMembersKnown,
  'policyIpAllowed': DiagnosticFlag.nativePolicyIpAllowed,
  'radioEnabled': DiagnosticFlag.nativeRadioEnabled,
  'dialed': DiagnosticFlag.nativeDialed,
  'keeper': DiagnosticFlag.nativeKeeper,
  'inbound': DiagnosticFlag.nativeInbound,
  'localAssociationKnown': DiagnosticFlag.nativeLocalAssociationKnown,
  'remoteAssociationKnown': DiagnosticFlag.nativeRemoteAssociationKnown,
  'resultApplied': DiagnosticFlag.nativeResultApplied,
  'coverageAvailable': DiagnosticFlag.nativeCoverageAvailable,
  'nativeDataOpen': DiagnosticFlag.nativeDataOpen,
};

class DiagnosticExternalSource {
  DiagnosticExternalSource._(
    this._owner,
    this._epoch,
    this.streamId,
    this.generation,
    this.clockDomain,
  );
  final Object? _owner;
  final int _epoch;
  final int streamId, generation;
  final DiagnosticClockDomain clockDomain;
  Map<String, Object?> toJson() => {
    'streamId': streamId,
    'generation': generation,
    'clockDomain': clockDomain.name,
  };
}

class DiagnosticExternalLink {
  DiagnosticExternalLink._(this.streamId, this.generation, this.span);
  final int streamId, generation, span;
  Map<String, Object?> toJson() => {
    'streamId': streamId,
    'generation': generation,
    'span': span,
  };
  factory DiagnosticExternalLink.fromJson(Map<String, dynamic> m) {
    _keys(m, {'streamId', 'generation', 'span'});
    return DiagnosticExternalLink._(
      _nativeInt(m['streamId'], positive: true),
      _nativeInt(m['generation'], positive: true),
      _nativeInt(m['span'], positive: true),
    );
  }
}

class DiagnosticExternalRecord {
  DiagnosticExternalRecord._(
    this.schemaVersion,
    this.sequence,
    this.monotonicNanos,
    this.operationCode,
    this.phaseCode,
    this.outcomeCode,
    this.reasonCode,
    this.operation,
    this.phase,
    this.outcome,
    this.reason,
    this.span,
    this.parent,
    this.links,
    this.engineGeneration,
    this.nodeGeneration,
    this.adapterGeneration,
    this.measures,
    this.flags,
  );
  final int schemaVersion;
  final int sequence,
      monotonicNanos,
      operationCode,
      phaseCode,
      outcomeCode,
      reasonCode;
  final DiagnosticSuboperation operation;
  final DiagnosticExternalPhase phase;
  final DiagnosticOutcome? outcome;
  final DiagnosticReason reason;
  final int? span, parent, engineGeneration, nodeGeneration, adapterGeneration;
  final List<DiagnosticExternalLink> links;
  final Map<DiagnosticMeasure, num> measures;
  final Map<DiagnosticFlag, bool> flags;
  factory DiagnosticExternalRecord.fromNativeJson(
    Map<String, dynamic> m, {
    int schemaVersion = 1,
  }) {
    if (schemaVersion != 1 && schemaVersion != 2) {
      throw const FormatException('Unknown native schema');
    }
    _keys(m, {
      'sequence',
      'monotonicNanos',
      'operationCode',
      'phaseCode',
      'outcomeCode',
      'reasonCode',
      'span',
      'parent',
      'links',
      'engineGeneration',
      'nodeGeneration',
      'adapterGeneration',
      'measures',
      'flags',
    });
    final op = _nativeInt(m['operationCode']),
        phase = _nativeInt(m['phaseCode']),
        outcome = _nativeInt(m['outcomeCode']),
        reason = _nativeInt(m['reasonCode']);
    final links = m['links'] as List? ?? const [];
    if (links.length > 8) {
      throw const FormatException('Too many native diagnostic links');
    }
    final measures = _map(m['measures']), flags = _map(m['flags']);
    _keys(
      measures,
      _nativeMeasures.keys
          .where(
            (key) =>
                schemaVersion == 2 ||
                (!_nativeClosedRequestMeasures.containsKey(key) &&
                    key != 'rnsLinkAlias'),
          )
          .toSet(),
    );
    _keys(flags, _nativeFlags.keys.toSet());
    if (measures.values.any(
      (v) => v is! num || !v.isFinite || v.abs() > _safeNativeMax,
    )) {
      throw const FormatException('Invalid native measure');
    }
    final transportKind = measures['transportKindCode'];
    if (transportKind != null) {
      if (transportKind is! int) {
        throw const FormatException('Invalid native transport kind');
      }
      if (transportKind < 0 || transportKind > 2) {
        throw const _UnknownNativeCode();
      }
    }
    final requestKind = measures['requestKindCode'];
    if (requestKind != null) {
      if (requestKind is! int) {
        throw const FormatException('Invalid native request kind');
      }
      if (requestKind < 0 || requestKind > 8) {
        throw const _UnknownNativeCode();
      }
    }
    for (final entry in _nativeClosedRequestMeasures.entries) {
      final code = measures[entry.key];
      if (code == null) {
        continue;
      }
      if (code is! int) {
        throw const FormatException('Invalid native request diagnostic code');
      }
      if (!entry.value.contains(code)) {
        throw const _UnknownNativeCode();
      }
    }
    if (measures['rnsLinkAlias'] != null) {
      _nativeInt(measures['rnsLinkAlias'], positive: true);
    }
    for (final key in const [
      'requestSubscriptionId',
      'selectedSessionId',
      'sessionSubscriptionId',
    ]) {
      if (measures[key] != null) {
        _nativeInt(measures[key]);
      }
    }
    if (flags.values.any((v) => v is! bool)) {
      throw const FormatException('Invalid native flag');
    }
    _nativeInt(m['sequence'], positive: true);
    _nativeInt(m['monotonicNanos']);
    for (final key in [
      'span',
      'parent',
      'engineGeneration',
      'nodeGeneration',
      'adapterGeneration',
    ]) {
      if (m[key] != null) {
        _nativeInt(m[key], positive: true);
      }
    }
    for (final value in links) {
      DiagnosticExternalLink.fromJson(_map(value));
    }
    if (!_nativeOps.containsKey(op) ||
        !_nativePhases.containsKey(phase) ||
        !_nativeOutcomes.containsKey(outcome) ||
        !_nativeReasons.containsKey(reason)) {
      throw const _UnknownNativeCode();
    }
    if (_nativePhases[phase] == DiagnosticExternalPhase.terminal &&
        outcome == 0) {
      throw const FormatException('Missing terminal outcome');
    }
    int? optional(String key) =>
        m[key] == null ? null : _nativeInt(m[key], positive: true);
    return DiagnosticExternalRecord._(
      schemaVersion,
      _nativeInt(m['sequence'], positive: true),
      _nativeInt(m['monotonicNanos']),
      op,
      phase,
      outcome,
      reason,
      _nativeOps[op]!,
      _nativePhases[phase]!,
      _nativeOutcomes[outcome],
      _nativeReasons[reason]!,
      optional('span'),
      optional('parent'),
      List.unmodifiable(
        links.map((v) => DiagnosticExternalLink.fromJson(_map(v))),
      ),
      optional('engineGeneration'),
      optional('nodeGeneration'),
      optional('adapterGeneration'),
      Map.unmodifiable({
        for (final e in measures.entries)
          _nativeMeasures[e.key]!: e.value as num,
      }),
      Map.unmodifiable({
        for (final e in flags.entries) _nativeFlags[e.key]!: e.value as bool,
      }),
    );
  }
  Map<String, Object?> toJson() => {
    'sequence': sequence,
    'monotonicNanos': monotonicNanos,
    'operationCode': operationCode,
    'phaseCode': phaseCode,
    'outcomeCode': outcomeCode,
    'reasonCode': reasonCode,
    if (span != null) 'span': span,
    if (parent != null) 'parent': parent,
    'links': links.map((l) => l.toJson()).toList(),
    if (engineGeneration != null) 'engineGeneration': engineGeneration,
    if (nodeGeneration != null) 'nodeGeneration': nodeGeneration,
    if (adapterGeneration != null) 'adapterGeneration': adapterGeneration,
    'measures': {
      for (final e in measures.entries)
        _nativeMeasures.entries.firstWhere((p) => p.value == e.key).key:
            e.value,
    },
    'flags': {
      for (final e in flags.entries)
        _nativeFlags.entries.firstWhere((p) => p.value == e.key).key: e.value,
    },
  };
}

class DiagnosticExternalCoverage {
  DiagnosticExternalCoverage(this.component, this.state, this.reason);
  final DiagnosticExternalComponent component;
  final DiagnosticCoverage state;
  final DiagnosticReason reason;
  Map<String, Object?> toJson() => {
    'component': component.name,
    'state': state.name,
    'reason': reason.name,
  };
  factory DiagnosticExternalCoverage.fromJson(Map<String, dynamic> m) {
    _keys(m, {'component', 'state', 'reason'});
    return DiagnosticExternalCoverage(
      _enum(DiagnosticExternalComponent.values, m['component']),
      _enum(DiagnosticCoverage.values, m['state']),
      _enum(DiagnosticReason.values, m['reason']),
    );
  }
}

class DiagnosticExternalBatch {
  DiagnosticExternalBatch._(
    this.streamId,
    this.generation,
    this.clockDomain,
    this.wallAnchorMillis,
    this.monotonicAnchorNanos,
    this.firstSequence,
    this.lastSequence,
    this.producedThrough,
    this.loss,
    this.coverage,
    this.records,
    this.sourceSequences,
    this.more,
    this.unmappedRecords,
    this.status,
  );
  final int streamId, generation, producedThrough, unmappedRecords;
  final int? wallAnchorMillis, monotonicAnchorNanos;
  final DiagnosticExternalStatus status;
  final int? firstSequence, lastSequence;
  final DiagnosticClockDomain? clockDomain;
  final Map<DiagnosticExternalLoss, int> loss;
  final List<DiagnosticExternalCoverage> coverage;
  final List<DiagnosticExternalRecord> records;
  final List<int> sourceSequences;
  final bool more;
  factory DiagnosticExternalBatch.unavailable({
    required DiagnosticExternalSource source,
    required DiagnosticReason reason,
    bool unsupported = false,
  }) => DiagnosticExternalBatch._(
    source.streamId,
    source.generation,
    null,
    null,
    null,
    null,
    null,
    0,
    const {},
    List.unmodifiable([
      for (final c in DiagnosticExternalComponent.values)
        DiagnosticExternalCoverage(
          c,
          unsupported
              ? DiagnosticCoverage.unsupported
              : DiagnosticCoverage.unavailable,
          reason,
        ),
    ]),
    const [],
    const [],
    false,
    0,
    unsupported
        ? DiagnosticExternalStatus.unsupported
        : DiagnosticExternalStatus.unavailable,
  );
  factory DiagnosticExternalBatch.fromNativeJson(
    Map<String, dynamic> m, {
    required DiagnosticLimits limits,
  }) {
    _keys(m, {
      'schemaVersion',
      'streamId',
      'generation',
      'clockDomain',
      'wallAnchorMillis',
      'monotonicAnchorNanos',
      'firstSequence',
      'lastSequence',
      'producedThrough',
      'loss',
      'coverage',
      'records',
      'more',
      'status',
    });
    final schemaVersion = m['schemaVersion'];
    if (schemaVersion != 1 && schemaVersion != 2) {
      throw const FormatException('Unknown native schema');
    }
    final status = _enum(DiagnosticExternalStatus.values, m['status']);
    final sourceId = _nativeInt(m['streamId'], positive: true),
        generation = _nativeInt(m['generation'], positive: true);
    if (status == DiagnosticExternalStatus.staleGeneration ||
        status == DiagnosticExternalStatus.unavailable ||
        status == DiagnosticExternalStatus.unsupported) {
      _keys(m, {
        'schemaVersion',
        'streamId',
        'generation',
        'status',
        'records',
      });
      if ((m['records'] as List).isNotEmpty) {
        throw const FormatException('Unavailable source carries records');
      }
      return DiagnosticExternalBatch._(
        sourceId,
        generation,
        null,
        null,
        null,
        null,
        null,
        0,
        const {},
        status == DiagnosticExternalStatus.staleGeneration
            ? const []
            : List.unmodifiable([
                for (final c in DiagnosticExternalComponent.values)
                  DiagnosticExternalCoverage(
                    c,
                    status == DiagnosticExternalStatus.unsupported
                        ? DiagnosticCoverage.unsupported
                        : DiagnosticCoverage.unavailable,
                    status == DiagnosticExternalStatus.unsupported
                        ? DiagnosticReason.nativeUnsupported
                        : DiagnosticReason.nativeUnknown,
                  ),
              ]),
        const [],
        const [],
        false,
        0,
        status,
      );
    }
    if (m['clockDomain'] != DiagnosticClockDomain.rustProcessMonotonic.name) {
      throw const FormatException('Unknown native clock');
    }
    final wall = _nativeInt(m['wallAnchorMillis']),
        anchor = _nativeInt(m['monotonicAnchorNanos']);
    _nativeInt(m['producedThrough']);
    final raw = m['records'] as List;
    if (raw.length > limits.maxRecords) {
      throw const FormatException('Native batch exceeds record limit');
    }
    final records = <DiagnosticExternalRecord>[], sequences = <int>[];
    var unmapped = 0, previous = 0;
    for (final value in raw) {
      final row = _map(value);
      final sequence = _nativeInt(row['sequence'], positive: true);
      if (sequence <= previous) {
        throw const FormatException('Native batch is out of order');
      }
      previous = sequence;
      sequences.add(sequence);
      try {
        records.add(
          DiagnosticExternalRecord.fromNativeJson(
            row,
            schemaVersion: schemaVersion as int,
          ),
        );
      } on _UnknownNativeCode {
        unmapped++;
      }
    }
    final first = m['firstSequence'] == null
        ? null
        : _nativeInt(m['firstSequence'], positive: true);
    final last = m['lastSequence'] == null
        ? null
        : _nativeInt(m['lastSequence'], positive: true);
    final produced = _nativeInt(m['producedThrough']);
    if ((sequences.isEmpty && (first != null || last != null)) ||
        (sequences.isNotEmpty &&
            (first != sequences.first ||
                last != sequences.last ||
                produced < sequences.last))) {
      throw const FormatException('Invalid native batch range');
    }
    final loss = _map(m['loss']);
    _keys(loss, DiagnosticExternalLoss.values.map((v) => v.name).toSet());
    if (loss.length != DiagnosticExternalLoss.values.length) {
      throw const FormatException('Unknown native loss availability');
    }
    final rawCoverage = m['coverage'] as List;
    if (rawCoverage.length > DiagnosticExternalComponent.values.length) {
      throw const FormatException('Native coverage exceeds limit');
    }
    const components = {
      1: DiagnosticExternalComponent.prns,
      2: DiagnosticExternalComponent.reticulum,
      3: DiagnosticExternalComponent.cacheSync,
      4: DiagnosticExternalComponent.platformBle,
    };
    const states = {
      0: DiagnosticCoverage.notIntegrated,
      1: DiagnosticCoverage.supportedDisabled,
      2: DiagnosticCoverage.recording,
      3: DiagnosticCoverage.unavailable,
      4: DiagnosticCoverage.unsupported,
    };
    final coverage = <DiagnosticExternalCoverage>[];
    for (final value in rawCoverage) {
      final c = _map(value);
      _keys(c, {'componentCode', 'stateCode', 'reasonCode'});
      final component = components[c['componentCode']],
          state = states[c['stateCode']],
          reason = _nativeReasons[c['reasonCode']];
      if (component == null ||
          state == null ||
          reason == null ||
          coverage.any((v) => v.component == component)) {
        throw const FormatException('Unknown/duplicate native coverage');
      }
      coverage.add(DiagnosticExternalCoverage(component, state, reason));
    }
    // Closed field types have been validated before serialization/allocation of the byte-bound check.
    if (utf8.encode(jsonEncode(m)).length > limits.maxBatchBytes) {
      throw const FormatException('Native batch exceeds byte limit');
    }
    return DiagnosticExternalBatch._(
      _nativeInt(m['streamId'], positive: true),
      _nativeInt(m['generation'], positive: true),
      DiagnosticClockDomain.rustProcessMonotonic,
      wall,
      anchor,
      first,
      last,
      produced,
      Map.unmodifiable({
        for (final e in loss.entries)
          _enum(DiagnosticExternalLoss.values, e.key): _nativeInt(e.value),
      }),
      List.unmodifiable(coverage),
      List.unmodifiable(records),
      List.unmodifiable(sequences),
      m['more'] as bool,
      unmapped,
      status,
    );
  }
}

/// Original source clock and local references. Never a link to the drain caller.
class DiagnosticExternalOrigin {
  DiagnosticExternalOrigin(
    this.source,
    this.wallAnchorMillis,
    this.monotonicAnchorNanos,
    this.record,
  );
  final DiagnosticExternalSource source;
  final int wallAnchorMillis, monotonicAnchorNanos;
  final DiagnosticExternalRecord record;
  Map<String, Object?> toJson() => {
    if (record.schemaVersion != 1) 'schemaVersion': record.schemaVersion,
    'source': source.toJson(),
    'wallAnchorMillis': wallAnchorMillis,
    'monotonicAnchorNanos': monotonicAnchorNanos,
    'record': record.toJson(),
  };
  factory DiagnosticExternalOrigin.fromJson(Map<String, dynamic> m) {
    _keys(m, {
      'schemaVersion',
      'source',
      'wallAnchorMillis',
      'monotonicAnchorNanos',
      'record',
    });
    final schemaVersion = m['schemaVersion'] ?? 1;
    if (schemaVersion != 1 && schemaVersion != 2) {
      throw const FormatException('Unknown native schema');
    }
    final s = _map(m['source']);
    _keys(s, {'streamId', 'generation', 'clockDomain'});
    final source = DiagnosticExternalSource._(
      null,
      -1,
      _nativeInt(s['streamId'], positive: true),
      _nativeInt(s['generation'], positive: true),
      _enum(DiagnosticClockDomain.values, s['clockDomain']),
    );
    return DiagnosticExternalOrigin(
      source,
      _nativeInt(m['wallAnchorMillis']),
      _nativeInt(m['monotonicAnchorNanos']),
      DiagnosticExternalRecord.fromNativeJson(
        _map(m['record']),
        schemaVersion: schemaVersion as int,
      ),
    );
  }
}

class DiagnosticExternalAdmission {
  const DiagnosticExternalAdmission(
    this.kind, {
    this.acceptedRecords = 0,
    this.rejectedRecords = 0,
  });
  final DiagnosticExternalAdmissionKind kind;
  final int acceptedRecords, rejectedRecords;
}

class DiagnosticExternalSnapshot {
  DiagnosticExternalSnapshot._(
    this.source,
    this.wallAnchorMillis,
    this.monotonicAnchorNanos,
    this.producedThrough,
    this.drainedThrough,
    this.lastAcceptedSequence,
    this.more,
    this.loss,
    this.coverage,
    this.dartRejectedRecords,
    this.unmappedRecords,
    this.rejectedBatches,
    this.status,
  );
  final DiagnosticExternalSource source;
  final int? wallAnchorMillis, monotonicAnchorNanos, lastAcceptedSequence;
  final int? producedThrough, drainedThrough;
  final int dartRejectedRecords, unmappedRecords, rejectedBatches;
  final bool more;
  final DiagnosticExternalStatus? status;
  final Map<DiagnosticExternalLoss, int> loss;
  final List<DiagnosticExternalCoverage> coverage;
  Map<String, Object?> toJson() => {
    'source': source.toJson(),
    'wallAnchorMillis': wallAnchorMillis,
    'monotonicAnchorNanos': monotonicAnchorNanos,
    'producedThrough': producedThrough,
    'drainedThrough': drainedThrough,
    'lastAcceptedSequence': lastAcceptedSequence,
    'more': more,
    'loss': {for (final e in loss.entries) e.key.name: e.value},
    'coverage': coverage.map((v) => v.toJson()).toList(),
    'status': status?.name,
    'dartRejectedRecords': dartRejectedRecords,
    'unmappedRecords': unmappedRecords,
    'rejectedBatches': rejectedBatches,
  };
  factory DiagnosticExternalSnapshot.fromJson(Map<String, dynamic> m) {
    _keys(m, {
      'source',
      'wallAnchorMillis',
      'monotonicAnchorNanos',
      'producedThrough',
      'drainedThrough',
      'lastAcceptedSequence',
      'more',
      'loss',
      'coverage',
      'status',
      'dartRejectedRecords',
      'unmappedRecords',
      'rejectedBatches',
    });
    final s = _map(m['source']);
    _keys(s, {'streamId', 'generation', 'clockDomain'});
    final source = DiagnosticExternalSource._(
      null,
      -1,
      _nativeInt(s['streamId'], positive: true),
      _nativeInt(s['generation'], positive: true),
      _enum(DiagnosticClockDomain.values, s['clockDomain']),
    );
    int? optional(String key) => m[key] == null ? null : _nativeInt(m[key]);
    final loss = _map(m['loss']);
    _keys(loss, DiagnosticExternalLoss.values.map((v) => v.name).toSet());
    return DiagnosticExternalSnapshot._(
      source,
      optional('wallAnchorMillis'),
      optional('monotonicAnchorNanos'),
      optional('producedThrough'),
      optional('drainedThrough'),
      optional('lastAcceptedSequence'),
      m['more'] as bool,
      Map.unmodifiable({
        for (final e in loss.entries)
          _enum(DiagnosticExternalLoss.values, e.key): _nativeInt(e.value),
      }),
      List.unmodifiable(
        (m['coverage'] as List).map(
          (v) => DiagnosticExternalCoverage.fromJson(_map(v)),
        ),
      ),
      _nativeInt(m['dartRejectedRecords']),
      _nativeInt(m['unmappedRecords']),
      _nativeInt(m['rejectedBatches']),
      m['status'] == null
          ? null
          : _enum(DiagnosticExternalStatus.values, m['status']),
    );
  }
}

class _ExternalState {
  _ExternalState(this.source);
  final DiagnosticExternalSource source;
  int? wall, anchor, retained;
  int? produced, drained;
  int rejected = 0, unmapped = 0, rejectedBatches = 0;
  bool more = false;
  DiagnosticExternalStatus? status;
  final loss = <DiagnosticExternalLoss, int>{};
  List<DiagnosticExternalCoverage> coverage = const [];
  final seen = <int>{};
  final order = Queue<int>();
  DiagnosticExternalSnapshot snapshot() => DiagnosticExternalSnapshot._(
    source,
    wall,
    anchor,
    produced,
    drained,
    retained,
    more,
    Map.unmodifiable(loss),
    List.unmodifiable(coverage),
    rejected,
    unmapped,
    rejectedBatches,
    status,
  );
}

int _externalGeneration = 0;
