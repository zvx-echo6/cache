import 'dart:async';
// Explicit cross-language verification; not run by the normal app test suite.
// Run with the staged app package_config and a compiled, focused Rust test binary.
// Arguments: <native-test-executable> <exact-test-filter> <new-output-directory>.
import 'dart:convert';
import 'dart:io';

import 'package:cache_search/diagnostics.dart';

import 'package:cache/files.dart' as files;
import 'package:cache/platform/diagnostic_spool.dart';

void require(bool condition, String message) {
  if (!condition) {
    throw StateError(message);
  }
}

bool equalJson(Object? left, Object? right) {
  if (left is Map && right is Map) {
    return left.length == right.length &&
        left.keys.every(
          (key) => right.containsKey(key) && equalJson(left[key], right[key]),
        );
  }
  if (left is List && right is List) {
    return left.length == right.length &&
        List.generate(
          left.length,
          (index) => equalJson(left[index], right[index]),
        ).every((value) => value);
  }
  return left == right;
}

Future<void> main(List<String> args) async {
  if (args.length != 3) {
    throw ArgumentError(
      'Expected native executable, exact test filter, and new output directory',
    );
  }
  final directory = Directory(args[2]);
  require(!await directory.exists(), 'Verification directory already exists');
  await directory.create(recursive: true);
  final spool = Directory('${directory.path}/spool');
  final limits = DiagnosticLimits(
    maxRecords: 512,
    maxRetainedBytes: 1048576,
    maxRecordBytes: 4096,
    maxInFlight: 64,
    maxQueuedBytes: 1048576,
    maxBatchBytes: 65536,
    maxSegmentBytes: 131072,
    maxSegments: 8,
    writeTimeout: const Duration(seconds: 3),
  );
  final recorder =
      DiagnosticRecorder(
        resource: DiagnosticResource(
          build: 67,
          platform: DiagnosticPlatform.linux,
          stream: DiagnosticStream.application,
          generation: 1,
        ),
        limits: limits,
        writer: FileDiagnosticRecordWriter(directory: spool, limits: limits),
      )..start(
        coverage: {DiagnosticComponent.native: DiagnosticCoverage.recording},
      );
  var stopped = false;
  try {
    final source = recorder.createExternalSource(
      clockDomain: DiagnosticClockDomain.rustProcessMonotonic,
    )!;
    final fixture = File('${directory.path}/native-batch.json');
    final child = await Process.start(
      args[0],
      [args[1], '--exact', '--test-threads=1'],
      environment: {
        'CACHE_DIAG_FIXTURE_PATH': fixture.absolute.path,
        'CACHE_DIAG_SOURCE_ID': '${source.streamId}',
        'CACHE_DIAG_GENERATION': '${source.generation}',
      },
    );
    final output = child.stdout.transform(utf8.decoder).join();
    final errors = child.stderr.transform(utf8.decoder).join();
    int exitCode;
    try {
      exitCode = await child.exitCode.timeout(const Duration(seconds: 60));
    } on TimeoutException {
      child.kill(ProcessSignal.sigkill);
      await child.exitCode;
      await Future.wait([output, errors]);
      rethrow;
    }
    await File(
      '${directory.path}/native-stdout.log',
    ).writeAsString(await output);
    await File(
      '${directory.path}/native-stderr.log',
    ).writeAsString(await errors);
    require(exitCode == 0, 'Native fixture test failed');
    require(await fixture.exists(), 'Native test did not produce a fixture');
    final raw = await fixture.readAsString();
    final native = jsonDecode(raw) as Map<String, dynamic>;
    require(native['streamId'] == source.streamId, 'Native source ID changed');
    require(
      native['generation'] == source.generation,
      'Native generation changed',
    );
    for (final canary in [
      'rnsLinkToken',
      'PRIVATE_TYPED_CANARY',
      'PRIVATE_KEY_CANARY',
      'raw_error',
      'raw_key',
    ]) {
      require(!raw.contains(canary), 'Private canary escaped collector');
    }
    final batch = DiagnosticExternalBatch.fromNativeJson(
      native,
      limits: limits,
    );
    final admission = recorder.tryIngest(batch, source: source);
    final nativeRows = (native['records'] as List).cast<Map<String, dynamic>>();
    require(nativeRows.isNotEmpty, 'No native records collected');
    require(
      admission.acceptedRecords == nativeRows.length,
      'Native records rejected',
    );
    require(admission.rejectedRecords == 0, 'Native records unmapped');
    final snapshot = await recorder.stop(
      drainBudget: const Duration(seconds: 3),
    );
    stopped = true;
    require(
      snapshot.manifest.persistence == DiagnosticPersistence.flushed,
      'Schema spool not flushed',
    );
    require(
      snapshot.manifest.unacknowledgedRecords == 0,
      'Unacknowledged spool records',
    );
    final recoveryWriter = FileDiagnosticRecordWriter(
      directory: spool,
      limits: limits,
    );
    final recovered = await recoveryWriter.recover();
    await recoveryWriter.close();
    if (recovered == null) {
      throw StateError('Schema spool recovery failed');
    }
    final bundle = DiagnosticExportBundle.fromSnapshots([recovered]);
    final wrapped = const LineSplitter()
        .convert(bundle.recordsJsonl)
        .map((line) => jsonDecode(line) as Map<String, dynamic>)
        .map((wrapper) => wrapper['record'] as Map<String, dynamic>)
        .where((record) => record['kind'] == 'external')
        .toList();
    require(
      wrapped.length == nativeRows.length,
      'Export changed native row count',
    );
    final bySequence = {for (final row in nativeRows) row['sequence']: row};
    final observedCodes = <int>{};
    final providerVerdicts = <int>{};
    final aliases = <int>{};
    for (final wrapper in wrapped) {
      final external = wrapper['external'] as Map<String, dynamic>;
      final origin = external['source'] as Map<String, dynamic>;
      require(origin['streamId'] == source.streamId, 'Export changed source');
      require(
        origin['generation'] == source.generation,
        'Export changed generation',
      );
      final row = external['record'] as Map<String, dynamic>;
      final original = bySequence[row['sequence']];
      if (original == null) {
        throw StateError('Export invented native sequence');
      }
      require(
        external['schemaVersion'] == native['schemaVersion'],
        'Native version lost',
      );
      require(
        external['wallAnchorMillis'] == native['wallAnchorMillis'],
        'Wall anchor changed',
      );
      require(
        external['monotonicAnchorNanos'] == native['monotonicAnchorNanos'],
        'Monotonic anchor changed',
      );
      for (final key in [
        'monotonicNanos',
        'operationCode',
        'phaseCode',
        'outcomeCode',
        'reasonCode',
        'span',
        'parent',
        'engineGeneration',
        'nodeGeneration',
        'adapterGeneration',
      ]) {
        require(row[key] == original[key], 'Export changed native $key');
      }
      require(
        equalJson(row['measures'], original['measures']),
        'Export changed typed measures',
      );
      require(
        equalJson(row['flags'], original['flags']),
        'Export changed typed flags',
      );
      require(
        equalJson(row['links'], original['links']),
        'Native causal links changed',
      );
      final measures = row['measures'] as Map<String, dynamic>;
      if (measures['requestFailureCode'] case final int code) {
        observedCodes.add(code);
      }
      if (measures['providerVerdictCode'] case final int verdict) {
        providerVerdicts.add(verdict);
      }
      if (measures['rnsLinkAlias'] case final int alias) {
        require(alias > 0, 'Invalid recording-local alias');
        aliases.add(alias);
      }
    }
    require(
      observedCodes.containsAll([2, 10, 11, 12, 14, 15]),
      'Representative typed request failures missing',
    );
    require(
      providerVerdicts.containsAll([1, 2, 3, 4, 5, 6]),
      'Representative provider verdicts missing',
    );
    require(aliases.isNotEmpty, 'No actual-link alias reached export');
    require(
      nativeRows.any(
        (row) =>
            row['reasonCode'] == 69 &&
            (row['measures'] as Map)['requestFailureCode'] == 14,
      ),
      'Inner typed timeout missing',
    );
    require(
      nativeRows.any(
        (row) =>
            row['reasonCode'] == 68 &&
            !(row['measures'] as Map).containsKey('requestFailureCode'),
      ),
      'Outer deadline distinction missing',
    );
    require(
      !bundle.recordsJsonl.contains('rnsLinkToken'),
      'Private token in export',
    );
    for (final entry in {
      'diagnostic-records.jsonl': bundle.recordsJsonl,
      'diagnostic-manifest.json': bundle.manifestJson,
      'diagnostic-summary.txt': bundle.summaryText,
    }.entries) {
      await files.writeStringAtomic(
        File('${directory.path}/${entry.key}'),
        entry.value,
      );
    }
    await files.writeStringAtomic(
      File('${directory.path}/proof.json'),
      jsonEncode({
        'nativeRecords': nativeRows.length,
        'sourceId': source.streamId,
        'generation': source.generation,
        'requestCodes': observedCodes.toList()..sort(),
        'providerVerdicts': providerVerdicts.toList()..sort(),
        'aliasCount': aliases.length,
        'nativeIdsRewritten': false,
        'spoolRecovered': true,
        'exportVerified': true,
      }),
    );
    stdout.writeln(
      'Native collection, SDK ingestion, spool recovery and export PASS',
    );
  } finally {
    if (!stopped) {
      await recorder.stop(drainBudget: const Duration(seconds: 3));
    }
  }
}
