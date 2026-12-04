import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/recording_types.dart';
import 'package:flutter/widgets.dart';

export 'package:cache_search/recording_types.dart';

abstract class AppRecording extends ChangeNotifier {
  DiagnosticRecorder? get currentRecorder;
  AppRecordingStatus get status;
  bool get canStart;
  bool get canStop;
  bool get canShare;
  Future<void> prepare();
  Future<void> start();
  Future<void> stop();
  Future<DiagnosticExportBundle?> export();
  Future<void> share(BuildContext context);
  Future<void> save();

  /// Called by the existing Sharing notification, never by a new timer.
  void onSharingSignal(Object? status);
}
