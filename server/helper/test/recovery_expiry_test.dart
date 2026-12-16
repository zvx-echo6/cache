import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

import '../bin/history_ops.dart';
import '../bin/recovery_expiry.dart';

void main() {
  test('the host finishes received restores before expiry and retries failed unlinks without a tab', () async {
    final dir = Directory.systemTemp.createTempSync('host-recovery-expiry');
    addTearDown(() => dir.deleteSync(recursive: true));
    var now = DateTime.utc(2026, 12, 16);
    final history = HistoryOps(Directory('${dir.path}/history'), now: () => now);
    history.handle('history.create', {'conversation': {'id': 1}});
    final chat = history.handle('history.delete', {'id': 1, 'operationId': 'deleted'}) as Map;
    now = DateTime.fromMillisecondsSinceEpoch(chat['expiresAt'] as int, isUtc: true);

    final restored = Completer<void>();
    final releasePass = Completer<void>();
    final retried = Completer<void>();
    final events = <String>[];
    final live = now.add(const Duration(days: 1)).millisecondsSinceEpoch;
    var held = [0, 1, live];
    var pending = 0;
    var attempts = 0;
    final host = RecoveryExpiry(
      history: history, now: () => now, log: events.add,
      applySharedChanges: () async {
        events.add('read shared restore');
        if (!restored.isCompleted) {
          restored.complete();
          await releasePass.future;
          held.remove(0);
        }
      },
      notebook: (op, _) {
        if (op == 'recovery_list') {
          return {'files_pending': pending, 'batches': [for (final end in held) {'expires_at': end}]};
        }
        expect(op, 'recovery_purge_expired');
        events.add('purge');
        final before = held.length;
        held = held.where((end) => end > now.millisecondsSinceEpoch).toList();
        pending = ++attempts == 1 ? 1 : 0;
        if (attempts == 2) retried.complete();
        return {'purged': before - held.length, 'files_pending': pending};
      },
    );
    addTearDown(host.stop);
    host.start(interval: const Duration(milliseconds: 5));
    await restored.future;
    final first = host.sweep();
    expect(host.sweep(), same(first));
    expect(held, [0, 1, live], reason: 'expiry waits for the received restore');
    releasePass.complete();
    await expectLater(first, throwsA(isA<Exception>()));
    await retried.future.timeout(const Duration(seconds: 2));
    expect(held, [live]);
    expect((await host.handle('recovery.expiryStatus', {}) as Map)['has_due'], isFalse);
    expect(File('${dir.path}/history/c1.json').existsSync(), isFalse);
    expect(events.take(2), ['read shared restore', 'purge']);
  });
}
