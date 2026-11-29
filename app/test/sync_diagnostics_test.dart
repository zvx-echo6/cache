import 'dart:async';
import 'dart:convert';

import 'package:cache/sharing/sync_diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

class _Probe implements SyncSpaceProbe {
  int calls = 0;
  bool closed = false;
  Completer<List<int?>>? pending;
  @override
  Future<List<int?>> read(List<String> paths) {
    calls++;
    return pending?.future ?? Future.value([100, 200, 101, 201]);
  }

  @override
  void dispose() => closed = true;
}

void main() {
  const secret = 'seeded-private-note-and-identity';
  Map<String, dynamic> status() => {
    'id': secret,
    'name': secret,
    'paused': 'Paused: /private/$secret.md',
    'rounds': 7,
    'last_round': 123,
    'reserve_bytes': 150,
    'log': [
      {'text': secret},
    ],
    'transfer': {
      'path': '/private/$secret.md',
      'peer': secret,
      'size': 40,
      'done': 9,
    },
    'peers': [
      {
        'id': secret,
        'name': secret,
        'error': secret,
        'via': 'bluetooth',
        'speed': 'slow',
        'live': true,
        'last_seen': 123456,
        'unconfirmed': true,
        'fetching': {'share': secret, 'size': 1000, 'done': 42},
      },
    ],
    'waiting': [
      {
        'peer': secret,
        'path': secret,
        'reason': 'Bigger files wait for Wi-Fi',
        'size': 10,
      },
    ],
    'shares': [
      {
        'id': 'notebooks',
        'name': secret,
        'path': '/private/$secret',
        'files': 1,
        'bytes': 272,
        'pending_files': 233,
        'pending_bytes': 1375850,
      },
    ],
  };

  test(
    'Detailed snapshot contains receive state and only safe fields',
    () async {
      final lines = <String>[];
      final probe = _Probe();
      final d = SyncDiagnostics(
        enabled: () => true,
        write: lines.add,
        space: probe,
      );
      d.observe(status(), storePath: '/private/$secret/store');
      await Future<void>.delayed(Duration.zero);
      expect(lines, hasLength(1));
      final j =
          jsonDecode(lines.single.substring(lines.single.indexOf('{'))) as Map;
      expect(j['rounds'], 7);
      expect(j['paused'], true);
      expect(
        j['transfer'],
        true,
        reason: 'paused can be stale during an active transfer',
      );
      expect((j['peers'] as List).single, containsPair('last_seen', 123456));
      expect((j['peers'] as List).single, containsPair('unconfirmed', true));
      expect((j['peers'] as List).single, containsPair('fetching', true));
      expect((j['peers'] as List).single, containsPair('fetching_done', 42));
      expect((j['peers'] as List).single, containsPair('fetching_size', 1000));
      expect(j['waiting_wifi_count'], 1);
      expect(j['notebooks_pending_bytes'], 1375850);
      expect(j['store_allowed_bytes'], 200);
      expect(lines.join(), isNot(contains(secret)));
      expect(lines.join(), isNot(contains('/private/')));
      d.dispose();
    },
  );

  test('disabled diagnostics never probe or write', () async {
    final probe = _Probe();
    final lines = <String>[];
    final d = SyncDiagnostics(
      enabled: () => false,
      write: lines.add,
      space: probe,
    );
    d.observe(status(), storePath: '/private/$secret');
    await Future<void>.delayed(Duration.zero);
    expect(probe.calls, 0);
    expect(lines, isEmpty);
    d.dispose();
  });

  test('30 second sampling, deduplication and one in-flight probe', () async {
    var now = DateTime.utc(2026);
    final lines = <String>[];
    final probe = _Probe();
    probe.pending = Completer<List<int?>>();
    final d = SyncDiagnostics(
      enabled: () => true,
      write: lines.add,
      space: probe,
      clock: () => now,
    );
    d.observe(status(), storePath: '/private/$secret');
    now = now.add(const Duration(minutes: 1));
    d.observe(status(), storePath: '/private/$secret');
    expect(probe.calls, 1);
    probe.pending!.complete([100, 200, 101, 201]);
    await Future<void>.delayed(Duration.zero);
    probe.pending = null;
    d.observe(status(), storePath: '/private/$secret');
    await Future<void>.delayed(Duration.zero);
    expect(probe.calls, 2);
    expect(lines, hasLength(1));
    now = now.add(const Duration(seconds: 29));
    d.observe(status()..['rounds'] = 8, storePath: '/private/$secret');
    expect(probe.calls, 2);
    now = now.add(const Duration(seconds: 1));
    d.observe(status()..['rounds'] = 8, storePath: '/private/$secret');
    await Future<void>.delayed(Duration.zero);
    expect(lines, hasLength(2));
    d.dispose();
  });

  test('dispose cancels probe ownership and suppresses late results', () async {
    final probe = _Probe()..pending = Completer<List<int?>>();
    final lines = <String>[];
    final d = SyncDiagnostics(
      enabled: () => true,
      write: lines.add,
      space: probe,
    );
    d.observe(status(), storePath: '/private/$secret');
    d.dispose();
    expect(probe.closed, true);
    probe.pending!.complete([100, 200, 101, 201]);
    await Future<void>.delayed(Duration.zero);
    expect(lines, isEmpty);
  });

  test('probe errors expose type only and recover at next sample', () async {
    var now = DateTime.utc(2026);
    final probe = _Probe()..pending = Completer<List<int?>>();
    final lines = <String>[];
    final d = SyncDiagnostics(
      enabled: () => true,
      write: lines.add,
      space: probe,
      clock: () => now,
    );
    d.observe(status(), storePath: '/private/$secret');
    probe.pending!.completeError(StateError(secret));
    await Future<void>.delayed(Duration.zero);
    expect(lines.single, contains('StateError'));
    expect(lines.single, isNot(contains(secret)));
    now = now.add(const Duration(seconds: 30));
    probe.pending = null;
    d.observe(status(), storePath: '/private/$secret');
    await Future<void>.delayed(Duration.zero);
    expect(lines, hasLength(2));
    d.dispose();
  });
  test('real capacity worker returns only numbers and closes', () async {
    final probe = IsolateSyncSpaceProbe();
    final values = await probe.read(['/tmp']);
    expect(values, hasLength(2));
    expect(values.every((v) => v == null || v >= 0), true);
    probe.dispose();
  });

  test('capacity worker deadline and disposal release ownership', () async {
    final probe = IsolateSyncSpaceProbe(timeout: Duration.zero);
    await expectLater(probe.read(['/tmp']), throwsA(isA<TimeoutException>()));
    probe.dispose();
    final other = IsolateSyncSpaceProbe();
    final result = expectLater(
      other.read(['/tmp']),
      throwsA(isA<StateError>()),
    );
    other.dispose();
    await result;
  });
  test('disabling Detailed during a probe suppresses its result', () async {
    var enabled = true;
    final probe = _Probe()..pending = Completer<List<int?>>();
    final lines = <String>[];
    final d = SyncDiagnostics(
      enabled: () => enabled,
      write: lines.add,
      space: probe,
    );
    final sample = status();
    (sample['peers'] as List).add({
      'via': secret,
      'speed': secret,
      'name': secret,
      'error': secret,
    });
    d.observe(sample, storePath: '/private/$secret');
    enabled = false;
    probe.pending!.complete([100, 200, 101, 201]);
    await Future<void>.delayed(Duration.zero);
    expect(lines, isEmpty);
    d.dispose();
  });

  test('unknown enum and numeric fields cannot carry private text', () async {
    final lines = <String>[];
    final d = SyncDiagnostics(
      enabled: () => true,
      write: lines.add,
      space: _Probe(),
    );
    final sample = status()..['rounds'] = secret;
    (sample['peers'] as List).add({
      'via': secret,
      'speed': secret,
      'name': secret,
    });
    d.observe(sample, storePath: '/private/$secret');
    await Future<void>.delayed(Duration.zero);
    expect(lines.single, isNot(contains(secret)));
    expect(lines.single, contains('unknown'));
    d.dispose();
  });
  test(
    'capacity timeout disables future probes but keeps changing status visible',
    () async {
      var now = DateTime.utc(2026);
      final probe = _Probe()..pending = Completer<List<int?>>();
      final lines = <String>[];
      final d = SyncDiagnostics(
        enabled: () => true,
        write: lines.add,
        space: probe,
        clock: () => now,
      );
      d.observe(status(), storePath: '/private/$secret');
      probe.pending!.completeError(TimeoutException(secret));
      await Future<void>.delayed(Duration.zero);
      expect(probe.closed, true);
      expect(lines.single, contains('TimeoutException'));
      expect(lines.single, contains('"capacity_disabled":true'));
      now = now.add(const Duration(seconds: 30));
      d.observe(status()..['rounds'] = 8, storePath: '/private/$secret');
      await Future<void>.delayed(Duration.zero);
      expect(probe.calls, 1);
      expect(lines, hasLength(2));
      expect(lines.last, contains('"rounds":8'));
      expect(lines.join(), isNot(contains(secret)));
      d.dispose();
    },
  );

  test(
    'status breadcrumbs are synchronous, bounded, and errors expose type only',
    () {
      var now = DateTime.utc(2026);
      final lines = <String>[];
      final d = SyncDiagnostics(
        enabled: () => true,
        write: lines.add,
        space: _Probe(),
        clock: () => now,
      );
      final trace = d.beginStatus();
      expect(trace, isNotNull);
      expect(
        lines.single,
        contains('status_begin'),
        reason: 'visible before the existing status future completes',
      );
      expect(d.beginStatus(), isNull);
      d.endStatus(trace, error: StateError('/private/$secret'));
      expect(lines, hasLength(2));
      expect(lines.last, contains('status_end'));
      expect(lines.last, contains('elapsed_ms'));
      expect(lines.last, contains('StateError'));
      expect(lines.join(), isNot(contains(secret)));
      d.endStatus(trace);
      expect(lines, hasLength(2));
      now = now.add(const Duration(seconds: 29));
      expect(d.beginStatus(), isNull);
      now = now.add(const Duration(seconds: 1));
      final next = d.beginStatus();
      d.endStatus(next);
      expect(lines, hasLength(4));
      d.dispose();
    },
  );

  test('disabled or disposed status tracing emits no late breadcrumb', () {
    var enabled = false;
    final lines = <String>[];
    final d = SyncDiagnostics(
      enabled: () => enabled,
      write: lines.add,
      space: _Probe(),
    );
    expect(d.beginStatus(), isNull);
    expect(lines, isEmpty);
    enabled = true;
    final trace = d.beginStatus();
    d.dispose();
    d.endStatus(trace, error: StateError(secret));
    expect(lines, hasLength(1));
    expect(d.beginStatus(), isNull);
  });
}
