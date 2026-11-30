import 'dart:async';
import 'dart:convert';

import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/src/transport_isolate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'component_recording_fixture.dart';
import 'engine_test.dart' show FakeNative;

CsNative _native() => FakeNative()..replies['version'] = '{"version":"secret-result"}';
const _failureCodes = ['no_space', 'io', 'busy', 'private-unknown-code', 'cancelled'];
class _Failures extends FakeNative {
  var next = 0;
  @override
  String? version() => throw CacheSearchException(_failureCodes[next++], 'private-message /private/path');
}
CsNative _failures() => _Failures();
http.Response _json(Object body) => http.Response(jsonEncode(body), 200);

void main() {
  test('stable core error codes survive isolate and HTTP while message/path stay private', () async {
    final allReasons = <List<DiagnosticReason>>[];
    for (final isolate in [true, false]) {
      for (final enabled in [false, true]) {
        final r = componentRecording();
        final CoreTransport transport;
        if (isolate) {
          transport = await IsolateTransport.spawn(_failures, diagnostics: enabled ? () => r : null);
          await transport.call('open', {'sources': []});
        } else {
          var next = 0;
          transport = HttpTransport(diagnostics: enabled ? () => r : null,
            client: MockClient((_) async => _json({'ok': false, 'error': {
              'code': _failureCodes[next++], 'message': 'private-message /private/path'}})));
        }
        for (final code in _failureCodes) {
          await expectLater(transport.call('version', {}), throwsA(isA<CacheSearchException>()
            .having((e) => e.code, 'original machine code', code)
            .having((e) => e.message, 'original caller message', 'private-message /private/path')));
        }
        final ends = componentEnds(r).where((e) => e.suboperation == DiagnosticSuboperation.coreVersion).toList();
        expect(ends.length, enabled ? 5 : 0);
        if (enabled) {
          expect(ends.map((e) => e.reason).toSet(), hasLength(5));
          expect(ends.map((e) => e.reason), [DiagnosticReason.coreNoSpace, DiagnosticReason.coreIo,
            DiagnosticReason.coreBusy, DiagnosticReason.unknown, DiagnosticReason.coreCancelled]);
          expect(ends.map((e) => e.outcome), [DiagnosticOutcome.failed, DiagnosticOutcome.failed,
            DiagnosticOutcome.failed, DiagnosticOutcome.failed, DiagnosticOutcome.cancelled]);
          allReasons.add(ends.map((e) => e.reason).toList());
          final exported = componentExport(r);
          for (final reason in ends.map((e) => e.reason)) {
            expect(exported, contains('"reason":"${reason.name}"'));
          }
        }
        expect(componentExport(r), isNot(contains('private-')));
        expect(componentExport(r), isNot(contains('/private/path')));
        await transport.close();
        await r.stop(drainBudget: const Duration(seconds: 1));
      }
    }
    expect(allReasons[0], allReasons[1]);
  });

  test('cap1 observer tracking stays bounded while every concurrent call still resolves', () async {
    for (final enabled in [false, true]) {
      final r = componentRecording(maxInFlight: 1);
      final t = await IsolateTransport.spawn(_native, diagnostics: enabled ? () => r : null);
      await t.call('open', {'sources': []});
      // No event-loop yield: every real completer remains pending on this side.
      final calls = [for (var i = 0; i < 64; i++) t.call('version', {})];
      expect(t.debugDiagnosticTrackingCount, enabled ? 1 : 0);
      if (enabled) expect(r.snapshot().manifest.loss[DiagnosticLoss.inFlightFull], 63);
      expect(await Future.wait(calls), List.filled(64, {'version': 'secret-result'}));
      expect(t.debugDiagnosticTrackingCount, 0);
      await t.close();
      await r.stop(drainBudget: const Duration(seconds: 1));
    }
  });

  test('stopped generations are pruned without dropping their real pending calls', () async {
    final recorders = <DiagnosticRecorder>[];
    DiagnosticRecorder? current;
    final t = await IsolateTransport.spawn(_native, diagnostics: () => current);
    await t.call('open', {'sources': []});
    final calls = <Future<dynamic>>[], stopped = <Future<DiagnosticSnapshot>>[];
    for (var generation = 1; generation <= 16; generation++) {
      if (current != null) stopped.add(current.stop(drainBudget: const Duration(seconds: 1)));
      current = componentRecording(generation: generation, maxInFlight: 1);
      recorders.add(current);
      for (var i = 0; i < 8; i++) {
        calls.add(t.call('version', {}));
      }
      expect(t.debugDiagnosticTrackingCount, 1, reason: 'generation $generation');
    }
    expect(await Future.wait(calls), List.filled(128, {'version': 'secret-result'}));
    await Future.wait(stopped);
    expect(t.debugDiagnosticTrackingCount, 0);
    for (final old in recorders.take(15)) {
      expect(componentEnds(old).single.outcome, DiagnosticOutcome.unfinished);
      expect(componentEnds(old).single.reason, DiagnosticReason.recordingStopped);
    }
    expect(componentEnds(recorders.last).single.outcome, DiagnosticOutcome.succeeded);
    await t.close();
    await recorders.last.stop(drainBudget: const Duration(seconds: 1));
  });

  test('SearchCore.open defaults off and forwards replaceable getter to selected transport', () async {
    final first = componentRecording(), second = componentRecording(generation: 2);
    var current = first;
    final off = await SearchCore.open([], native: _native);
    await off.version();
    await off.close();
    expect(componentEnds(first), isEmpty);
    final core = await SearchCore.open([], native: _native, diagnostics: () => current);
    expect(componentEnds(first).single.suboperation, DiagnosticSuboperation.coreOpen);
    current = second;
    expect(await core.version(), {'version': 'secret-result'});
    expect(componentEnds(second).single.suboperation, DiagnosticSuboperation.coreVersion);
    await core.close();
    await first.stop(drainBudget: const Duration(seconds: 1));
    await second.stop(drainBudget: const Duration(seconds: 1));
  });

  test('HTTP preserves result/wire and records typed failures without content', () async {
    for (final enabled in [false, true]) {
      final r = componentRecording();
      final seen = <Map>[];
      var attempt = 0;
      final t = HttpTransport(diagnostics: enabled ? () => r : null,
        endpoint: Uri.parse('https://private-endpoint.invalid/secret'),
        client: MockClient((request) async {
          seen.add(jsonDecode(request.body) as Map);
          return switch (attempt++) {
            0 => _json({'ok': true, 'result': 'secret-result'}),
            1 => http.Response('private-auth-body', 401),
            2 => http.Response('private-malformed-body', 502),
            3 => _json({'ok': false, 'error': {'code': 'secret-code', 'message': 'private-error'}}),
            4 => throw http.ClientException('private-network-error'),
            _ => throw TimeoutException('private-timeout'),
          };
        }));
      expect(await t.call('version', {'token': 'private-token'}), 'secret-result');
      for (var i = 0; i < 5; i++) {
        await expectLater(t.call('version', {}), throwsA(isA<CacheSearchException>()));
      }
      expect(seen.first, {'op': 'version', 'args': {'token': 'private-token'}});
      expect(componentEnds(r).map((e) => e.reason), enabled
        ? [DiagnosticReason.none, DiagnosticReason.coreUnauthorized, DiagnosticReason.decode,
            DiagnosticReason.unknown, DiagnosticReason.transport, DiagnosticReason.timeout] : isEmpty);
      final exported = componentExport(r);
      if (enabled) {
        expect(exported, contains('"suboperation":"coreVersion"'));
        expect(exported, contains('"outcome":"timedOut"'));
        expect(exported, contains('"reason":"decode"'));
      }
      for (final secret in ['private-', 'secret-result', 'secret-code']) {
        expect(exported, isNot(contains(secret)));
      }
      await t.close();
      await r.stop(drainBudget: const Duration(seconds: 1));
    }
  });

  test('getter session replacement keeps outstanding HTTP operation on original recording', () async {
    final first = componentRecording(), second = componentRecording(generation: 2);
    var current = first;
    final gate = Completer<http.Response>();
    var count = 0;
    final t = HttpTransport(diagnostics: () => current,
      client: MockClient((_) => count++ == 0 ? gate.future : Future.value(_json({'ok': true, 'result': 2}))));
    final pending = t.call('search', {'query': 'private-question'});
    expect(first.snapshot().manifest.inFlight, hasLength(1));
    current = second;
    expect(await t.call('version', {}), 2);
    gate.complete(_json({'ok': true, 'result': 1}));
    expect(await pending, 1);
    expect(componentEnds(first).single.suboperation, DiagnosticSuboperation.coreSearch);
    expect(componentEnds(second).single.suboperation, DiagnosticSuboperation.coreVersion);
    expect(first.snapshot().manifest.inFlight, isEmpty);
    await t.close();
    await first.stop(drainBudget: const Duration(seconds: 1));
    await second.stop(drainBudget: const Duration(seconds: 1));
  });

  test('late reply after recording stop cannot end a successor span', () async {
    final first = componentRecording(), second = componentRecording(generation: 2);
    var current = first;
    final gates = [Completer<http.Response>(), Completer<http.Response>()];
    var next = 0;
    final t = HttpTransport(diagnostics: () => current,
      client: MockClient((_) => gates[next++].future));
    final old = t.call('version', {});
    await first.stop(drainBudget: const Duration(seconds: 1));
    current = second;
    final replacement = t.call('version', {});
    gates[0].complete(_json({'ok': true, 'result': 1}));
    expect(await old, 1);
    expect(componentEnds(second), isEmpty);
    expect(second.snapshot().manifest.inFlight, hasLength(1));
    gates[1].complete(_json({'ok': true, 'result': 2}));
    expect(await replacement, 2);
    expect(componentEnds(second).single.outcome, DiagnosticOutcome.succeeded);
    expect(componentEnds(first).single.outcome, DiagnosticOutcome.unfinished);
    expect(componentEnds(first).single.reason, DiagnosticReason.recordingStopped);
    expect(componentExport(first), contains('"outcome":"unfinished"'));
    expect(componentExport(first), contains('"reason":"recordingStopped"'));
    await t.close();
    await second.stop(drainBudget: const Duration(seconds: 1));
  });

  test('scope links nested calls and throwing getter leaves transport result intact', () async {
    final r = componentRecording();
    final parent = r.begin(DiagnosticOperation.toolCall);
    final t = HttpTransport(diagnostics: () => r,
      client: MockClient((_) async => _json({'ok': true, 'result': 7})));
    expect(await runWithDiagnosticContext(parent, () => t.call('version', {})), 7);
    final child = r.snapshot().records.singleWhere((e) =>
      e.kind == DiagnosticRecordKind.spanStart && e.operation == DiagnosticOperation.httpCall);
    expect(child.parent?.spanId, parent.context!.spanId);
    expect(child.context.traceId, parent.context!.traceId);
    final faulty = HttpTransport(diagnostics: () => throw StateError('private-getter'),
      client: MockClient((_) async => _json({'ok': true, 'result': 8})));
    expect(await faulty.call('version', {}), 8);
    parent.end(DiagnosticOutcome.succeeded);
    await t.close(); await faulty.close();
    await r.stop(drainBudget: const Duration(seconds: 1));
  });

  test('isolate IDs correlate overlap, failures and close without argument capture', () async {
    final r = componentRecording();
    final t = await IsolateTransport.spawn(_native, diagnostics: () => r);
    await t.call('open', {'sources': []});
    final results = await Future.wait([t.call('version', {}), t.call('version', {})]);
    expect(results, [{'version': 'secret-result'}, {'version': 'secret-result'}]);
    await expectLater(t.call('private-unrecognized-operation', {'secret': 'private-arg'}),
      throwsA(isA<CacheSearchException>()));
    final pending = t.call('version', {});
    final assertion = expectLater(pending, throwsA(isA<CacheSearchException>()));
    await t.close();
    await assertion;
    final ends = componentEnds(r);
    expect(ends.map((e) => e.outcome), [DiagnosticOutcome.succeeded,
      DiagnosticOutcome.succeeded, DiagnosticOutcome.succeeded,
      DiagnosticOutcome.failed, DiagnosticOutcome.failed]);
    expect(ends.last.reason, DiagnosticReason.lifecycle);
    expect(ends[3].suboperation, DiagnosticSuboperation.unknown);
    final queued = r.snapshot().records.where((e) => e.phase == DiagnosticPhase.queued);
    expect(queued.map((e) => e.measures[DiagnosticMeasure.requestId]).toSet(), hasLength(5));
    expect(componentExport(r), isNot(contains('private-')));
    expect(componentExport(r), isNot(contains('secret-result')));
    await r.stop(drainBudget: const Duration(seconds: 1));
  });
}
