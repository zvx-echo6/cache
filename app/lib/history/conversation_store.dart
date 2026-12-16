import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:sqlite3/common.dart';

import '../chat/navigation_action.dart';
import '../settings/retention.dart';
import 'sqlite_open.dart';

/// Where a conversation's title came from. A title the user typed is never replaced.
enum TitleSource { question, generated, user }

/// One conversation in the list.
class Conversation {
  const Conversation({
    required this.id,
    required this.title,
    required this.titleSource,
    required this.created,
    required this.updated,
    required this.pinned,
    required this.model,
    this.voice = false,
  });

  final int id;
  final String title;
  final TitleSource titleSource;
  final DateTime created;
  final DateTime updated;
  final bool pinned;

  /// The model that gave the last answer (its display name), or empty.
  final String model;

  /// Started in voice mode; it stays in that mode for its whole life (project decision, 2026-10-30).
  final bool voice;
}

/// A cited result as the answer showed it: its number, and the address it opens.
class StoredCitation {
  const StoredCitation({required this.n, required this.title, required this.snippet, required this.address, this.link, this.time, this.pdfPage, this.quote, this.timeEnd, this.lang});

  factory StoredCitation.fromJson(Map<String, dynamic> j) => StoredCitation(
        n: j['n'] as int,
        title: (j['title'] ?? '') as String,
        snippet: (j['snippet'] ?? '') as String,
        address: (j['address'] ?? '') as String,
        link: j['link'] as String?,
        time: (j['time'] as num?)?.toDouble(),
        pdfPage: (j['pdf_page'] as num?)?.toInt(),
        quote: j['quote'] is String ? j['quote'] as String : null,
        timeEnd: (j['time_end'] as num?)?.toDouble(),
        lang: j['lang'] is String ? j['lang'] as String : null,
      );

  final int n;
  final String title;
  final String snippet;
  final String address;

  /// Where the citation opens (a video and the moment in it), when known.
  final String? link;
  final double? time;

  /// The PDF page and passage it opens at, when known.
  final int? pdfPage;
  final String? quote;

  /// A caption passage's end (seconds) and language code, when the core gives them (a caption citation opens the player at
  /// [time] with that language's cue marked). Never part of what the model reads.
  final double? timeEnd;
  final String? lang;

  Map<String, dynamic> toJson() =>
      {'n': n, 'title': title, 'snippet': snippet, 'address': address, 'link': ?link, 'time': ?time, 'pdf_page': ?pdfPage, 'quote': ?quote, 'time_end': ?timeEnd, 'lang': ?lang};
}

/// Prompt size, answer size and time of one answer.
class GenerationStats {
  const GenerationStats({this.promptTokens = 0, this.generatedTokens = 0, this.durationMs = 0});

  final int promptTokens;
  final int generatedTokens;
  final int durationMs;
}

/// One stored message. [message] is the exact OpenAI style map the model saw (tool calls and tool results
/// included). [content] is the text the screen shows (the answer with unknown [n] markers removed).
class StoredMessage {
  const StoredMessage({
    required this.id,
    required this.role,
    required this.content,
    required this.message,
    required this.citations,
    required this.error,
    required this.created,
    required this.stats,
    required this.inTranscript,
    this.navigationActions = const [],
  });

  final int id;
  final String role;
  final String content;
  final Map<String, dynamic> message;
  final List<StoredCitation> citations;
  final String? error;
  final DateTime created;
  final GenerationStats stats;

  /// False for rows only the screen needs (an error line); true for what the model saw.
  final bool inTranscript;
  final List<NavigationAction> navigationActions;

  /// Whether the Ask screen shows this row: questions and final answers, not tool calls or results.
  bool get shown => !inTranscript || role == 'user' || (role == 'assistant' && message['tool_calls'] == null);
}

/// A search hit: the conversation and a short piece of the matching text.
class SearchHit {
  const SearchHit(this.conversation, this.snippet);

  final Conversation conversation;

  /// Empty when only the title matched.
  final String snippet;
}

/// The recovery list contains metadata only. [operationId] identifies this
/// particular deletion, even when the same chat is restored and deleted again.
class DeletedConversation {
  const DeletedConversation({
    required this.id,
    required this.operationId,
    required this.title,
    required this.deletedAt,
    required this.expiresAt,
    required this.bytes,
  });

  final int id;
  final String operationId;
  final String title;
  final DateTime deletedAt;
  final DateTime expiresAt;
  final int bytes;
}

String newConversationDeletionId() {
  final random = Random.secure();
  return List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

const int _schemaVersion = 4;

/// The conversations on this phone, in SQLite (the `sqlite3` package, which brings its own SQLite with FTS5).
/// Calls are synchronous: rows are small and the database is local.
class ConversationStore {
  ConversationStore._(this._db, this._now, this._retention) {
    try {
      _migrate();
      purgeExpiredDeletedConversations();
    } catch (_) {
      _db.close();
      rethrow;
    }
  }

  /// Opens (or creates) the database file at [path].
  factory ConversationStore.open(String path, {DateTime Function()? now, DeletedItemRetention Function()? retention}) =>
      ConversationStore._(openSqliteFile(path), now ?? DateTime.now, retention ?? _defaultRetention);

  /// A throwaway database in memory (tests).
  factory ConversationStore.memory({DateTime Function()? now, DeletedItemRetention Function()? retention}) =>
      ConversationStore._(openSqliteMemory(), now ?? DateTime.now, retention ?? _defaultRetention);

  final CommonDatabase _db;
  final DateTime Function() _now;
  final DeletedItemRetention Function() _retention;

  static DeletedItemRetention _defaultRetention() => DeletedItemRetention.defaultValue;

  void close() => _db.close();

  void _migrate() {
    _db.execute('PRAGMA foreign_keys = ON');
    try {
      _db.execute('PRAGMA journal_mode = WAL');
    } catch (_) {}
    final v = _db.userVersion;
    if (v >= _schemaVersion) return;
    atomic(() {
      if (v < 1) {
        _db.execute('''
        CREATE TABLE conversations (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          title TEXT NOT NULL,
          title_source INTEGER NOT NULL DEFAULT 0,
          created INTEGER NOT NULL,
          updated INTEGER NOT NULL,
          pinned INTEGER NOT NULL DEFAULT 0,
          model TEXT NOT NULL DEFAULT '',
          numbering BLOB,
          deleted INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
          role TEXT NOT NULL,
          content TEXT NOT NULL,
          message_json TEXT NOT NULL,
          citations_json TEXT NOT NULL DEFAULT '[]',
          error TEXT,
          created INTEGER NOT NULL,
          prompt_tokens INTEGER NOT NULL DEFAULT 0,
          generated_tokens INTEGER NOT NULL DEFAULT 0,
          duration_ms INTEGER NOT NULL DEFAULT 0,
          in_transcript INTEGER NOT NULL DEFAULT 1
        );
        CREATE INDEX messages_by_conversation ON messages(conversation_id, id);
        CREATE VIRTUAL TABLE search_fts USING fts5(
          text,
          conversation_id UNINDEXED,
          message_id UNINDEXED,
          tokenize = 'unicode61 remove_diacritics 2'
        );
      ''');
      }
      if (v < 2) _db.execute("ALTER TABLE messages ADD COLUMN navigation_actions_json TEXT NOT NULL DEFAULT '[]'");
      final columns = _db.select('PRAGMA table_info(conversations)').map((row) => row['name']).toSet();
      if (!columns.contains('voice')) {
        _db.execute('ALTER TABLE conversations ADD COLUMN voice INTEGER NOT NULL DEFAULT 0');
      }
      _db.execute('''
        ALTER TABLE conversations ADD COLUMN deletion_id TEXT;
        ALTER TABLE conversations ADD COLUMN deleted_at INTEGER;
        ALTER TABLE conversations ADD COLUMN expires_at INTEGER;
        CREATE INDEX conversations_by_expiry ON conversations(expires_at) WHERE deleted = 1;
      ''');
      _purgeWhere('deleted = 1 AND deletion_id IS NULL');
      _db.userVersion = _schemaVersion;
    });
  }

  /// Keeps a completed turn and removal of its recoverable action draft atomic.
  void atomic(void Function() write) {
    _db.execute('SAVEPOINT chat_write');
    try {
      write();
      _db.execute('RELEASE chat_write');
    } catch (_) {
      _db.execute('ROLLBACK TO chat_write');
      _db.execute('RELEASE chat_write');
      rethrow;
    }
  }

  void setNavigationActions(int messageId, List<NavigationAction> actions) =>
      _db.execute('UPDATE messages SET navigation_actions_json = ? WHERE id = ? AND conversation_id IN '
          '(SELECT id FROM conversations WHERE deleted = 0)',
          [jsonEncode([for (final a in actions) a.toJson()]), messageId]);

  void removeActionDraft(int messageId) {
    atomic(() {
      _db.execute('DELETE FROM messages WHERE id = ? AND in_transcript = 0 AND conversation_id IN '
          '(SELECT id FROM conversations WHERE deleted = 0)', [messageId]);
      if (_db.updatedRows != 0) {
        _db.execute('DELETE FROM search_fts WHERE message_id = ?', [messageId]);
      }
    });
  }

  int _ms(DateTime t) => t.millisecondsSinceEpoch;

  Conversation _conversation(Row r) => Conversation(
        id: r['id'] as int,
        title: r['title'] as String,
        titleSource: TitleSource.values[r['title_source'] as int],
        created: DateTime.fromMillisecondsSinceEpoch(r['created'] as int),
        updated: DateTime.fromMillisecondsSinceEpoch(r['updated'] as int),
        pinned: (r['pinned'] as int) != 0,
        model: r['model'] as String,
        voice: (r['voice'] as int) != 0,
      );

  /// Starts a conversation titled with the (trimmed) first question. [voice]: it is a voice conversation.
  Conversation create({required String title, String model = '', bool voice = false}) {
    final t = _ms(_now());
    _db.execute('INSERT INTO conversations (title, created, updated, model, voice) VALUES (?, ?, ?, ?, ?)',
        [title, t, t, model, voice ? 1 : 0]);
    final id = _db.lastInsertRowId;
    _indexTitle(id, title);
    return get(id)!;
  }

  Conversation? get(int id) {
    final rows = _db.select('SELECT * FROM conversations WHERE id = ? AND deleted = 0', [id]);
    return rows.isEmpty ? null : _conversation(rows.first);
  }

  /// Identifies the live generation of a chat for work that crosses an await.
  /// A restore starts a new generation. A hidden or missing chat returns null.
  String? writeGeneration(int id) {
    final rows = _db.select("SELECT coalesce(deletion_id, '') AS generation FROM conversations WHERE id = ? AND deleted = 0", [id]);
    return rows.isEmpty ? null : rows.single['generation'] as String;
  }

  /// Every conversation that is not deleted, most recently changed first.
  List<Conversation> list() => [
        for (final r in _db.select('SELECT * FROM conversations WHERE deleted = 0 ORDER BY updated DESC, id DESC'))
          _conversation(r),
      ];

  void _touch(int id, {String? model}) {
    _db.execute('UPDATE conversations SET updated = ?, model = COALESCE(?, model) WHERE id = ?', [_ms(_now()), model, id]);
  }

  void _indexTitle(int id, String title) {
    _db.execute('DELETE FROM search_fts WHERE conversation_id = ? AND message_id = 0', [id]);
    _db.execute('INSERT INTO search_fts (text, conversation_id, message_id) VALUES (?, ?, 0)', [title, id]);
  }

  /// A title the user typed. Never replaced by a generated one.
  void rename(int id, String title) {
    atomic(() {
      _db.execute('UPDATE conversations SET title = ?, title_source = ? WHERE id = ? AND deleted = 0',
          [title, TitleSource.user.index, id]);
      if (_db.updatedRows != 0) _indexTitle(id, title);
    });
  }

  /// The title the model wrote. Only used while the title is still the trimmed question.
  bool setGeneratedTitle(int id, String title) {
    var changed = false;
    atomic(() {
      _db.execute('UPDATE conversations SET title = ?, title_source = ? WHERE id = ? AND deleted = 0 AND title_source = ?',
          [title, TitleSource.generated.index, id, TitleSource.question.index]);
      changed = _db.updatedRows > 0;
      if (changed) _indexTitle(id, title);
    });
    return changed;
  }

  void setPinned(int id, bool pinned) {
    _db.execute('UPDATE conversations SET pinned = ? WHERE id = ? AND deleted = 0', [pinned ? 1 : 0, id]);
  }

  /// Appends a message and returns its id. Text the person can read (questions and shown answers) is
  /// indexed for search.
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
    var id = 0;
    atomic(() {
      _db.execute(
        'INSERT INTO messages (conversation_id, role, content, message_json, citations_json, error, created, '
        'prompt_tokens, generated_tokens, duration_ms, in_transcript, navigation_actions_json) '
        'SELECT id, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ? FROM conversations WHERE id = ? AND deleted = 0',
        [
          role,
          content,
          jsonEncode(message),
          jsonEncode([for (final c in citations) c.toJson()]),
          error,
          _ms(_now()),
          stats.promptTokens,
          stats.generatedTokens,
          stats.durationMs,
          inTranscript ? 1 : 0,
          jsonEncode([for (final a in navigationActions) a.toJson()]),
          conversationId,
        ],
      );
      if (_db.updatedRows == 0) {
        throw StateError('The conversation is no longer available');
      }
      id = _db.lastInsertRowId;
      if (content.trim().isNotEmpty && (role == 'user' || (role == 'assistant' && message['tool_calls'] == null))) {
        _db.execute('INSERT INTO search_fts (text, conversation_id, message_id) VALUES (?, ?, ?)', [content, conversationId, id]);
      }
      _touch(conversationId, model: model);
    });
    return id;
  }

  List<StoredMessage> messages(int conversationId) => [
        for (final r in _db.select('SELECT m.* FROM messages m JOIN conversations c ON c.id = m.conversation_id '
            'WHERE c.id = ? AND c.deleted = 0 ORDER BY m.id', [conversationId]))
          StoredMessage(
            id: r['id'] as int,
            role: r['role'] as String,
            content: r['content'] as String,
            message: (jsonDecode(r['message_json'] as String) as Map).cast<String, dynamic>(),
            citations: [
              for (final c in jsonDecode(r['citations_json'] as String) as List)
                StoredCitation.fromJson((c as Map).cast<String, dynamic>()),
            ],
            error: r['error'] as String?,
            created: DateTime.fromMillisecondsSinceEpoch(r['created'] as int),
            stats: GenerationStats(
              promptTokens: r['prompt_tokens'] as int,
              generatedTokens: r['generated_tokens'] as int,
              durationMs: r['duration_ms'] as int,
            ),
            inTranscript: (r['in_transcript'] as int) != 0,
            navigationActions: NavigationAction.decode(r['navigation_actions_json'] as String),
          ),
      ];

  /// The conversation exactly as the model saw it (without the system prompt), in order.
  List<Map<String, dynamic>> transcript(int conversationId) => [
        for (final m in messages(conversationId))
          if (m.inTranscript) m.message,
      ];

  /// The opaque numbering state saved by the core (or its stand-in).
  Uint8List? numbering(int id) {
    final rows = _db.select('SELECT numbering FROM conversations WHERE id = ? AND deleted = 0', [id]);
    if (rows.isEmpty) return null;
    final v = rows.first['numbering'];
    return v is Uint8List ? v : (v is List<int> ? Uint8List.fromList(v) : null);
  }

  void setNumbering(int id, Uint8List? state) {
    _db.execute('UPDATE conversations SET numbering = ? WHERE id = ? AND deleted = 0', [state, id]);
  }

  /// Hides a chat and fixes its deadline using the current device preference.
  FutureOr<DeletedConversation?> delete(int id) {
    final deletedAt = _now().toUtc();
    final expiresAt = _retention().deadline(deletedAt);
    DeletedConversation? deleted;
    atomic(() {
      _db.execute(
        'UPDATE conversations SET deleted = 1, deletion_id = ?, deleted_at = ?, expires_at = ? WHERE id = ? AND deleted = 0',
        [newConversationDeletionId(), _ms(deletedAt), _ms(expiresAt), id],
      );
      if (_db.updatedRows != 0) {
        deleted = _deletedRows('c.id = ?', [id]).single;
      }
    });
    return deleted;
  }

  /// Held summaries, newest first. A due row may remain until its next sweep.
  List<DeletedConversation> listDeletedConversations({bool includeExpired = false}) =>
      includeExpired ? _deletedRows('c.deletion_id IS NOT NULL', []) : _deletedRows('c.expires_at > ?', [_ms(_now())]);

  List<DeletedConversation> _deletedRows(String where, List<Object?> args) => [
    for (final r in _db.select('''
      SELECT c.id, c.title, c.deletion_id, c.deleted_at, c.expires_at,
        64 + length(CAST(c.title AS BLOB)) + length(CAST(c.model AS BLOB))
        + coalesce(length(c.numbering), 0) + coalesce((
          SELECT sum(64 + length(CAST(m.role AS BLOB)) + length(CAST(m.content AS BLOB))
            + length(CAST(m.message_json AS BLOB)) + length(CAST(m.citations_json AS BLOB))
            + length(CAST(m.navigation_actions_json AS BLOB)) + coalesce(length(CAST(m.error AS BLOB)), 0))
          FROM messages m WHERE m.conversation_id = c.id
        ), 0) AS bytes
      FROM conversations c WHERE c.deleted = 1 AND $where ORDER BY c.deleted_at DESC, c.id DESC
    ''', args))
      DeletedConversation(
        id: r['id'] as int,
        operationId: r['deletion_id'] as String,
        title: r['title'] as String,
        deletedAt: DateTime.fromMillisecondsSinceEpoch(r['deleted_at'] as int, isUtc: true),
        expiresAt: DateTime.fromMillisecondsSinceEpoch(r['expires_at'] as int, isUtc: true),
        bytes: r['bytes'] as int,
      ),
  ];

  FutureOr<bool> restoreDeletedConversation(int id, String operationId) {
    _db.execute(
      'UPDATE conversations SET deleted = 0, deleted_at = NULL, expires_at = NULL '
      'WHERE id = ? AND deleted = 1 AND deletion_id = ? AND expires_at > ?',
      [id, operationId, _ms(_now())],
    );
    return _db.updatedRows != 0;
  }

  FutureOr<bool> purgeDeletedConversation(int id, String operationId) =>
      _purgeWhere('id = ? AND deleted = 1 AND deletion_id = ?', [id, operationId]) != 0;

  FutureOr<int> purgeAllDeletedConversations() => _purgeWhere('deleted = 1');

  FutureOr<int> purgeExpiredDeletedConversations() => _purgeWhere('deleted = 1 AND expires_at <= ?', [_ms(_now())]);

  int _purgeWhere(String where, [List<Object?> args = const []]) {
    var purged = 0;
    atomic(() {
      final removed = _db.select('DELETE FROM conversations WHERE $where RETURNING id', args);
      purged = removed.length;
      for (final row in removed) {
        _db.execute('DELETE FROM search_fts WHERE conversation_id = ?', [row['id']]);
      }
    });
    return purged;
  }

  /// Counts both visible and held chats for the permanent Ask wipe.
  int get conversationCountForWipe => _db.select('SELECT count(*) AS count FROM conversations').single['count'] as int;

  FutureOr<void> deleteAll() {
    atomic(() {
      _db.execute('DELETE FROM search_fts');
      _db.execute('DELETE FROM conversations');
    });
  }

  /// Full-text search over titles and message text. Each word must match; the last one may be a start of
  /// a word. One hit per conversation, best match first.
  List<SearchHit> search(String query) {
    final match = ftsQuery(query);
    if (match.isEmpty) return const [];
    final ResultSet rows;
    try {
      rows = _db.select(
        'SELECT f.conversation_id AS cid, f.message_id AS mid, '
        "snippet(search_fts, 0, '', '', '…', 14) AS snip, bm25(search_fts) AS rank "
        'FROM search_fts f JOIN conversations c ON c.id = f.conversation_id '
        'WHERE search_fts MATCH ? AND c.deleted = 0 ORDER BY rank',
        [match],
      );
    } on SqliteException {
      return const [];
    }
    final seen = <int>{};
    final hits = <SearchHit>[];
    for (final r in rows) {
      final cid = r['cid'] as int;
      if (!seen.add(cid)) continue;
      final c = get(cid);
      if (c != null) hits.add(SearchHit(c, (r['mid'] as int) == 0 ? '' : (r['snip'] as String)));
    }
    return hits;
  }
}

/// Turns what was typed into an FTS5 query: each word quoted, the last one a prefix. This only escapes
/// text for the database; it does not interpret it.
String ftsQuery(String input) {
  final words = input.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
  if (words.isEmpty) return '';
  return [
    for (var i = 0; i < words.length; i++) '"${words[i].replaceAll('"', '""')}"${i == words.length - 1 ? '*' : ''}',
  ].join(' ');
}
