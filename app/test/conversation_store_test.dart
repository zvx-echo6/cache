import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache/chat/chat_controller.dart';
import 'package:cache/history/conversation_store.dart';
import 'package:cache/history/markdown_export.dart';
import 'package:cache/history/memory_conversation_store.dart';
import 'package:cache/history/titles.dart';
import 'package:cache/settings/retention.dart';
import 'package:cache_llama/cache_llama.dart' show PartialMessage;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'chat_fakes.dart';
import 'support/act_core_stand_in.dart';

class _LateAnswer extends ScriptedBackend {
  _LateAnswer() : super([]);

  final started = Completer<void>();
  final finish = Completer<void>();

  @override
  Stream<PartialMessage> generate(Map<String, dynamic> request) async* {
    started.complete();
    await finish.future;
    yield say('Late answer');
  }
}

class _DelayedWipeStore extends MemoryConversationStore {
  final finishWipe = Completer<void>();

  @override
  Future<void> deleteAll() async {
    super.deleteAll();
    await finishWipe.future;
  }
}

void main() {
  late ConversationStore store;
  var clock = DateTime(2026, 10, 26, 12);

  setUp(() {
    clock = DateTime(2026, 10, 26, 12);
    store = ConversationStore.memory(now: () => clock);
  });
  tearDown(() => store.close());

  void say1(int id, String q, String a, {List<StoredCitation> cites = const []}) {
    store.addMessage(id, role: 'user', content: q, message: {'role': 'user', 'content': q});
    store.addMessage(id,
        role: 'assistant',
        content: a,
        message: {'role': 'assistant', 'content': a},
        citations: cites,
        stats: const GenerationStats(promptTokens: 10, generatedTokens: 5, durationMs: 900));
  }

  group('store', () {
    test('FTS5 is available', () {
      expect(store.search('anything'), isEmpty);
    });

    test('create and continue keep the exact transcript and the stats', () {
      final c = store.create(title: 'How do I treat a burn?', model: 'Gemma 4 E2B');
      store.addMessage(c.id, role: 'user', content: 'burn?', message: {'role': 'user', 'content': 'burn?'});
      final call = {
        'role': 'assistant',
        'content': '',
        'tool_calls': [
          {'id': 'c1', 'type': 'function', 'function': {'name': 'search', 'arguments': '{"query":"burn"}'}},
        ],
      };
      store.addMessage(c.id, role: 'assistant', content: '', message: call);
      store.addMessage(c.id,
          role: 'tool', content: '[1] Burn — Cool it.', message: {'role': 'tool', 'tool_call_id': 'c1', 'content': '[1] Burn — Cool it.'});
      store.addMessage(c.id,
          role: 'assistant',
          content: 'Cool it [1].',
          message: {'role': 'assistant', 'content': 'Cool it [1]. Also [9].'},
          citations: const [StoredCitation(n: 1, title: 'Burn', snippet: 'Cool it.', address: 'zim:Burn')],
          stats: const GenerationStats(promptTokens: 321, generatedTokens: 42, durationMs: 1234));

      expect(store.transcript(c.id), [
        {'role': 'user', 'content': 'burn?'},
        call,
        {'role': 'tool', 'tool_call_id': 'c1', 'content': '[1] Burn — Cool it.'},
        {'role': 'assistant', 'content': 'Cool it [1]. Also [9].'},
      ]);
      final msgs = store.messages(c.id);
      expect([for (final m in msgs) m.shown], [true, false, false, true]);
      expect(msgs.last.content, 'Cool it [1].');
      expect(msgs.last.citations.single.address, 'zim:Burn');
      expect(msgs.last.stats.promptTokens, 321);
      expect(msgs.last.stats.generatedTokens, 42);
      expect(msgs.last.stats.durationMs, 1234);

      // Continue: more messages go after the old ones.
      say1(c.id, 'and a scald?', 'Same.');
      expect(store.transcript(c.id).length, 6);
      expect(store.get(c.id)!.model, 'Gemma 4 E2B');
    });

    test('rename, pin, generated title only replaces the question title', () {
      final a = store.create(title: 'q');
      expect(store.setGeneratedTitle(a.id, 'Burns'), isTrue);
      expect(store.get(a.id)!.title, 'Burns');
      store.rename(a.id, 'My title');
      expect(store.setGeneratedTitle(a.id, 'Other'), isFalse);
      expect(store.get(a.id)!.title, 'My title');
      expect(store.get(a.id)!.titleSource, TitleSource.user);
      store.setPinned(a.id, true);
      expect(store.get(a.id)!.pinned, isTrue);
    });

    test('list is most recently changed first', () {
      final a = store.create(title: 'a');
      clock = clock.add(const Duration(minutes: 1));
      final b = store.create(title: 'b');
      expect([for (final c in store.list()) c.id], [b.id, a.id]);
      clock = clock.add(const Duration(minutes: 1));
      say1(a.id, 'x', 'y');
      expect([for (final c in store.list()) c.id], [a.id, b.id]);
    });

    test('search finds titles and message text, one hit per chat, prefix on the last word', () {
      final a = store.create(title: 'Water purification');
      say1(a.id, 'How do I boil water?', 'Boil it for one minute at a rolling boil.');
      final b = store.create(title: 'Fire starting');
      say1(b.id, 'flint steel?', 'Strike the steel against the flint.');

      expect([for (final h in store.search('purif')) h.conversation.id], [a.id]);
      final byText = store.search('rolling boi');
      expect([for (final h in byText) h.conversation.id], [a.id]);
      expect(byText.single.snippet, contains('rolling'));
      expect(store.search('water').length, 1);
      expect([for (final h in store.search('flint')) h.conversation.id], [b.id]);
      expect(store.search('zzzz'), isEmpty);
      expect(store.search('   '), isEmpty);
      // Quotes and operators typed by a person are plain text, not query syntax.
      expect(() => store.search('"unbalanced AND (OR *'), returnsNormally);
      // Renamed titles are searchable at once; the old title is not.
      store.rename(a.id, 'Drinking supply');
      expect([for (final h in store.search('drinking')) h.conversation.id], [a.id]);
      expect(store.search('purification'), isEmpty);
    });

    for (final memory in [false, true]) {
      test('${memory ? 'memory' : 'SQLite'}: deletion hides content and preserves it for restore', () async {
        var retention = DeletedItemRetention.week;
        final s = memory
            ? MemoryConversationStore(now: () => clock, retention: () => retention)
            : ConversationStore.memory(now: () => clock, retention: () => retention);
        addTearDown(s.close);
        final a = s.create(title: 'Gone soon', voice: true);
        say1Via(s, a.id);
        s.setNumbering(a.id, Uint8List.fromList([1, 2]));
        final first = (await s.delete(a.id))!;
        expect(first.title, a.title);
        expect(first.deletedAt, clock.toUtc());
        expect(first.expiresAt, clock.toUtc().add(const Duration(days: 7)));
        expect(first.bytes, greaterThan(a.title.length));
        expect(s.listDeletedConversations().single.operationId, first.operationId);
        expect(s.conversationCountForWipe, 1);
        expect(s.list(), isEmpty);
        expect(s.search('Cool'), isEmpty);
        expect(s.get(a.id), isNull);
        expect(s.messages(a.id), isEmpty);
        expect(s.transcript(a.id), isEmpty);
        expect(s.numbering(a.id), isNull);
        expect(await s.delete(a.id), isNull);
        s.rename(a.id, 'stale rename');
        expect(() => say1Via(s, a.id), throwsStateError);

        retention = DeletedItemRetention.quarter;
        clock = first.expiresAt.subtract(const Duration(milliseconds: 1));
        expect(await s.purgeExpiredDeletedConversations(), 0);
        expect(await s.restoreDeletedConversation(a.id, first.operationId), isTrue);
        expect(await s.purgeDeletedConversation(a.id, first.operationId), isFalse);
        expect(s.get(a.id)!.title, a.title);
        expect(s.get(a.id)!.voice, isTrue);
        expect(s.search('Gone').single.conversation.id, a.id);
        expect(s.search('Cool').single.conversation.id, a.id);
        expect(s.numbering(a.id), [1, 2]);

        final next = (await s.delete(a.id))!;
        expect(next.operationId, isNot(first.operationId));
        expect(next.expiresAt.difference(next.deletedAt), const Duration(days: 90));
        expect(await s.restoreDeletedConversation(a.id, first.operationId), isFalse);
        expect(await s.purgeDeletedConversation(a.id, first.operationId), isFalse);
        clock = next.expiresAt;
        expect(await s.restoreDeletedConversation(a.id, next.operationId), isFalse);
        expect(await s.purgeExpiredDeletedConversations(), 1);
        expect(s.conversationCountForWipe, 0);
      });
    }

    test('delete all removes live and held chats', () async {
      final held = store.create(title: 'Held');
      final deletion = (await store.delete(held.id))!;
      for (var i = 0; i < 3; i++) {
        say1(store.create(title: 'chat $i').id, 'question $i', 'answer $i');
      }
      await store.deleteAll();
      expect(store.conversationCountForWipe, 0);
      expect(store.listDeletedConversations(), isEmpty);
      expect(await store.restoreDeletedConversation(held.id, deletion.operationId), isFalse);
      expect(store.list(), isEmpty);
      expect(store.search('question'), isEmpty);
    });

    test('purge all held leaves live chats and their search rows', () async {
      final live = store.create(title: 'Water purification');
      await store.delete(store.create(title: 'Kindling').id);
      expect(await store.purgeAllDeletedConversations(), 1);
      expect(await store.purgeAllDeletedConversations(), 0);
      expect(store.conversationCountForWipe, 1);
      expect(store.search('purif').single.conversation.id, live.id);
    });
  });

  group('restart', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('chat_store_'));
    tearDown(() => dir.deleteSync(recursive: true));

    for (final (version, voiceColumn) in [(1, false), (2, false), (2, true), (3, true)]) {
      test('schema $version with voice=$voiceColumn purges undated deletions and preserves live history', () async {
        final path = '${dir.path}/old.db';
        final initial = ConversationStore.open(path);
        final live = initial.create(title: 'Still here', voice: voiceColumn);
        final old = initial.create(title: 'Legacy hidden');
        say1Via(initial, live.id);
        say1Via(initial, old.id);
        initial.close();

        final db = sqlite3.open(path);
        db.execute('UPDATE conversations SET deleted = 1 WHERE id = ?', [old.id]);
        db.execute('''
          DROP INDEX conversations_by_expiry;
          ALTER TABLE conversations DROP COLUMN deletion_id;
          ALTER TABLE conversations DROP COLUMN deleted_at;
          ALTER TABLE conversations DROP COLUMN expires_at;
        ''');
        if (!voiceColumn) db.execute('ALTER TABLE conversations DROP COLUMN voice');
        if (version == 1) db.execute('ALTER TABLE messages DROP COLUMN navigation_actions_json');
        db.userVersion = version;
        db.close();

        final s = ConversationStore.open(path);
        expect(s.get(live.id)!.voice, voiceColumn);
        expect(s.conversationCountForWipe, 1);
        expect(s.search('Cool').single.conversation.id, live.id);
        expect(await s.purgeAllDeletedConversations(), 0);
        s.close();

        final migrated = sqlite3.open(path);
        addTearDown(migrated.close);
        expect(migrated.userVersion, 4);
        expect(migrated.select('SELECT * FROM messages WHERE conversation_id = ?', [old.id]), isEmpty);
        expect(migrated.select('SELECT * FROM search_fts WHERE conversation_id = ?', [old.id]), isEmpty);
      });
    }

    test('startup retains a future deadline and purges at the exact expiry', () async {
      final path = '${dir.path}/timer.db';
      var s = ConversationStore.open(path, now: () => clock);
      final id = s.create(title: 'Remember me').id;
      say1Via(s, id);
      final deletion = (await s.delete(id))!;
      s.close();

      clock = deletion.expiresAt.subtract(const Duration(milliseconds: 1));
      s = ConversationStore.open(path, now: () => clock);
      expect(s.listDeletedConversations().single.expiresAt, deletion.expiresAt);
      s.close();

      clock = deletion.expiresAt;
      s = ConversationStore.open(path, now: () => clock);
      expect(s.conversationCountForWipe, 0);
      expect(s.listDeletedConversations(), isEmpty);
      expect(await s.restoreDeletedConversation(id, deletion.operationId), isFalse);
      s.close();
      final db = sqlite3.open(path);
      addTearDown(db.close);
      expect(db.select('SELECT * FROM messages'), isEmpty);
      expect(db.select('SELECT * FROM search_fts'), isEmpty);
    });

    test('conversation, messages and numbering survive closing and reopening the file', () async {
      final path = '${dir.path}/c.db';
      var s = ConversationStore.open(path);
      final c = s.create(title: 'Burns', model: 'M');
      say1Via(s, c.id);
      const state = MemoryNumberingState();
      final numbering = MemoryNumbering([]);
      await numbering.format([hit('Burn', 'Cool it.'), hit('Scald', 'Same.')]);
      s.setNumbering(c.id, await state.save(numbering));
      s.close();

      s = ConversationStore.open(path);
      addTearDown(s.close);
      expect(s.list().single.title, 'Burns');
      expect(s.messages(c.id).length, 2);
      expect(s.search('cool').length, 1);
      final restored = (await state.restore(s.numbering(c.id)!))!;
      expect([for (final i in await restored.ids()) '${i.n}:${i.address}'], ['1:zim:Burn', '2:zim:Scald']);
      // Numbers continue at 3; an address seen before keeps its number.
      expect(await restored.format([hit('New', 'x'), hit('Burn', 'again')]), '[3] New — x\n[1] Burn — again');
    });
  });

  group('titles and export', () {
    test('question title is trimmed to about 40 characters', () {
      expect(questionTitle('  How do I   treat a burn? '), 'How do I treat a burn?');
      final long = questionTitle('How do I purify water from a stream when I have no filter or tablets?');
      expect(long.runes.length, lessThanOrEqualTo(kQuestionTitleLength + 1));
      expect(long.endsWith('…'), isTrue);
      expect(long, 'How do I purify water from a stream…');
    });

    test('a generated title keeps the first line only', () {
      expect(cleanTitle('  Treating burns \nExplanation'), 'Treating burns');
      expect(cleanTitle('   '), isNull);
    });

    test('markdown lists the cited sources at the end', () {
      final c = store.create(title: 'Burns');
      say1(c.id, 'burn?', 'Cool it [1], see [2].', cites: const [
        StoredCitation(n: 1, title: 'Burn', snippet: '', address: 'zim:Burn'),
        StoredCitation(n: 2, title: 'Scald', snippet: '', address: 'zim:Scald'),
      ]);
      say1(c.id, 'again?', 'Yes [1].', cites: const [StoredCitation(n: 1, title: 'Burn', snippet: '', address: 'zim:Burn')]);
      final md = conversationToMarkdown(store.get(c.id)!, store.messages(c.id));
      expect(md, startsWith('# Burns\n\n**You**\n\nburn?\n\n**Cache**\n\nCool it [1], see [2].'));
      expect(md, endsWith('## Sources\n\n- [1] Burn (zim:Burn)\n- [2] Scald (zim:Scald)'));
    });
  });

  group('chat controller', () {
    ChatController make(ConversationStore s, ScriptedBackend backend, BatchSearch search) {
      final chat = ChatController(actCore: const ActCoreStandIn(), 
        tools: [search],
        newNumbering: () => MemoryNumbering([]),
        numberingState: const MemoryNumberingState(),
      )
        ..attachStore(s)
        ..setBackend(backend, modelName: 'Test model');
      return chat;
    }

    test('stores a chat as it goes, writes a title, and a restart continues it with numbering intact', () async {
      final dir = Directory.systemTemp.createTempSync('chat_ctl_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/c.db';

      var s = ConversationStore.open(path);
      var backend = ScriptedBackend([
        (_) => callSearch('burn'),
        (_) => say('Cool it [1], get help [2]. Bogus [7].'),
      ]);
      var chat = make(s, backend, BatchSearch([[hit('Burn', 'Cool it.'), hit('Manual', 'Seek help.')]]));
      await chat.send('How do I treat a burn on my hand?');
      await chat.whenIdle();

      final id = chat.activeId!;
      expect(s.get(id)!.title, 'Treating burns'); // replaced by the model's title
      expect(s.get(id)!.titleSource, TitleSource.generated);
      expect(backend.titleRequests.length, 1);
      // The title request is the conversation plus the instruction, with the same tool definitions.
      final tr = backend.titleRequests.single;
      expect(tr['tools'], backend.requests.first['tools']);
      expect((tr['messages'] as List).length, 6); // system, user, call, tool, answer, instruction
      final stored = s.messages(id);
      expect([for (final m in stored) m.role], ['user', 'assistant', 'tool', 'assistant']);
      expect(stored.last.content, 'Cool it [1], get help [2]. Bogus.');
      expect([for (final c in stored.last.citations) c.n], [1, 2]);
      expect(stored.last.stats.promptTokens, 120);
      expect(stored.last.stats.durationMs, greaterThanOrEqualTo(0));
      expect(s.get(id)!.model, 'Test model');
      s.close();

      // Restart: new store, new controller, nothing in memory.
      s = ConversationStore.open(path);
      addTearDown(s.close);
      backend = ScriptedBackend([
        (_) => callSearch('water', id: 'c2'),
        (_) => say('Boil it [3]. Earlier advice [1].'),
      ]);
      final search = BatchSearch([[hit('Water', 'Boil it.'), hit('Burn', 'Cool it, again.')]]);
      chat = make(s, backend, search);
      expect(chat.messages, isEmpty);
      chat.openConversation(id);
      expect([for (final m in chat.messages) m.isUser], [true, false]);
      expect(chat.messages.last.text, 'Cool it [1], get help [2]. Bogus.');
      expect([for (final r in chat.messages.last.sources) r.id], [1, 2]);
      expect(chat.messages.last.sources.first.result.address, 'zim:Burn');

      await chat.send('And dirty water?');
      await chat.whenIdle();
      // The model got the earlier transcript exactly as it saw it, then the new question.
      final sent = (backend.requests.first['messages'] as List).skip(1).toList();
      expect(sent.take(4), s.transcript(id).take(4));
      expect(sent[4]['role'], 'user');
      expect(sent[4]['content'], matches(RegExp(r'^Local time: \d\d:\d\d\n\nAnd dirty water\?$')));
      // The question is stored as the model read it, its time line included.
      expect(s.transcript(id)[4], sent[4]);
      // The new tool message continues the numbering: Burn keeps [1], Water is [3].
      final toolMsg = (backend.requests[1]['messages'] as List).last as Map;
      expect(toolMsg['content'], '[3] Water — Boil it.\n[1] Burn — Cool it, again.');
      expect(chat.messages.last.text, 'Boil it [3]. Earlier advice [1].');
      expect([for (final r in chat.messages.last.sources) r.id], [1, 3]);
      expect(s.list().length, 1);
      expect(s.get(id)!.title, 'Treating burns'); // not asked again
      expect(backend.titleRequests, isEmpty);

      // A second restart still numbers on from [3].
      final blob = await const MemoryNumberingState().restore(s.numbering(id)!);
      expect([for (final i in await blob!.ids()) i.n], [1, 2, 3]);
    });

    test('a title the user typed is never replaced and a new chat starts empty', () async {
      final s = ConversationStore.memory(now: () => clock);
      addTearDown(s.close);
      final chat = make(s, ScriptedBackend([(_) => say('Hi.')]), BatchSearch([[]]));
      await chat.send('hello there');
      final id = chat.activeId!;
      await chat.renameConversation(id, 'Mine');
      await chat.whenIdle();
      expect(s.get(id)!.title, 'Mine');
      chat.newChat();
      expect(chat.messages, isEmpty);
      expect(chat.activeId, isNull);
      await chat.send('second chat');
      await chat.whenIdle();
      expect(s.list().length, 2);
    });

    test('a question stops a title that is being written', () async {
      final s = ConversationStore.memory(now: () => clock);
      addTearDown(s.close);
      final backend = ScriptedBackend([(_) => say('Hi.')]);
      final chat = make(s, backend, BatchSearch([[]]));
      await chat.send('hello there');
      await chat.send('and again'); // started while the title may still be running
      await chat.whenIdle();
      expect(chat.messages.length, 4);
      expect(s.messages(chat.activeId!).where((m) => m.role == 'user').length, 2);
    });

    test('delete can be undone; delete all empties the list', () async {
      final s = ConversationStore.memory(now: () => clock);
      addTearDown(s.close);
      final chat = make(s, ScriptedBackend([(_) => say('Hi.')]), BatchSearch([[]]));
      await chat.send('hello there');
      await chat.whenIdle();
      final id = chat.activeId!;
      final deletion = (await chat.deleteConversation(id))!;
      expect(chat.activeId, isNull);
      expect(s.list(), isEmpty);
      expect(chat.exportMarkdown(id), isNull);
      expect(await chat.restoreDeletedConversation(id, deletion.operationId), isTrue);
      expect(s.list().length, 1);
      expect(chat.exportMarkdown(id), contains('hello there'));
      await chat.deleteAllConversations();
      expect(s.list(), isEmpty);
    });

    test('a question cannot create a new chat while Delete all is pending', () async {
      final s = _DelayedWipeStore();
      addTearDown(s.close);
      s.create(title: 'Old chat');
      final chat = make(s, ScriptedBackend([(_) => say('Hi.')]), BatchSearch([[]]));
      final wipe = chat.deleteAllConversations();
      expect(chat.deleteAllConversations(), same(wipe));
      expect(chat.canSend, isFalse);
      await chat.send('Sent during the wipe');
      s.finishWipe.complete();
      await wipe;
      expect(s.list(), isEmpty);
      expect(chat.messages, isEmpty);
      expect(chat.canSend, isTrue);
    });

    test('a turn from before deletion cannot write into the restored chat', () async {
      final s = ConversationStore.memory(now: () => clock);
      addTearDown(s.close);
      final backend = _LateAnswer();
      final chat = make(s, backend, BatchSearch([[]]));
      final sending = chat.send('question');
      await backend.started.future;
      final id = chat.activeId!;
      final deletion = (await chat.deleteConversation(id))!;
      expect(await chat.restoreDeletedConversation(id, deletion.operationId), isTrue);
      backend.finish.complete();
      await sending;
      expect(s.messages(id).map((m) => m.content), ['question']);
    });

    test('a failed answer is stored and shown again as an error', () async {
      final s = ConversationStore.memory(now: () => clock);
      addTearDown(s.close);
      final chat = make(s, ScriptedBackend([(_) => throw StateError('model crashed')]), BatchSearch([[]]));
      await chat.send('hello there');
      final id = chat.activeId!;
      expect(chat.messages.last.error, isNotNull);
      chat.newChat();
      chat.openConversation(id);
      expect(chat.messages.last.error, isNotNull);
      expect(chat.messages.length, 2);
    });
  });
}

void say1Via(ConversationStore s, int id) {
  s.addMessage(id, role: 'user', content: 'How to cool a burn?', message: {'role': 'user', 'content': 'How to cool a burn?'});
  s.addMessage(id, role: 'assistant', content: 'Cool it [1].', message: {'role': 'assistant', 'content': 'Cool it [1].'});
}
