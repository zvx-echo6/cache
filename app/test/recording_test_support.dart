import 'dart:async';
import 'dart:io';

import 'package:cache/platform/app_recording.dart';
import 'package:cache/platform/diagnostic_controller.dart';
import 'package:cache/platform/diagnostic_spool.dart';
import 'package:cache_search/diagnostics.dart';

AppRecordingPolicy recordingPolicy({int exportBytes = 1048576}) =>
    AppRecordingPolicy(
      limits: DiagnosticLimits(
        maxRecords: 128,
        maxRetainedBytes: 131072,
        maxRecordBytes: 4096,
        maxInFlight: 16,
        maxQueuedBytes: 65536,
        maxBatchBytes: 16384,
        maxSegmentBytes: 8192,
        maxSegments: 4,
        writeTimeout: const Duration(seconds: 1),
      ),
      nativeLimits: DiagnosticNativeLimits(
        maxRecords: 32,
        maxBytes: 65536,
        maxBatchBytes: 16384,
        maxMappings: 32,
      ),
      maxExportBytes: exportBytes,
      pumpBudget: const Duration(milliseconds: 25),
      stopBudget: const Duration(milliseconds: 500),
      exportBudget: const Duration(milliseconds: 500),
      pumpBatches: 1,
      stopBatches: 4,
    );

Future<void> recordingSettled() async {
  for (var i = 0; i < 3; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class GatedRecordingWriter implements DiagnosticRecordWriter {
  GatedRecordingWriter(String path, DiagnosticLimits limits)
    : delegate = FileDiagnosticRecordWriter(
        directory: Directory(path),
        limits: limits,
      );
  final FileDiagnosticRecordWriter delegate;
  final gate = Completer<void>();
  final closed = Completer<void>();
  final entered = Completer<void>();
  @override
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch batch) async {
    if (!entered.isCompleted) entered.complete();
    await gate.future;
    return delegate.append(batch);
  }

  @override
  Future<DiagnosticSnapshot?> recover() => delegate.recover();
  @override
  Future<void> close() async {
    await delegate.close();
    if (!closed.isCompleted) closed.complete();
  }
}

Map<String, dynamic> recordingAck(Map<String, Object?> args, String status) => {
  'schemaVersion': 1,
  'streamId': args['streamId'],
  'generation': args['generation'] ?? args['expectedGeneration'],
  'status': status,
  'coverage': [
    {'componentCode': 3, 'stateCode': 2, 'reasonCode': 0},
  ],
  'clockDomain': 'rustProcessMonotonic',
  'wallAnchorMillis': 1796112000000,
  'monotonicAnchorNanos': 0,
};
Map<String, dynamic> recordingFrame(
  Map<String, Object?> args, {
  bool stopped = false,
  int sequence = 0,
}) => {
  ...recordingAck(args, stopped ? 'stopped' : 'recording'),
  'firstSequence': sequence == 0 ? null : sequence,
  'lastSequence': sequence == 0 ? null : sequence,
  'producedThrough': sequence,
  'loss': {
    for (final k in [
      'bufferFull',
      'contended',
      'oversize',
      'evicted',
      'mappingExhausted',
      'coalesced',
    ])
      k: 0,
  },
  'more': false,
  'records': [
    if (sequence != 0)
      {
        'sequence': sequence,
        'monotonicNanos': 12345,
        'operationCode': 12,
        'phaseCode': 6,
        'outcomeCode': 1,
        'reasonCode': 0,
        'span': 1,
        'links': <Object>[],
        'measures': {'requestKindCode': 1},
        'flags': <String, bool>{},
      },
  ],
};

class RecordingEndpoint implements DiagnosticNativeEndpoint {
  final calls = <Map<String, Object?>>[];
  Future<Map<String, dynamic>> Function(Map<String, Object?>)? handler;
  bool frozen = false;
  int active = 0, maxActive = 0;
  @override
  Future<Map<String, dynamic>> callDiagnostics(
    Map<String, Object?> args,
  ) async {
    calls.add(Map.of(args));
    active++;
    if (active > maxActive) maxActive = active;
    try {
      if (handler != null) return await handler!(args);
      if (args['action'] == 'start') return recordingAck(args, 'recording');
      if (args['action'] == 'stop') {
        frozen = true;
        return recordingAck(args, 'stopped');
      }
      return recordingFrame(args, stopped: frozen);
    } finally {
      active--;
    }
  }
}
