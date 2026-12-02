import 'package:cache_search/diagnostics.dart';
import 'package:flutter/widgets.dart';

import 'app_recording_base.dart';
import 'diagnostic_controller.dart';

AppRecording createAppRecording({
  required AppRecordingPolicy policy,
  required int build,
  required DiagnosticPlatform platform,
  DiagnosticNativeEndpoint? Function()? nativeEndpoint,
  Future<String> Function()? supportPath,
  Future<String> Function()? tempPath,
  DiagnosticRecordWriter Function(String path, DiagnosticLimits limits)?
  writerFactory,
}) => _UnsupportedRecording();

class _UnsupportedRecording extends AppRecording {
  @override
  DiagnosticRecorder? get currentRecorder => null;
  @override
  AppRecordingStatus get status => const AppRecordingStatus(
    phase: AppRecordingPhase.unsupported,
    failure: AppRecordingFailure.unavailable,
    sessions: 0,
    hasLoss: false,
  );
  @override
  bool get canStart => false;
  @override
  bool get canStop => false;
  @override
  bool get canShare => false;
  @override
  Future<void> prepare() async {}
  @override
  Future<void> start() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<DiagnosticExportBundle?> export() async => null;
  @override
  Future<void> share(BuildContext context) async {}
  @override
  Future<void> save() async {}
  @override
  void onSharingSignal(Object? status) {}
}
