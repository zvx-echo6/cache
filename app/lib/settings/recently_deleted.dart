import 'dart:async';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/foundation.dart';

import '../history/conversation_store.dart';
import '../notebook/notebook_store.dart';

class RecentlyDeletedItem {
  RecentlyDeletedItem.notebook(DeletedNotebookBatch batch)
      : key = 'notebook:${batch.id}',
        kind = switch (batch.kind) {'notebook' => 'Notebook', 'place' => 'Saved place', _ => 'Entry'},
        title = batch.private
            ? (batch.kind == 'notebook' ? 'Private notebook' : 'Private entry')
            : batch.title,
        private = batch.private,
        parent = batch.parentTitle,
        entryCount = batch.kind == 'notebook' ? batch.entryCount : null,
        deletedAt = batch.deletedAt,
        expiresAt = batch.expiresAt,
        bytes = batch.bytes,
        notebookBatch = batch.id,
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
        chat = value;

  final String key, kind, title;
  final bool private;
  final String? parent;
  final int? entryCount;
  final DateTime deletedAt, expiresAt;
  final int bytes;
  final String? notebookBatch;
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
  Future<void> _tail = Future.value();

  bool get hasDue => _filesPending || items.any((item) => !item.expiresAt.isAfter(now()));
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
    await _read();
    var retry = unavailable;
    if (!hosted && hasDue) {
      try {
        await _purge(expired: true);
      } catch (error) {
        retry = true;
        log?.call(error);
      }
      await _read();
    }
    _schedule(retry: retry);
  });

  void _schedule({bool retry = false}) {
    _timer?.cancel();
    if (!_active || _disposed) return;
    final current = now();
    Duration? delay = switch ((hosted, retry || unavailable || hasDue)) {
      (true, _) => const Duration(seconds: 10),
      (false, true) => const Duration(minutes: 1),
      _ => null,
    };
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
    int count;
    try {
      count = await _purge(expired: expired);
    } finally {
      await _read();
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
        if (expired) await beforeExpiry?.call();
        return expired ? notebooks.purgeExpiredDeletedBatches() : notebooks.purgeAllDeletedBatches();
      }(),
      () async {
        if (store == null) return 0;
        return expired ? await store.purgeExpiredDeletedConversations() : await store.purgeAllDeletedConversations();
      }(),
    ]);
    final count = counts[0] + counts[1];
    if ((count > 0 || _filesPending) && !_disposed) onPurged();
    return count;
  }

  @override
  void dispose() {
    _disposed = true;
    pause();
    super.dispose();
  }
}
