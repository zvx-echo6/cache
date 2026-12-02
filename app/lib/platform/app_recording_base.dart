import 'package:cache_search/diagnostics.dart';
import 'package:flutter/widgets.dart';

import 'diagnostic_controller.dart';

/// Explicit evaluation profile. No recording starts merely by constructing it.
/// Shipping defaults remain subject to resource and platform measurements.
class AppRecordingPolicy {
  AppRecordingPolicy({
    required this.limits,
    required this.nativeLimits,
    required this.maxExportBytes,
    required this.pumpBudget,
    required this.stopBudget,
    required this.exportBudget,
    required this.pumpBatches,
    required this.stopBatches,
  }) {
    if (maxExportBytes <= 0 ||
        pumpBudget <= Duration.zero ||
        stopBudget <= Duration.zero ||
        exportBudget <= Duration.zero ||
        pumpBatches < 1 ||
        stopBatches < 1) {
      throw ArgumentError('Invalid recording policy');
    }
  }

  factory AppRecordingPolicy.candidate() => AppRecordingPolicy(
    limits: DiagnosticLimits(
      maxRecords: 4096,
      maxRetainedBytes: 4194304,
      maxRecordBytes: 4096,
      maxInFlight: 128,
      maxQueuedBytes: 262144,
      maxBatchBytes: 65536,
      maxSegmentBytes: 524288,
      maxSegments: 8,
      writeTimeout: const Duration(seconds: 2),
    ),
    nativeLimits: DiagnosticNativeLimits(
      maxRecords: 2048,
      maxBytes: 2097152,
      maxBatchBytes: 65536,
      maxMappings: 1024,
    ),
    maxExportBytes: 16908288,
    pumpBudget: const Duration(milliseconds: 100),
    stopBudget: const Duration(milliseconds: 1500),
    exportBudget: const Duration(milliseconds: 1500),
    pumpBatches: 2,
    stopBatches: 64,
  );

  final DiagnosticLimits limits;
  final DiagnosticNativeLimits nativeLimits;
  final int maxExportBytes, pumpBatches, stopBatches;
  final Duration pumpBudget, stopBudget, exportBudget;
}

enum AppRecordingPhase { off, busy, recording, stillStopping, unsupported }

enum AppRecordingFailure {
  none,
  capacity,
  io,
  invalidData,
  unavailable,
  shareFailed,
  saveFailed,
}

class AppRecordingStatus {
  const AppRecordingStatus({
    required this.phase,
    required this.failure,
    required this.sessions,
    required this.hasLoss,
    this.native,
    this.nativeAvailable = false,
  });
  final AppRecordingPhase phase;
  final AppRecordingFailure failure;
  final int sessions;
  final bool hasLoss, nativeAvailable;
  final DiagnosticNativeReport? native;
}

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
