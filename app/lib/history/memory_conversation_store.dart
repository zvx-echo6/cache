import 'dart:convert';
import 'dart:typed_data';

import '../chat/navigation_action.dart';
import '../settings/retention.dart';
import 'conversation_store.dart';

/// In-memory history for tests and for the browser's live history cache.
class MemoryConversationStore implements ConversationStore {
  MemoryConversationStore({DateTime Function()? now, DeletedItemRetention Function()? retention})
      : _now = now ?? DateTime.now,
        _retention = retention ?? (() => DeletedItemRetention.defaultValue);

  final DateTime Function() _now;
  final DeletedItemRetention Function() _retention;
  final Map<int, _Row> _rows = {};
  int _nextConversation = 1;
  int _nextMessage = 1;

  @override
  void close() {}

  /// Replaces a cached live row with the server's copy.
  void replace(Conversation c, {Uint8List? numbering, required List<StoredMessage> messages}) {
    final r = _Row(c.id, c.title, c.created, c.model, c.voice)
      ..titleSource = c.titleSource
      ..updated = c.updated
      ..pinned = c.pinned
      ..numbering = numbering
      ..messages.addAll(messages);
    _rows[c.id] = r;
  }

  /// Drops a conversation without the delete and purge steps (the server says it is gone).
  void forget(int id) => _rows.remove(id);

  @override
  void atomic(void Function() write) => write();

  _Row? _live(int id) {
    final r = _rows[id];
    return r?.deletion == null ? r : null;
  }

  Conversation _view(_Row r) => Conversation(
        id: r.id,
        title: r.title,
        titleSource: r.titleSource,
        created: r.created,
        updated: r.updated,
        pinned: r.pinned,
        model: r.model,
        voice: r.voice,
      );

  @override
  Conversation create({required String title, String model = '', bool voice = false, int? id}) {
    final t = _now();
    final r = _Row(id ?? _nextConversation++, title, t, model, voice);
    _rows[r.id] = r;
    return _view(r);
  }

  @override
  Conversation? get(int id) {
    final r = _live(id);
    return r == null ? null : _view(r);
  }

  @override
  String? writeGeneration(int id) => _live(id)?.generation;

  @override
  List<Conversation> list() {
    final rows = [for (final r in _rows.values) if (r.deletion == null) r]
      ..sort((a, b) {
        final byTime = b.updated.compareTo(a.updated);
        return byTime != 0 ? byTime : b.id.compareTo(a.id);
      });
    return [for (final r in rows) _view(r)];
  }

  @override
  void rename(int id, String title) {
    final r = _live(id);
    if (r == null) return;
    r.title = title;
    r.titleSource = TitleSource.user;
  }

  @override
  bool setGeneratedTitle(int id, String title) {
    final r = _live(id);
    if (r == null || r.titleSource != TitleSource.question) return false;
    r.title = title;
    r.titleSource = TitleSource.generated;
    return true;
  }

  @override
  void setPinned(int id, bool pinned) => _live(id)?.pinned = pinned;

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
    int? id,
  }) {
    final r = _live(conversationId);
    if (r == null) throw StateError('The conversation is no longer available');
    id ??= _nextMessage++;
    final t = _now();
    r.messages.add(StoredMessage(
      id: id,
      role: role,
      content: content,
      message: message,
      citations: citations,
      error: error,
      created: t,
      stats: stats,
      inTranscript: inTranscript,
      navigationActions: navigationActions,
    ));
    r.updated = t;
    if (model != null) r.model = model;
    return id;
  }

  @override
  void setNavigationActions(int messageId, List<NavigationAction> actions) {
    for (final r in _rows.values) {
      if (r.deletion != null) continue;
      for (var i = 0; i < r.messages.length; i++) {
        final m = r.messages[i];
        if (m.id != messageId) continue;
        r.messages[i] = StoredMessage(
          id: m.id,
          role: m.role,
          content: m.content,
          message: m.message,
          citations: m.citations,
          error: m.error,
          created: m.created,
          stats: m.stats,
          inTranscript: m.inTranscript,
          navigationActions: actions,
        );
        return;
      }
    }
  }

  @override
  void removeActionDraft(int messageId) {
    for (final r in _rows.values) {
      if (r.deletion != null) continue;
      r.messages.removeWhere((m) => m.id == messageId && !m.inTranscript);
    }
  }

  @override
  List<StoredMessage> messages(int conversationId) => List.of(_live(conversationId)?.messages ?? const <StoredMessage>[]);

  @override
  List<Map<String, dynamic>> transcript(int conversationId) => [
        for (final m in messages(conversationId))
          if (m.inTranscript) m.message,
      ];

  @override
  Uint8List? numbering(int id) => _live(id)?.numbering;

  @override
  void setNumbering(int id, Uint8List? state) => _live(id)?.numbering = state;

  @override
  DeletedConversation? delete(int id) {
    final r = _live(id);
    if (r == null) return null;
    final deletedAt = DateTime.fromMillisecondsSinceEpoch(_now().millisecondsSinceEpoch, isUtc: true);
    final deletion = DeletedConversation(
      id: id,
      operationId: newConversationDeletionId(),
      title: r.title,
      deletedAt: deletedAt,
      expiresAt: _retention().deadline(deletedAt),
      bytes: 64 + utf8.encode(r.title).length + utf8.encode(r.model).length + (r.numbering?.length ?? 0) +
          r.messages.fold(0, (total, m) => total + 64 + utf8.encode(m.content).length + utf8.encode(jsonEncode(m.message)).length +
              utf8.encode(jsonEncode([for (final c in m.citations) c.toJson()])).length +
              utf8.encode(jsonEncode([for (final a in m.navigationActions) a.toJson()])).length),
    );
    return r.deletion = deletion;
  }

  @override
  List<DeletedConversation> listDeletedConversations({bool includeExpired = false}) {
    final now = _now();
    return [
      for (final r in _rows.values)
        if (r.deletion case final deletion? when includeExpired || deletion.expiresAt.isAfter(now)) deletion,
    ]..sort((a, b) {
        final byTime = b.deletedAt.compareTo(a.deletedAt);
        return byTime != 0 ? byTime : b.id.compareTo(a.id);
      });
  }

  @override
  bool restoreDeletedConversation(int id, String operationId) {
    final r = _rows[id];
    final deletion = r?.deletion;
    if (r == null || deletion == null || deletion.operationId != operationId || !deletion.expiresAt.isAfter(_now())) return false;
    r
      ..deletion = null
      ..generation = operationId;
    return true;
  }

  @override
  bool purgeDeletedConversation(int id, String operationId) {
    if (_rows[id]?.deletion?.operationId != operationId) return false;
    _rows.remove(id);
    return true;
  }

  @override
  int purgeAllDeletedConversations() => _purgeWhere((r) => r.deletion != null);

  @override
  int purgeExpiredDeletedConversations() {
    final now = _now();
    return _purgeWhere((r) => r.deletion?.expiresAt.isAfter(now) == false);
  }

  int _purgeWhere(bool Function(_Row) matches) {
    final before = _rows.length;
    _rows.removeWhere((_, row) => matches(row));
    return before - _rows.length;
  }

  @override
  int get conversationCountForWipe => _rows.length;

  @override
  void deleteAll() => _rows.clear();

  @override
  List<SearchHit> search(String query) {
    final words = query.toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    if (words.isEmpty) return const [];
    bool matches(String text) {
      final t = text.toLowerCase();
      return words.every(t.contains);
    }

    final hits = <SearchHit>[];
    for (final c in list()) {
      final r = _rows[c.id]!;
      String? snippet;
      for (final m in r.messages) {
        if (m.shown && m.content.trim().isNotEmpty && matches(m.content)) {
          snippet = m.content;
          break;
        }
      }
      if (snippet != null) {
        hits.add(SearchHit(c, snippet));
      } else if (matches(c.title)) {
        hits.add(SearchHit(c, ''));
      }
    }
    return hits;
  }
}

class _Row {
  _Row(this.id, this.title, this.created, this.model, this.voice) : updated = created;

  final int id;
  String title;
  TitleSource titleSource = TitleSource.question;
  final DateTime created;
  DateTime updated;
  bool pinned = false;
  String model;
  final bool voice;
  String generation = '';
  DeletedConversation? deletion;
  Uint8List? numbering;
  final List<StoredMessage> messages = [];
}
