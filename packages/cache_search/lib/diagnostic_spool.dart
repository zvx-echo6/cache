import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'diagnostics.dart';
import 'temporary_file.dart';

/// Owns a dedicated schema directory, never AppLog or its mixed content files.
/// A writer has one recording lifetime. Recovering does not activate recording.
class FileDiagnosticRecordWriter implements DiagnosticRecordWriter {
  FileDiagnosticRecordWriter({required this.directory, required this.limits});
  final Directory directory;
  final DiagnosticLimits limits;
  bool _busy = false, _closed = false, _initialized = false;
  String? _recordingId;
  final _segments = <Map<String, int>>[];
  int _next = 1, _evicted = 0;
  File get _metadata => File('${directory.path}/manifest.json');
  File _segment(int n) =>
      File('${directory.path}/segment-${n.toString().padLeft(8, '0')}.jsonl');

  Future<void> _ownedDirectory() async {
    await directory.create(recursive: true);
    var segments = 0, temporaries = 0;
    await for (final entry in directory.list(followLinks: false)) {
      final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (entry is! File ||
          (name != 'manifest.json' &&
              !RegExp(r'^segment-[0-9]+\.jsonl$').hasMatch(name) &&
              !RegExp(r'^\.manifest\.json\.[0-9-]+\.tmp$').hasMatch(name))) {
        throw const FormatException(
          'Directory is not an owned diagnostic spool',
        );
      }
      if (name.startsWith('segment-')) {
        segments++;
        if (segments > limits.maxSegments ||
            await entry.length() > limits.maxSegmentBytes) {
          throw const FormatException('Spool segment bound exceeded');
        }
      } else {
        if (name != 'manifest.json') {
          temporaries++;
        }
        if (temporaries > 1 || await entry.length() > limits.maxRetainedBytes) {
          throw const FormatException('Spool metadata bound exceeded');
        }
      }
    }
  }

  Future<void> _initialize(DiagnosticManifest manifest) async {
    if (_initialized) {
      if (_recordingId != manifest.recordingId) {
        throw StateError('Writer belongs to another recording');
      }
      return;
    }
    await _ownedDirectory();
    if (await _metadata.exists()) {
      throw StateError(
        'Existing recordings are recovery-only; use another owned directory',
      );
    }
    if (await directory.list().isEmpty == false) {
      throw const FormatException('Unowned spool fragments');
    }
    _recordingId = manifest.recordingId;
    // Establish provenance before the first incremental start is appended.
    await _checkpoint(manifest);
    _initialized = true;
  }

  Future<void> _checkpoint(DiagnosticManifest manifest) async {
    final text = jsonEncode({
      'spool_schema': diagnosticSchemaVersion,
      'manifest': manifest.toJson(),
      'segments': _segments,
      'next_segment': _next,
      'evicted_records': _evicted,
    });
    if (utf8.encode(text).length > limits.maxRetainedBytes) {
      throw const FormatException('Diagnostic manifest exceeds limit');
    }
    await _writeStringAtomic(_metadata, text);
  }

  @override
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch batch) async {
    if (_busy || _closed) {
      return const DiagnosticWriteReceipt(
        persistence: DiagnosticPersistence.unknown,
        failure: DiagnosticWriteFailure.closed,
      );
    }
    _busy = true;
    try {
      await _initialize(batch.manifest);
      if (batch.records.isEmpty ||
          batch.records.fold<int>(0, (n, r) => n + r.encodedBytes) >
              limits.maxBatchBytes) {
        throw const FormatException('Invalid diagnostic batch');
      }
      final evictedBefore = _evicted;
      final pending = StringBuffer();
      var pendingBytes = 0, pendingRecords = 0, pendingLastSequence = 0;
      Future<void> flushSegment() async {
        if (pendingRecords == 0) return;
        final segment = _segments.last;
        // The batch already has a hard byte cap. Flush each contiguous segment
        // once, then advance its accounting only after that actual flush.
        await _segment(
          segment['number']!,
        ).writeAsString(pending.toString(), mode: FileMode.append, flush: true);
        segment['bytes'] = segment['bytes']! + pendingBytes;
        segment['records'] = segment['records']! + pendingRecords;
        segment['last'] = pendingLastSequence;
        pending.clear();
        pendingBytes = pendingRecords = 0;
      }

      for (final record in batch.records) {
        final size = record.encodedBytes;
        if (size > limits.maxRecordBytes ||
            record.context.recordingId != _recordingId ||
            record.context.streamId != batch.manifest.streamId) {
          throw const FormatException('Record does not belong to this spool');
        }
        if (_segments.isEmpty ||
            _segments.last['bytes']! + pendingBytes + size >
                limits.maxSegmentBytes) {
          await flushSegment();
          // Remove only our own numbered segment; never a foreign file or symlink.
          if (_segments.length >= limits.maxSegments) {
            final old = _segments.removeAt(0);
            final file = _segment(old['number']!);
            if (await FileSystemEntity.type(file.path, followLinks: false) !=
                FileSystemEntityType.file) {
              throw const FormatException('Invalid spool segment');
            }
            await file.delete();
            _evicted += old['records']!;
          }
          _segments.add({
            'number': _next++,
            'bytes': 0,
            'records': 0,
            'first': record.sequence,
            'last': record.sequence,
          });
        }
        pending.write(record.jsonLine);
        pendingBytes += size;
        pendingRecords++;
        pendingLastSequence = record.sequence;
      }
      await flushSegment();
      final manifest = DiagnosticManifest.fromJson({
        ...batch.manifest.toJson(),
        'persistence': DiagnosticPersistence.flushed.name,
        'write_failure': DiagnosticWriteFailure.none.name,
        'flushed_through_sequence': batch.records.last.sequence,
        'first_spool_sequence': _segments.first['first'],
        'last_spool_sequence': _segments.last['last'],
        'spool_evicted_records': _evicted,
        'unacknowledged_records': 0,
      });
      await _checkpoint(manifest);
      return DiagnosticWriteReceipt(
        persistence: DiagnosticPersistence.flushed,
        flushedThroughSequence: batch.records.last.sequence,
        firstRetainedSequence: _segments.first['first'],
        lastRetainedSequence: _segments.last['last'],
        evictedRecords: _evicted - evictedBefore,
      );
    } on FileSystemException {
      return const DiagnosticWriteReceipt(
        persistence: DiagnosticPersistence.unknown,
        failure: DiagnosticWriteFailure.io,
      );
    } on FormatException {
      return const DiagnosticWriteReceipt(
        persistence: DiagnosticPersistence.unknown,
        failure: DiagnosticWriteFailure.corrupt,
      );
    } on StateError {
      return const DiagnosticWriteReceipt(
        persistence: DiagnosticPersistence.unknown,
        failure: DiagnosticWriteFailure.closed,
      );
    } finally {
      _busy = false;
    }
  }

  @override
  Future<DiagnosticSnapshot?> recover() async {
    if (_busy || _closed) {
      throw StateError('Writer is closed or an operation is unresolved');
    }
    _busy = true;
    try {
      if (!await directory.exists()) {
        return null;
      }
      await _ownedDirectory();
      if (!await _metadata.exists()) {
        return null;
      }
      if (await _metadata.length() > limits.maxRetainedBytes) {
        throw const FormatException('Diagnostic manifest exceeds limit');
      }
      final json = (jsonDecode(await _metadata.readAsString()) as Map)
          .cast<String, dynamic>();
      if (json.keys.any(
            (k) => !{
              'spool_schema',
              'manifest',
              'segments',
              'next_segment',
              'evicted_records',
            }.contains(k),
          ) ||
          json['spool_schema'] != diagnosticSchemaVersion) {
        throw const FormatException('Unknown diagnostic spool');
      }
      final manifest = DiagnosticManifest.fromJson(
        (json['manifest'] as Map).cast<String, dynamic>(),
      );
      if (manifest.inFlight.length > limits.maxInFlight ||
          manifest.externalSources.length > limits.maxInFlight) {
        throw const FormatException('Spool in-flight limit exceeded');
      }
      final segments = (json['segments'] as List).cast<Map>();
      if (segments.length > limits.maxSegments) {
        throw const FormatException('Spool segment limit exceeded');
      }
      final records = Queue<DiagnosticRecord>();
      var bytes = 0, previous = 0;
      var truncated = false;
      var checkpointIntact = true;
      int? firstSpoolSequence;
      var inFlightDropped = 0;
      final inFlight = {
        for (final span in manifest.inFlight) span.context.spanId: span,
      };
      var sawStop = false;
      for (final segment in segments) {
        if (segment.keys.any(
          (k) => !{'number', 'bytes', 'records', 'first', 'last'}.contains(k),
        )) {
          throw const FormatException('Unknown segment metadata');
        }
        final number = segment['number'] as int;
        if (number < 1) {
          throw const FormatException('Invalid segment number');
        }
        final file = _segment(number);
        if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
          truncated = true;
          checkpointIntact = false;
          continue;
        }
        final segmentBytes = await file.length();
        if (segmentBytes > limits.maxSegmentBytes) {
          throw const FormatException('Spool segment exceeds limit');
        }
        var segmentRecords = 0;
        int? segmentFirst, segmentLast;
        for (final line in const LineSplitter().convert(
          await file.readAsString(),
        )) {
          try {
            if (utf8.encode('$line\n').length > limits.maxRecordBytes) {
              throw const FormatException('Record exceeds limit');
            }
            final record = DiagnosticRecord.fromJson(
              (jsonDecode(line) as Map).cast<String, dynamic>(),
            );
            if (record.context.recordingId != manifest.recordingId ||
                record.context.streamId != manifest.streamId ||
                record.sequence <= previous) {
              throw const FormatException('Record source/range mismatch');
            }
            previous = record.sequence;
            firstSpoolSequence ??= record.sequence;
            segmentFirst ??= record.sequence;
            segmentLast = record.sequence;
            segmentRecords++;
            records.add(record);
            bytes += record.encodedBytes;
            if (record.kind == DiagnosticRecordKind.spanStart &&
                record.operation != null) {
              if (!inFlight.containsKey(record.context.spanId) &&
                  inFlight.length >= limits.maxInFlight) {
                inFlightDropped++;
                truncated = true;
              } else {
                inFlight[record.context.spanId] = DiagnosticOpenSpan(
                  record.context,
                  record.operation!,
                  record.utcMicros,
                  record.monotonicMicros,
                  suboperation: record.suboperation,
                );
              }
            } else if (record.kind == DiagnosticRecordKind.spanEnd) {
              inFlight.remove(record.context.spanId);
            } else if (record.kind == DiagnosticRecordKind.recordingStop) {
              sawStop = true;
            }
            while (records.length > limits.maxRecords ||
                bytes > limits.maxRetainedBytes) {
              bytes -= records.removeFirst().encodedBytes;
              truncated = true;
            }
          } catch (_) {
            truncated = true;
            checkpointIntact = false;
          }
        }
        if (segmentBytes != segment['bytes'] ||
            segmentRecords != segment['records'] ||
            segmentFirst != segment['first'] ||
            segmentLast != segment['last']) {
          checkpointIntact = false;
          truncated = true;
        }
      }
      // Stop itself can be dropped by a full queue. An atomic, flushed terminal
      // checkpoint still proves the recorder stopped. Trust it only when its
      // complete disk suffix validates; projection limits may trim that suffix
      // in memory without making the durable checkpoint incomplete.
      final stoppedCheckpoint =
          !manifest.recording &&
          manifest.persistence == DiagnosticPersistence.flushed &&
          manifest.writeFailure == DiagnosticWriteFailure.none &&
          manifest.unacknowledgedRecords == 0 &&
          manifest.inFlight.isEmpty &&
          checkpointIntact &&
          segments.isNotEmpty &&
          firstSpoolSequence == manifest.firstSpoolSequence &&
          previous == manifest.lastSpoolSequence &&
          previous == manifest.flushedThroughSequence;
      final recovered = DiagnosticManifest.fromJson({
        ...manifest.toJson(),
        'recovered': true,
        'recording': !sawStop && !stoppedCheckpoint,
        'in_flight': inFlight.values.map((s) => s.toJson()).toList(),
        'recovery_truncated': truncated,
        'loss': {
          for (final e in manifest.loss.entries) e.key.name: e.value,
          if (inFlightDropped > 0)
            DiagnosticLoss.recoveryInFlightFull.name:
                (manifest.loss[DiagnosticLoss.recoveryInFlightFull] ?? 0) +
                inFlightDropped,
        },
        'first_retained_sequence': records.isEmpty
            ? null
            : records.first.sequence,
        'last_retained_sequence': records.isEmpty
            ? null
            : records.last.sequence,
      });
      return DiagnosticSnapshot(recovered, records);
    } finally {
      _busy = false;
    }
  }

  @override
  Future<void> close() async {
    if (_busy) {
      throw StateError('An append is still unresolved');
    }
    _closed = true;
  }
}

// A spool checkpoint is installed whole, beside its segments. This file is also
// used by the plain Dart Linux helper, which cannot import the Flutter app.
Future<void> _writeStringAtomic(File file, String text) async {
  final name = file.uri.pathSegments.last;
  // Keep the owned-spool schema unchanged. One fixed temp satisfies its bound;
  // the kernel lock is outside the spool and its recording-owner directory.
  final tmp = File('${file.parent.path}/.$name.0.tmp');
  final writer = await TemporaryFile.acquire(file,
      lockFile: TemporaryFile.externalLockFor(file), temporary: tmp, manageTemporary: false);
  try {
    writer.recoverLegacy('.$name.', '.tmp');
    await tmp.writeAsString(text, flush: true);
    for (var attempt = 0;; attempt++) {
      try {
        await tmp.rename(file.path);
        break;
      } on FileSystemException {
        if (!Platform.isWindows || attempt >= 20) rethrow;
        try { await file.delete(); } on FileSystemException catch (_) {}
        await Future<void>.delayed(Duration(milliseconds: 5 * (attempt + 1)));
      }
    }
  } catch (_) {
    try { if (await tmp.exists()) await tmp.delete(); } catch (_) {}
    rethrow;
  } finally {
    try { if (await tmp.exists()) await tmp.delete(); } finally { writer.close(); }
  }
}
