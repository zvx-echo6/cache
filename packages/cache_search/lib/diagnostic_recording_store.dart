import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'diagnostics.dart';
import 'diagnostic_controller.dart';
import 'diagnostic_spool.dart';
import 'recording_types.dart';

/// One recording owner, shared by the native app and Linux helper. No Flutter,
/// browser, network endpoint, automatic start or timer is created here.
class DiagnosticRecordingStore {
  DiagnosticRecordingStore({
    required this.policy,
    required this.build,
    required this.platform,
    required this.supportPath,
    this.onChanged,
    this.stream = DiagnosticStream.application,
    this.sourceRevision,
    this.coverage = _coverage,
    DiagnosticNativeEndpoint? Function()? nativeEndpoint,
    DiagnosticRecordWriter Function(String path, DiagnosticLimits limits)?
    writerFactory,
  }) : _writerFactory =
           writerFactory ??
           ((path, limits) => FileDiagnosticRecordWriter(
             directory: Directory(path),
             limits: limits,
           )) {
    controller = DiagnosticController(
      limits: policy.limits,
      nativeLimits: policy.nativeLimits,
      nativeSupported: true,
      nativeEndpoint: nativeEndpoint,
      writerFactory: (_) {
        final writer = _preparedWriter;
        if (writer == null) throw StateError('Recording slot not prepared');
        _preparedWriter = null;
        return writer;
      },
    );
  }
  final AppRecordingPolicy policy;
  final int build;
  final DiagnosticPlatform platform;
  final DiagnosticStream stream;
  final String? sourceRevision;
  final Map<DiagnosticComponent, DiagnosticCoverage> coverage;
  final Future<String> Function() supportPath;
  final void Function()? onChanged;
  final DiagnosticRecordWriter Function(String, DiagnosticLimits)
  _writerFactory;
  late final DiagnosticController controller;
  final _sessions =
      <_Session>[]; // Hard cap: two, including protected recovery.
  _TrackedWriter? _preparedWriter;
  Directory? _root;
  bool _loaded = false, _busy = false, _disposed = false, _pumping = false;
  bool _closing = false;
  Completer<void>? _actionDone;
  Future<void>? _closingAction;
  int _generation = 0;
  AppRecordingFailure _failure = AppRecordingFailure.none;
  WeakReference<Object>? _lastStatus;

  DiagnosticRecorder? get currentRecorder =>
      _disposed ? null : controller.currentRecorder;
  bool get canStart =>
      !_disposed &&
      !_closing &&
      !_busy &&
      currentRecorder == null &&
      (_sessions.length < 2 || _sessions.any((s) => !s.protected));
  bool get canStop => !_disposed && !_closing && !_busy && currentRecorder != null;
  bool get canShare =>
      !_disposed && !_closing && !_busy && _sessions.any((s) => s.snapshot != null);
  AppRecordingStatus get status {
    final snapshots = _sessions
        .map((s) => s.snapshot)
        .whereType<DiagnosticSnapshot>();
    final loss = snapshots.any(
      (s) =>
          s.manifest.writeFailure != DiagnosticWriteFailure.none ||
          s.manifest.loss.values.any((n) => n > 0) ||
          s.manifest.externalSources.any(
            (e) => e.loss.entries.any(
              (entry) =>
                  entry.key != DiagnosticExternalLoss.coalesced &&
                  entry.value > 0,
            ),
          ),
    );
    return AppRecordingStatus(
      phase: _busy || _closing
          ? AppRecordingPhase.busy
          : currentRecorder != null
          ? AppRecordingPhase.recording
          : controller.nativeReport.retiringSdkActive
          ? AppRecordingPhase.stillStopping
          : AppRecordingPhase.off,
      failure:
          _failure == AppRecordingFailure.none &&
              currentRecorder == null &&
              _sessions.length >= 2 &&
              _sessions.every((s) => s.protected)
          ? AppRecordingFailure.capacity
          : _failure,
      sessions: _sessions.length,
      hasLoss: loss,
      nativeAvailable:
          currentRecorder
              ?.snapshot()
              .manifest
              .coverage[DiagnosticComponent.native] ==
          DiagnosticCoverage.recording,
      native: controller.nativeReport,
    );
  }

  void _changed() {
    if (!_disposed) onChanged?.call();
  }

  void _alive() {
    if (_disposed || _closing) throw StateError('Recording owner is closing');
  }

  Future<T?> _action<T>(Future<T?> Function() body) async {
    if (_disposed || _closing || _busy) return null;
    final done = Completer<void>();
    _actionDone = done;
    _busy = true;
    _failure = AppRecordingFailure.none;
    _changed();
    try {
      return await body();
    } on RecordingActionFailure catch (error) {
      _failure = error.failure;
    } on _Capacity {
      _failure = AppRecordingFailure.capacity;
    } on FormatException {
      _failure = AppRecordingFailure.invalidData;
    } on FileSystemException {
      _failure = AppRecordingFailure.io;
    } catch (_) {
      _failure = AppRecordingFailure.unavailable;
    } finally {
      _busy = false;
      _actionDone = null;
      done.complete();
      _changed();
    }
    return null;
  }

  Future<void> _load() async {
    _alive();
    if (_loaded) return;
    final support = await supportPath();
    _alive();
    final root = Directory('$support/technical-recordings');
    final type = await FileSystemEntity.type(root.path, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.directory) {
      throw const FormatException('Not a recording directory');
    }
    await root.create(recursive: true);
    final recovered = <_Session>[];
    await for (final entry in root.list(followLinks: false)) {
      final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (entry is! Directory ||
          !RegExp(r'^recording-[A-Za-z0-9_-]+$').hasMatch(name)) {
        throw const FormatException('Foreign recording entry');
      }
      if (recovered.length >= 2) throw const _Capacity();
      final snapshot = await FileDiagnosticRecordWriter(
        directory: entry,
        limits: policy.limits,
      ).recover();
      if (snapshot == null ||
          snapshot.manifest.resource.generation >= 9007199254740991) {
        throw const FormatException('Unowned recording fragment');
      }
      recovered.add(_Session(entry, recovered: snapshot));
    }
    _alive();
    recovered.sort(
      (a, b) => a.snapshot!.manifest.resource.generation.compareTo(
        b.snapshot!.manifest.resource.generation,
      ),
    );
    _root = root;
    _sessions.addAll(recovered);
    for (final session in recovered) {
      final generation = session.snapshot!.manifest.resource.generation;
      if (generation > _generation) _generation = generation;
    }
    _loaded = true;
  }

  Future<void> prepare() async {
    await _action<void>(() async {
      await _load();
    });
  }

  Future<void> _validateEviction(_Session session) async {
    if (session.protected ||
        await FileSystemEntity.type(
              session.directory.path,
              followLinks: false,
            ) !=
            FileSystemEntityType.directory) {
      throw const _Capacity();
    }
    final verified = await FileDiagnosticRecordWriter(
      directory: session.directory,
      limits: policy.limits,
    ).recover();
    if (verified == null) throw const FormatException('Unowned recording');
    final manifest = File('${session.directory.path}/manifest.json');
    if (await manifest.length() > policy.limits.maxRetainedBytes) {
      throw const _Capacity();
    }
    final metadata = jsonDecode(await manifest.readAsString()) as Map;
    final expected = <String>{'manifest.json'};
    for (final segment in metadata['segments'] as List) {
      final number = (segment as Map)['number'] as int;
      expected.add('segment-${number.toString().padLeft(8, '0')}.jsonl');
    }
    await for (final entry in session.directory.list(followLinks: false)) {
      final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (entry is! File || !expected.remove(name)) {
        throw const FormatException('Foreign recording fragment');
      }
    }
    if (expected.isNotEmpty || session.protected) throw const _Capacity();
  }

  Future<void> start() async {
    await _action<void>(() async {
      await _load();
      _alive();
      if (currentRecorder != null) return;
      if (_sessions.length >= 2) {
        final candidates = _sessions.where((s) => !s.protected).toList();
        if (candidates.isEmpty) throw const _Capacity();
        final old = candidates.first;
        // Revalidate immediately before eviction: a foreign file added after
        // preparation must never be swept up by recursive deletion.
        await _validateEviction(old);
        if (old.recorder != null && !old.recorder!.releaseStoppedBuffers()) {
          throw const _Capacity();
        }
        await old.directory.delete(recursive: true);
        _sessions.remove(old);
      }
      _alive();
      final directory = await _root!.createTemp('recording-');
      _TrackedWriter? writer;
      try {
        _alive();
        writer = _TrackedWriter(
          _writerFactory(directory.path, policy.limits),
          _changed,
        );
        _preparedWriter = writer;
        controller.start(
          resource: DiagnosticResource(
            build: build,
            platform: platform,
            stream: stream,
            sourceRevision: sourceRevision,
            generation: ++_generation,
          ),
          coverage: coverage,
        );
        _sessions.add(
          _Session(directory, recorder: currentRecorder!, writer: writer),
        );
      } catch (_) {
        _preparedWriter = null;
        // This fresh directory is ours, but never delete unresolved IO.
        if (writer != null && writer.pending == 0) {
          await writer.close();
          if (writer.closed) await directory.delete(recursive: true);
        } else if (writer == null) {
          await directory.delete(recursive: true);
        }
        rethrow;
      }
      // Explicit user action arms an existing endpoint. Each host chooses its
      // recurring pump source; no engine is created by this store.
      await controller.pumpNative(
        budget: policy.pumpBudget,
        maxBatches: policy.pumpBatches,
      );
    });
  }

  // Only installed boundary families in this foreground stream. Physical/OS and
  // pending module coverage is not implied by these labels or by recording on.
  static const _coverage = <DiagnosticComponent, DiagnosticCoverage>{
    DiagnosticComponent.application: DiagnosticCoverage.notIntegrated,
    DiagnosticComponent.core: DiagnosticCoverage.recording,
    DiagnosticComponent.models: DiagnosticCoverage.recording,
    DiagnosticComponent.tools: DiagnosticCoverage.recording,
    DiagnosticComponent.search: DiagnosticCoverage.recording,
    DiagnosticComponent.downloads: DiagnosticCoverage.recording,
    DiagnosticComponent.maps: DiagnosticCoverage.recording,
    DiagnosticComponent.location: DiagnosticCoverage.recording,
    DiagnosticComponent.navigation: DiagnosticCoverage.recording,
    DiagnosticComponent.sources: DiagnosticCoverage.notIntegrated,
    DiagnosticComponent.background: DiagnosticCoverage.supportedDisabled,
    DiagnosticComponent.sharing: DiagnosticCoverage.unavailable,
    DiagnosticComponent.notebooks: DiagnosticCoverage.notIntegrated,
    DiagnosticComponent.firstAid: DiagnosticCoverage.recording,
    DiagnosticComponent.settings: DiagnosticCoverage.recording,
    DiagnosticComponent.updates: DiagnosticCoverage.recording,
    DiagnosticComponent.car: DiagnosticCoverage.recording,
    DiagnosticComponent.library: DiagnosticCoverage.notIntegrated,
    DiagnosticComponent.guide: DiagnosticCoverage.notIntegrated,
  };

  Future<void> stop() async {
    await _action<void>(() async {
      await controller.stop(
        budget: policy.stopBudget,
        maxNativeBatches: policy.stopBatches,
      );
    });
  }

  Future<DiagnosticExportBundle?> _bundle() async {
    _alive();
    await _load();
    final clock = Stopwatch()..start();
    final snapshots = <DiagnosticSnapshot>[];
    for (final session in _sessions) {
      final remaining = policy.exportBudget - clock.elapsed;
      if (session.recorder != null && remaining > Duration.zero) {
        await session.recorder!.exportSnapshot(drainBudget: remaining);
      }
      _alive();
      // A new reader is allowed only once the actual writer is closed; an SDK
      // caller timeout is not that receipt. Active snapshots stay RAM-only.
      if (session.writer?.closed == true) {
        final persisted = await FileDiagnosticRecordWriter(
          directory: session.directory,
          limits: policy.limits,
        ).recover();
        if (persisted != null) session.recovered = persisted;
      }
      final snapshot = session.snapshot;
      if (snapshot != null) snapshots.add(snapshot);
    }
    if (snapshots.isEmpty) return null;
    final bundle = DiagnosticExportBundle.fromSnapshots(snapshots);
    final bytes =
        utf8.encode(bundle.recordsJsonl).length +
        utf8.encode(bundle.manifestJson).length +
        utf8.encode(bundle.summaryText).length;
    if (bytes > policy.maxExportBytes) throw const _Capacity();
    return bundle;
  }

  Future<DiagnosticExportBundle?> export() => _action(_bundle);

  /// Keep export buffers protected until the caller has finished saving/sharing.
  Future<T?> withExport<T>(Future<T?> Function(DiagnosticExportBundle bundle) action) => _action(() async {
    await _load();
    for (final session in _sessions) { session.sharing = true; }
    try {
      final bundle = await _bundle();
      return bundle == null || _disposed ? null : await action(bundle);
    } finally {
      for (final session in _sessions) { session.sharing = false; }
    }
  });

  void onSharingSignal(Object? status) {
    if (_disposed ||
        _busy ||
        _pumping ||
        status is! Map ||
        (currentRecorder == null &&
            !controller.nativeReport.retiringSdkActive)) {
      return;
    }
    if (identical(_lastStatus?.target, status)) return;
    _lastStatus = WeakReference<Object>(status);
    pump();
  }

  /// The Linux host may call this from its one active-recording timer.
  void pump() {
    if (_disposed || _closing || _busy || _pumping ||
        (currentRecorder == null && !controller.nativeReport.retiringSdkActive)) {
      return;
    }
    if (controller.nativeReport.callInFlight) {
      _changed();
      return;
    }
    _pumping = true;
    unawaited(
      controller
          .pumpNative(budget: policy.pumpBudget, maxBatches: policy.pumpBatches)
          .then<void>(
            (_) {},
            onError: (Object _, StackTrace _) {
              _failure = AppRecordingFailure.unavailable;
            },
          )
          .whenComplete(() {
            _pumping = false;
            _changed();
          }),
    );
  }

  /// Retire the exact borrowed native owner before its engine is closed. A slow
  /// filesystem action cannot postpone that attempt beyond the stop budget.
  Future<void> close() => _closingAction ??= _close();

  Future<void> _close() async {
    if (_disposed) return;
    _closing = true;
    _changed();
    try {
      final pending = _actionDone?.future;
      if (pending != null) {
        try {
          await pending.timeout(policy.stopBudget);
        } on TimeoutException {
          _failure = AppRecordingFailure.unavailable;
        }
      }
      await controller.stop(
        budget: policy.stopBudget,
        maxNativeBatches: policy.stopBatches,
      );
    } catch (_) {
      _failure = AppRecordingFailure.unavailable;
    } finally {
      dispose();
    }
  }

  void dispose() {
    if (_disposed) return;
    final wasRecording = currentRecorder != null;
    _disposed = true;
    // Best effort only; no new scheduling, engine or post-dispose notifications.
    if (wasRecording) {
      unawaited(
        controller
            .stop(
              budget: policy.stopBudget,
              maxNativeBatches: policy.stopBatches,
            )
            .then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
    }
  }
}

class _Session {
  _Session(this.directory, {this.recorder, this.writer, this.recovered});
  final Directory directory;
  final DiagnosticRecorder? recorder;
  final _TrackedWriter? writer;
  DiagnosticSnapshot? recovered;
  bool sharing = false;
  DiagnosticSnapshot? get snapshot => recorder?.snapshot() ?? recovered;
  bool get protected =>
      sharing ||
      (snapshot?.manifest.recording ?? true) ||
      (writer != null && !writer!.closed) ||
      (recorder == null &&
          recovered?.manifest.writeFailure != DiagnosticWriteFailure.none);
}

class _TrackedWriter implements DiagnosticRecordWriter {
  _TrackedWriter(this.delegate, this.changed);
  final DiagnosticRecordWriter delegate;
  final void Function() changed;
  int pending = 0;
  bool closed = false;
  @override
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch batch) async {
    pending++;
    try {
      return await delegate.append(batch);
    } finally {
      pending--;
      changed();
    }
  }

  @override
  Future<DiagnosticSnapshot?> recover() => delegate.recover();
  @override
  Future<void> close() async {
    if (pending != 0) throw StateError('Recording IO is still unresolved');
    await delegate.close();
    closed = true;
    changed();
  }
}

class _Capacity implements Exception {
  const _Capacity();
}

class RecordingActionFailure implements Exception {
  const RecordingActionFailure(this.failure);
  final AppRecordingFailure failure;
}
