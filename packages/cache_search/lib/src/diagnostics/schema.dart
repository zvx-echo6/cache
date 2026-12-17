part of '../../diagnostics.dart';

const diagnosticSchemaVersion = 1;

enum DiagnosticPlatform {
  android,
  ios,
  linux,
  macos,
  windows,
  browser,
  server,
  unknown,
}

enum DiagnosticStream {
  application,
  coreWorker,
  modelWorker,
  background,
  server,
  native,
  platform,
}

enum DiagnosticComponent {
  application,
  core,
  models,
  tools,
  search,
  library,
  downloads,
  maps,
  location,
  navigation,
  car,
  sources,
  background,
  sharing,
  notebooks,
  firstAid,
  settings,
  updates,
  guide,
  native,
}

enum DiagnosticCoverage {
  notIntegrated,
  supportedDisabled,
  recording,
  unavailable,
  unsupported,
}

enum DiagnosticOutcome {
  succeeded,
  completedUnknown,
  failed,
  timedOut,
  cancelled,
  skipped,
  held,
  staleResult,
  unfinished,
}

enum DiagnosticOperation {
  appStartup,
  lifecycle,
  coreCall,
  coreWorker,
  httpCall,
  modelLoad,
  modelUnload,
  modelGenerate,
  toolCall,
  search,
  ingest,
  job,
  download,
  verify,
  publish,
  readerOpen,
  readerRender,
  location,
  navigation,
  carCapability,
  sourceFetch,
  backgroundRun,
  sharing,
  notebookImport,
  permission,
  settingsRead,
  settingsWrite,
  updateCheck,
  assetLoad,
  cprFeedback,
  tcccRead,
  tcccWrite,
  tcccExport,
  nativeEvent,
}

enum DiagnosticSuboperation {
  regionAdd,
  regionStatus,
  regionPackFetch,
  regionPackPublish,
  regionPackRemoteFetch,
  pdfPrepare,
  pdfList,
  pdfOpenIndex,
  pdfReadEntry,
  pdfSample,
  pdfEstimate,
  pdfSaveStart,
  downloadFile,
  downloadMirror,
  downloadVerify,
  modelDownloadStart,
  modelDownloadRun,
  modelDownloadRemoteStart,
  modelDownloadRemoteRefresh,
  modelPublish,
  regionDownloadResume,
  ingestClassifier,
  ingestProbe,
  ingestOperation,
  watchScheduleDetect,
  watchScheduleAdd,
  watchDetect,
  watchReadFolders,
  watchAdd,
  watchHandOff,
  watchContextWrite,
  nativeBleSession,
  nativeBleDiscovery,
  nativeBleConnection,
  nativeBleGreeting,
  nativeBleAdmission,
  nativeBleIo,
  nativeBleClose,
  nativeRnsPath,
  nativeRnsLink,
  nativeRnsIdentify,
  nativeCacheHello,
  nativeSyncRequest,
  nativeRnsResource,
  nativeBlobWindow,
  nativeBlobVerify,
  nativeFilePublish,
  nativeSyncRound,
  nativeSyncPolicy,
  none,
  unknown,
  searchLibrary,
  searchPlacesSaved,
  searchPlacesNearby,
  searchMapLayers,
  searchProvider,
  coreOpen,
  coreVersion,
  coreMapSearch,
  coreMapRoute,
  coreMapProgress,
  coreMapVoiceNotes,
  corePlacesRefresh,
  coreSavedPlaces,
  coreSavePlace,
  coreDeleteSavedPlace,
  coreSetSources,
  coreOpenTimings,
  coreRejected,
  coreStatus,
  coreSearch,
  coreRead,
  coreReadDocument,
  coreZimGet,
  coreZimMainPage,
  coreZimIllustration,
  coreSuggest,
  coreConvNew,
  coreConvFormat,
  coreConvIds,
  coreConvImport,
  coreConvExport,
  coreConvTool,
  coreSetLocation,
  coreClearLocation,
  coreSetWeb,
  coreToolSchemas,
  coreActSetDefinitions,
  coreActSetModulesOff,
  coreActResolve,
  coreConvActFinish,
  coreConvActOutcome,
  coreNotebook,
  coreHasPdfIndex,
  coreZimPdfs,
  corePdfIndex,
  coreHasCaptionsSearch,
  coreCaptionsSearch,
  coreShelves,
  coreUserLayers,
  corePlacesList,
  corePlaceSave,
  corePlaceDelete,
  coreLiveSources,
  coreLiveFetch,
  coreLiveFetchStart,
  coreLayersRefreshStart,
  coreLiveGet,
  coreLiveSetFetchPolicy,
  coreLiveSetKey,
  coreLivePreview,
  coreLayers,
  coreConvFree,
  coreJobStart,
  coreJobProgress,
  coreJobCancel,
  coreJobSet,
  coreJobFree,
  coreClose,
  toolSearch,
  toolRead,
  toolNavigate,
  toolNearby,
  toolLocate,
  toolLiveData,
  toolCalculate,
  toolAct,
  toolWebSearch,
  modelLoad,
  modelGenerate,
  rnsPeerBinding,
  rnsIndex,
  rnsFile,
  bleScan,
  bleConnect,
  bleGreeting,
  bleClose,
  platformPermission,
  settingPersist,
  updateCheck,
  assetLoad,
  modelWorkerStart,
  modelWorkerExit,
  modelWarm,
  modelWarmCheck,
  modelUnload,
  modelStop,
  searchEmbed,
  searchEmbedWarm,
  searchEmbedRelease,
  searchModelServerRefresh,
  searchModelServerEnsure,
  searchModelWarmLoad,
  searchModelVector,
  backgroundModelRelease,
  askIdleModelRelease,
  backgroundDispatch,
  backgroundTaskRun,
  locationChatPrepare,
  locationCurrentFix,
  locationInitialize,
  locationPermissionCheck,
  locationPermissionPrompt,
  locationRequest,
  locationResume,
  locationServiceCheck,
  locationStreamHealth,
  locationStreamStop,
  locationStreamSubscribe,
  navGuidanceAddStop,
  navGuidanceStart,
  navGuidanceStop,
  navGuidanceSummary,
  navPositionStreamFailure,
  navProgressFailure,
  navReroute,
  navRoutePreview,
  navSavedPlaces,
  navSearch,
  syncBackgroundAdmission,
  syncBackgroundClose,
  syncBackgroundConfigRead,
  syncBackgroundConfigWrite,
  syncBackgroundFilesRead,
  syncBackgroundLateClose,
  syncBackgroundOpen,
  syncBackgroundRefresh,
  syncBackgroundRound,
  syncBackgroundRun,
  syncBackgroundSchedule,
  weatherAlertDelivery,
  weatherAlertsCheck,
  weatherBackgroundRun,
  weatherBackgroundSchedule,
  weatherCacheBorrow,
  weatherCatalogueRefresh,
  weatherDefinitionCheck,
  weatherDueCheck,
  weatherFetch,
  weatherFetchHere,
  weatherForegroundTick,
  weatherPushPolicy,
  weatherRateWait,
  weatherRead,
  weatherRegisterSources,
  weatherStart,
  weatherUpdate,
  weatherUpdateSource,
  apiKeyCheck,
  apiKeyRead,
  apiKeyRemove,
  apiKeyRescan,
  apiKeySave,
  apiKeyTest,
  carBridgeClose,
  carBridgeStart,
  carConnection,
  carDriveStart,
  carDriveStop,
  carNavigate,
  carPrompt,
  carPromptDone,
  carPromptStop,
  carReadyWait,
  carRequestAddStop,
  carRequestDirections,
  carRequestNavigate,
  carRequestStart,
  carRequestStop,
  carRequestUnknown,
  carSavedPlaces,
  carSearch,
  carSendFailure,
  carSpeak,
  carStyle,
  carSupportCheck,
  cprBuzzFailure,
  cprCueFailure,
  cprFeedbackBegin,
  cprFeedbackEnd,
  cprFeedbackFailure,
  cprSessionRelease,
  cprSessionStart,
  cprSessionStop,
  cprTickFailure,
  settingsInit,
  settingsParse,
  settingsRead,
  settingsReload,
  settingsUnreadablePreserve,
  settingsWrite,
  tcccDelete,
  tcccList,
  tcccPdfBuild,
  tcccPdfExport,
  tcccPublish,
  tcccRead,
  tcccSave,
  updateReleaseCheck,
  updateReleaseFetch,
  updateReleaseParse,
  videoAdoptJobs,
  videoAuthMethods,
  videoBrowseChannels,
  videoBrowseList,
  videoCaptionsFetch,
  videoCoreClose,
  videoCoreOpen,
  videoDetails,
  videoDownloadCancel,
  videoDownloadPause,
  videoDownloadRemove,
  videoDownloadStart,
  videoDownloadTerminal,
  videoInit,
  videoInstanceAdd,
  videoInstanceRemove,
  videoLogin,
  videoLoginExternal,
  videoLogout,
  videoRefresh,
  videoRepair,
  videoResolve,
  videoSavedDelete,
  videoSearch,
  videoTokenRead,
  videoTokenRefresh,
  videoTokenWrite,
  weatherKeyCheck,
  weatherKeyApply,
  webSearchInit,
  webSearchCheck,
  webSearchApply,
}

enum DiagnosticPhase {
  queued,
  admitted,
  running,
  waiting,
  retrying,
  received,
  verified,
  published,
  imported,
  applied,
  ignored,
  progress,
  decided,
  firstPartial,
  stopRequested,
}

enum DiagnosticReason {
  coreBadJson,
  coreNotFound,
  coreConflict,
  coreExpired,
  coreIndexMissing,
  coreIndexStale,
  coreBusy,
  coreUnsupported,
  coreIo,
  coreCancelled,
  coreNoSpace,
  coreDamaged,
  coreNotConfigured,
  coreFetchFailed,
  coreQuota,
  coreKeyMissing,
  coreBadResponse,
  coreAuthFailed,
  coreOtpRequired,
  coreLimitExceeded,
  coreOffline,
  coreNotPdf,
  coreLocked,
  coreEmbed,
  coreNoText,
  coreInternal,
  coreUnauthorized,
  nativeNone,
  nativeUnknown,
  nativeMalformedReply,
  nativeProviderMissing,
  nativeProviderNotReady,
  nativeProviderRefused,
  nativeStoreNotReady,
  nativeNetworkDisallowed,
  nativeWinnerSelected,

  nativeUnsupported,
  nativeFeatureNotCompiled,
  nativeForeignSubscriber,
  nativeOwnerUnknown,
  nativeStaleGeneration,
  nativePermissionDenied,
  nativeRadioDisabled,
  nativeControlMalformed,
  nativeControlChannelClosed,
  nativeInitialControlSendFailed,
  nativeReplyControlSendFailed,
  nativeHandshakeTimedOut,
  nativeSelfConnection,
  nativeDiscoveryGroupMismatch,
  nativeWrongGreetingPhase,
  nativeRemoteControlClose,
  nativeHandshakeCapacity,
  nativePeerCapacity,
  nativeDuplicateRetained,
  nativeKeeperEviction,
  nativeRoleRedial,
  nativeLocalTeardown,
  nativeAttRadioDisabled,
  nativeAttSessionCapacity,
  nativeAttInboundQueue,
  nativeAttControlQueue,
  nativeAttDataBudget,
  nativeAttOffset,
  nativeAttValueLength,
  nativeAttProfile,
  nativeReceiveClosed,
  nativeSendFailed,
  nativeInvalidFrame,
  nativeOsDisconnect,
  nativeNodeUnavailable,
  nativeNodeIneligible,
  nativeBindingAbsent,
  nativePeerNotAllowed,
  nativePathNotFound,
  nativeLinkEstablishFailed,
  nativeIdentifyFailed,
  nativeHelloRefused,
  nativeRequestDeadline,
  nativeNativeRequestFailed,
  nativeClassRefused,
  nativeFileCap,
  nativeWindowRateBudget,
  nativeWindowElapsedBudget,
  nativeProofInvalid,
  nativeStoreIo,
  nativePublishIo,
  nativeBufferFull,
  nativeIngressContended,
  nativeMappingExhausted,
  nativeNotRunning,
  none,
  unknown,
  exception,
  timeout,
  denied,
  unavailable,
  unsupported,
  policyHeld,
  offline,
  budget,
  cancelled,
  staleGeneration,
  lifecycle,
  decode,
  transport,
  verification,
  io,
  capacity,
  workerExit,
  recordingStopped,
  navNoRoute,
  navTooFar,
  navOutOfCoverage,
  navNoRoadData,
  navRouteTooLong,
  navUpstreamTimeout,
  navNotSetUp,
}

enum DiagnosticMeasure {
  nativeElapsedNs,
  nativeQueuedNs,
  nativeRunNs,
  nativeBytes,
  nativeVerifiedBytes,
  nativePublishedBytes,
  nativeRequestedStartChunk,
  nativeRequestedEndChunk,
  nativeWindowCount,
  nativeSkippedWindowCount,
  nativeAttemptCount,
  nativeNativeMemberCount,
  nativeQueueItems,
  nativeQueueBytes,
  nativeRetainedBytes,
  nativeRttMs,
  nativeRateBytesPerSecond,
  nativeNativeStatusCode,
  nativeControlKindCode,
  nativeTransportKindCode,
  nativeRequestKindCode,
  nativeInterfaceKindCode,
  nativeLocalSpeedClassCode,
  nativeRemoteSpeedClassCode,
  nativeDroppedRecords,
  nativeSuppressedRecords,
  nativeCoalescedEvents,
  count,
  bytes,
  total,
  completed,
  queuedMicros,
  runMicros,
  elapsedMicros,
  requestId,
  jobId,
  engineId,
  nativeCode,
  osCode,
  attempt,
  generation,
  ageMillis,
  accuracyMetres,
  phaseCode,
  reasonCode,
  startChunk,
  endChunk,
  verifiedBytes,
  suppressed,
  promptTokens,
  generatedTokens,
  reusedTokens,
  queuePosition,
  questionId,
  locationFixCount,
  locationStreamErrorCount,
  navigationProgressCount,
  navigationProgressErrorCount,
  navigationRerouteFailureCount,
  navigationRerouteHeldCount,
  nativeRequestFailureCode,
  nativeProviderVerdictCode,
  nativeResponseSubmissionCode,
  nativeRnsLinkAlias,
  nativeRequestSubscriptionId,
  nativeSelectedSessionId,
  nativeSessionSubscriptionId,
}

enum DiagnosticFlag {
  nativeEligibleNode,
  nativeRuntimeBindingPresent,
  nativePathKnown,
  nativeNativeMembersKnown,
  nativePolicyIpAllowed,
  nativeRadioEnabled,
  nativeDialed,
  nativeKeeper,
  nativeInbound,
  nativeLocalAssociationKnown,
  nativeRemoteAssociationKnown,
  nativeResultApplied,
  nativeCoverageAvailable,
  available,
  enabled,
  cached,
  verified,
  published,
  applied,
  foreground,
  network,
  ipAllowed,
  confirmed,
  bindingPresent,
  cancelled,
  truncated,
  nativeDataOpen,
}

enum DiagnosticLoss {
  recordTooLarge,
  queueFull,
  bufferEvicted,
  inFlightFull,
  writeFailed,
  writeTimedOut,
  lateWrite,
  staleCallback,
  duplicateTerminal,
  invalidRecord,
  notSubmitted,
  externalRejected,
  externalUnknownCode,
  recoveryInFlightFull,
}

enum DiagnosticRecordKind {
  recordingStart,
  spanStart,
  spanEvent,
  spanEnd,
  coverage,
  recordingStop,
  external,
  externalCheckpoint,
}

enum DiagnosticPersistence { unknown, flushed, failed }

enum DiagnosticWriteFailure {
  none,
  io,
  timeout,
  closed,
  unsupported,
  corrupt,
  unknown,
}

enum DiagnosticLibrary { searchCore, llama, prns, prnsFfi, platform }

T _enum<T extends Enum>(Iterable<T> values, Object? name) {
  for (final value in values) {
    if (value.name == name) {
      return value;
    }
  }
  throw const FormatException('Unknown diagnostic code');
}

void _keys(Map<String, dynamic> m, Set<String> allowed) {
  if (m.keys.any((k) => !allowed.contains(k))) {
    throw const FormatException('Unknown diagnostic field');
  }
}

Map<String, dynamic> _map(Object? o) => (o as Map).cast<String, dynamic>();
String _hexId(String s, int length) {
  if (s.length != length ||
      !RegExp(r'^[0-9a-f]+$').hasMatch(s) ||
      !s.contains(RegExp('[1-9a-f]'))) {
    throw const FormatException('Invalid diagnostic identifier');
  }
  return s;
}

/// Explicit fixture/release limits. This library chooses no shipped quota.
class DiagnosticLimits {
  DiagnosticLimits({
    required this.maxRecords,
    required this.maxRetainedBytes,
    required this.maxRecordBytes,
    required this.maxInFlight,
    required this.maxQueuedBytes,
    required this.maxBatchBytes,
    required this.maxSegmentBytes,
    required this.maxSegments,
    required this.writeTimeout,
  }) {
    if ([
          maxRecords,
          maxRetainedBytes,
          maxRecordBytes,
          maxInFlight,
          maxQueuedBytes,
          maxBatchBytes,
          maxSegmentBytes,
          maxSegments,
        ].any((v) => v <= 0) ||
        maxRecordBytes > maxBatchBytes ||
        maxBatchBytes > maxQueuedBytes ||
        maxRecordBytes > maxRetainedBytes ||
        maxRecordBytes > maxSegmentBytes ||
        maxSegmentBytes * maxSegments + 2 * maxRetainedBytes >
            9007199254740991 ||
        writeTimeout <= Duration.zero) {
      throw ArgumentError('Invalid diagnostic limits');
    }
  }
  final int maxRecords,
      maxRetainedBytes,
      maxRecordBytes,
      maxInFlight,
      maxQueuedBytes,
      maxBatchBytes,
      maxSegmentBytes,
      maxSegments;
  final Duration writeTimeout;

  /// Stable schema spool bytes: segments plus one bounded manifest.
  int get maxSpoolRetainedBytes =>
      maxSegments * maxSegmentBytes + maxRetainedBytes;

  /// Peak logical file bytes including the atomic manifest replacement.
  /// Filesystem allocation/metadata overhead is outside this logical-byte bound.
  int get maxSpoolWriteBytes => maxSpoolRetainedBytes + maxRetainedBytes;
}

class DiagnosticVersion {
  DiagnosticVersion(this.major, this.minor, this.patch) {
    if ([major, minor, patch].any((n) => n < 0)) {
      throw ArgumentError('Invalid version');
    }
  }
  final int major, minor, patch;
  List<int> toJson() => [major, minor, patch];
  factory DiagnosticVersion.fromJson(Object? o) {
    final a = o as List;
    if (a.length != 3) {
      throw const FormatException('Invalid version');
    }
    return DiagnosticVersion(a[0] as int, a[1] as int, a[2] as int);
  }
}

class DiagnosticResource {
  DiagnosticResource({
    required this.build,
    required this.platform,
    required this.stream,
    required this.generation,
    String? sourceRevision,
    Map<DiagnosticLibrary, DiagnosticVersion> versions = const {},
  }) : sourceRevision = sourceRevision == null
           ? null
           : _hexId(sourceRevision, 40),
       versions = Map.unmodifiable(versions) {
    if (build < 0 || generation < 0) {
      throw ArgumentError('Invalid resource generation');
    }
  }
  final int build, generation;
  final DiagnosticPlatform platform;
  final DiagnosticStream stream;
  final String? sourceRevision;
  final Map<DiagnosticLibrary, DiagnosticVersion> versions;
  Map<String, Object?> toJson() => {
    'build': build,
    'platform': platform.name,
    'stream': stream.name,
    'generation': generation,
    'source_revision': sourceRevision,
    'versions': {
      for (final e in versions.entries) e.key.name: e.value.toJson(),
    },
  };
  factory DiagnosticResource.fromJson(Map<String, dynamic> m) {
    _keys(m, {
      'build',
      'platform',
      'stream',
      'generation',
      'source_revision',
      'versions',
    });
    return DiagnosticResource(
      build: m['build'] as int,
      platform: _enum(DiagnosticPlatform.values, m['platform']),
      stream: _enum(DiagnosticStream.values, m['stream']),
      generation: m['generation'] as int,
      sourceRevision: m['source_revision'] as String?,
      versions: {
        for (final e in _map(m['versions']).entries)
          _enum(DiagnosticLibrary.values, e.key): DiagnosticVersion.fromJson(
            e.value,
          ),
      },
    );
  }
}

class DiagnosticContext {
  DiagnosticContext({
    required String recordingId,
    required String streamId,
    required this.generation,
    required String traceId,
    required String spanId,
  }) : recordingId = _hexId(recordingId, 32),
       streamId = _hexId(streamId, 16),
       traceId = _hexId(traceId, 32),
       spanId = _hexId(spanId, 16) {
    if (generation < 0) {
      throw ArgumentError('Invalid context generation');
    }
  }
  final String recordingId, streamId, traceId, spanId;
  final int generation;
  Map<String, Object?> toJson() => {
    'recording_id': recordingId,
    'stream_id': streamId,
    'generation': generation,
    'trace_id': traceId,
    'span_id': spanId,
  };
  factory DiagnosticContext.fromJson(Map<String, dynamic> m) {
    _keys(m, {
      'recording_id',
      'stream_id',
      'generation',
      'trace_id',
      'span_id',
    });
    return DiagnosticContext(
      recordingId: m['recording_id'] as String,
      streamId: m['stream_id'] as String,
      generation: m['generation'] as int,
      traceId: m['trace_id'] as String,
      spanId: m['span_id'] as String,
    );
  }
}

class DiagnosticRecord {
  DiagnosticRecord({
    required this.sequence,
    required this.kind,
    required this.context,
    required this.utcMicros,
    required this.monotonicMicros,
    this.operation,
    this.suboperation = DiagnosticSuboperation.none,
    this.parent,
    List<DiagnosticContext> links = const [],
    this.phase,
    this.outcome,
    this.reason = DiagnosticReason.none,
    this.elapsedMicros,
    Map<DiagnosticMeasure, num> measures = const {},
    Map<DiagnosticFlag, bool> flags = const {},
    this.component,
    this.coverage,
    this.external,
  }) : links = List.unmodifiable(links),
       measures = Map.unmodifiable(measures),
       flags = Map.unmodifiable(flags) {
    if (sequence < 1 ||
        links.length > 8 ||
        measures.values.any((v) => !v.isFinite) ||
        ((kind == DiagnosticRecordKind.spanStart ||
                kind == DiagnosticRecordKind.spanEvent ||
                kind == DiagnosticRecordKind.spanEnd) &&
            operation == null) ||
        (kind == DiagnosticRecordKind.spanEnd && outcome == null)) {
      throw ArgumentError('Invalid diagnostic record');
    }
  }
  final int sequence, utcMicros, monotonicMicros;
  final DiagnosticRecordKind kind;
  final DiagnosticContext context;
  final DiagnosticContext? parent;
  final List<DiagnosticContext> links;
  final DiagnosticOperation? operation;
  final DiagnosticSuboperation suboperation;
  final DiagnosticPhase? phase;
  final DiagnosticOutcome? outcome;
  final DiagnosticReason reason;
  final int? elapsedMicros;
  final Map<DiagnosticMeasure, num> measures;
  final Map<DiagnosticFlag, bool> flags;
  final DiagnosticComponent? component;
  final DiagnosticCoverage? coverage;
  final DiagnosticExternalOrigin? external;
  Map<String, Object?> toJson() => {
    if (external != null) 'external': external!.toJson(),
    'schema': diagnosticSchemaVersion,
    'sequence': sequence,
    'kind': kind.name,
    'context': context.toJson(),
    'suboperation': suboperation.name,
    'utc_us': utcMicros,
    'monotonic_us': monotonicMicros,
    if (operation != null) 'operation': operation!.name,
    if (parent != null) 'parent': parent!.toJson(),
    if (links.isNotEmpty) 'links': links.map((l) => l.toJson()).toList(),
    if (phase != null) 'phase': phase!.name,
    if (outcome != null) 'outcome': outcome!.name,
    'reason': reason.name,
    if (elapsedMicros != null) 'elapsed_us': elapsedMicros,
    'measures': {for (final e in measures.entries) e.key.name: e.value},
    'flags': {for (final e in flags.entries) e.key.name: e.value},
    if (component != null) 'component': component!.name,
    if (coverage != null) 'coverage': coverage!.name,
  };
  String get jsonLine => '${jsonEncode(toJson())}\n';
  int get encodedBytes => utf8.encode(jsonLine).length;
  factory DiagnosticRecord.fromJson(Map<String, dynamic> m) {
    _keys(m, {
      'external',
      'schema',
      'sequence',
      'kind',
      'context',
      'suboperation',
      'utc_us',
      'monotonic_us',
      'operation',
      'parent',
      'links',
      'phase',
      'outcome',
      'reason',
      'elapsed_us',
      'measures',
      'flags',
      'component',
      'coverage',
    });
    if (m['schema'] != diagnosticSchemaVersion) {
      throw const FormatException('Unknown diagnostic schema');
    }
    return DiagnosticRecord(
      sequence: m['sequence'] as int,
      kind: _enum(DiagnosticRecordKind.values, m['kind']),
      context: DiagnosticContext.fromJson(_map(m['context'])),
      utcMicros: m['utc_us'] as int,
      monotonicMicros: m['monotonic_us'] as int,
      suboperation: _enum(DiagnosticSuboperation.values, m['suboperation']),
      operation: m['operation'] == null
          ? null
          : _enum(DiagnosticOperation.values, m['operation']),
      parent: m['parent'] == null
          ? null
          : DiagnosticContext.fromJson(_map(m['parent'])),
      links: [
        for (final x in (m['links'] as List? ?? const []))
          DiagnosticContext.fromJson(_map(x)),
      ],
      phase: m['phase'] == null
          ? null
          : _enum(DiagnosticPhase.values, m['phase']),
      outcome: m['outcome'] == null
          ? null
          : _enum(DiagnosticOutcome.values, m['outcome']),
      reason: _enum(DiagnosticReason.values, m['reason']),
      elapsedMicros: m['elapsed_us'] as int?,
      measures: {
        for (final e in _map(m['measures']).entries)
          _enum(DiagnosticMeasure.values, e.key): e.value as num,
      },
      flags: {
        for (final e in _map(m['flags']).entries)
          _enum(DiagnosticFlag.values, e.key): e.value as bool,
      },
      component: m['component'] == null
          ? null
          : _enum(DiagnosticComponent.values, m['component']),
      coverage: m['coverage'] == null
          ? null
          : _enum(DiagnosticCoverage.values, m['coverage']),
      external: m['external'] == null
          ? null
          : DiagnosticExternalOrigin.fromJson(_map(m['external'])),
    );
  }
}

class DiagnosticOpenSpan {
  DiagnosticOpenSpan(
    this.context,
    this.operation,
    this.startedUtcMicros,
    this.startedMonotonicMicros, {
    this.suboperation = DiagnosticSuboperation.none,
  });
  final DiagnosticContext context;
  final DiagnosticOperation operation;
  final DiagnosticSuboperation suboperation;
  final int startedUtcMicros, startedMonotonicMicros;
  Map<String, Object?> toJson() => {
    'context': context.toJson(),
    'operation': operation.name,
    'suboperation': suboperation.name,
    'started_utc_us': startedUtcMicros,
    'started_monotonic_us': startedMonotonicMicros,
  };
  factory DiagnosticOpenSpan.fromJson(Map<String, dynamic> m) {
    _keys(m, {
      'context',
      'operation',
      'suboperation',
      'started_utc_us',
      'started_monotonic_us',
    });
    return DiagnosticOpenSpan(
      DiagnosticContext.fromJson(_map(m['context'])),
      _enum(DiagnosticOperation.values, m['operation']),
      m['started_utc_us'] as int,
      m['started_monotonic_us'] as int,
      suboperation: _enum(DiagnosticSuboperation.values, m['suboperation']),
    );
  }
}

class DiagnosticManifest {
  DiagnosticManifest({
    required this.resource,
    required String recordingId,
    required String streamId,
    required this.startedUtcMicros,
    required this.attemptedSequence,
    required this.recording,
    required this.persistence,
    required this.writeFailure,
    required Map<DiagnosticComponent, DiagnosticCoverage> coverage,
    required Map<DiagnosticLoss, int> loss,
    required List<DiagnosticOpenSpan> inFlight,
    List<DiagnosticExternalSnapshot> externalSources = const [],
    this.firstRetainedSequence,
    this.lastRetainedSequence,
    this.flushedThroughSequence,
    this.firstSpoolSequence,
    this.lastSpoolSequence,
    this.spoolEvictedRecords = 0,
    this.unacknowledgedRecords = 0,
    this.recovered = false,
    this.recoveryTruncated = false,
  }) : recordingId = _hexId(recordingId, 32),
       streamId = _hexId(streamId, 16),
       coverage = Map.unmodifiable(coverage),
       loss = Map.unmodifiable(loss),
       inFlight = List.unmodifiable(inFlight),
       externalSources = List.unmodifiable(externalSources);
  final DiagnosticResource resource;
  final String recordingId, streamId;
  final int startedUtcMicros, attemptedSequence;
  final bool recording, recovered, recoveryTruncated;
  final DiagnosticPersistence persistence;
  final DiagnosticWriteFailure writeFailure;
  final Map<DiagnosticComponent, DiagnosticCoverage> coverage;
  final Map<DiagnosticLoss, int> loss;
  final List<DiagnosticOpenSpan> inFlight;
  final List<DiagnosticExternalSnapshot> externalSources;
  final int? firstRetainedSequence,
      lastRetainedSequence,
      flushedThroughSequence,
      firstSpoolSequence,
      lastSpoolSequence;
  final int spoolEvictedRecords, unacknowledgedRecords;
  Map<String, Object?> toJson() => {
    'cache_technical_recording': diagnosticSchemaVersion,
    'resource': resource.toJson(),
    'recording_id': recordingId,
    'stream_id': streamId,
    'started_utc_us': startedUtcMicros,
    'attempted_sequence': attemptedSequence,
    'recording': recording,
    'persistence': persistence.name,
    'write_failure': writeFailure.name,
    'coverage': {for (final e in coverage.entries) e.key.name: e.value.name},
    'loss': {for (final e in loss.entries) e.key.name: e.value},
    'external_sources': externalSources.map((s) => s.toJson()).toList(),
    'in_flight': inFlight.map((s) => s.toJson()).toList(),
    'first_retained_sequence': firstRetainedSequence,
    'last_retained_sequence': lastRetainedSequence,
    'flushed_through_sequence': flushedThroughSequence,
    'first_spool_sequence': firstSpoolSequence,
    'last_spool_sequence': lastSpoolSequence,
    'recovered': recovered,
    'spool_evicted_records': spoolEvictedRecords,
    'unacknowledged_records': unacknowledgedRecords,
    'recovery_truncated': recoveryTruncated,
  };
  factory DiagnosticManifest.fromJson(Map<String, dynamic> m) {
    _keys(m, {
      'cache_technical_recording',
      'resource',
      'recording_id',
      'stream_id',
      'started_utc_us',
      'attempted_sequence',
      'recording',
      'persistence',
      'write_failure',
      'coverage',
      'loss',
      'external_sources',
      'in_flight',
      'first_retained_sequence',
      'last_retained_sequence',
      'flushed_through_sequence',
      'first_spool_sequence',
      'last_spool_sequence',
      'spool_evicted_records',
      'unacknowledged_records',
      'recovered',
      'recovery_truncated',
    });
    if (m['cache_technical_recording'] != diagnosticSchemaVersion) {
      throw const FormatException('Not a diagnostic spool');
    }
    return DiagnosticManifest(
      resource: DiagnosticResource.fromJson(_map(m['resource'])),
      recordingId: _hexId(m['recording_id'] as String, 32),
      streamId: _hexId(m['stream_id'] as String, 16),
      startedUtcMicros: m['started_utc_us'] as int,
      attemptedSequence: m['attempted_sequence'] as int,
      recording: m['recording'] as bool,
      persistence: _enum(DiagnosticPersistence.values, m['persistence']),
      writeFailure: _enum(DiagnosticWriteFailure.values, m['write_failure']),
      coverage: {
        for (final e in _map(m['coverage']).entries)
          _enum(DiagnosticComponent.values, e.key): _enum(
            DiagnosticCoverage.values,
            e.value,
          ),
      },
      loss: {
        for (final e in _map(m['loss']).entries)
          _enum(DiagnosticLoss.values, e.key): e.value as int,
      },
      externalSources: [
        for (final x in m['external_sources'] as List)
          DiagnosticExternalSnapshot.fromJson(_map(x)),
      ],
      inFlight: [
        for (final x in m['in_flight'] as List)
          DiagnosticOpenSpan.fromJson(_map(x)),
      ],
      firstRetainedSequence: m['first_retained_sequence'] as int?,
      lastRetainedSequence: m['last_retained_sequence'] as int?,
      flushedThroughSequence: m['flushed_through_sequence'] as int?,
      firstSpoolSequence: m['first_spool_sequence'] as int?,
      lastSpoolSequence: m['last_spool_sequence'] as int?,
      spoolEvictedRecords: m['spool_evicted_records'] as int,
      unacknowledgedRecords: m['unacknowledged_records'] as int,
      recovered: m['recovered'] as bool,
      recoveryTruncated: m['recovery_truncated'] as bool,
    );
  }
}

class DiagnosticSnapshot {
  DiagnosticSnapshot(this.manifest, Iterable<DiagnosticRecord> records)
    : records = List.unmodifiable(records);
  final DiagnosticManifest manifest;
  final List<DiagnosticRecord> records;
}

class DiagnosticBatch {
  DiagnosticBatch(Iterable<DiagnosticRecord> records, this.manifest)
    : records = List.unmodifiable(records);
  final List<DiagnosticRecord> records;
  final DiagnosticManifest manifest;
}

class DiagnosticWriteReceipt {
  const DiagnosticWriteReceipt({
    required this.persistence,
    this.failure = DiagnosticWriteFailure.none,
    this.flushedThroughSequence,
    this.firstRetainedSequence,
    this.lastRetainedSequence,
    this.evictedRecords = 0,
  });
  final DiagnosticPersistence persistence;
  final DiagnosticWriteFailure failure;
  final int? flushedThroughSequence,
      firstRetainedSequence,
      lastRetainedSequence;
  final int evictedRecords;
}

abstract interface class DiagnosticRecordWriter {
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch batch);
  Future<DiagnosticSnapshot?> recover();
  Future<void> close();
}

DiagnosticSuboperation diagnosticCoreSuboperation(String machineOperation) =>
    switch (machineOperation) {
      'open' => DiagnosticSuboperation.coreOpen,
      'version' => DiagnosticSuboperation.coreVersion,
      'mapSearch' => DiagnosticSuboperation.coreMapSearch,
      'mapRoute' || 'mapChoiceStart' => DiagnosticSuboperation.coreMapRoute,
      'mapProgress' => DiagnosticSuboperation.coreMapProgress,
      'mapVoiceNotes' => DiagnosticSuboperation.coreMapVoiceNotes,
      'placesRefresh' => DiagnosticSuboperation.corePlacesRefresh,
      'savedPlaces' => DiagnosticSuboperation.coreSavedPlaces,
      'savePlace' => DiagnosticSuboperation.coreSavePlace,
      'deleteSavedPlace' => DiagnosticSuboperation.coreDeleteSavedPlace,
      'setSources' => DiagnosticSuboperation.coreSetSources,
      'openTimings' => DiagnosticSuboperation.coreOpenTimings,
      'rejected' => DiagnosticSuboperation.coreRejected,
      'status' => DiagnosticSuboperation.coreStatus,
      'search' => DiagnosticSuboperation.coreSearch,
      'read' => DiagnosticSuboperation.coreRead,
      'readDocument' => DiagnosticSuboperation.coreReadDocument,
      'zimGet' => DiagnosticSuboperation.coreZimGet,
      'zimMainPage' => DiagnosticSuboperation.coreZimMainPage,
      'zimIllustration' => DiagnosticSuboperation.coreZimIllustration,
      'suggest' => DiagnosticSuboperation.coreSuggest,
      'convNew' => DiagnosticSuboperation.coreConvNew,
      'convFormat' => DiagnosticSuboperation.coreConvFormat,
      'convIds' => DiagnosticSuboperation.coreConvIds,
      'convImport' => DiagnosticSuboperation.coreConvImport,
      'convExport' => DiagnosticSuboperation.coreConvExport,
      'convTool' => DiagnosticSuboperation.coreConvTool,
      'setLocation' => DiagnosticSuboperation.coreSetLocation,
      'clearLocation' => DiagnosticSuboperation.coreClearLocation,
      'setWeb' => DiagnosticSuboperation.coreSetWeb,
      'toolSchemas' => DiagnosticSuboperation.coreToolSchemas,
      'actSetDefinitions' => DiagnosticSuboperation.coreActSetDefinitions,
      'actSetModulesOff' => DiagnosticSuboperation.coreActSetModulesOff,
      'actResolve' => DiagnosticSuboperation.coreActResolve,
      'convActFinish' => DiagnosticSuboperation.coreConvActFinish,
      'convActOutcome' => DiagnosticSuboperation.coreConvActOutcome,
      'notebook' => DiagnosticSuboperation.coreNotebook,
      'hasPdfIndex' => DiagnosticSuboperation.coreHasPdfIndex,
      'zimPdfs' => DiagnosticSuboperation.coreZimPdfs,
      'pdfIndex' => DiagnosticSuboperation.corePdfIndex,
      'hasCaptionsSearch' => DiagnosticSuboperation.coreHasCaptionsSearch,
      'captionsSearch' => DiagnosticSuboperation.coreCaptionsSearch,
      'shelves' => DiagnosticSuboperation.coreShelves,
      'userLayers' => DiagnosticSuboperation.coreUserLayers,
      'placesList' => DiagnosticSuboperation.corePlacesList,
      'placeSave' => DiagnosticSuboperation.corePlaceSave,
      'placeDelete' => DiagnosticSuboperation.corePlaceDelete,
      'liveSources' => DiagnosticSuboperation.coreLiveSources,
      'liveFetch' => DiagnosticSuboperation.coreLiveFetch,
      'liveFetchStart' => DiagnosticSuboperation.coreLiveFetchStart,
      'layersRefreshStart' => DiagnosticSuboperation.coreLayersRefreshStart,
      'liveGet' => DiagnosticSuboperation.coreLiveGet,
      'liveSetFetchPolicy' => DiagnosticSuboperation.coreLiveSetFetchPolicy,
      'liveSetKey' => DiagnosticSuboperation.coreLiveSetKey,
      'livePreview' => DiagnosticSuboperation.coreLivePreview,
      'layers' => DiagnosticSuboperation.coreLayers,
      'convFree' => DiagnosticSuboperation.coreConvFree,
      'jobStart' => DiagnosticSuboperation.coreJobStart,
      'jobProgress' => DiagnosticSuboperation.coreJobProgress,
      'jobCancel' => DiagnosticSuboperation.coreJobCancel,
      'jobSet' => DiagnosticSuboperation.coreJobSet,
      'jobFree' => DiagnosticSuboperation.coreJobFree,
      'close' => DiagnosticSuboperation.coreClose,
      _ => DiagnosticSuboperation.unknown,
    };
DiagnosticSuboperation diagnosticToolSuboperation(String machineOperation) =>
    switch (machineOperation) {
      'search' => DiagnosticSuboperation.toolSearch,
      'read' => DiagnosticSuboperation.toolRead,
      'navigate' => DiagnosticSuboperation.toolNavigate,
      'nearby' => DiagnosticSuboperation.toolNearby,
      'locate' => DiagnosticSuboperation.toolLocate,
      'live_data' => DiagnosticSuboperation.toolLiveData,
      'calculate' => DiagnosticSuboperation.toolCalculate,
      'act' => DiagnosticSuboperation.toolAct,
      'web_search' => DiagnosticSuboperation.toolWebSearch,
      _ => DiagnosticSuboperation.unknown,
    };

DiagnosticReason diagnosticCoreFailureReason(String machineCode) =>
    switch (machineCode) {
      'bad_json' => DiagnosticReason.coreBadJson,
      'not_found' => DiagnosticReason.coreNotFound,
      'conflict' => DiagnosticReason.coreConflict,
      'expired' => DiagnosticReason.coreExpired,
      'index_missing' => DiagnosticReason.coreIndexMissing,
      'index_stale' => DiagnosticReason.coreIndexStale,
      'busy' => DiagnosticReason.coreBusy,
      'unsupported' => DiagnosticReason.coreUnsupported,
      'io' => DiagnosticReason.coreIo,
      'cancelled' => DiagnosticReason.coreCancelled,
      'no_space' => DiagnosticReason.coreNoSpace,
      'damaged' => DiagnosticReason.coreDamaged,
      'not_configured' => DiagnosticReason.coreNotConfigured,
      'fetch_failed' => DiagnosticReason.coreFetchFailed,
      'quota' => DiagnosticReason.coreQuota,
      'key_missing' => DiagnosticReason.coreKeyMissing,
      'bad_response' => DiagnosticReason.coreBadResponse,
      'auth_failed' => DiagnosticReason.coreAuthFailed,
      'otp_required' => DiagnosticReason.coreOtpRequired,
      'limit_exceeded' => DiagnosticReason.coreLimitExceeded,
      'offline' => DiagnosticReason.coreOffline,
      'not_pdf' => DiagnosticReason.coreNotPdf,
      'locked' => DiagnosticReason.coreLocked,
      'embed' => DiagnosticReason.coreEmbed,
      'no_text' => DiagnosticReason.coreNoText,
      'internal' => DiagnosticReason.coreInternal,
      'unauthorized' => DiagnosticReason.coreUnauthorized,
      _ => DiagnosticReason.unknown,
    };
bool diagnosticCoreFailureIsCancellation(String machineCode) =>
    machineCode == 'cancelled';

/// Exact router machine codes only; never parse a route message or user text.
DiagnosticReason diagnosticRouteFailureReason(String machineCode) =>
    switch (machineCode) {
      'no_route' => DiagnosticReason.navNoRoute,
      'too_far' => DiagnosticReason.navTooFar,
      'out_of_coverage' => DiagnosticReason.navOutOfCoverage,
      'no_road_data' => DiagnosticReason.navNoRoadData,
      'route_too_long' => DiagnosticReason.navRouteTooLong,
      'upstream_timeout' => DiagnosticReason.navUpstreamTimeout,
      'not_set_up' => DiagnosticReason.navNotSetUp,
      _ => DiagnosticReason.unknown,
    };
