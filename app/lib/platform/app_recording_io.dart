import 'dart:io';

import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/diagnostic_recording_store.dart';
import 'package:flutter/widgets.dart';

import '../app_fs.dart';
import 'app_recording_base.dart';
import 'diagnostic_controller.dart';
import 'diagnostic_recording.dart';

AppRecording createAppRecording({
  required AppRecordingPolicy policy,
  required int build,
  required DiagnosticPlatform platform,
  DiagnosticNativeEndpoint? Function()? nativeEndpoint,
  Future<String> Function()? supportPath,
  Future<String> Function()? tempPath,
  DiagnosticRecordWriter Function(String path, DiagnosticLimits limits)? writerFactory,
}) => _IoRecording(
  policy: policy,
  build: build,
  platform: platform,
  nativeEndpoint: nativeEndpoint,
  supportPath: supportPath ?? appSupportPath,
  tempPath: tempPath ?? appTempPath,
  writerFactory: writerFactory,
);

class _IoRecording extends AppRecording {
  _IoRecording({
    required this.policy,
    required int build,
    required DiagnosticPlatform platform,
    required Future<String> Function() supportPath,
    required this.tempPath,
    DiagnosticNativeEndpoint? Function()? nativeEndpoint,
    DiagnosticRecordWriter Function(String, DiagnosticLimits)? writerFactory,
  }) {
    store = DiagnosticRecordingStore(
      policy: policy,
      build: build,
      platform: platform,
      supportPath: supportPath,
      nativeEndpoint: nativeEndpoint,
      writerFactory: writerFactory,
      onChanged: () { if (!_disposed) notifyListeners(); },
    );
  }

  final AppRecordingPolicy policy;
  final Future<String> Function() tempPath;
  late final DiagnosticRecordingStore store;
  bool _disposed = false;

  @override
  DiagnosticRecorder? get currentRecorder => store.currentRecorder;
  @override
  AppRecordingStatus get status => store.status;
  @override
  bool get canStart => store.canStart;
  @override
  bool get canStop => store.canStop;
  @override
  bool get canShare => store.canShare;
  @override
  Future<void> prepare() => store.prepare();
  @override
  Future<void> start() => store.start();
  @override
  Future<void> stop() => store.stop();
  @override
  Future<DiagnosticExportBundle?> export() => store.export();
  @override
  void onSharingSignal(Object? status) => store.onSharingSignal(status);

  @override
  Future<void> share(BuildContext context) async {
    await store.withExport<void>((bundle) async {
      if (_disposed || !context.mounted) return;
      Directory? scratchParent;
      try {
        scratchParent = Directory('${await tempPath()}/technical-recording-share');
        if (_disposed || !context.mounted) return;
        try {
          await sharePreparedDiagnosticExport(context, bundle, directory: scratchParent);
        } catch (_) {
          throw const RecordingActionFailure(AppRecordingFailure.shareFailed);
        }
      } finally {
        if (scratchParent != null && await scratchParent.exists() && await scratchParent.list().isEmpty) {
          await scratchParent.delete();
        }
      }
    });
  }

  @override
  Future<void> save() async {
    await store.withExport<void>((bundle) async {
      if (_disposed) return;
      try {
        await saveDiagnosticExport(bundle, maxContentBytes: policy.maxExportBytes);
      } on DiagnosticSaveCapacityException {
        throw const RecordingActionFailure(AppRecordingFailure.capacity);
      } catch (_) {
        throw const RecordingActionFailure(AppRecordingFailure.saveFailed);
      }
    });
  }

  @override
  void dispose() {
    _disposed = true;
    store.dispose();
    super.dispose();
  }
}
