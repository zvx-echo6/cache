import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cache_search/cache_search.dart' show CacheSearchException, CoreTransport;
import 'package:flutter/foundation.dart' show debugPrint;

import '../chat/navigation_action.dart';
import 'conversation_store.dart';
import 'memory_conversation_store.dart';

/// The browser's chat history: the conversations are kept on the server (the helper's `history.*` ops, server/helper/bin/
/// history_ops.dart) so every tab and browser lists, reopens, renames and deletes the same ones.
///
/// [ConversationStore] is synchronous, so this keeps the conversations in a [MemoryConversationStore] and answers from it. Every
/// Ordinary chat writes are cached and queued. Recovery operations wait for the
/// helper's reply. Held chats are cached as summaries without their messages.

class ServerConversationStore implements ConversationStore {
  ServerConversationStore(this._t, {DateTime Function()? now, Random? random, this.onChanged, this.onInvalidated, void Function(String message)? log, Duration? retryDelay})
      : _now = now ?? DateTime.now,
        _log = log ?? ((m) => debugPrint('history: $m')),
        _retryDelay = retryDelay ?? const Duration(seconds: 3),
        _random = random ?? Random(),
        _mem = MemoryConversationStore(now: now);

  /// Opens the store: the first sync must work (it throws when the server cannot be reached). [poll] is how often it looks for
  /// changes made elsewhere; null never polls (tests call [refresh]).
  static Future<ServerConversationStore> open(
    CoreTransport transport, {
    Duration? poll = const Duration(seconds: 4),
    DateTime Function()? now,
    Random? random,
    void Function()? onChanged,
    void Function(int)? onInvalidated,
    void Function(String message)? log,
    Duration? retryDelay,
    int attempts = 1,
    Duration backoff = const Duration(milliseconds: 500),
    bool keepOnFailure = false,
  }) async {
    final s = ServerConversationStore(transport, now: now, random: random, onChanged: onChanged, onInvalidated: onInvalidated, log: log, retryDelay: retryDelay);
    // The first sync is tried [attempts] times, waiting [backoff], 2x, 4x... between. If it still fails: throw, unless [keepOnFailure]
    // (then the store goes on with what this session writes: the writes queue, the poll keeps asking, and the first sync that works
    // brings the server's history in and sends the queue, so nothing of the session is lost).
    for (var i = 1;; i++) {
      try {
        await s.refresh();
        break;
      } catch (e) {
        s._log('the first sync failed (try $i of $attempts): $e');
        if (i < attempts) {
          await Future<void>.delayed(backoff * (1 << (i - 1)));
          continue;
        }
        if (!keepOnFailure) rethrow;
        s._log('the server could not be reached; this session keeps its chats and sends them when the server answers');
        break;
      }
    }
    if (poll != null) s._timer = Timer.periodic(poll, (_) => unawaited(s._poll()));
    return s;
  }

  final CoreTransport _t;
  final DateTime Function() _now;
  final Random _random;
  final MemoryConversationStore _mem;
  final void Function(String message) _log;
  final Duration _retryDelay;

  /// How many times in a row the server may answer `internal` to one write while it can still be reached (a probe sync works)
  /// before that write is dropped and logged: a helper-side exception would otherwise block every write behind it forever.
  static const int maxInternalRetries = 5;
  int _internalFails = 0;

  /// Called when a refresh changed what the list or an open conversation shows.
  void Function()? onChanged;

  /// A formerly live chat was deleted or went through a delete and restore in another tab.
  final void Function(int)? onInvalidated;

  Timer? _timer;
  Timer? _retry;
  int _since = 0;
  int _lastId = 0;
  bool _forceFull = false;
  Future<void>? _refreshJob;
  bool _closed = false;
  final List<_Op> _queue = [];
  bool _pumping = false;
  final Set<int> _touched = {};
  final Map<int, int> _messageConversation = {};
  final Map<int, DeletedConversation> _held = {};
  final Map<int, String> _generations = {};

  int _newId() {
    var id = _now().millisecondsSinceEpoch * 1024 + _random.nextInt(1024);
    if (id <= _lastId) id = _lastId + 1;
    return _lastId = id;
  }

  static int _ms(DateTime t) => t.millisecondsSinceEpoch;

  // ---- the queue to the server

  void _send(String op, Map<String, dynamic> args, int conversation) {
    _touched.add(conversation);
    final generation = _generations[conversation];
    _queue.add(_Op(op, {
      ...args,
      'generation': ?generation,
    }, conversation));
    unawaited(_pump());
  }

  bool _unsent(int id) => _queue.any((o) => o.conversation == id);

  Future<dynamic> _request(String op, Map<String, dynamic> args, {int? id}) async {
    if (_closed) {
      throw const CacheSearchException('core_unavailable', 'Could not reach conversation storage');
    }
    final result = Completer<dynamic>();
    if (id != null) _touched.add(id);
    _queue.add(_Op(op, args, id, result: result));
    unawaited(_pump());
    return result.future;
  }

  /// One look for changes from the timer: an error (the server is away) is logged, never left uncaught.
  Future<void> _poll() async {
    try {
      await refresh();
    } catch (e) {
      _log('could not look for changes: $e');
    }
  }

  Future<void> _pump() async {
    if (_pumping || _closed) return;
    _pumping = true;
    var refreshNeeded = false;
    try {
      while (!_closed && _queue.isNotEmpty) {
        final o = _queue.first;
        final cid = o.conversation;
        try {
          final result = await _t.call(o.op, o.args);
          if (_closed) return;
          _internalFails = 0;
          if (cid != null) _touched.add(cid);
          o.result?.complete(result);
        } on CacheSearchException catch (e) {
          if (_closed) return;
          final explicit = o.result != null;
          var retry = !explicit && (e.code == 'unauthorized' || e.code == 'core_unavailable');
          if (!explicit && e.code == 'internal') {
            retry = true;
            // `internal` is also what an unreachable server looks like: ask once whether it answers. If it does, this write is what fails.
            if (++_internalFails >= maxInternalRetries) {
              var reachable = true;
              try {
                await _t.call('history.ping', {});
              } catch (_) {
                reachable = false;
              }
              if (reachable) {
                retry = false;
              } else {
                _internalFails = 0;
              }
            }
          }
          if (retry) {
            // Preserve queued chat edits offline. A visible recovery action
            // needs a definite error so the caller can keep the row in place.
            _queue.removeWhere((queued) {
              final reply = queued.result;
              if (reply == null) return false;
              reply.completeError(e);
              return true;
            });
            _log('${o.op} will be tried again: ${e.code}: ${e.message}');
            _retry ??= Timer(_retryDelay, () {
              _retry = null;
              unawaited(_pump());
            });
            return;
          }
          // The server refused this op (it would be refused again), or kept failing on it: drop it, and say so.
          _log('${o.op} was dropped: ${e.code}: ${e.message}');
          if (e.code == 'history_stale') {
            if (cid != null) {
              // An older poll may still have a snapshot from before this rejection.
              _touched.add(cid);
              if (o.op != 'history.create' && _generations[cid] == o.args['generation'] && _forgetLive(cid)) onChanged?.call();
            }
            _forceFull = true;
            refreshNeeded = true;
          }
          o.result?.completeError(e);
          _internalFails = 0;
        } catch (e, stack) {
          if (_closed) return;
          // Anything else would fail the same way again: drop it rather than block the ones behind it.
          _log('${o.op} was dropped: $e');
          o.result?.completeError(e, stack);
        }
        if (_closed) return;
        _queue.removeAt(0);
      }
    } finally {
      _pumping = false;
      if (refreshNeeded && !_closed) unawaited(_refreshAfterWrite());
    }
  }

  /// Sends what is queued and waits until the queue is empty or the server cannot be reached (for tests and for closing).
  Future<void> flush() async {
    await _pump();
    while (_pumping) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  // ---- taking in what the server has

  /// Applies a server delta or a full snapshot when the revision is too old.
  Future<void> refresh() => _refreshJob ??= _refresh().whenComplete(() => _refreshJob = null);

  Future<void> _refresh() async {
    if (_closed) return;
    _touched.clear();
    final forceFull = _forceFull;
    _forceFull = false;
    try {
      final r = await _t.call('history.sync', {'since': forceFull ? 0 : _since, 'retention': true});
      if (_closed || r is! Map) return;
      var skipped = false;
      var changed = false;
      final present = <int>{};
      // One bad row is logged and skipped; the rest are taken in and `_since` still moves on.
      for (final raw in (r['conversations'] as List? ?? const [])) {
        try {
          final c = (raw as Map).cast<String, dynamic>();
          final id = (c['id'] as num).toInt();
          present.add(id);
          final sameGeneration = _generations[id] == c['generation'];
          if (_touched.contains(id) || (sameGeneration && _unsent(id))) {
            skipped = true;
            continue;
          }
          final before = _sig(id);
          final wasHeld = _held.remove(id) != null;
          _apply(c);
          if (wasHeld || !sameGeneration || _sig(id) != before) changed = true;
        } catch (e) {
          _log('skipped a conversation the server sent: $e');
        }
      }
      for (final raw in (r['held'] as List? ?? const [])) {
        try {
          final held = _summary(raw as Map);
          present.add(held.id);
          if (_touched.contains(held.id)) {
            skipped = true;
            continue;
          }
          if (_hold(held)) changed = true;
        } catch (e) {
          _log('skipped a held conversation the server sent: $e');
        }
      }
      for (final raw in (r['gone'] as List? ?? const [])) {
        try {
          final id = (raw as num).toInt();
          if (_touched.contains(id)) {
            skipped = true;
            continue;
          }
          if (_forget(id)) changed = true;
        } catch (e) {
          _log('skipped a removed id the server sent: $e');
        }
      }
      if (r['full'] == true) {
        final cached = {for (final c in _mem.list()) c.id, ..._held.keys};
        for (final id in cached.difference(present)) {
          final creating = _queue.any((o) => o.op == 'history.create' && o.conversation == id);
          if (_touched.contains(id) || creating) {
            skipped = true;
          } else if (_forget(id)) {
            changed = true;
          }
        }
      }
      // A skipped conversation is looked at again next time: its rev is not passed over.
      if (!skipped) {
        _since = (r['rev'] as num?)?.toInt() ?? _since;
      } else if (r['full'] == true) {
        _forceFull = true;
      }
      if (changed) onChanged?.call();
    } catch (_) {
      if (forceFull) _forceFull = true;
      rethrow;
    }
  }

  DeletedConversation _summary(Map row) => DeletedConversation(
    id: row['id'] as int,
    operationId: row['operationId'] as String,
    title: row['title'] as String,
    deletedAt: DateTime.fromMillisecondsSinceEpoch(row['deletedAt'] as int, isUtc: true),
    expiresAt: DateTime.fromMillisecondsSinceEpoch(row['expiresAt'] as int, isUtc: true),
    bytes: row['bytes'] as int,
  );

  bool _hold(DeletedConversation summary) {
    final before = _held[summary.id];
    final lostLive = _forgetLive(summary.id);
    _held[summary.id] = summary;
    return lostLive || before?.operationId != summary.operationId;
  }

  bool _forget(int id) {
    final wasHeld = _held.remove(id) != null;
    return _forgetLive(id) || wasHeld;
  }

  bool _forgetLive(int id) {
    _generations.remove(id);
    if (_mem.get(id) == null) return false;
    for (final message in _mem.messages(id)) {
      _messageConversation.remove(message.id);
    }
    _mem.forget(id);
    onInvalidated?.call(id);
    return true;
  }

  String _sig(int id) {
    final c = _mem.get(id);
    if (c == null) return 'none';
    final m = _mem.messages(id);
    return '${c.title}|${c.titleSource.name}|${_ms(c.updated)}|${c.pinned}|${c.model}|${m.length}|${m.isEmpty ? 0 : m.last.id}|${m.fold<int>(0, (a, x) => a + x.navigationActions.length)}';
  }

  void _apply(Map<String, dynamic> c) {
    final id = (c['id'] as num).toInt();
    final messages = [for (final m in (c['messages'] as List? ?? const [])) _message((m as Map).cast<String, dynamic>())];
    final conversation = Conversation(
      id: id,
      title: (c['title'] ?? '') as String,
      titleSource: TitleSource.values.firstWhere((t) => t.name == c['titleSource'], orElse: () => TitleSource.question),
      created: DateTime.fromMillisecondsSinceEpoch((c['created'] as num).toInt()),
      updated: DateTime.fromMillisecondsSinceEpoch((c['updated'] as num).toInt()),
      pinned: c['pinned'] == true,
      model: (c['model'] ?? '') as String,
      voice: c['voice'] == true,
    );
    final n = c['numbering'];
    final numbering = n is String ? base64Decode(n) : null;
    if (c['generation'] != _generations[id]) _forgetLive(id);
    if (c['generation'] case final String generation) _generations[id] = generation;
    for (final message in _mem.messages(id)) {
      _messageConversation.remove(message.id);
    }
    _mem.replace(conversation, numbering: numbering, messages: messages);
    for (final m in messages) {
      _messageConversation[m.id] = id;
    }
  }

  StoredMessage _message(Map<String, dynamic> m) => StoredMessage(
        id: (m['id'] as num).toInt(),
        role: m['role'] as String,
        content: (m['content'] ?? '') as String,
        message: (m['message'] as Map).cast<String, dynamic>(),
        citations: [for (final c in (m['citations'] as List? ?? const [])) StoredCitation.fromJson((c as Map).cast<String, dynamic>())],
        error: m['error'] as String?,
        created: DateTime.fromMillisecondsSinceEpoch((m['created'] as num).toInt()),
        stats: GenerationStats(
          promptTokens: (m['promptTokens'] as num?)?.toInt() ?? 0,
          generatedTokens: (m['generatedTokens'] as num?)?.toInt() ?? 0,
          durationMs: (m['durationMs'] as num?)?.toInt() ?? 0,
        ),
        inTranscript: m['inTranscript'] != false,
        navigationActions: NavigationAction.decode(jsonEncode(m['navigationActions'] ?? const [])),
      );

  Map<String, dynamic> _messageJson(StoredMessage m) => {
        'id': m.id,
        'role': m.role,
        'content': m.content,
        'message': m.message,
        'citations': [for (final c in m.citations) c.toJson()],
        'error': m.error,
        'created': _ms(m.created),
        'promptTokens': m.stats.promptTokens,
        'generatedTokens': m.stats.generatedTokens,
        'durationMs': m.stats.durationMs,
        'inTranscript': m.inTranscript,
        'navigationActions': [for (final a in m.navigationActions) a.toJson()],
      };

  void _update(int id, Map<String, dynamic> fields) => _send('history.update', {'id': id, 'fields': fields}, id);

  // ---- ConversationStore

  @override
  void close() {
    _closed = true;
    _timer?.cancel();
    _retry?.cancel();
    for (final op in _queue) {
      op.result?.completeError(const CacheSearchException('core_unavailable', 'Conversation storage closed'));
    }
    _queue.clear();
    _mem.close();
  }

  @override
  void atomic(void Function() write) => write();

  @override
  Conversation create({required String title, String model = '', bool voice = false}) {
    final c = _mem.create(title: title, model: model, voice: voice, id: _newId());
    _send(
      'history.create',
      {
        'conversation': {
          'id': c.id,
          'title': c.title,
          'titleSource': c.titleSource.name,
          'created': _ms(c.created),
          'updated': _ms(c.updated),
          'pinned': c.pinned,
          'model': c.model,
          'voice': c.voice,
        },
      },
      c.id,
    );
    return c;
  }

  @override
  Conversation? get(int id) => _mem.get(id);

  @override
  String? writeGeneration(int id) => _mem.get(id) == null ? null : (_generations[id] ?? '');

  @override
  List<Conversation> list() => _mem.list();

  @override
  void rename(int id, String title) {
    if (_mem.get(id) == null) return;
    _mem.rename(id, title);
    _update(id, {'title': title, 'titleSource': TitleSource.user.name});
  }

  @override
  bool setGeneratedTitle(int id, String title) {
    if (!_mem.setGeneratedTitle(id, title)) return false;
    _update(id, {'title': title, 'titleSource': TitleSource.generated.name});
    return true;
  }

  @override
  void setPinned(int id, bool pinned) {
    if (_mem.get(id) == null) return;
    _mem.setPinned(id, pinned);
    _update(id, {'pinned': pinned});
  }

  @override
  int addMessage(
    int conversationId, {
    required String role,
    required String content,
    required Map<String, dynamic> message,
    List<StoredCitation> citations = const [],
    List<NavigationAction> navigationActions = const [],
    String? error,
    GenerationStats stats = const GenerationStats(),
    bool inTranscript = true,
    String? model,
  }) {
    final id = _newId();
    _mem.addMessage(conversationId,
        role: role,
        content: content,
        message: message,
        citations: citations,
        navigationActions: navigationActions,
        error: error,
        stats: stats,
        inTranscript: inTranscript,
        model: model,
        id: id);
    final c = _mem.get(conversationId);
    final stored = _mem.messages(conversationId).where((m) => m.id == id);
    if (c == null || stored.isEmpty) return id;
    _messageConversation[id] = conversationId;
    _send('history.addMessage', {'id': conversationId, 'message': _messageJson(stored.first), 'updated': _ms(c.updated), 'model': ?model}, conversationId);
    return id;
  }

  @override
  void setNavigationActions(int messageId, List<NavigationAction> actions) {
    final cid = _messageConversation[messageId];
    _mem.setNavigationActions(messageId, actions);
    if (cid != null) _send('history.setNavigationActions', {'id': cid, 'messageId': messageId, 'actions': [for (final a in actions) a.toJson()]}, cid);
  }

  @override
  void removeActionDraft(int messageId) {
    final cid = _messageConversation.remove(messageId);
    _mem.removeActionDraft(messageId);
    if (cid != null) _send('history.removeMessage', {'id': cid, 'messageId': messageId}, cid);
  }

  @override
  List<StoredMessage> messages(int conversationId) => _mem.messages(conversationId);

  @override
  List<Map<String, dynamic>> transcript(int conversationId) => _mem.transcript(conversationId);

  @override
  Uint8List? numbering(int id) => _mem.numbering(id);

  @override
  void setNumbering(int id, Uint8List? state) {
    if (_mem.get(id) == null) return;
    _mem.setNumbering(id, state);
    _update(id, {'numbering': state == null ? null : base64Encode(state)});
  }

  @override
  Future<DeletedConversation?> delete(int id) async {
    if (_mem.get(id) == null) return null;
    final result = await _request('history.delete', {
      'id': id,
      'operationId': newConversationDeletionId(),
      'generation': _generations[id],
    }, id: id);
    final held = _summary(result as Map);
    if (_hold(held)) onChanged?.call();
    return held;
  }

  @override
  List<DeletedConversation> listDeletedConversations({bool includeExpired = false}) {
    final now = _now();
    return _held.values.where((chat) => includeExpired || chat.expiresAt.isAfter(now)).toList()
      ..sort((a, b) {
        final byTime = b.deletedAt.compareTo(a.deletedAt);
        return byTime != 0 ? byTime : b.id.compareTo(a.id);
      });
  }

  @override
  Future<bool> restoreDeletedConversation(int id, String operationId) async {
    final result = await _request('history.restore', {'id': id, 'operationId': operationId}, id: id);
    if (result == null) {
      final held = _held[id];
      if (held != null && held.operationId == operationId) {
        _held.remove(id);
        onChanged?.call();
      }
      return false;
    }
    _held.remove(id);
    _apply((result as Map).cast<String, dynamic>());
    onChanged?.call();
    return true;
  }

  @override
  Future<bool> purgeDeletedConversation(int id, String operationId) async {
    final purged = await _request('history.purge', {'id': id, 'operationId': operationId}, id: id) == true;
    if (purged && _held[id]?.operationId == operationId && _forget(id)) onChanged?.call();
    return purged;
  }

  @override
  Future<int> purgeAllDeletedConversations() => _purgeBatch('history.purgeAll');

  @override
  Future<int> purgeExpiredDeletedConversations() => _purgeBatch('history.purgeExpired');

  @override
  int get conversationCountForWipe => _mem.conversationCountForWipe + _held.length;

  Future<int> _purgeBatch(String op) async {
    final held = op == 'history.purgeExpired' ? const <int, DeletedConversation>{} : Map.of(_held);
    final live = op == 'history.deleteAll' ? _mem.list() : const <Conversation>[];
    final purged = await _request(op, {
      if (op != 'history.purgeExpired') 'requestId': newConversationDeletionId(),
    }) as int;
    var changed = false;
    for (final c in live) {
      if (_forget(c.id)) changed = true;
      _touched.add(c.id);
    }
    for (final entry in held.entries) {
      if (_held[entry.key]?.operationId == entry.value.operationId) {
        if (_forget(entry.key)) changed = true;
        _touched.add(entry.key);
      }
    }
    if (changed) onChanged?.call();
    await _refreshAfterWrite();
    return purged;
  }

  Future<void> _refreshAfterWrite() async {
    // Apply a fresh delta after any earlier refresh has finished.
    try {
      await _refreshJob;
    } catch (_) {
      // The command succeeded. Try a fresh sync even if the earlier poll failed.
    }
    await _poll();
  }

  @override
  Future<void> deleteAll() async {
    await _purgeBatch('history.deleteAll');
  }

  @override
  List<SearchHit> search(String query) => _mem.search(query);
}

class _Op {
  _Op(this.op, this.args, this.conversation, {this.result});

  final String op;
  final Map<String, dynamic> args;

  final int? conversation;
  final Completer<dynamic>? result;
}
