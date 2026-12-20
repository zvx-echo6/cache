// The headless helper runs this fixture without the Flutter package.
// ignore_for_file: avoid_relative_lib_imports

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../../packages/cache_search/lib/src/errors.dart';
import '../../../server/helper/bin/core_notebook_store.dart';
import '../../lib/notebook/notebook_model.dart';
import '../../lib/notebook/notebook_store.dart';
import '../../lib/notebook/sync/group_notebook_state.dart';
import '../../lib/notebook/sync/group_notebook_sync.dart';

class GroupNotebookNetwork {
  final members = <String>{};
  final offers = <String, Map<String, NotebookJson>>{};
  final syntheticInbox = <NotebookJson>[];
  final signatures = <String, String>{};
  final rosters = <String, Set<String>>{};
  int next = 0;
}

class GroupNotebookDevice extends GroupNotebookExchange {
  GroupNotebookDevice(Directory root, super.author, super.network)
    : support = Directory('${root.path}/$author')..createSync(),
      clock = DateTime.utc(2026, 12, 17, 17).millisecondsSinceEpoch {
    store = CoreNotebookStore(call: db, mediaDir: Directory('${support.path}/media'));
  }

  final Directory support;
  late final CoreNotebookStore store;
  final books = <String, NotebookJson>{};
  final entries = <String, NotebookJson>{};
  final identities = <String, NotebookJson>{};
  final applied = <(String, String), NotebookJson>{};
  final held =
      <
        ({
          String id,
          IncomingNotebookDeleteKind kind,
          GroupDeleteAttribution attribution,
          Map<String, int> expectedEntries,
        })
      >[];
  final hardDeletes = <String>[];
  final activities = <(String, String)>[];
  final logs = <String>[];
  int clock, next = 0;
  bool recoveryAvailable = true;
  bool photoWritesAvailable = true;
  bool failHold = false;
  final failIncoming = <String>{};

  Directory get syncDir => Directory('${support.path}/notebook-sync')..createSync(recursive: true);
  Directory get linked => Directory('${support.path}/notebook-share')..createSync(recursive: true);
  GroupNotebookState get state => GroupNotebookState(File('${syncDir.path}/group-v1.json'));
  String uuid(String id) => groupDerivedUuid('fixture-identity', [author, id]);

  void advance([int ms = 100]) => clock += ms;
  Future<void> pass({GroupNotebookExchange? transport}) => GroupNotebookSync(
    notebooks: store,
    core: store.groupSyncCall,
    exchange: transport?.exchange ?? exchange,
    directory: syncDir,
    linkedFolder: linked,
    storePhoto: (id, bytes) async {
      if (photoWritesAvailable) await store.storePhoto(id, bytes);
    },
    holdDelete: recoveryAvailable ? hold : null,
    activity: (text, key) => activities.add((text, key)),
    log: logs.add,
    clock: () => DateTime.fromMillisecondsSinceEpoch(clock, isUtc: true),
  ).run();

  Notebook book(
    String name, {
    bool private = false,
    bool places = false,
    List<LogField> fields = const [],
    String? id,
  }) {
    return Notebook.fromJson(
      db('notebook_save', {
        'id': id,
        'template': places ? 'places' : 'log',
        'private': private,
        'def': NotebookDef(name: name, fields: fields).toJson(),
      }),
    );
  }

  Notebook rename(Notebook book, String name) =>
      Notebook.fromJson(db('notebook_save', {'id': book.id, 'def': book.def.copyWith(name: name).toJson()}));

  NbEntry entry(
    Notebook book,
    String title, {
    String? id,
    bool draft = false,
    bool private = false,
    List<String> photos = const [],
    Map<String, Object?> values = const {},
    NbPlace? place,
  }) {
    return NbEntry.fromJson(
      db('entry_save', {
        'id': id,
        'notebook_id': book.id,
        'occurred_at': '2026-12-17T10:00:00-07:00',
        'title': title,
        'draft': draft,
        'private': private,
        'photos': [
          for (final id in photos) {'id': id},
        ],
        'values': values,
        'place': place?.toJson(),
      }),
    );
  }

  Future<void> photo(String id, List<int> bytes) => store.storePhoto(id, Uint8List.fromList(bytes));

  void legacyAssociation(Iterable<Notebook> books, Map<String, String> entryFolders) {
    final definitions = Directory('${linked.path}/.cache')..createSync();
    File('${definitions.path}/notebooks.json').writeAsStringSync(
      jsonEncode({
        'notebooks': [
          for (final b in books) {'id': b.id, 'def': b.def.toJson()},
        ],
      }),
    );
    File('${syncDir.path}/share.json').writeAsStringSync(
      jsonEncode({
        'items': {
          for (final e in entryFolders.entries) e.key: {'path': '${e.value}/entry.md'},
        },
      }),
    );
  }

  NotebookJson db(String op, NotebookJson args) {
    switch (op) {
      case 'recovery_list':
        return {'batches': const []};
      case 'recovery_sync_ids':
      case 'recovery_sync_entry':
        return {};
      case 'notebooks':
        return {'notebooks': books.values.toList()};
      case 'notebook':
        return books[args['id']] ?? (throw const CacheSearchException('not_found', 'missing book'));
      case 'entries':
        return {
          'entries': [
            for (final e in entries.values)
              if (e['notebook_id'] == args['notebook_id']) e,
          ],
        };
      case 'entry':
        return entries[args['id']] ?? (throw const CacheSearchException('not_found', 'missing entry'));
      case 'notebook_save':
        final id = args['id'] as String? ?? '$author-b${next++}';
        final old = books[id];
        return books[id] = {...?old, ...args, 'id': id, 'updated': clock, 'rev': (old?['rev'] as int? ?? 0) + 1};
      case 'entry_save':
        final id = args['id'] as String? ?? '$author-e${next++}';
        final old = entries[id];
        return entries[id] = {...?old, ...args, 'id': id, 'updated': clock, 'rev': (old?['rev'] as int? ?? 0) + 1};
      case 'entry_delete':
      case 'notebook_delete':
        hardDeletes.add(op);
        throw StateError('The group conversion called a permanent delete');
      case 'saved_places':
        final present = books.values.where((b) => b['saved_places'] == true).firstOrNull;
        return present ??
            db('notebook_save', {
              'template': 'places',
              'saved_places': true,
              'def': {'name': 'Saved Places', 'fields': []},
            });
      case 'group_sync_identities':
        for (final id in books.keys) {
          identities.putIfAbsent(id, () => {'local_id': id, 'sync_id': uuid(id)});
        }
        return {'identities': identities.values.toList(), 'applied': applied.values.toList()};
      case 'group_sync_photo_owners':
        final owners = <String, String>{};
        for (final raw in entries.values) {
          final e = NbEntry.fromJson(raw);
          final book = Notebook.fromJson(books[e.notebookId]!);
          owners.addEntries(e.photos.map((p) => MapEntry(p.id, e.id)));
          for (final field in book.def.fields.where((f) => f.type == FieldType.photo)) {
            for (final p in (e.values[field.fid] as List? ?? const []).whereType<String>()) {
              owners[p] = e.id;
            }
          }
        }
        owners.removeWhere((_, owner) => entries[owner]!['notebook_id'] != args['notebook_id']);
        return {'owners': owners};
      case 'group_sync_save_notebook':
        final book = notebookJson(args['book']);
        final id = book['id'] as String;
        _guard(books[id], args);
        final display = args['display_name'] as String;
        final taken = books.values.any(
          (b) => b['id'] != id && b['def']['name'].toString().toLowerCase() == display.toLowerCase(),
        );
        final name = taken ? '$display (${(args['sync_id'] as String).substring(0, 8)})' : display;
        final old = identities[id];
        identities[id] = {
          'local_id': id,
          'sync_id': args['sync_id'],
          'origin_group': old == null ? args['origin_group'] : old['origin_group'],
          'display_name': display,
          'stored_name': name,
        };
        final saved = db('notebook_save', {
          ...book,
          'def': {...notebookJson(book['def']), 'name': name},
          'group_origin': identities[id]!['origin_group'],
        });
        _remember('notebook', saved, args);
        return saved;
      case 'group_sync_save_entry':
        final entry = notebookJson(args['entry']);
        final id = entry['id'] as String;
        if (failIncoming.contains(id)) throw StateError('Fixture entry write failed');
        final old = entries[id];
        _guard(old, args);
        if (old != null && old['notebook_id'] != entry['notebook_id']) {
          throw StateError('Entry moved to another notebook');
        }
        final saved = db('entry_save', {
          ...entry,
          'group_origin': old == null ? args['origin_group'] : old['group_origin'],
        });
        _remember('entry', saved, args);
        return saved;
    }
    throw ArgumentError(op);
  }

  void _guard(NotebookJson? current, NotebookJson arguments) {
    if (current?['rev'] != arguments['expected_rev']) throw StateError('Concurrent edit');
  }

  void _remember(String kind, NotebookJson saved, NotebookJson args) {
    final id = saved['id'] as String;
    applied[(kind, id)] = {'kind': kind, 'local_id': id, 'rev': saved['rev'], 'receipt': args['receipt']};
  }

  Future<DeletedNotebookBatch> hold(
    String id, {
    required IncomingNotebookDeleteKind kind,
    required DeleteAttribution attribution,
    Map<String, int>? expectedEntries,
  }) async {
    if (failHold) throw StateError('Fixture hold failed');
    final revisions = expectedEntries!;
    for (final expected in revisions.entries) {
      if (entries[expected.key]?['rev'] != expected.value) throw StateError('Concurrent edit');
    }
    held.add((id: id, kind: kind, attribution: attribution as GroupDeleteAttribution, expectedEntries: revisions));
    if (kind == IncomingNotebookDeleteKind.notebook) {
      books.remove(id);
      entries.removeWhere((_, entry) => entry['notebook_id'] == id);
    } else {
      entries.remove(id);
    }
    return DeletedNotebookBatch.fromJson({
      'id': 'held-${held.length}',
      'kind': kind.name,
      'object_id': id,
      'title': 'held fixture',
      'private': false,
      'attribution': attribution.toJson(),
      'deleted_at': clock,
      'expires_at': clock + 1000,
      'entry_count': revisions.length,
      'bytes': 0,
    });
  }
}

/// Stand-in at the verified package boundary. The stores can be native or in-memory.
class GroupNotebookExchange {
  GroupNotebookExchange(this.author, this.network, {this.group = 'family'}) {
    network.members.add(author);
  }

  final String author;
  final GroupNotebookNetwork network;
  final String group;
  final choices = <String, bool>{};
  final publicChoices = <String>{};
  int generation = 1;
  bool enabled = true;

  void select(Map<String, bool> values, {bool enabled = true, Set<String> public = const {}}) {
    this.enabled = enabled;
    choices
      ..clear()
      ..addAll(values);
    publicChoices
      ..clear()
      ..addAll(public);
    generation++;
  }

  bool _available(NotebookJson package) =>
      network.members.contains(package['author']) &&
      choices[package['uuid']] != false &&
      (package['private'] != true || choices[package['uuid']] == true);

  Future<NotebookJson> exchange(String op, NotebookJson args) async {
    final on = enabled && network.members.contains(author);
    final scope = {
      'group': group,
      'generation': '$generation',
      'roster': 'verified roster',
      'choices': choices,
      'public_choices': publicChoices.toList(),
    };
    final own = network.offers.putIfAbsent(author, () => {});
    final fromOthers = [
      for (final other in network.offers.entries)
        if (other.key != author) ...other.value.values.where(_available),
    ];
    switch (op) {
      case 'group_notebook_status':
        return {
          'author': author,
          'circles': [if (on) scope],
        };
      case 'group_notebook_inbox':
        return {
          'packages': [if (on) ...fromOthers, ...network.syntheticInbox],
        };
      case 'group_notebook_check':
        final actor = args['entry_author'] as String?;
        return {
          'allowed':
              on &&
              args['generation'] == '$generation' &&
              fromOthers.any(
                (p) => p['id'] == args['id'] && p['revision'] == args['revision'] && p['hash'] == args['hash'],
              ),
          'member_name': ?actor?.toUpperCase(),
        };
      case 'group_notebook_sign_entries':
        final rows = notebookJson(args['entries']);
        final signatures = <String, String>{};
        final roster = groupDerivedUuid('fixture-signed-roster', [group, ...(network.members.toList()..sort())]);
        network.rosters[roster] = {...network.members};
        for (final row in rows.entries) {
          if (row.value['author'] != author) throw StateError('A device can only sign for itself');
          final body = jsonEncode([
            group,
            row.key,
            {...notebookJson(row.value), 'signed_roster': roster},
          ]);
          final signature = groupDerivedUuid('fixture-entry-proof', [body]);
          network.signatures[signature] = body;
          signatures[row.key] = signature;
        }
        return {'signatures': signatures, 'signed_roster': roster};
      case 'group_notebook_verify_entries':
        final rows = notebookJson(args['entries']);
        final verified = <String>[];
        for (final row in rows.entries) {
          final body = {...notebookJson(row.value)};
          final signature = body.remove('signature');
          if (network.rosters[body['signed_roster']]?.contains(body['author']) == true &&
              network.signatures[signature] == jsonEncode([group, row.key, body])) {
            verified.add(row.key);
          }
        }
        return {'verified': verified};
      case 'group_notebook_aliases':
        return {};
      case 'group_notebook_restrict':
        own.removeWhere((uuid, _) => !(args['keep'] as List).contains(uuid));
        return {};
      case 'group_notebook_publish':
        if (!on || choices[args['uuid']] == false) throw StateError('Scope disabled');
        final uuid = args['uuid'] as String;
        final key = args['private'] == true ? '$uuid/private' : uuid;
        final old = own[key];
        if (old?['body'] != args['body']) {
          final rev = ++network.next;
          own[key] = {
            ...args,
            'id': '$author:$key',
            'revision': rev,
            'author': author,
            'hash': '$rev',
            'member_name': author.toUpperCase(),
            'group_name': 'Family',
          };
        }
        return {};
    }
    throw ArgumentError(op);
  }
}
