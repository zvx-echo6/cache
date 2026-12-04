import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../../packages/cache_search/lib/diagnostics.dart';
import '../../../packages/cache_search/lib/diagnostic_controller.dart';
import '../../../packages/cache_search/lib/src/errors.dart';
import '../bin/technical_recording.dart';
import 'fake_native.dart';

class Endpoint implements DiagnosticNativeEndpoint {
  final actions = <String>[];
  bool stopped = false;
  Completer<void>? holdStart;
  int active = 0, maximum = 0;
  @override
  Future<Map<String, dynamic>> callDiagnostics(Map<String, Object?> args) async {
    final action = args['action'] as String;
    actions.add(action);
    active++;
    if (active > maximum) maximum = active;
    await Future<void>.delayed(Duration.zero);
    try {
      if (action == 'start') {
        stopped = false;
        await holdStart?.future;
      }
      if (action == 'stop') stopped = true;
      return {
        'schemaVersion': 1, 'streamId': args['streamId'],
        'generation': args['generation'] ?? args['expectedGeneration'],
        'status': stopped ? 'stopped' : 'recording',
        'coverage': [{'componentCode': 3, 'stateCode': 2, 'reasonCode': 0}],
        'clockDomain': 'rustProcessMonotonic', 'wallAnchorMillis': 1796112000000, 'monotonicAnchorNanos': 0,
        if (action == 'drain') ...{
          'firstSequence': null, 'lastSequence': null, 'producedThrough': 0,
          'more': false, 'records': <Object>[],
          'loss': {for (final key in ['bufferFull', 'contended', 'oversize', 'evicted', 'mappingExhausted', 'coalesced']) key: 0},
        },
      };
    } finally { active--; }
  }
}

void main() {
  late Directory directory;
  late Endpoint endpoint;
  late HostTechnicalRecording host;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('cache-host-recording-');
    endpoint = Endpoint();
    host = HostTechnicalRecording(directory: directory, build: 74,
      sourceRevision: '785a7c47196b1813d376b62a3f18d4a509a4faa2',
      nativeEndpoint: () => endpoint, pumpEvery: Duration.zero);
  });
  tearDown(() async {
    await host.close();
    await directory.delete(recursive: true);
  });

  test('preparation and status never activate native recording; two clients share one start', () async {
    await host.prepare();
    await host.handle('recording.status', {});
    expect(endpoint.actions, isEmpty);
    await Future.wait([host.handle('recording.start', {}), host.handle('recording.start', {})]);
    expect(endpoint.actions.where((a) => a == 'start'), hasLength(1));
    expect(host.status()['sessions'], 1);
    expect(host.status()['phase'], 'recording');
    final before = endpoint.actions.length;
    await Future.wait([host.handle('recording.status', {}), host.handle('recording.status', {})]);
    expect(endpoint.actions.length, before, reason: 'reading status cannot drain the native source');
    await host.handle('recording.stop', {});
    expect(endpoint.maximum, 1);
  });

  test('host pump continues with no browser, then stops with the recording', () async {
    await host.close();
    host = HostTechnicalRecording(directory: directory, build: 74, nativeEndpoint: () => endpoint,
      pumpEvery: const Duration(milliseconds: 10));
    await host.handle('recording.start', {});
    final initial = endpoint.actions.length;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(endpoint.actions.length, greaterThan(initial));
    await host.handle('recording.stop', {});
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final stopped = endpoint.actions.length;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(endpoint.actions.length, stopped);
    expect(endpoint.maximum, 1);
  });

  test('helper close waits for its active start then retires that exact native owner', () async {
    endpoint.holdStart = Completer<void>();
    final starting = host.handle('recording.start', {});
    while (!endpoint.actions.contains('start')) {
      await Future<void>.delayed(Duration.zero);
    }
    final closing = host.close();
    endpoint.holdStart!.complete();
    await starting;
    await closing;
    expect(endpoint.actions.where((action) => action == 'stop'), hasLength(1));
    expect(endpoint.maximum, 1);
    expect(host.currentRecorder, isNull);
  });

  test('headless core spans export only schema metadata and honest server coverage', () async {
    await host.handle('recording.start', {});
    final native = FakeNative()..replies['version'] = '{"private":"PRIVATE_RESULT"}';
    final dispatcher = RecordingCoreDispatcher(() => native, () => host.currentRecorder);
    dispatcher.handle('open', {'sources': [], 'extra': {'PRIVATE_CONFIG': 'PRIVATE_SECRET'}});
    dispatcher.handle('version', {'PRIVATE_REQUEST': 'PRIVATE_ARGUMENT'});
    await host.handle('recording.stop', {});
    final result = await host.handle('recording.export', {}) as Map;
    final data = result['bundle'] as Map;
    final bundle = DiagnosticExportBundle.fromSerialized(recordsJsonl: data['records'] as String,
      manifestJson: data['manifest'] as String, maxBytes: 16908288);
    expect(bundle.recordsJsonl, contains('coreVersion'));
    expect(bundle.recordsJsonl + bundle.manifestJson + bundle.summaryText, isNot(contains('PRIVATE_')));
    final manifest = (jsonDecode(bundle.manifestJson)['streams'] as List).single as Map;
    expect(manifest['resource']['platform'], 'linux');
    expect(manifest['resource']['stream'], 'server');
    expect(manifest['resource']['source_revision'], '785a7c47196b1813d376b62a3f18d4a509a4faa2');
    expect(manifest['coverage']['core'], 'recording');
    expect(manifest['coverage']['models'], 'notIntegrated');
    final corrupted = jsonDecode(bundle.manifestJson) as Map<String, dynamic>;
    corrupted['privateLog'] = 'PRIVATE_TEXT';
    expect(() => DiagnosticExportBundle.fromSerialized(recordsJsonl: bundle.recordsJsonl,
      manifestJson: jsonEncode(corrupted), maxBytes: 16908288), throwsFormatException);
    final lines = const LineSplitter().convert(bundle.recordsJsonl);
    final first = jsonDecode(lines.first) as Map<String, dynamic>;
    (first['resource'] as Map)['build'] = 999;
    lines[0] = jsonEncode(first);
    expect(() => DiagnosticExportBundle.fromSerialized(recordsJsonl: '${lines.join('\n')}\n',
      manifestJson: bundle.manifestJson, maxBytes: 16908288), throwsFormatException,
      reason: 'an inconsistent resource must not be silently relabelled');
  });

  test('retention is two sessions and restart recovers without enabling recording', () async {
    for (var i = 0; i < 3; i++) {
      await host.handle('recording.start', {});
      await host.handle('recording.stop', {});
    }
    expect(host.status()['sessions'], 2);
    expect(await Directory('${directory.path}/technical-recordings').list().length, 2);
    await host.close();
    endpoint.actions.clear();
    host = HostTechnicalRecording(directory: directory, build: 74, nativeEndpoint: () => endpoint, pumpEvery: Duration.zero);
    await host.prepare();
    expect(host.status()['sessions'], 2);
    expect(host.status()['phase'], 'off');
    expect(host.status()['can_share'], isTrue);
    expect(endpoint.actions, isEmpty);
  });

  test('browser cannot supply native drain arguments or change recording quotas', () async {
    await expectLater(host.handle('recording.drain', {}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'forbidden')));
    await expectLater(host.handle('recording.start', {'maxBytes': 1000000000}), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'bad_args')));
    expect(endpoint.actions, isEmpty);
  });
}
