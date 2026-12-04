import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../packages/cache_search/lib/diagnostics.dart';
import '../../../packages/cache_search/lib/diagnostic_controller.dart';
import '../../../packages/cache_search/lib/diagnostic_recording_store.dart';
import '../../../packages/cache_search/lib/recording_types.dart';
import '../../../packages/cache_search/lib/src/core_dispatch.dart';
import '../../../packages/cache_search/lib/src/errors.dart';
import 'line_protocol.dart';
import 'sharing_host.dart';

/// One helper owner for all tabs. A browser can request status/start/stop/export,
/// but cannot drain or configure a native source independently. No recording is
/// enabled by constructing this owner, preparing it, or opening another tab.
class HostTechnicalRecording implements OpHandler {
  HostTechnicalRecording({
    required Directory directory,
    required int build,
    String? sourceRevision,
    SharingHost? sharing,
    DiagnosticNativeEndpoint? Function()? nativeEndpoint,
    AppRecordingPolicy? policy,
    this.pumpEvery = const Duration(seconds: 2),
  }) {
    store = DiagnosticRecordingStore(
      policy: policy ?? AppRecordingPolicy.candidate(),
      build: build,
      sourceRevision: sourceRevision,
      platform: DiagnosticPlatform.linux,
      stream: DiagnosticStream.server,
      supportPath: () async => directory.path,
      nativeEndpoint: nativeEndpoint ?? () => _native(sharing),
      coverage: {
        for (final component in DiagnosticComponent.values)
          component: component == DiagnosticComponent.core
              ? DiagnosticCoverage.recording : DiagnosticCoverage.notIntegrated,
      },
      onChanged: _maintainPump,
    );
  }

  late final DiagnosticRecordingStore store;
  final Duration pumpEvery;
  Timer? _pump;
  bool _disposed = false;
  Future<void>? _preparing;
  SyncCoreLike? _borrowedCore;
  DiagnosticNativeEndpoint? _borrowedEndpoint;
  DiagnosticRecorder? get currentRecorder => store.currentRecorder;

  DiagnosticNativeEndpoint? _native(SharingHost? sharing) {
    final core = sharing?.diagnosticCore;
    if (core == null) return null;
    if (!identical(core, _borrowedCore)) {
      _borrowedCore = core;
      _borrowedEndpoint = _HostNativeEndpoint(core);
    }
    return _borrowedEndpoint;
  }

  void _maintainPump() {
    if (_disposed) return;
    final needed = currentRecorder != null || store.controller.nativeReport.retiringSdkActive;
    if (!needed) {
      _pump?.cancel();
      _pump = null;
    } else if (_pump == null && pumpEvery > Duration.zero) {
      _pump = Timer.periodic(pumpEvery, (_) => store.pump());
    }
  }

  Future<void> prepare() => _preparing ??= store.prepare();

  Map<String, Object?> status() {
    final s = store.status;
    final n = s.native;
    return {
      'schema': 1,
      'phase': s.phase.name,
      'failure': s.failure.name,
      'sessions': s.sessions,
      'has_loss': s.hasLoss,
      'native_available': s.nativeAvailable,
      'can_start': store.canStart,
      'can_stop': store.canStop,
      'can_share': store.canShare,
      if (n != null) 'native': {
        'state': n.state.name,
        'call_in_flight': n.callInFlight,
        'retained_source': n.retainedSource,
        'retiring_sdk_active': n.retiringSdkActive,
        'native_frozen': n.nativeFrozen,
        'fully_drained': n.fullyDrained,
      },
    };
  }

  @override
  bool handles(String op) => op.startsWith('recording.');

  @override
  Future<Object?> handle(String op, Map<String, dynamic> args) async {
    if (_disposed) throw const CacheSearchException('unavailable', 'Technical recording is stopped');
    if (args.isNotEmpty) throw const CacheSearchException('bad_args', 'Recording controls take no arguments');
    await prepare();
    switch (op) {
      case 'recording.prepare':
      case 'recording.status':
        return status();
      case 'recording.start':
        await store.start();
        return status();
      case 'recording.stop':
        await store.stop();
        return status();
      case 'recording.export':
        final bundle = await store.export();
        return {
          ...status(),
          if (bundle != null) 'bundle': {
            'records': bundle.recordsJsonl,
            'manifest': bundle.manifestJson,
          },
        };
      default:
        throw const CacheSearchException('forbidden', 'Unknown recording operation');
    }
  }

  /// The helper stops this owner before closing the borrowed sharing engine.
  Future<void> close() async {
    if (_disposed) return;
    _disposed = true;
    _pump?.cancel();
    _pump = null;
    await store.close();
  }
}

class _HostNativeEndpoint implements DiagnosticNativeEndpoint {
  _HostNativeEndpoint(this.core);
  final SyncCoreLike core;
  @override
  Future<Map<String, dynamic>> callDiagnostics(Map<String, Object?> args) => core.call('diagnostics', args);
}

/// Records only schema enums and outcomes around the actual helper-owned core
/// calls, including indexing/live/notebook work that continues without a tab.
/// No operation arguments, results, paths, queries or exception text are recorded.
class RecordingCoreDispatcher extends CoreDispatcher {
  RecordingCoreDispatcher(super.factory, this.diagnostics);
  final DiagnosticRecorderGetter diagnostics;
  @override
  Object? handle(String op, Map<String, dynamic> args) {
    final span = diagnosticBegin(diagnostics, DiagnosticOperation.coreCall,
      suboperation: diagnosticCoreSuboperation(op));
    try {
      final result = runWithDiagnosticContext(span, () => super.handle(op, args));
      span?.end(DiagnosticOutcome.succeeded);
      return result;
    } catch (error) {
      span?.end(error is CacheSearchException && diagnosticCoreFailureIsCancellation(error.code)
          ? DiagnosticOutcome.cancelled : DiagnosticOutcome.failed,
        reason: error is CacheSearchException ? diagnosticCoreFailureReason(error.code) : DiagnosticReason.exception);
      rethrow;
    }
  }
}

/// Identity comes from the installed package, never a browser's requested build.
/// A helper run directly with `dart` has no package identity and reports unknown.
({int build, String? source}) hostRecordingIdentity() {
  try {
    final root = File(Platform.resolvedExecutable).parent.parent;
    final sourceFile = File('${root.path}/SOURCE');
    final versionFile = File('${root.path}/web/version.json');
    String? source;
    var build = 0;
    if (sourceFile.existsSync() && sourceFile.lengthSync() <= 128) {
      final value = sourceFile.readAsStringSync().trim();
      if (RegExp(r'^[0-9a-f]{40}$').hasMatch(value)) source = value;
    }
    if (versionFile.existsSync() && versionFile.lengthSync() <= 4096) {
      final value = jsonDecode(versionFile.readAsStringSync());
      final parsed = value is Map ? int.tryParse('${value['build_number']}') : null;
      if (parsed != null && parsed >= 0 && parsed <= 9007199254740991) build = parsed;
    }
    return (build: build, source: source);
  } catch (_) {
    return (build: 0, source: null);
  }
}
