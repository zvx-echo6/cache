import 'dart:async';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/foundation.dart';

import '../history/conversation_store.dart';
import '../notebook/notebook_store.dart';
import 'recovery_retry.dart';

class RecentlyDeletedItem {
  RecentlyDeletedItem.notebook(DeletedNotebookBatch batch)
      : key = batch.key,
        kind = switch (batch.kind) {'notebook' => 'Notebook', 'place' => 'Saved place', _ => 'Entry'},
        title = batch.private
            ? (batch.kind == 'notebook' ? 'Private notebook' : 'Private entry')
            : batch.title ?? '',
        private = batch.private,
        parent = batch.attribution?.parentText ?? batch.parentTitle,
        entryCount = batch.kind == 'notebook' ? batch.entryCount : null,
        deletedAt = batch.deletedAt,
        expiresAt = batch.expiresAt,
        bytes = batch.bytes,
        notebookBatch = batch.id,
        keyHoldId = null,
        chat = null;

  RecentlyDeletedItem.chat(DeletedConversation value)
      : key = 'chat:${value.operationId}',
        kind = 'Chat',
        title = value.title,
        private = false,
        parent = null,
        entryCount = null,
        deletedAt = value.deletedAt,
        expiresAt = value.expiresAt,
        bytes = value.bytes,
        notebookBatch = null,
        keyHoldId = null,
        chat = value;

  RecentlyDeletedItem.apiKey(Map<String, dynamic> row)
      : key = row['key'] as String,
        kind = 'API key',
        title = row['title'] as String,
        private = false,
        parent = null,
        entryCount = null,
        deletedAt = DateTime.fromMillisecondsSinceEpoch(row['deletedAt'] as int, isUtc: true),
        expiresAt = DateTime.fromMillisecondsSinceEpoch(row['expiresAt'] as int, isUtc: true),
        bytes = 0,
        notebookBatch = null,
        keyHoldId = row['id'] as String,
        chat = null;

  final String key, kind, title;
  final bool private;
  final String? parent;
  final int? entryCount;
  final DateTime deletedAt, expiresAt;
  final int bytes;
  final String? notebookBatch;
  final String? keyHoldId;
  final DeletedConversation? chat;
}

/// The Storage view and device expiry use the same snapshot. Linux owns its
/// own timer and the browser refreshes the view from the host stores.
class RecentlyDeleted extends ChangeNotifier {
  RecentlyDeleted({
    required this.notebooks,
    required this.history,
    required this.restoreChat,
    required this.onPurged,
    this.onNotebookRestored,
    this.beforeExpiry,
    this.keyHolds,
    this.restoreKey,
    this.purgeKeys,
    this.hosted = false,
    DateTime Function()? now,
    this.log,
  }) : _clock = now ?? DateTime.now;

  final NotebookRecovery notebooks;
  final ConversationStore? Function() history;
  final Future<bool> Function(int, String) restoreChat;
  final VoidCallback onPurged;
  final void Function(RecentlyDeletedItem)? onNotebookRestored;
  final Future<void> Function()? beforeExpiry;
  final Future<List<Map<String, dynamic>>> Function()? keyHolds;
  final Future<bool> Function(String id)? restoreKey;
  final Future<int> Function({required bool expired})? purgeKeys;
  final bool hosted;
  final DateTime Function() _clock;
  Duration _hostClockOffset = Duration.zero;
  DateTime now() => _clock().add(_hostClockOffset);
  final void Function(Object error)? log;

  List<RecentlyDeletedItem> items = const [];
  bool loaded = false;
  bool unavailable = false;
  bool _filesPending = false;
  bool _active = false;
  bool _disposed = false;
  Timer? _timer;
  static const _retryInterval = Duration(minutes: 1);
  final _retry = RecoveryRetry();
  DateTime? _lastExpiryAttempt;
  Future<void> _tail = Future.value();

  bool get hasDue => _filesPending || items.any((item) => !item.expiresAt.isAfter(now()));
  bool get _notebooksDue => items.any((item) => item.notebookBatch != null && !item.expiresAt.isAfter(now()));
  int get heldBytes => items.fold(0, (bytes, item) => bytes + item.bytes);

  Future<T> _serial<T>(Future<T> Function() run) {
    final result = _tail.then((_) => run());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _read() async {
    if (_disposed) return;
    final previous = items;
    final newItems = <RecentlyDeletedItem>[];
    unavailable = false;
    try {
      final chats = history()?.listDeletedConversations(includeExpired: true) ?? const <DeletedConversation>[];
      newItems.addAll(chats.map(RecentlyDeletedItem.chat));
    } catch (error) {
      newItems.addAll(items.where((item) => item.chat != null));
      unavailable = true;
      log?.call(error);
    }
    try {
      final status = await notebooks.deletedBatchStatus();
      if (status.serverNow case final host? when hosted) _hostClockOffset = host.difference(_clock());
      newItems.addAll(status.batches.map(RecentlyDeletedItem.notebook));
      _filesPending = status.filesPending;
      loaded = true;
    } catch (error) {
      newItems.addAll(items.where((item) => item.notebookBatch != null));
      unavailable = true;
      log?.call(error);
    }
    try {
      final keys = await keyHolds?.call();
      if (keys != null) newItems.addAll(keys.map(RecentlyDeletedItem.apiKey));
    } catch (_) {
      newItems.addAll(items.where((item) => item.keyHoldId != null));
      unavailable = true;
    }
    items = newItems..sort((a, b) => b.deletedAt.compareTo(a.deletedAt));
    if (hosted && !unavailable && !_disposed) {
      final keys = items.map((item) => item.key).toSet();
      if (previous.any((item) => !keys.contains(item.key))) onPurged();
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> refresh() => _serial(() async {
    if (_disposed) return;
    await _read();
    _schedule();
  });

  void resume() {
    _active = true;
    unawaited(_sweep());
  }

  void pause() {
    _active = false;
    _timer?.cancel();
  }

  Future<void> _sweep() => _serial(() async {
    if (_disposed || !_active) return;
    final wasPending = _filesPending;
    await _read();
    final current = now();
    final freshDeadline = items.any((item) => !item.expiresAt.isAfter(current) &&
        _lastExpiryAttempt?.isBefore(item.expiresAt) == true);
    if (!hosted && (_retry.ready(current) || freshDeadline)) {
      _lastExpiryAttempt = current;
      var failed = unavailable;
      if (hasDue) {
        try {
          await _purge(expired: true);
        } catch (error) {
          failed = true;
          log?.call(error);
        }
        await _read();
      }
      _recordOutcome(failed || unavailable || hasDue);
    }
    if (wasPending && !_filesPending && !_disposed) onPurged();
    _schedule();
  });

  void _recordOutcome(bool failed) {
    if (failed) {
      _retry.failed(now(), _retryInterval);
    } else {
      _retry.reset();
    }
  }

  void _schedule() {
    _timer?.cancel();
    if (!_active || _disposed) return;
    final current = now();
    final retry = _retry.retryAt?.difference(current);
    final waiting = !hosted && retry != null && retry > Duration.zero;
    Duration? delay = hosted ? const Duration(seconds: 10) : (waiting ? retry : null);
    if (!hosted && !waiting && (unavailable || hasDue)) delay = _retryInterval;
    for (final item in items) {
      final wait = item.expiresAt.difference(current);
      if (wait > Duration.zero && (delay == null || wait < delay)) delay = wait;
    }
    if (delay != null) _timer = Timer(delay, () => unawaited(_sweep()));
  }

  /// Returns whether the restored entry includes a later edit.
  Future<bool> restore(RecentlyDeletedItem item) => _serial(() async {
    final chat = item.chat;
    bool laterEdit;
    if (chat != null) {
      if (!await restoreChat(chat.id, chat.operationId)) {
        throw CacheSearchException('unavailable', item.expiresAt.isAfter(now())
            ? 'This chat is no longer available to restore.'
            : 'The recovery deadline has passed.');
      }
      laterEdit = false;
    } else if (item.keyHoldId case final id?) {
      if (await restoreKey?.call(id) != true) {
        throw const CacheSearchException('unavailable', 'This API key is no longer available to restore.');
      }
      laterEdit = false;
    } else {
      laterEdit = (await notebooks.restoreDeletedBatch(item.notebookBatch!)).withLaterEdit;
      if (!_disposed) onNotebookRestored?.call(item);
    }
    items = [for (final current in items) if (current.key != item.key) current];
    await _read();
    _schedule();
    return laterEdit;
  });

  Future<int> purge({required bool expired}) => _serial(() async {
    final wasPending = _filesPending;
    var succeeded = false;
    int count;
    try {
      if (expired) _lastExpiryAttempt = now();
      count = await _purge(expired: expired);
      succeeded = true;
    } finally {
      await _read();
      if (!hosted) _recordOutcome(!succeeded || unavailable || hasDue);
      if (wasPending && !_filesPending && !_disposed) onPurged();
      _schedule();
    }
    if (_filesPending) {
      throw const CacheSearchException('io_error', 'Some retained files could not be removed. Clean up will retry.');
    }
    return count;
  });

  Future<int> _purge({required bool expired}) async {
    final store = history();
    final counts = await Future.wait([
      () async {
        if (expired && _notebooksDue) await beforeExpiry?.call();
        return expired ? notebooks.purgeExpiredDeletedBatches() : notebooks.purgeAllDeletedBatches();
      }(),
      () async {
        if (store == null) return 0;
        return expired ? await store.purgeExpiredDeletedConversations() : await store.purgeAllDeletedConversations();
      }(),
      if (purgeKeys case final purge?) purge(expired: expired),
    ]);
    final count = counts.fold(0, (sum, count) => sum + count);
    if (count > 0 && !_disposed) onPurged();
    return count;
  }

  @override
  void dispose() {
    _disposed = true;
    pause();
    super.dispose();
  }
}
