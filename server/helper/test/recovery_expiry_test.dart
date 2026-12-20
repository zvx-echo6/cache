import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

import '../../../app/test/support/file_recovery_fake.dart';
import '../bin/history_ops.dart';
import '../bin/recovery_expiry.dart';

void main() {
  test('browser Clean up asks the sync engine to expire held files and reports pending removal', () async {
    final dir = Directory.systemTemp.createTempSync('host-file-recovery-expiry');
    addTearDown(() => dir.deleteSync(recursive: true));
    final history = HistoryOps(Directory('${dir.path}/history'));
    var sweeps = 0;
    final host = RecoveryExpiry(
      notebook: (_, _) => {'batches': []},
      applySharedChanges: () async {},
      history: history, log: (_) {},
      purgeExpiredFiles: () async => ++sweeps == 1,
    );
    addTearDown(host.stop);
    expect(await host.handle('recovery.sweep', {}), {'has_due': true, 'recovery_warning': true});
    expect(await host.handle('recovery.sweep', {}), {'has_due': false});
    expect(sweeps, 2);
  });

  test('the background sweep removes expired file holds without a browser', () async {
    final dir = Directory.systemTemp.createTempSync('host-background-file-expiry');
    addTearDown(() => dir.deleteSync(recursive: true));
    var now = DateTime.utc(2026, 12, 19);
    final history = HistoryOps(Directory('${dir.path}/history'), now: () => now);
    final files = FileRecoveryFake(() => now)..hold('group:held', 'Held file', 'Deleted by Jo · Family', reshares: true);
    final firstSweep = Completer<void>();
    final expiredSweep = Completer<void>();
    final host = RecoveryExpiry(
      notebook: (_, _) => {'batches': []},
      applySharedChanges: () async {},
      history: history, log: (_) {}, now: () => now,
      purgeExpiredFiles: () async {
        final result = await files.call('group_recovery_purge_expired', const {});
        if (!firstSweep.isCompleted) firstSweep.complete();
        if (result['count'] == 1 && !expiredSweep.isCompleted) expiredSweep.complete();
        return result['files_pending'] == true;
      },
    );
    addTearDown(host.stop);
    host.start(interval: const Duration(milliseconds: 10));
    await firstSweep.future.timeout(const Duration(seconds: 2));
    expect(files.rows.single['key'], 'group:held');
    now = now.add(const Duration(days: 8));
    await expiredSweep.future.timeout(const Duration(seconds: 2));
    expect(files.rows, isEmpty);
    expect(files.calls.map((call) => call.$1), everyElement('group_recovery_purge_expired'));
  });

  test('the host finishes received restores before expiry and retries failed unlinks without a tab', () async {
    final dir = Directory.systemTemp.createTempSync('host-recovery-expiry');
    addTearDown(() => dir.deleteSync(recursive: true));
    var now = DateTime.utc(2026, 12, 16);
    final running = Stopwatch()..start();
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
      history: history, now: () => now.add(running.elapsed), log: events.add,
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
    expect(await first, {'has_due': true, 'recovery_warning': true});
    await retried.future.timeout(const Duration(seconds: 2));
    expect(held, [live]);
    expect((await host.handle('recovery.expiryStatus', {}) as Map)['has_due'], isFalse);
    expect(File('${dir.path}/history/c1.json').existsSync(), isFalse);
    expect(events.take(2), ['read shared restore', 'purge']);
    expect(events.where((event) => event == 'read shared restore'), hasLength(1),
        reason: 'retrying an old unlink is independent of a share pass');
  });

  test('a failed recovery listing returns a warning and the host still purges chats', () async {
    final dir = Directory.systemTemp.createTempSync('host-recovery-list-failure');
    addTearDown(() => dir.deleteSync(recursive: true));
    var now = DateTime.utc(2026, 12, 16);
    final history = HistoryOps(Directory('${dir.path}/history'), now: () => now);
    history.handle('history.create', {'conversation': {'id': 1}});
    final chat = history.handle('history.delete', {'id': 1, 'operationId': 'deleted'}) as Map;
    now = DateTime.fromMillisecondsSinceEpoch(chat['expiresAt'] as int, isUtc: true);
    final log = <String>[];
    final host = RecoveryExpiry(
      notebook: (_, _) => throw const FileSystemException('private path'),
      applySharedChanges: () async => fail('no share pass without recovery status'),
      history: history, now: () => now, log: log.add,
    );
    const warning = {'has_due': true, 'recovery_warning': true};
    expect(await host.handle('recovery.expiryStatus', {}), warning);
    expect(await host.handle('recovery.sweep', {}), warning);
    expect(File('${dir.path}/history/c1.json').existsSync(), isFalse);
    expect(log.join(), isNot(contains('private path')));
  });
}
