part of '../../diagnostics.dart';

/// Technical data only. Existing mixed AppLog text is never an export input.
class DiagnosticExportBundle {
  DiagnosticExportBundle._(
    this.recordsJsonl,
    this.manifestJson,
    this.summaryText,
  );
  final String recordsJsonl, manifestJson, summaryText;
  /// Rehydrate an authenticated host export through the same closed schema as
  /// local recovery. Summary prose is regenerated; arbitrary text is not copied.
  factory DiagnosticExportBundle.fromSerialized({
    required String recordsJsonl,
    required String manifestJson,
    required int maxBytes,
    int maxRecords = 8192,
    int maxStreams = 2,
  }) {
    if (maxBytes <= 0 || maxRecords <= 0 || maxStreams <= 0 ||
        utf8.encode(recordsJsonl).length + utf8.encode(manifestJson).length > maxBytes) {
      throw const FormatException('Export exceeds bounds');
    }
    final metadata = _map(jsonDecode(manifestJson));
    _keys(metadata, {'schema', 'streams', 'cross_stream_links'});
    if (metadata['schema'] != diagnosticSchemaVersion || metadata['cross_stream_links'] != 'explicit_context_only') {
      throw const FormatException('Unknown export schema');
    }
    final rawStreams = metadata['streams'];
    if (rawStreams is! List || rawStreams.isEmpty || rawStreams.length > maxStreams) {
      throw const FormatException('Invalid export streams');
    }
    final manifests = <String, DiagnosticManifest>{};
    final records = <String, List<DiagnosticRecord>>{};
    for (final raw in rawStreams) {
      final manifest = DiagnosticManifest.fromJson(_map(raw));
      if (manifests.containsKey(manifest.streamId)) throw const FormatException('Duplicate export stream');
      manifests[manifest.streamId] = manifest;
      records[manifest.streamId] = [];
    }
    var count = 0;
    for (final line in const LineSplitter().convert(recordsJsonl)) {
      if (line.isEmpty) continue;
      if (++count > maxRecords) throw const FormatException('Too many exported records');
      final value = _map(jsonDecode(line));
      _keys(value, {'resource', 'record'});
      final resource = DiagnosticResource.fromJson(_map(value['resource']));
      final record = DiagnosticRecord.fromJson(_map(value['record']));
      final manifest = manifests[record.context.streamId];
      final stream = records[record.context.streamId];
      if (manifest == null || stream == null || record.context.recordingId != manifest.recordingId ||
          jsonEncode(resource.toJson()) != jsonEncode(manifest.resource.toJson()) ||
          (stream.isNotEmpty && record.sequence <= stream.last.sequence)) {
        throw const FormatException('Record does not belong to export');
      }
      stream.add(record);
    }
    final bundle = DiagnosticExportBundle.fromSnapshots([
      for (final manifest in manifests.values) DiagnosticSnapshot(manifest, records[manifest.streamId]!),
    ]);
    if (utf8.encode(bundle.recordsJsonl).length + utf8.encode(bundle.manifestJson).length +
        utf8.encode(bundle.summaryText).length > maxBytes) {
      throw const FormatException('Export exceeds bounds');
    }
    return bundle;
  }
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
