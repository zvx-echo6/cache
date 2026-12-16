import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../bin/history_ops.dart';

void main() {
  late Directory tmp;
  late HistoryOps h;
  var clock = DateTime.fromMillisecondsSinceEpoch(1000000);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('history_ops_test');
    clock = DateTime.fromMillisecondsSinceEpoch(1000000);
    h = HistoryOps(Directory('${tmp.path}/history'), now: () => clock);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Map<String, dynamic> sync(HistoryOps o, [int since = 0]) =>
      (o.handle('history.sync', {'since': since, 'retention': true}) as Map).cast<String, dynamic>();
  Map<String, dynamic> msg(int id, {bool inTranscript = true}) => {
        'id': id, 'role': 'user', 'content': 'q$id', 'message': {'role': 'user', 'content': 'q$id'}, 'citations': [], 'error': null,
        'created': 5, 'promptTokens': 0, 'generatedTokens': 0, 'durationMs': 0, 'inTranscript': inTranscript, 'navigationActions': [],
      };
  Object? create(int id, [String title = 'T']) => h.handle('history.create', {'conversation': {'id': id, 'title': title, 'created': 10, 'updated': 10}});
  Map delete(HistoryOps o, int id, {String operation = 'delete', String? generation}) =>
      o.handle('history.delete', {'id': id, 'operationId': operation, 'generation': ?generation}) as Map;
  Object? restore(HistoryOps o, int id, [String operation = 'delete']) =>
      o.handle('history.restore', {'id': id, 'operationId': operation});
  Object? purge(HistoryOps o, int id, [String operation = 'delete']) =>
      o.handle('history.purge', {'id': id, 'operationId': operation});
  Matcher stale() => throwsA(isA<Exception>().having((e) => (e as dynamic).code, 'code', 'history_stale'));

  test('create, add messages, rename, and a second helper over the same folder sees it all', () {
    final history = Directory('${tmp.path}/history')..createSync();
    final stranded = File('${history.path}/c1.json.2147483647.tmp');
    if (!Platform.isWindows) stranded.writeAsStringSync('interrupted');
    create(1, 'How?');
    if (!Platform.isWindows) expect(stranded.existsSync(), isFalse);
    create(1, 'ignored: the id exists');
    expect(h.handle('history.addMessage', {'id': 1, 'message': msg(7), 'updated': 20, 'model': 'M'}), isTrue);
    expect(h.handle('history.addMessage', {'id': 1, 'message': msg(7), 'updated': 30}), isFalse, reason: 'repeat is a no-op');
    h.handle('history.update', {'id': 1, 'fields': {'title': 'Mine', 'titleSource': 'user', 'pinned': true, 'numbering': 'AQI=', 'evil': 1}});
    final c = (sync(HistoryOps(Directory('${tmp.path}/history')))['conversations'] as List).single as Map;
    expect(c['title'], 'Mine');
    expect(c['titleSource'], 'user');
    expect(c['pinned'], true);
    expect(c['model'], 'M');
    expect(c['updated'], 20);
    expect(c['numbering'], 'AQI=');
    expect(c.containsKey('evil'), isFalse);
    expect((c['messages'] as List).single['content'], 'q7');
  });

  test('sync sends only what changed since a rev, and purges are reported as gone', () {
    create(1);
    create(2);
    final first = sync(h);
    final rev = first['rev'] as int;
    h.handle('history.update', {'id': 2, 'fields': {'title': 'B'}});
    var s = sync(h, rev);
    expect([for (final c in s['conversations'] as List) (c as Map)['id']], [2]);
    delete(h, 1);
    expect(purge(h, 2), isFalse, reason: 'only a deleted one');
    expect(purge(h, 1), isTrue);
    expect(purge(h, 1), isTrue, reason: 'a repeated purge of the same ID succeeds');
    s = sync(h, rev);
    expect(s['gone'], [1]);
    expect(sync(HistoryOps(Directory('${tmp.path}/history')))['gone'], [1], reason: 'tombstones survive a restart');
    expect(File('${tmp.path}/history/c1.json').existsSync(), isFalse);
  });

  test('host retention is fixed, using its preferences and clock, and excludes content from sync', () {
    final pref = File('${tmp.path}/preferences.json')..writeAsStringSync('{"deletedItemRetentionDays":7}');
    create(1);
    create(2);
    h.handle('history.addMessage', {'id': 1, 'message': msg(1)});
    final held = delete(h, 1);
    final deadline = clock.add(const Duration(days: 7));
    expect(held['deletedAt'], clock.millisecondsSinceEpoch);
    expect(held['expiresAt'], deadline.millisecondsSinceEpoch);
    expect(held['bytes'], greaterThan(100));
    expect(held.keys.toSet(), {'id', 'title', 'deletedAt', 'expiresAt', 'operationId', 'bytes'});
    expect(sync(h)['held'], [held]);
    expect([for (final row in sync(h)['conversations'] as List) row['id']], [2]);
    expect((h.handle('history.sync', {'since': 0}) as Map)['gone'], contains(1), reason: 'old tabs also hide the chat');
    pref.writeAsStringSync('{"deletedItemRetentionDays":90}');
    clock = clock.add(const Duration(minutes: 2));
    expect(delete(h, 1), held);
    expect(h.handle('history.purge', {'id': 1}), isFalse, reason: 'old Undo dismissal carries no operation ID');
    expect(h.handle('history.purgeDeleted', {'olderThanMs': 60000}), 0);
    clock = deadline.subtract(const Duration(milliseconds: 1));
    final restored = restore(h, 1) as Map;
    expect(restored['messages'], [msg(1)]);
    expect(restore(h, 1), restored, reason: 'repeating restore is safe');
    final next = delete(h, 1, generation: 'delete', operation: 'another');
    expect(next['expiresAt'], clock.add(const Duration(days: 90)).millisecondsSinceEpoch);
    expect(purge(h, 1), isFalse);
    clock = DateTime.fromMillisecondsSinceEpoch(next['expiresAt'] as int);
    expect(restore(h, 1, 'another'), isNull);
    expect(h.handle('history.purgeExpired', {}), 1);
    expect(h.handle('history.deleteAll', {}), 1);
    expect(sync(h)['conversations'], isEmpty);
  });

  test('stale writes and create replays cannot mutate a held, restored or purged chat', () {
    create(1);
    delete(h, 1);
    expect(() => create(1), stale());
    final changes = <String, Map<String, Object?>>{
      'history.update': {'fields': {'title': 'stale'}},
      'history.addMessage': {'message': msg(1)},
      'history.removeMessage': {'messageId': 1},
      'history.setNavigationActions': {'messageId': 1, 'actions': []},
    };
    for (final e in changes.entries) {
      expect(() => h.handle(e.key, {'id': 1, ...e.value}), stale());
    }
    expect(restore(h, 1), isNotNull);
    expect(create(1), isNull, reason: 'a create retry acknowledges the live row');
    expect(() => delete(h, 1), stale(), reason: 'replayed delete cannot start a second retention period');
    for (final e in changes.entries) {
      expect(() => h.handle(e.key, {'id': 1, ...e.value}), stale());
    }
    expect(h.handle('history.update', {'id': 1, 'generation': 'delete', 'fields': {'title': 'fresh'}}), isTrue);
    expect(h.handle('history.deleteAll', {'requestId': 'wipe'}), 1);
    expect(() => create(1), stale());
    expect(purge(h, 1), isTrue, reason: 'a permanently removed chat is already gone');
    create(2);
    final again = HistoryOps(Directory('${tmp.path}/history'), now: () => clock);
    expect(again.handle('history.deleteAll', {'requestId': 'wipe'}), 1);
    expect((sync(again)['conversations'] as List).single['id'], 2);
    expect(() => again.handle('history.create', {'conversation': {'id': 1}}), stale());
  });

  test('a live chat below the purge watermark accepts a create retry without changing it', () {
    create(1);
    create(2);
    delete(h, 2);
    purge(h, 2);
    final dir = Directory('${tmp.path}/history');
    final journal = File('${dir.path}/tombstones.json');
    final saved = jsonDecode(journal.readAsStringSync()) as Map;
    journal.writeAsStringSync(jsonEncode({...saved, 'forgottenThrough': 2}));
    final opened = HistoryOps(dir, now: () => clock);
    final before = sync(opened)['conversations'];
    expect(opened.handle('history.create', {'conversation': {'id': 1, 'title': 'Retry'}}), isNull);
    expect(sync(opened)['conversations'], before);
    expect(() => opened.handle('history.create', {'conversation': {'id': 2}}), stale());
  });

  test('a held-only wipe survives a restart and the host timer expires chats without sync', () async {
    create(1);
    delete(h, 1);
    final dir = Directory('${tmp.path}/history');
    var restarted = HistoryOps(dir, now: () => clock);
    expect(sync(restarted)['held'], hasLength(1));
    expect(restarted.handle('history.deleteAll', {'requestId': 'wipe'}), 1);
    expect(restore(restarted, 1), isNull);
    expect(sync(restarted)['held'], isEmpty);

    final removed = Completer<int>();
    restarted = HistoryOps(dir, now: () => clock, deleteFile: (f) {
      final journal = jsonDecode(File('${dir.path}/tombstones.json').readAsStringSync()) as Map;
      expect(journal['pendingUnlinks'], contains(2), reason: 'the tombstone is committed before unlink');
      f.deleteSync();
      removed.complete(2);
    });
    restarted.handle('history.create', {'conversation': {'id': 2}});
    final held = delete(restarted, 2);
    restarted.startExpiry(interval: const Duration(milliseconds: 10));
    addTearDown(restarted.stopExpiry);
    clock = DateTime.fromMillisecondsSinceEpoch(held['expiresAt'] as int);
    expect(await removed.future.timeout(const Duration(seconds: 5)), 2);
    expect(File('${dir.path}/c2.json').existsSync(), isFalse);
  });

  test('startup removes overdue and old undated chat files and keeps the rest', () {
    create(1);
    create(2);
    create(3);
    final dir = Directory('${tmp.path}/history');
    final oldFile = File('${dir.path}/c1.json');
    final old = jsonDecode(oldFile.readAsStringSync()) as Map;
    oldFile.writeAsStringSync(jsonEncode({...old, 'deleted': true, 'deletedAt': 10}));
    final held = delete(h, 2);
    clock = DateTime.fromMillisecondsSinceEpoch(held['expiresAt'] as int);
    final restarted = HistoryOps(dir, now: () => clock);
    expect(sync(restarted)['gone'], unorderedEquals([1, 2]));
    expect((sync(restarted)['conversations'] as List).single['id'], 3);
    expect(oldFile.existsSync(), isFalse);
    expect(File('${dir.path}/c2.json').existsSync(), isFalse);
  });

  test('navigation actions and action drafts', () {
    create(1);
    h.handle('history.addMessage', {'id': 1, 'message': msg(1, inTranscript: false)});
    h.handle('history.addMessage', {'id': 1, 'message': msg(2)});
    expect(h.handle('history.setNavigationActions', {'id': 1, 'messageId': 1, 'actions': [{'address': 'nav:x'}]}), isTrue);
    expect(h.handle('history.removeMessage', {'id': 1, 'messageId': 2}), isFalse, reason: 'the model saw it');
    expect(h.handle('history.removeMessage', {'id': 1, 'messageId': 1}), isTrue);
    expect((((sync(h)['conversations'] as List).single as Map)['messages'] as List).single['id'], 2);
  });

  group('a damaged store', () {
    late Directory hdir;
    late List<String> logs;
    setUp(() {
      hdir = Directory('${tmp.path}/history')..createSync(recursive: true);
      logs = [];
    });
    HistoryOps open() => HistoryOps(hdir, now: () => clock, log: logs.add);

    test('a file with no numeric rev, and a tombstone without one, are logged and skipped; the helper starts', () {
      File('${hdir.path}/c5.json').writeAsStringSync('{"id":5,"title":"no rev","messages":[]}');
      File('${hdir.path}/c6.json').writeAsStringSync('{"id":6,"rev":"x","messages":[]}');
      File('${hdir.path}/c7.json').writeAsStringSync('{"id":7,"rev":4,"title":"ok","messages":[]}');
      File('${hdir.path}/tombstones.json').writeAsStringSync('[{"id":9},{"id":8,"rev":6}]');
      final o = open();
      final s = sync(o);
      expect([for (final c in s['conversations'] as List) (c as Map)['id']], [7]);
      expect(s['gone'], [8]);
      expect(s['rev'], 6);
      expect(logs.where((l) => l.contains('c5.json')), hasLength(1));
      expect(logs.where((l) => l.contains('c6.json')), hasLength(1));
      expect(logs.where((l) => l.contains('tombstone')), hasLength(1));
    });

    test('a purged conversation whose file could not be deleted is deleted at the next start', () {
      final o = open();
      o.handle('history.create', {'conversation': {'id': 1, 'title': 'T'}});
      delete(o, 1);
      final file = File('${hdir.path}/c1.json');
      final copy = file.readAsStringSync();
      expect(purge(o, 1), isTrue);
      file.writeAsStringSync(copy); // as if the delete had failed
      final again = open();
      expect(file.existsSync(), isFalse, reason: 'the tombstone says it is purged');
      expect(sync(again)['conversations'], isEmpty);
      expect(sync(again)['gone'], [1]);
    });

    test('a failed delete in a purge is logged', () {
      final o = HistoryOps(hdir, now: () => clock, log: logs.add, deleteFile: (f) => throw const FileSystemException('locked'));
      o.handle('history.create', {'conversation': {'id': 2, 'title': 'T'}});
      delete(o, 2);
      final abandoned = File('${hdir.path}/.c2.json.cache-pending')..writeAsStringSync('abandoned copy');
      expect(purge(o, 2), isTrue);
      expect(logs.any((l) => l.contains('cannot delete c2.json')), isTrue);
      expect(restore(o, 2), isNull);
      expect(sync(o)['gone'], [2]);
      expect(File('${hdir.path}/c2.json').existsSync(), isTrue);
      expect(abandoned.existsSync(), isFalse);
      open();
      expect(File('${hdir.path}/c2.json').existsSync(), isFalse);
    });

    test('malformed tombstones rebuild live and held history and exclude pending purges', () {
      final o = HistoryOps(hdir, now: () => clock, log: logs.add, deleteFile: (_) => throw const FileSystemException('locked'));
      for (final id in [1, 2, 3]) {
        o.handle('history.create', {'conversation': {'id': id, 'title': 'Chat $id'}});
      }
      delete(o, 2);
      expect(o.handle('history.deleteAll', {'requestId': 'wipe-before-corruption'}), 3);
      for (final id in [4, 5, 6]) {
        o.handle('history.create', {'conversation': {'id': id, 'title': 'Chat $id'}});
      }
      final held = delete(o, 5);
      final legacy = File('${hdir.path}/c6.json');
      final legacyRow = jsonDecode(legacy.readAsStringSync()) as Map;
      legacy.writeAsStringSync(jsonEncode(legacyRow..['deletedAt'] = clock.millisecondsSinceEpoch));
      final previousRev = sync(o)['rev'] as int;
      final tombstones = File('${hdir.path}/tombstones.json')..writeAsStringSync('broken journal');
      final recovered = open();
      final snapshot = sync(recovered, previousRev);
      expect(snapshot['full'], isTrue);
      expect((snapshot['conversations'] as List).map((row) => row['id']), [4]);
      expect((snapshot['held'] as List).map((row) => row['id']).toSet(), {5, 6});
      expect((snapshot['held'] as List).singleWhere((row) => row['id'] == 5), held);
      expect([for (final id in [1, 2, 3]) File('${hdir.path}/c$id.json').existsSync()], [false, false, false]);
      expect(tombstones.existsSync(), isTrue);
      final bad = hdir.listSync().whereType<File>().singleWhere((file) => file.path.contains('tombstones.json.bad-'));
      expect(bad.readAsStringSync(), 'broken journal');
      expect(logs.any((line) => line.contains('moved malformed tombstones')), isTrue);
      expect(() => recovered.handle('history.create', {'conversation': {'id': 1}}), stale());
      expect(restore(recovered, 5), isNotNull);
    });

    test('retired IDs and bulk results retain only their newest bounded records', () {
      hdir.createSync(recursive: true);
      final journal = File('${hdir.path}/tombstones.json')..writeAsStringSync(jsonEncode({
        'recent': [], 'retired': List.generate(8100, (i) => i + 1),
        'floor': 10, 'pendingUnlinks': [],
        'bulkResults': {for (var i = 0; i < 300; i++) 'history.deleteAll:wipe-$i': i},
      }));
      final o = open();
      o.handle('history.create', {'conversation': {'id': 9000}});
      expect(o.handle('history.deleteAll', {'requestId': 'wipe-299'}), 299);
      expect((sync(o)['conversations'] as List).single['id'], 9000);
      expect(o.handle('history.purgeAll', {'requestId': 'latest'}), 0);
      final bounded = jsonDecode(journal.readAsStringSync()) as Map;
      expect(bounded['retired'], hasLength(8000));
      expect((bounded['retired'] as List).first, 101);
      expect(bounded['bulkResults'], hasLength(256));
      expect((bounded['bulkResults'] as Map).keys, contains('history.purgeAll:latest'));
      expect((bounded['bulkResults'] as Map).keys, isNot(contains('history.deleteAll:wipe-0')));
      expect(() => open().handle('history.create', {'conversation': {'id': 100}}), stale());
      journal.writeAsStringSync('broken journal');
      final recovered = open();
      expect(() => recovered.handle('history.create', {'conversation': {'id': 8100}}), stale());
      recovered.handle('history.create', {'conversation': {'id': 9001}});
      expect((sync(recovered)['conversations'] as List).map((c) => c['id']).toSet(), {9000, 9001});
    });

    test('opening a valid journal replaces an uncommitted pending purge before quarantine', () {
      final o = open();
      o.handle('history.create', {'conversation': {'id': 1}});
      o.handle('history.create', {'conversation': {'id': 2}});
      delete(o, 1);
      purge(o, 1);
      final pending = File('${hdir.path}/pending-purges.json')..writeAsStringSync('[2]');
      expect((sync(open())['conversations'] as List).single['id'], 2);
      expect(jsonDecode(pending.readAsStringSync()), isEmpty);
      File('${hdir.path}/tombstones.json').writeAsStringSync('broken journal');
      expect((sync(open())['conversations'] as List).single['id'], 2);
    });

    test('a failed tombstone commit leaves both live and retained content intact', () {
      final o = open();
      o.handle('history.create', {'conversation': {'id': 1}});
      o.handle('history.create', {'conversation': {'id': 2}});
      delete(o, 2);
      final blocker = Directory('${hdir.path}/tombstones.json')..createSync();
      expect(() => o.handle('history.deleteAll', {'requestId': 'wipe'}), throwsA(isA<Exception>()));
      expect((sync(o)['conversations'] as List).single['id'], 1);
      expect((sync(o)['held'] as List).single['id'], 2);
      expect(File('${hdir.path}/c1.json').existsSync(), isTrue);
      expect(File('${hdir.path}/c2.json').existsSync(), isTrue);
      blocker.deleteSync();
      expect(o.handle('history.deleteAll', {'requestId': 'wipe'}), 2);
    });

    test('a tab beyond 2,000 tombstones receives a full snapshot and pending unlink survives eviction', () {
      void cannotUnlink(File f) {
        if (f.path.endsWith('/c1.json')) throw const FileSystemException('locked');
        f.deleteSync();
      }
      var o = HistoryOps(hdir, now: () => clock, log: logs.add, deleteFile: cannotUnlink);
      o.handle('history.create', {'conversation': {'id': 1}});
      final staleRev = sync(o)['rev'] as int;
      delete(o, 1);
      purge(o, 1);
      for (var id = 2; id <= 2002; id++) {
        File('${hdir.path}/c$id.json').writeAsStringSync(jsonEncode({
          'id': id, 'rev': 4, 'title': 'Chat', 'messages': [], 'deleted': id < 2002,
          'deletedAt': 10, 'expiresAt': clock.millisecondsSinceEpoch + 1000, 'deletionId': 'd$id', 'heldBytes': 32,
        }));
      }
      o = HistoryOps(hdir, now: () => clock, log: logs.add, deleteFile: cannotUnlink);
      expect(o.handle('history.purgeAll', {}), 2000);
      final old = sync(o, staleRev);
      expect(old['full'], isTrue);
      expect(old['gone'], hasLength(2000));
      expect(old['gone'], isNot(contains(1)));
      expect((old['conversations'] as List).single['id'], 2002);
      expect(File('${hdir.path}/c1.json').existsSync(), isTrue);
      expect(() => o.handle('history.create', {'conversation': {'id': 1}}), stale());
      final restarted = open();
      expect(sync(restarted, staleRev)['full'], isTrue);
      expect(File('${hdir.path}/c1.json').existsSync(), isFalse);
      expect(() => restarted.handle('history.create', {'conversation': {'id': 1}}), stale());
    });
  });

  test('history.update and history.addMessage refuse fields of the wrong type with bad_args, and store nothing', () {
    create(1);
    String code(void Function() f) {
      try {
        f();
      } on Exception catch (e) {
        return (e as dynamic).code as String;
      }
      return 'none';
    }

    for (final f in [
      {'title': 5}, {'updated': 'x'}, {'deleted': 'yes'}, {'pinned': 1}, {'model': []}, {'numbering': 3}, {'titleSource': {}},
    ]) {
      expect(code(() => h.handle('history.update', {'id': 1, 'fields': f})), 'bad_args', reason: '$f');
    }
    expect(code(() => h.handle('history.update', {'id': 1, 'fields': {'title': 'ok', 'pinned': 'x'}})), 'bad_args');
    expect(((sync(h)['conversations'] as List).single as Map)['title'], 'T', reason: 'a refused update changes nothing');
    final bad = [
      {...msg(1), 'role': 3}, {...msg(2), 'content': null}, {...msg(3), 'message': 'x'}, {...msg(4), 'citations': 'x'},
      {...msg(5), 'created': 'x'}, {...msg(6), 'inTranscript': 'x'}, {...msg(7), 'navigationActions': {}},
    ];
    for (final m in bad) {
      expect(code(() => h.handle('history.addMessage', {'id': 1, 'message': m})), 'bad_args', reason: '$m');
    }
    expect(((sync(h)['conversations'] as List).single as Map)['messages'], isEmpty);
    expect(h.handle('history.addMessage', {'id': 1, 'message': msg(8)}), isTrue);
  });
}
