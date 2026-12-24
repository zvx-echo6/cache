// The helper fixture and the Flutter tests must load the same Dart libraries.
// ignore_for_file: avoid_relative_lib_imports

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../lib/notebook/notebook_model.dart';
import '../lib/notebook/notebook_store.dart';
import '../lib/notebook/sync/group_notebook_state.dart';
import 'support/group_notebook_fixture.dart';

void main() {
  late Directory root;
  late GroupNotebookNetwork network;
  late GroupNotebookDevice a, b;

  setUp(() {
    root = Directory.systemTemp.createTempSync('cache-group-notebooks');
    network = GroupNotebookNetwork();
    a = GroupNotebookDevice(root, 'a', network);
    b = GroupNotebookDevice(root, 'b', network);
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('same-title, case and folder collisions stay distinct, with empty definitions and portable renames', () async {
    final camp = a.book('Camp');
    final caseCamp = b.book('camp');
    final slash = a.book('Trip / Day');
    final backslash = b.book(r'Trip \ Day');
    a.entry(camp, 'A’s camp');
    b.entry(caseCamp, 'B’s camp');
    await a.pass();
    await b.pass();
    await a.pass();
    expect(a.books.length, 4);
    expect(b.books.length, 4);
    final arrived = b.entries.values.singleWhere((e) => e['title'] == 'A’s camp');
    final arrivedId = arrived['notebook_id'] as String;
    expect(b.books[arrivedId]!['def']['name'], startsWith('Camp ('));
    expect(b.books[caseCamp.id]!['def']['name'], 'camp');
    expect(a.entries.values.where((e) => e['notebook_id'] == slash.id), isEmpty);
    expect(b.entries.values.where((e) => e['notebook_id'] == backslash.id), isEmpty);
    final echoed = network.offers['b']![a.uuid(camp.id)]!;
    expect((jsonDecode(echoed['body'] as String) as Map)['definition']['data']['def']['name'], 'Camp');
    a.advance();
    a.rename(camp, 'Camp Ridge');
    await a.pass();
    await b.pass();
    expect(b.books[arrivedId]!['def']['name'], 'Camp Ridge');
    expect(b.books[caseCamp.id]!['def']['name'], 'camp');
    expect(b.entries[arrived['id']]!['notebook_id'], arrivedId);
  });

  test('renaming an empty notebook reaches the other device without any entry', () async {
    final quiet = a.book('Quiet');
    await a.pass();
    await b.pass();
    await a.pass();
    final arrivedId = b.books.keys.singleWhere((id) => b.books[id]!['def']['name'] == 'Quiet');
    expect(b.entries, isEmpty);
    a.advance();
    a.rename(quiet, 'Quiet Ridge');
    await a.pass();
    await b.pass();
    expect(b.books[arrivedId]!['def']['name'], 'Quiet Ridge');
    expect(b.entries, isEmpty);
    // The later name wins when the other device renames it back.
    b.advance(1000);
    b.rename(Notebook.fromJson(b.books[arrivedId]!), 'Quiet Valley');
    await b.pass();
    await a.pass();
    expect(a.books[quiet.id]!['def']['name'], 'Quiet Valley');
  });

  test('different local IDs reconcile only through prior linked entries and retain UUID aliases', () async {
    final left = a.book('Camp');
    final right = b.book('Old camp title');
    final empty = b.book('Camp');
    a.entry(left, 'left', id: 'prior-linked-entry');
    b.entry(right, 'right', id: 'prior-linked-entry');
    a.legacyAssociation([left], {'prior-linked-entry': 'Camp'});
    b.legacyAssociation([right], {'prior-linked-entry': 'Old camp title'});
    await a.pass();
    await b.pass();
    await a.pass();
    final state = b.state;
    await state.load();
    final binding = state.circles['family']!.books[right.id]!;
    expect(binding.aliases, {a.uuid(left.id), b.uuid(right.id)});
    expect(binding.uuid, (binding.aliases.toList()..sort()).first);
    expect(b.entries['prior-linked-entry']!['notebook_id'], right.id);
    expect(b.books.keys, {right.id, empty.id});
  });

  test('ambiguous association and a legacy name-only delete are held in the migration checkpoint', () async {
    final source = a.book('Camp');
    final first = b.book('First');
    final second = b.book('Second');
    a.entry(source, 'one', id: 'shared-one');
    a.entry(source, 'two', id: 'shared-two');
    b.entry(first, 'one', id: 'shared-one');
    b.entry(second, 'two', id: 'shared-two');
    a.legacyAssociation([source], {'shared-one': 'Camp', 'shared-two': 'Camp'});
    b.legacyAssociation([first, second], {'shared-one': 'First', 'shared-two': 'Second'});
    final markers = Directory('${b.linked.path}/_deleted')..createSync();
    File('${markers.path}/notebook-old.json').writeAsStringSync('{"name":"First","at":1797527000000}');
    await a.pass();
    await b.pass();
    final resumed = b.state;
    await resumed.load();
    expect(resumed.legacyDeletes, {'notebook-old.json': null});
    expect(resumed.circles['family']!.conflicts, contains('association:${a.uuid(source.id)}'));
    expect(b.books.keys, {first.id, second.id});
    expect(b.held, isEmpty);
    expect(b.hardDeletes, isEmpty);
  });

  test('drafts and private books are off, and field photos require a visible owned reference', () async {
    final public = a.book(
      'Public',
      fields: const [LogField(fid: 'f1', label: 'Field photo', type: FieldType.photo)],
    );
    final private = a.book('Private', private: true);
    await a.photo('shared-photo', [1, 3, 5]);
    await a.photo('private-photo', [2, 4, 6]);
    a.entry(
      public,
      'field',
      values: {
        'f1': ['shared-photo'],
      },
    );
    a.entry(public, 'draft', draft: true);
    a.entry(public, 'false-ref', photos: ['private-photo']);
    a.entry(public, 'private entry in a public book', private: true);
    a.entry(private, 'private', photos: ['private-photo']);
    await a.pass();
    await b.pass();
    expect(b.entries.values.map((e) => e['title']), ['field']);
    final field = (b.entries.values.single['values'] as Map)['f1'] as List;
    expect(await b.store.photoBytes(field.single as String), [1, 3, 5]);
    expect(field.single, isNot('shared-photo'));
    a.select({a.uuid(private.id): true, a.uuid(public.id): true});
    await a.pass();
    await b.pass();
    expect(b.books.values.any((n) => n['private'] == true), isFalse);
    expect(b.entries.values.map((e) => e['title']), ['field']);
    b.select({a.uuid(private.id): true, a.uuid(public.id): true});
    await b.pass();
    expect(
      b.entries.values.map((e) => e['title']),
      containsAll(['field', 'private', 'private entry in a public book']),
    );
    expect(b.entries.values.map((e) => e['title']), isNot(contains('false-ref')));
  });

  test('group entry and notebook deletions are held with attribution and new notebooks get new identities', () async {
    final camp = a.book('Camp');
    final first = a.entry(camp, 'first');
    final second = a.entry(camp, 'second');
    await a.pass();
    await b.pass();
    final before = b.books.keys.single;
    a.advance(500);
    a.entries.remove(first.id);
    await a.pass();
    b.recoveryAvailable = false;
    await b.pass();
    expect(b.entries.containsKey(first.id), isTrue);
    expect(b.held, isEmpty);
    b.recoveryAvailable = true;
    await b.pass();
    expect(b.entries.containsKey(first.id), isFalse);
    expect(b.held.single.kind, IncomingNotebookDeleteKind.entry);
    expect(b.held.single.attribution.toJson(), {
      'type': 'group',
      'member_id': 'a',
      'member_name': 'A',
      'group_id': 'family',
      'group_name': 'Family',
    });
    expect(b.held.single.expectedEntries.keys, [first.id]);
    a.advance(500);
    a.entries.remove(second.id);
    a.books.remove(camp.id);
    final replacement = a.book('Camp');
    await a.pass();
    await b.pass();
    expect(b.held.last.kind, IncomingNotebookDeleteKind.notebook);
    expect(b.held.last.id, before);
    expect(b.held.last.expectedEntries.keys, [second.id]);
    expect(b.books.keys, isNot(contains(before)));
    expect(b.books.values.single['def']['name'], startsWith('Camp'));
    expect(a.uuid(replacement.id), isNot(a.uuid(camp.id)));
    const activity = 'A deleted held fixture in Family · Restore it from Recently deleted';
    expect(b.activities, [(activity, 'notebook:held-1'), (activity, 'notebook:held-2')]);
    expect(b.logs.where((line) => line.startsWith('delete held: key=linked:held-')).length, 2);
    expect(b.hardDeletes, isEmpty);
  });

  test('a public choice for a book from another group keeps private entries off', () async {
    final book = a.book('From another group');
    a.books[book.id]!['group_origin'] = 'other-group';
    final uuid = a.uuid(book.id);
    a.identities[book.id] = {'local_id': book.id, 'sync_id': uuid, 'origin_group': 'other-group'};
    final visible = a.entry(book, 'visible');
    a.entries[visible.id]!['group_origin'] = 'other-group';
    a.entry(book, 'private', private: true);
    await a.pass();
    expect(network.offers['a'], isEmpty);
    a.select({}, public: {uuid});
    await a.pass();
    final offers = network.offers['a']!;
    expect(offers.keys, [uuid]);
    final body = notebookJson(jsonDecode(offers[uuid]!['body'] as String));
    expect(notebookJson(body['entries']).keys, [visible.id]);
  });

  test('missing package media completes with the notebook and cannot borrow a local private photo', () async {
    final public = a.book('Camp');
    final private = b.book('Private archive', private: true);
    await a.photo('authored', [10, 20, 30]);
    await b.photo('private-copy', [10, 20, 30]);
    a.entry(public, 'arrives with media', photos: ['authored']);
    final unrelated = b.entry(private, 'stays private', photos: ['private-copy']);
    await a.pass();
    final package = network.offers['a']![a.uuid(public.id)]!;
    final media = package['media'];
    package['media'] = <String, String>{};
    await b.pass();
    expect(b.books.keys, [private.id]);
    expect(b.entries.keys, [unrelated.id]);
    package['media'] = media;
    b.photoWritesAvailable = false;
    await b.pass();
    expect(b.entries.keys, [unrelated.id]);
    b.photoWritesAvailable = true;
    await b.pass();
    final photo =
        (b.entries.values.singleWhere((e) => e['title'] == 'arrives with media')['photos'] as List).single['id']
            as String;
    expect(photo, isNot('private-copy'));
    expect(await b.store.photoBytes(photo), [10, 20, 30]);
    expect(await b.store.photoBytes('private-copy'), [10, 20, 30]);
  });

  // Native authorization is exercised by
  // cache_sync/tests/rns_two_devices.rs::notebook_packages_are_complete_signed_and_checked_against_current_group_policy.
  test('conversion honors simulated receipt refusal and rejects unshared and switched-off deletes', () async {
    final camp = a.book('Camp');
    final entry = a.entry(camp, 'original');
    await a.pass();
    await b.pass();
    final uuid = a.uuid(camp.id);
    final old = network.offers['a']![uuid]!;
    final fake = <String, dynamic>{
      ...old,
      'id': 'unverified-receipt',
      'author': 'not-member',
      'body': jsonEncode({
        ...(jsonDecode(old['body'] as String) as Map),
        'definition': {'at': a.clock + 1000, 'deleted': true},
      }),
    };
    network.syntheticInbox.add(fake);
    await b.pass();
    expect(b.held, isEmpty);
    network.syntheticInbox.clear();

    const unrelatedUuid = '315f0903-10d6-4caa-9a36-d9224fe9933b';
    network.offers['a']![unrelatedUuid] = {
      ...old,
      'uuid': unrelatedUuid,
      'id': 'unrelated-current-publication',
      'body': jsonEncode({
        ...(jsonDecode(fake['body'] as String) as Map),
        'uuid': unrelatedUuid,
        'aliases': [uuid, unrelatedUuid],
      }),
    };
    await b.pass();
    expect(b.held, isEmpty);
    network.offers['a']!.remove(unrelatedUuid);

    b.select({uuid: false});
    a.advance(1000);
    a.entries.remove(entry.id);
    a.books.remove(camp.id);
    await a.pass();
    final marker = network.offers['a']![uuid]!;
    network.syntheticInbox.add(marker);
    await b.pass();
    expect(b.held, isEmpty);
    expect(b.entries.values.single['title'], 'original');
    b.select({});
    network.offers['a']!.remove(uuid);
    await b.pass();
    expect(b.held, isEmpty);
    expect(b.books, hasLength(1));
    expect(b.hardDeletes, isEmpty);
  });

  test('an edit made after receiving a fast clock wins on both members', () async {
    final book = a.book('Camp');
    final entry = a.entry(book, 'original');
    await a.pass();
    await b.pass();
    b.advance(const Duration(minutes: 5).inMilliseconds);
    b.entry(Notebook.fromJson(b.books.values.single), 'fast clock', id: entry.id);
    await b.pass();
    await a.pass();
    expect(a.entries[entry.id]!['title'], 'fast clock');

    a.advance();
    a.entry(book, 'made later', id: entry.id);
    await a.pass();
    await b.pass();
    await a.pass();
    expect(a.entries[entry.id]!['title'], 'made later');
    expect(b.entries[entry.id]!['title'], 'made later');
  });

  test('a far-future group edit is refused', () async {
    final book = a.book('Camp');
    final entry = a.entry(book, 'original');
    await a.pass();
    await b.pass();
    b.advance(const Duration(days: 2).inMilliseconds);
    b.entry(Notebook.fromJson(b.books.values.single), 'far future', id: entry.id);
    await b.pass();
    await a.pass();
    expect(a.entries[entry.id]!['title'], 'original');
  });

  for (final otherCircle in [false, true]) {
    test(
      'a member follows a canonical alias ${otherCircle ? 'learned in another circle' : 'after legacy reconciliation'}',
      () async {
        final p3 = GroupNotebookDevice(root, 'p3', network);
        final original = a.book('Camp');
        final x = a.uuid(original.id);
        final priorId = List.generate(100, (i) => 'older-$i').firstWhere((id) => b.uuid(id).compareTo(x) < 0);
        final prior = b.book('Camp', id: priorId);
        final y = b.uuid(prior.id);
        final entry = a.entry(original, 'original', id: 'shared-note');
        b.entry(prior, 'older linked copy', id: entry.id);
        a.legacyAssociation([original], {entry.id: 'Camp'});
        b.legacyAssociation([prior], {entry.id: 'Camp'});
        if (otherCircle) b.select({}, enabled: false);
        await a.pass();
        await p3.pass();
        final p3Book = p3.books.keys.single;

        if (otherCircle) {
          final extra = GroupNotebookNetwork();
          final aExtra = GroupNotebookExchange('a', extra, group: 'another-circle');
          final bExtra = GroupNotebookExchange('b', extra, group: 'another-circle');
          await a.pass(transport: aExtra);
          await b.pass(transport: bExtra);
          await a.pass(transport: aExtra);
        } else {
          await b.pass();
          await a.pass();
        }
        a.advance(1000);
        a.entry(original, 'after alias', id: entry.id);
        await a.pass();
        expect(network.offers['a']!.keys, contains(y));
        expect(network.offers['a']!.keys, isNot(contains(x)));
        final p3State = p3.state;
        await p3.pass();
        await p3State.load();
        expect(p3.books.keys, [p3Book]);
        expect(p3.entries.values.single['title'], 'after alias');
        expect(p3State.circles['family']!.books[p3Book]!.aliases, {x, y});
        expect(p3State.circles['family']!.conflicts, isEmpty);
      },
    );
  }

  test('a new member receives the departed author’s edit with its original stamp', () async {
    final book = a.book(
      'Camp',
      fields: const [LogField(fid: 'f1', label: 'Field image', type: FieldType.photo)],
    );
    final entry = a.entry(book, 'original');
    await a.pass();
    await b.pass();
    b.advance(1000);
    await b.photo('relay-image', [1, 4, 7]);
    b.entry(
      Notebook.fromJson(b.books.values.single),
      'B’s version',
      id: entry.id,
      values: {
        'f1': ['relay-image'],
      },
    );
    await b.pass();
    await a.pass();
    final seen = a.state;
    await seen.load();
    final stamp = seen.circles['family']!.books[book.id]!.entries[entry.id]!.stamp!;
    expect(stamp.author, 'b');
    network.members.remove('b');
    await a.pass();
    final d = GroupNotebookDevice(root, 'd', network);
    await d.pass();
    expect(d.entries[entry.id]?['title'], 'B’s version');
    final photo = (d.entries[entry.id]!['values']['f1'] as List).single as String;
    expect(await d.store.photoBytes(photo), [1, 4, 7]);
    final joined = d.state;
    await joined.load();
    expect(joined.circles['family']!.books.values.single.entries[entry.id]!.stamp!.toJson(), stamp.toJson());
  });

  test('a current publisher cannot alter another author’s entry stamp', () async {
    final book = a.book('Camp');
    final entry = a.entry(book, 'original');
    await a.pass();
    await b.pass();
    b.advance(1000);
    b.entry(Notebook.fromJson(b.books.values.single), 'B’s edit', id: entry.id);
    await b.pass();
    await a.pass();
    final d = GroupNotebookDevice(root, 'd', network);
    await d.pass();
    expect(d.entries[entry.id]?['title'], 'B’s edit');
    final uuid = a.uuid(book.id);
    final aOffer = network.offers['a']![uuid]!;
    final bBody = notebookJson(jsonDecode(network.offers['b']![uuid]!['body'] as String));
    final row = notebookJson(bBody['entries'][entry.id]);
    final forged = {
      ...row,
      'author': 'b',
      'at': b.clock + 1000,
      'data': {...notebookJson(row['data']), 'title': 'forged'},
    };
    aOffer['body'] = jsonEncode({
      ...notebookJson(jsonDecode(aOffer['body'] as String)),
      'entries': {entry.id: forged},
    });
    await d.pass();
    expect(d.entries[entry.id]?['title'], 'B’s edit');
  });

  test('a signed delete reaches one member before its author leaves and another after', () async {
    final book = a.book('Camp');
    final entry = a.entry(book, 'original');
    final uuid = a.uuid(book.id);
    final d = GroupNotebookDevice(root, 'd', network);
    final early = GroupNotebookDevice(root, 'early', network);
    await a.pass();
    await b.pass();
    await d.pass();
    await early.pass();
    expect(d.entries[entry.id]?['title'], 'original');
    b.advance(1000);
    b.entries.remove(entry.id);
    await b.pass();
    await a.pass();
    expect(a.held.single.attribution.memberId, 'b');
    await early.pass();
    expect(early.entries[entry.id], isNull);
    expect(early.held.single.attribution.memberId, 'b');

    network.members.remove('b');
    await a.pass();
    final relay = notebookJson(jsonDecode(network.offers['a']![uuid]!['body'] as String));
    final marker = optionalNotebookJson(relay['entries'][entry.id]);
    expect(marker?['deleted'], isTrue);
    expect(marker?['author'], 'b');
    network.offers['b']!.clear();
    await d.pass();
    expect(d.entries[entry.id], isNull);
    expect(d.held.single.attribution.memberId, 'b');
    await d.pass();
    expect(d.held, hasLength(1));
  });

  test('a clock rollback keeps a relayed tombstone publishable with its signed bytes', () async {
    final book = a.book('Camp');
    final entry = a.entry(book, 'original');
    final uuid = a.uuid(book.id);
    await a.pass();
    await b.pass();
    b.advance(1000);
    b.entries.remove(entry.id);
    await b.pass();
    await a.pass();
    final wire = notebookJson(jsonDecode(network.offers['a']![uuid]!['body'] as String))['entries'][entry.id];
    expect(wire, containsPair('deleted', true));

    a.advance(-const Duration(days: 2).inMilliseconds);
    await a.pass();
    final state = a.state;
    await state.load();
    final version = state.circles['family']!.books[book.id]!.entries[entry.id]!;
    final offer = notebookJson(jsonDecode(network.offers['a']![uuid]!['body'] as String));
    expect(version.deleted, isTrue);
    expect(version.stamp?.at, a.clock + const Duration(hours: 24).inMilliseconds);
    expect(version.tombstone, wire);
    expect(offer['entries'][entry.id], wire);
    expect(a.entries[entry.id], isNull);
  });

  test('version 1 is refused and an applied version 2 row is relayed unchanged', () async {
    final book = a.book('Camp');
    final entry = a.entry(book, 'original');
    await a.pass();
    final offer = network.offers['a']![a.uuid(book.id)]!;
    final current = offer['body'] as String;
    final body = notebookJson(jsonDecode(current));
    final row = notebookJson(body['entries'][entry.id]);
    offer['body'] = jsonEncode({...body, 'version': 1});
    await b.pass();
    expect(b.books, isEmpty);
    expect(b.entries, isEmpty);

    offer['body'] = current;
    await b.pass();
    expect(b.entries[entry.id]?['title'], 'original');
    final relay = network.offers['b']![a.uuid(book.id)]!;
    expect(relay['author'], 'b');
    expect(notebookJson(jsonDecode(relay['body'] as String))['entries'][entry.id], row);
  });

  test('an unrelated switch change preserves an unpublished local deletion', () async {
    final book = a.book('Camp');
    final other = a.book('Other');
    final entry = a.entry(book, 'original');
    await a.pass();
    await b.pass();
    a.advance(1000);
    a.entries.remove(entry.id);
    a.select({a.uuid(other.id): false});
    await a.pass();
    await b.pass();
    expect(b.entries[entry.id], isNull);
    expect(b.held.single.id, entry.id);
  });

  test('one failed entry write does not stop the rest of its package', () async {
    final book = a.book('Camp');
    final blocked = a.entry(book, 'first');
    final good = a.entry(book, 'second');
    b.failIncoming.add(blocked.id);
    await a.pass();
    await b.pass();
    expect(b.entries[blocked.id], isNull);
    expect(b.entries[good.id]?['title'], 'second');
  });

  test('a failed incoming hold does not author a later local delete', () async {
    final book = a.book('Camp');
    final entry = a.entry(book, 'original');
    final uuid = a.uuid(book.id);
    await a.pass();
    await b.pass();
    b.failHold = true;
    a.advance(1000);
    a.entries.remove(entry.id);
    await a.pass();
    await b.pass();
    expect(b.entries[entry.id], isNotNull);
    final state = b.state;
    await state.load();
    final pending = state.circles['family']!.books.values.single.entries[entry.id]!.holding;

    b.advance(5000);
    b.entries.remove(entry.id);
    await b.pass();
    final offer = notebookJson(jsonDecode(network.offers['b']![uuid]!['body'] as String));
    final marker = optionalNotebookJson(offer['entries'][entry.id]);
    expect(marker?['deleted'], isTrue);
    expect(marker?['at'], b.clock);
    expect(pending, isNull);
    final deleted = b.state;
    await deleted.load();
    expect(deleted.circles['family']!.books.values.single.entries[entry.id]!.stamp!.author, 'b');
  });

  test('a late newer edit survives a delete and reaches the other member', () async {
    final camp = a.book('Camp');
    final original = a.entry(camp, 'original');
    await a.pass();
    await b.pass();
    final bBook = Notebook.fromJson(b.books.values.single);
    a.advance(100);
    a.entries.remove(original.id);
    await a.pass();
    b.advance(200);
    b.entry(bBook, 'late edit', id: original.id);
    await b.pass();
    await a.pass();
    expect(a.entries[original.id]!['title'], 'late edit');
    expect(b.entries[original.id]!['title'], 'late edit');
    expect(b.held, isEmpty);
  });

  test('entry IDs are scoped to notebooks even when the original is held', () async {
    final camp = a.book('Camp');
    final original = a.entry(camp, 'Camp record', id: 'same-entry');
    await a.pass();
    await b.pass();
    a.advance(1000);
    a.entries.remove(original.id);
    await a.pass();
    await b.pass();
    expect(b.held.single.id, 'same-entry');

    final c = GroupNotebookDevice(root, 'c', network);
    final trail = c.book('Trail');
    c.entry(trail, 'Trail record', id: 'same-entry');
    await c.pass();
    await b.pass();
    final imported = b.entries.values.single;
    expect(imported['id'], isNot(original.id));
    expect(imported['title'], 'Trail record');
    final state = b.state;
    await state.load();
    final book = state.circles['family']!.books[imported['notebook_id']]!;
    expect(book.entries['same-entry']!.local, imported['id']);
  });

  test('saved Places merges both ways and holds entry deletes while ordinary Places stays distinct', () async {
    final ordinary = a.book('Places', places: true);
    final first = Notebook.fromJson(a.db('saved_places', {}));
    final second = Notebook.fromJson(b.db('saved_places', {}));
    const point = NbPlace(lat: 43, lon: -116, key: 'local-only');
    final left = a.entry(first, 'Lake', place: point);
    final right = b.entry(second, 'Trail', place: point);
    a.entry(ordinary, 'ordinary entry', place: point);
    await a.pass();
    await b.pass();
    await a.pass();
    expect(a.entries[right.id]!['notebook_id'], first.id);
    expect(b.entries[left.id]!['notebook_id'], second.id);
    expect(b.entries.values.singleWhere((e) => e['title'] == 'ordinary entry')['notebook_id'], isNot(second.id));
    b.advance(500);
    b.entry(second, 'Lake edit', id: left.id, place: const NbPlace(lat: 44, lon: -115));
    await b.pass();
    await a.pass();
    expect(a.entries[left.id]!['title'], 'Lake edit');
    b.advance(500);
    b.entries.remove(left.id);
    await b.pass();
    await a.pass();
    expect(a.held.single.kind, IncomingNotebookDeleteKind.entry);
    expect(a.held.single.attribution.memberId, 'b');
    expect(a.books[first.id]!['saved_places'], true);
    expect(a.entries[right.id]!['notebook_id'], first.id);
  });

  test('switch-off, leave and removal retain local notebooks through another pass', () async {
    final camp = a.book('Camp');
    final entry = a.entry(camp, 'original');
    await a.pass();
    await b.pass();
    final localId = b.books.keys.single;
    b.select({}, enabled: false);
    a.advance(100);
    a.entry(camp, 'later', id: entry.id);
    await a.pass();
    await b.pass();
    expect(b.entries[entry.id]!['title'], 'original');
    b.select({});
    network.members.remove('b');
    await b.pass();
    expect(b.books.keys, [localId]);
    expect(b.entries[entry.id]!['title'], 'original');
    expect(b.held, isEmpty);
    expect(b.hardDeletes, isEmpty);
  });
}
