import 'dart:convert';

import 'package:cache/platform/app_recording_web.dart';
import 'package:cache/platform/app_recording_base.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/src/core_transport.dart';
import 'package:flutter_test/flutter_test.dart';

class Host {
  bool recording = false;
  int sessions = 0, starts = 0;
  DiagnosticExportBundle? bundle;
  final calls = <String>[];
  Future<dynamic> call(String op) async {
    calls.add(op);
    if (op == 'recording.start' && !recording) { recording = true; sessions++; starts++; }
    if (op == 'recording.stop') recording = false;
    return {
      'schema': 1, 'phase': recording ? 'recording' : 'off', 'failure': 'none',
      'sessions': sessions, 'has_loss': false, 'native_available': recording,
      'can_start': !recording, 'can_stop': recording, 'can_share': sessions > 0,
      if (op == 'recording.export' && bundle != null)
        'bundle': {'records': bundle!.recordsJsonl, 'manifest': bundle!.manifestJson},
    };
  }
}

class _MemoryWriter implements DiagnosticRecordWriter {
  @override
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch batch) async => DiagnosticWriteReceipt(
    persistence: DiagnosticPersistence.flushed,
    flushedThroughSequence: batch.records.last.sequence,
    firstRetainedSequence: batch.records.first.sequence,
    lastRetainedSequence: batch.records.last.sequence,
  );
  @override
  Future<DiagnosticSnapshot?> recover() async => null;
  @override
  Future<void> close() async {}
}
class Transport implements CoreTransport {
  Transport(this.host);
  final Host host;
  bool closed = false;
  @override
  Future<dynamic> call(String op, Map<String, dynamic> args) {
    expect(args, isEmpty);
    return host.call(op);
  }
  @override
  Future<void> close() async { closed = true; }
}

void main() {
  test('Save hands the closed-schema host snapshot to the browser download', () async {
    final policy = AppRecordingPolicy.candidate();
    final recorder = DiagnosticRecorder(
      resource: DiagnosticResource(build: 74, platform: DiagnosticPlatform.linux,
        stream: DiagnosticStream.server, generation: 1),
      limits: policy.limits, writer: _MemoryWriter(),
    );
    recorder.start(coverage: {DiagnosticComponent.core: DiagnosticCoverage.recording});
    final snapshot = await recorder.stop(drainBudget: const Duration(seconds: 1));
    final host = Host()..bundle = DiagnosticExportBundle.fromSnapshots([snapshot]);
    String? fileName, text;
    final browser = WebAppRecording(policy: policy, transport: Transport(host), pollEvery: Duration.zero,
      download: (name, body) { fileName = name; text = body; });
    await browser.save();
    expect(fileName, 'cache-technical-recording.json');
    final envelope = jsonDecode(text!) as Map;
    expect(envelope['format'], 'cache-technical-recording');
    expect(envelope['version'], 1);
    expect(envelope['files'], hasLength(3));
    expect(host.calls, ['recording.export']);
    expect(browser.status.failure, AppRecordingFailure.none);
    browser.dispose();
  });

  test('two tabs see the same host owner and closing either tab does not stop it', () async {
    final host = Host();
    final firstTransport = Transport(host), secondTransport = Transport(host);
    final first = WebAppRecording(policy: AppRecordingPolicy.candidate(), transport: firstTransport, pollEvery: Duration.zero);
    final second = WebAppRecording(policy: AppRecordingPolicy.candidate(), transport: secondTransport, pollEvery: Duration.zero);
    await first.prepare();
    await second.prepare();
    expect(host.starts, 0);
    await first.start();
    await second.prepare();
    expect(second.status.phase, AppRecordingPhase.recording);
    expect(second.canStart, isFalse);
    expect(second.canStop, isTrue);
    expect(first.currentRecorder, isNull);
    expect(second.currentRecorder, isNull);
    first.dispose();
    expect(firstTransport.closed, isTrue);
    expect(host.recording, isTrue);
    expect(host.calls.where((op) => op == 'recording.stop'), isEmpty);
    await second.stop();
    expect(host.recording, isFalse);
    expect(host.starts, 1);
    second.dispose();
  });
}
