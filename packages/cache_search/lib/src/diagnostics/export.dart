part of '../../diagnostics.dart';

/// Technical data only. Existing mixed AppLog text is never an export input.
class DiagnosticExportBundle {
  DiagnosticExportBundle._(
    this.recordsJsonl,
    this.manifestJson,
    this.summaryText,
  );
  final String recordsJsonl, manifestJson, summaryText;
  factory DiagnosticExportBundle.fromSnapshots(
    Iterable<DiagnosticSnapshot> snapshots,
  ) {
    final lines = <String>[];
    final manifests = <Map<String, Object?>>[];
    final summary = <String>[
      'Cache technical recording schema $diagnosticSchemaVersion',
      'A flush is not a durability guarantee. Missing coverage and record loss are listed in the manifest.',
    ];
    for (final snapshot in snapshots) {
      final m = snapshot.manifest;
      manifests.add(m.toJson());
      for (final record in snapshot.records) {
        lines.add(
          jsonEncode({
            'resource': m.resource.toJson(),
            'record': record.toJson(),
          }),
        );
      }
      final state = m.recovered
          ? 'recovered; current liveness unknown'
          : m.recording
          ? 'recording'
          : 'stopped';
      summary.add(
        'Build ${m.resource.build}; ${m.resource.platform.name}/${m.resource.stream.name}; generation ${m.resource.generation}: $state',
      );
      summary.add(
        'Retained ${snapshot.records.length} records, sequence ${m.firstRetainedSequence ?? "unknown"}..${m.lastRetainedSequence ?? "unknown"}; persistence ${m.persistence.name}; unacknowledged ${m.unacknowledgedRecords}.',
      );
      for (final open in m.inFlight) {
        summary.add(
          '${open.operation.name}/${open.suboperation.name}: ${m.recovered
              ? "unfinished snapshot; current state unknown"
              : m.recording
              ? "still running at snapshot"
              : "unfinished at stop"}',
        );
      }
      for (final record in snapshot.records.where(
        (r) => r.kind == DiagnosticRecordKind.spanEnd,
      )) {
        summary.add(
          '${record.operation!.name}/${record.suboperation.name}: ${record.outcome!.name}; ${record.reason.name}',
        );
      }
      for (final source in m.externalSources) {
        summary.add(
          'Native source ${source.source.streamId}/${source.source.generation}: ${source.status?.name ?? "unknown"}; clock ${source.source.clockDomain.name}; produced ${source.producedThrough}, drained ${source.drainedThrough}, more ${source.more}; Dart rejected ${source.dartRejectedRecords}, unmapped ${source.unmappedRecords}.',
        );
      }
      summary.add(
        'Coverage: ${m.coverage.entries.map((e) => "${e.key.name}=${e.value.name}").join(", ")}',
      );
      summary.add(
        'Loss: ${m.loss.entries.map((e) => "${e.key.name}=${e.value}").join(", ")}; spool evicted ${m.spoolEvictedRecords}; recovery truncated ${m.recoveryTruncated}.',
      );
    }
    return DiagnosticExportBundle._(
      lines.isEmpty ? '' : '${lines.join('\n')}\n',
      '${jsonEncode({'schema': diagnosticSchemaVersion, 'streams': manifests, 'cross_stream_links': 'explicit_context_only'})}\n',
      '${summary.join('\n')}\n',
    );
  }
}
