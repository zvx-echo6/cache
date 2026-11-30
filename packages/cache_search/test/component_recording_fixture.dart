import 'package:cache_search/diagnostics.dart';

class ComponentWriter implements DiagnosticRecordWriter {
  @override
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch batch) async => DiagnosticWriteReceipt(
        persistence: DiagnosticPersistence.flushed,
        flushedThroughSequence: batch.records.last.sequence,
      );
  @override
  Future<DiagnosticSnapshot?> recover() async => null;
  @override
  Future<void> close() async {}
}

DiagnosticRecorder componentRecording({int generation = 1, int maxInFlight = 100}) => DiagnosticRecorder(
      resource: DiagnosticResource(build: 65, platform: DiagnosticPlatform.linux,
          stream: DiagnosticStream.application, generation: generation),
      limits: DiagnosticLimits(maxRecords: 1000, maxRetainedBytes: 2000000,
          maxRecordBytes: 8000, maxInFlight: maxInFlight, maxQueuedBytes: 2000000,
          maxBatchBytes: 64000, maxSegmentBytes: 100000, maxSegments: 4,
          writeTimeout: const Duration(seconds: 1)),
      writer: ComponentWriter(),
    )..start(coverage: const {});

List<DiagnosticRecord> componentEnds(DiagnosticRecorder recorder) => recorder.snapshot().records
    .where((r) => r.kind == DiagnosticRecordKind.spanEnd).toList();

String componentExport(DiagnosticRecorder recorder) {
  final bundle = DiagnosticExportBundle.fromSnapshots([recorder.snapshot()]);
  return bundle.recordsJsonl + bundle.manifestJson + bundle.summaryText;
}
