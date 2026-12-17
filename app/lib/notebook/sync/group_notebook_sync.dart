import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;

import '../notebook_model.dart';
import '../notebook_store.dart';
import 'group_notebook_media.dart';
import 'group_notebook_state.dart';

typedef GroupNotebookCall = Future<NotebookJson> Function(String operation, NotebookJson args);
typedef HoldGroupNotebookDelete =
    Future<DeletedNotebookBatch> Function(
      String id, {
      required IncomingNotebookDeleteKind kind,
      required DeleteAttribution attribution,
      Map<String, int>? expectedEntries,
    });

class _Scope {
  _Scope(NotebookJson json)
    : group = json['group'] as String,
      generation = json['generation'] as String,
      roster = json['roster'] as String,
      membership = json['membership'] as String? ?? '',
      choices = notebookJson(json['choices']).cast<String, bool>();

  final String group, generation, roster, membership;
  final Map<String, bool> choices;

  String get places => groupDerivedUuid('cache-saved-places-v1', [group]);

  NotebookJson get request => {'group': group, 'generation': generation, 'roster': roster};

  bool explicitlyIncludes(Iterable<String> ids) => ids.any((id) => choices[id] == true);

  bool admits(Iterable<String> ids, {required bool private, String? origin}) =>
      !ids.any((id) => choices[id] == false) &&
      ((!private && (origin == null || origin == group)) || explicitlyIncludes(ids));
}

class _Package {
  _Package(NotebookJson row)
    : id = row['id'] as String,
      revision = row['revision'] as int,
      hash = row['hash'] as String,
      uuid = row['uuid'] as String,
      author = row['author'] as String,
      memberName = row['member_name'] as String,
      groupName = row['group_name'] as String,
      restricted = row['private'] == true,
      media = notebookJson(row['media']).cast<String, String>(),
      body = notebookJson(jsonDecode(row['body'] as String));

  final String id, uuid, author, memberName, groupName, hash;
  final int revision;
  final bool restricted;
  final Map<String, String> media;
  final NotebookJson body;

  bool get places => body['role'] == 'saved_places';
  bool get private => body['private'] == true;
  NotebookJson? get definition => optionalNotebookJson(body['definition']);
  NotebookJson get entries => notebookJson(body['entries']);
  Set<String> get aliases => {uuid, ...(body['aliases'] as List).cast<String>()};
  Set<String> get evidence => (body['linked_entries'] as List).cast<String>().toSet();
  NotebookJson get check => {'id': id, 'revision': revision, 'hash': hash};

  bool valid(_Scope scope) =>
      body['version'] == 1 &&
      body['uuid'] == uuid &&
      groupNotebookUuid(uuid) &&
      (places
          ? uuid == scope.places && aliases.length == 1
          : body['role'] == 'notebook' && !aliases.contains(scope.places)) &&
      aliases.length <= 256 &&
      aliases.every(groupNotebookUuid) &&
      entries.keys.every(groupNotebookEntryId) &&
      evidence.every(groupNotebookEntryId) &&
      (!private || restricted);

  GroupNotebookStamp? stamp(Object? at) => at is int && at > 0 ? GroupNotebookStamp(at, author) : null;
}

/// One conversion for the phone and the headless helper. The transfer engine
/// supplies signed, current, complete packages through [exchange]. Nothing
/// here reads a group payload through the linked Markdown scanner.
class GroupNotebookSync {
  GroupNotebookSync({
    required this.notebooks,
    required this.core,
    required this.exchange,
    required this.directory,
    required this.storePhoto,
    this.linkedFolder,
    this.holdDelete,
    this.activity,
    this.log,
    DateTime Function()? clock,
  }) : clock = clock ?? DateTime.now;

  final NotebookStore notebooks;
  final GroupNotebookCall core, exchange;
  final Directory directory;
  final Directory? linkedFolder;
  final StoreGroupNotebookPhoto storePhoto;
  final HoldGroupNotebookDelete? holdDelete;
  final void Function(String text, String heldKey)? activity;
  final void Function(String message)? log;
  final DateTime Function() clock;
  Future<void>? _running;

  Future<void> run() => _running ??= _pass().whenComplete(() => _running = null);

  Future<void> _pass() async {
    final status = await exchange('group_notebook_status', {});
    final scopes = [for (final row in status['circles'] as List) _Scope(notebookJson(row))];
    final state = GroupNotebookState(File('${directory.path}/group-v1.json'));
    if (scopes.isEmpty && !await state.file.exists()) return;
    await state.load();
    final active = {for (final scope in scopes) scope.group};
    for (final id in state.circles.keys.where((id) => !active.contains(id))) {
      state.circles[id]!.suspend();
    }
    if (scopes.isEmpty) {
      await state.save();
      return;
    }

    final me = status['author'] as String;
    await notebooks.reload();
    var snapshot = await core('group_sync_identities', {});
    Map<String, NotebookJson> identities() => {
      for (final row in (snapshot['identities'] as List).cast<Map>()) row['local_id'] as String: notebookJson(row),
    };
    await state.migrate(
      linkedFolder,
      File('${directory.path}/share.json'),
      notebooks.notebooks,
      notebooks.entries,
      identities(),
    );
    for (final scope in scopes) {
      final local = state.circles.putIfAbsent(scope.group, GroupNotebookCircleState.new);
      final selection = '${scope.membership}:${scope.generation}';
      if (local.selection != selection) {
        local.suspend();
        local.selection = selection;
      }
      final initial = {
        for (final row in (snapshot['applied'] as List? ?? const []).cast<Map>())
          (row['kind'] as String, row['local_id'] as String): notebookJson(row),
      };
      await _capture(state, scope, local, me, identities(), initial);
      await _restrict(scope, local);
      await state.save();
      final inbox = await exchange('group_notebook_inbox', scope.request);
      for (final row in inbox['packages'] as List) {
        try {
          final incoming = _Package(notebookJson(row));
          if (incoming.valid(scope)) {
            await _receive(state, scope, local, incoming, identities(), me);
          }
        } on Object catch (e) {
          // A bad or interrupted package must not prevent the other members'
          // current packages from completing. Avoid logging member data.
          log?.call('Group notebook package deferred (${e.runtimeType})');
        }
      }
      await notebooks.reload();
      snapshot = await core('group_sync_identities', {});
      await exchange('group_notebook_aliases', {
        ...scope.request,
        'aliases': {
          for (final b in local.books.values)
            if (b.aliases.length > 1) b.uuid: b.aliases.toList()..sort(),
        },
      });
      await _publish(state, scope, local, me, identities());
      await state.save();
    }
  }

  void _markLocal(
    GroupNotebookVersion version,
    int rev,
    int at,
    String me,
    String group,
    NotebookJson? applied, {
    GroupNotebookStamp? restoredWithBook,
  }) {
    final deletion = restoredWithBook ?? (version.deleted ? version.stamp : null);
    if (version.rev == rev && deletion == null) return;
    version.rev = rev;
    version.deleted = false;
    version.holding = null;
    final receipt = applied?['rev'] == rev ? optionalNotebookJson(applied?['receipt']) : null;
    final stamp = GroupNotebookStamp.decode(receipt);
    if (stamp != null && (deletion == null || deletion.compareTo(stamp) < 0)) {
      if (receipt!['group'] == group || version.precedes(stamp)) {
        version.stamp = stamp;
        version.restored = receipt['restored'] == true;
      }
      return;
    }
    final time = deletion == null && at > 0 ? at : clock().millisecondsSinceEpoch;
    version.stamp = GroupNotebookStamp(max(time, (deletion?.at ?? 0) + 1), me);
    version.restored = version.restored || deletion != null;
  }

  GroupNotebookBinding _bind(GroupNotebookCircleState state, _Scope scope, Notebook book, String identity) =>
      state.books.putIfAbsent(
        book.id,
        () => GroupNotebookBinding(
          GroupNotebookVersion(book.id),
          book.savedPlaces ? scope.places : identity,
          places: book.savedPlaces,
        ),
      );

  Iterable<NbEntry> _visibleEntries(_Scope scope, GroupNotebookBinding binding, List<NbEntry> entries) => entries.where(
    (entry) => !entry.draft && scope.admits(binding.aliases, private: entry.private, origin: entry.groupOrigin),
  );

  void _markAbsent(GroupNotebookVersion version, String me, {required bool active, int after = 0}) {
    if (version.holding case final pending?) {
      version.stamp = pending;
      version.holding = null;
      version.deleted = true;
    } else if (active && version.visible && !version.deleted) {
      final now = clock().millisecondsSinceEpoch;
      version.stamp = GroupNotebookStamp(max(now, max(after, version.stamp?.at ?? 0) + 1), me);
      version.deleted = true;
    }
    version.visible = false;
    version.rev = 0;
    version.restored = false;
  }

  Future<void> _capture(
    GroupNotebookState state,
    _Scope scope,
    GroupNotebookCircleState local,
    String me,
    Map<String, NotebookJson> identities,
    Map<(String, String), NotebookJson> applied,
  ) async {
    final live = <String>{};
    for (final book in notebooks.notebooks) {
      live.add(book.id);
      final identity = identities[book.id]?['sync_id'];
      if (identity is! String) continue;
      final binding = _bind(local, scope, book, identity);
      if (!binding.places) {
        for (final circle in state.circles.values) {
          final known = circle.books[book.id];
          if (known != null) binding.aliases.addAll(known.aliases);
        }
      }
      binding.private = book.private;
      final eligible = scope.admits(binding.aliases, private: book.private, origin: book.groupOrigin);
      if (!eligible) {
        binding.definition.visible = false;
        for (final entry in binding.entries.values) {
          entry.visible = false;
        }
        continue;
      }
      final removed = binding.definition.deleted ? binding.definition.stamp : null;
      _markLocal(binding.definition, book.rev, book.updated, me, scope.group, applied[('notebook', book.id)]);
      final restored = binding.definition.restored ? removed : null;
      final entries = await notebooks.entries(book.id);
      final visible = _visibleEntries(scope, binding, entries).toList();
      final ids = {for (final e in entries) e.id};
      final eligibleIds = {for (final e in visible) e.id};
      final byLocal = {for (final e in binding.entries.values) e.local: e};
      for (final entry in visible) {
        final version =
            byLocal[entry.id] ?? binding.entries.putIfAbsent(entry.id, () => GroupNotebookVersion(entry.id));
        _markLocal(
          version,
          entry.rev,
          entry.updated,
          me,
          scope.group,
          applied[('entry', entry.id)],
          restoredWithBook: restored,
        );
        version.private = entry.private;
      }
      for (final v in binding.entries.values) {
        if (!ids.contains(v.local) && await notebooks.entry(v.local) == null) {
          _markAbsent(v, me, active: true);
        } else if (!eligibleIds.contains(v.local)) {
          v.visible = false;
        }
      }
    }
    for (final binding in local.books.values.where((b) => !live.contains(b.definition.local))) {
      final id = binding.definition.local;
      if (await notebooks.storedNotebook(id) != null) continue;
      _markAbsent(
        binding.definition,
        me,
        after: binding.entries.values
            .where((entry) => entry.stamp?.author == me)
            .fold(0, (at, entry) => max(at, entry.stamp!.at)),
        active:
            !binding.places &&
            scope.admits(binding.aliases, private: binding.private, origin: identities[id]?['origin_group'] as String?),
      );
    }
  }

  Future<void> _restrict(_Scope scope, GroupNotebookCircleState local) async {
    final keep = <String>[];
    for (final b in local.books.values) {
      final origin = notebooks.notebook(b.definition.local)?.groupOrigin;
      if (!b.private && scope.admits(b.aliases, private: false, origin: origin)) keep.add(b.uuid);
      if (scope.admits(b.aliases, private: true, origin: origin)) keep.add('${b.uuid}/private');
    }
    await exchange('group_notebook_restrict', {...scope.request, 'keep': keep});
  }

  Future<void> _publish(
    GroupNotebookState state,
    _Scope scope,
    GroupNotebookCircleState local,
    String me,
    Map<String, NotebookJson> identities,
  ) async {
    final published = <String>{};
    for (final binding in local.books.values) {
      final book = notebooks.notebook(binding.definition.local);
      final identity = identities[binding.definition.local];
      if (!scope.admits(
        binding.aliases,
        private: book?.private ?? binding.private,
        origin: identity?['origin_group'] as String?,
      )) {
        continue;
      }
      final definition = binding.definition;
      if (book == null && (!definition.deleted || definition.stamp?.author != me)) continue;
      final changes = {false: <String, NotebookJson>{}, true: <String, NotebookJson>{}};
      final media = {false: GroupNotebookMedia(notebooks), true: GroupNotebookMedia(notebooks)};
      final legacy = {false: <String>[], true: <String>[]};
      final offered = <GroupNotebookVersion>[];
      if (book != null) {
        final entries = _visibleEntries(scope, binding, await notebooks.entries(book.id)).toList();
        final live = {for (final entry in entries) entry.id: entry};
        final ownerResult = await core('group_sync_photo_owners', {'notebook_id': book.id});
        final owners = notebookJson(ownerResult['owners']).cast<String, String>();
        for (final entry in entries) {
          if (state.legacyEntries[book.id]?.contains(entry.id) == true) {
            legacy[binding.private || entry.private]!.add(entry.id);
          }
        }
        for (final e in binding.entries.entries) {
          final version = e.value;
          final entry = live[version.local];
          final restricted = binding.private || version.private;
          if (entry != null && entry.rev == version.rev && !version.deleted) {
            if (version.stamp?.author == me) {
              final data = await media[restricted]!.project(book, entry, owners);
              if (data == null) continue;
              changes[restricted]![e.key] = {
                'at': version.stamp!.at,
                'data': data,
                if (version.restored) 'restored': true,
              };
            }
            offered.add(version);
          } else if (entry == null &&
              version.deleted &&
              version.stamp?.author == me &&
              scope.admits(binding.aliases, private: version.private)) {
            changes[restricted]![e.key] = {'at': version.stamp!.at, 'deleted': true};
          }
        }
      }
      if (book != null) {
        final currentBook = await notebooks.storedNotebook(book.id);
        if (currentBook == null ||
            currentBook.rev != book.rev ||
            !scope.admits(binding.aliases, private: currentBook.private, origin: currentBook.groupOrigin)) {
          continue;
        }
        final current = {
          for (final e in _visibleEntries(scope, binding, await notebooks.entries(book.id))) e.id: e.rev,
        };
        if (offered.any((version) => current[version.local] != version.rev)) continue;
      }
      final display = book?.name == identity?['stored_name'] ? (identity?['display_name'] as String?) : book?.name;
      final body = {
        'version': 1,
        'uuid': binding.uuid,
        'aliases': binding.aliases.toList()..sort(),
        'role': binding.places ? 'saved_places' : 'notebook',
        'private': binding.private,
        'definition': book == null
            ? {'at': definition.stamp!.at, 'deleted': true}
            : {
                if (definition.stamp?.author == me) 'at': definition.stamp!.at,
                if (definition.stamp?.author == me && definition.restored) 'restored': true,
                'data': {
                  'template': book.template,
                  'def': book.def.copyWith(name: display ?? book.name).toJson(),
                  'map': book.map,
                  'template_ref': ?book.templateRef,
                },
              },
      };
      for (final restricted in [binding.private, if (!binding.private && changes[true]!.isNotEmpty) true]) {
        await exchange('group_notebook_publish', {
          ...scope.request,
          'uuid': binding.uuid,
          'body': jsonEncode({...body, 'linked_entries': legacy[restricted]!..sort(), 'entries': changes[restricted]}),
          'media': media[restricted]!.paths,
          'private': restricted,
        });
        published.add(restricted ? '${binding.uuid}/private' : binding.uuid);
      }
      definition.visible = book != null;
      for (final v in offered) {
        v.visible = true;
      }
    }
    await exchange('group_notebook_restrict', {...scope.request, 'keep': published.toList()..sort(), 'complete': true});
  }

  Future<bool> _allowed(_Scope scope, _Package pkg) async =>
      (await exchange('group_notebook_check', {...scope.request, ...pkg.check}))['allowed'] == true;

  Future<void> _receive(
    GroupNotebookState state,
    _Scope scope,
    GroupNotebookCircleState local,
    _Package pkg,
    Map<String, NotebookJson> ids,
    String me,
  ) async {
    if (!scope.admits(pkg.aliases, private: pkg.restricted)) return;
    final definition = pkg.definition;
    if (definition == null) return;
    final deleting = definition['deleted'] == true;
    final data = optionalNotebookJson(definition['data']);
    final stamp = pkg.stamp(definition['at']);
    if (deleting && (stamp == null || pkg.places) || !deleting && data == null) return;
    if (!await _allowed(scope, pkg)) return;
    if (!deleting && !await GroupNotebookMedia.complete(notebookJson(data!['def']), pkg.entries, pkg.media)) {
      return;
    }
    final candidates = local.books.values.where((b) {
      if (b.places != pkg.places) return false;
      if (b.aliases.contains(pkg.uuid)) return true;
      final prior = state.legacyEntries[b.definition.local];
      return !deleting && !pkg.places && prior != null && prior.any(pkg.evidence.contains);
    }).toList();
    if (candidates.length > 1) {
      local.conflicts.add('association:${pkg.uuid}');
      return;
    }
    var binding = candidates.firstOrNull;
    if (binding == null) {
      if (local.books.values.any((book) => book.aliases.any(pkg.aliases.contains))) {
        local.conflicts.add('association:${pkg.uuid}');
        return;
      }
      if (deleting) {
        local.conflicts.add('unassociated-delete:${pkg.uuid}');
        return;
      }
      if (pkg.places) {
        final saved = await notebooks.ensureSavedPlaces();
        binding = _bind(local, scope, saved, ids[saved.id]?['sync_id'] as String? ?? scope.places);
      } else {
        final localId = groupRandomUuid();
        binding = GroupNotebookBinding(GroupNotebookVersion(localId), pkg.uuid, places: false);
        local.books[localId] = binding;
      }
    }
    final id = binding.definition.local;
    var book = await notebooks.storedNotebook(id);
    final previousAliases = {...binding.aliases};
    final associated = previousAliases.contains(pkg.uuid);
    final combined = {...previousAliases, ...pkg.aliases};
    if (combined.length > 256 ||
        !binding.places &&
            state.circles.values.any(
              (circle) =>
                  circle.books.values.any((book) => book.definition.local != id && book.aliases.any(combined.contains)),
            )) {
      local.conflicts.add('association:${pkg.uuid}');
      return;
    }
    if (!scope.admits(
      combined,
      private: pkg.private || (book?.private ?? binding.private),
      origin: book?.groupOrigin,
    )) {
      return;
    }
    if (deleting) {
      if (book != null &&
          binding.definition.visible &&
          binding.definition.precedes(stamp!) &&
          book.rev == binding.definition.rev) {
        await _deleteBook(state, scope, local, pkg, binding, book, stamp);
      }
      return;
    }
    binding.aliases.addAll(pkg.aliases);

    final template = notebookJson(data!['def']);
    GroupNotebookStamp? change;
    if (!pkg.places && (book == null || stamp != null && binding.definition.precedes(stamp))) {
      final newerEntry = pkg.entries.values
          .map(optionalNotebookJson)
          .whereType<NotebookJson>()
          .where((row) => row['deleted'] != true)
          .map((row) => pkg.stamp(row['at']))
          .nonNulls
          .fold<GroupNotebookStamp?>(null, (a, b) => a == null || a.compareTo(b) < 0 ? b : a);
      change = stamp ?? GroupNotebookStamp(0, pkg.author);
      if (binding.definition.deleted && newerEntry != null && change.compareTo(newerEntry) < 0) change = newerEntry;
      if (binding.definition.deleted && !binding.definition.precedes(change)) return;
      if (book != null && book.rev != binding.definition.rev) return;
      await state.save();
      if (!await _allowed(scope, pkg)) return;
      if (book == null && await _restoreHeld(scope, pkg, binding.definition, me, kind: 'notebook')) {
        book = await notebooks.storedNotebook(id);
        final live = {for (final entry in await notebooks.entries(id)) entry.id: entry.rev};
        for (final version in binding.entries.values) {
          version.rev = live[version.local] ?? 0;
        }
      }
    }
    final mapped = _fields(binding, pkg, template, book, preferLegacyLabels: !associated);
    if (change != null) {
      if (!await _allowed(scope, pkg)) return;
      final restored = definition['restored'] == true && stamp != null;
      final result = await core('group_sync_save_notebook', {
        'expected_rev': book?.rev,
        'origin_group': scope.group,
        'sync_id': ids[id]?['sync_id'] ?? binding.seed,
        'display_name': template['name'],
        'book': {
          'id': id,
          'template': data['template'],
          'def': {...template, 'fields': mapped},
          'private': pkg.private || book?.private == true,
          'map': data['map'],
          'template_ref': data['template_ref'],
        },
        'receipt': _receipt(scope, change, restored: restored),
      });
      book = Notebook.fromJson(result);
      binding.definition.rev = book.rev;
      binding.definition.stamp = change;
      binding.definition.deleted = false;
      binding.definition.restored = restored;
      binding.private = book.private;
    }
    if (book == null) return;
    binding.definition.visible = true;
    for (final e in pkg.entries.entries) {
      final row = optionalNotebookJson(e.value);
      final rev = pkg.stamp(row?['at']);
      if (row != null && rev != null) {
        await _receiveEntry(state, scope, local, pkg, binding, book, e.key, row, rev, me);
      }
    }
    await state.save();
  }

  List<NotebookJson> _fields(
    GroupNotebookBinding binding,
    _Package pkg,
    NotebookJson template,
    Notebook? book, {
    required bool preferLegacyLabels,
  }) {
    final fields = binding.fieldMaps.putIfAbsent(pkg.author, () => {});
    final here = book?.def.fields ?? const <LogField>[];
    final used = {
      for (final field in here)
        if (field.fid != null) field.fid!,
      ...fields.values,
    };
    final resolved = <String>{};
    final out = <NotebookJson>[];
    for (final raw in template['fields'] as List) {
      final json = notebookJson(raw);
      final fid = json['fid'] as String;
      final label = json['label'];
      final type = FieldType.byWire(json['type']);
      var local = fields[fid];
      local ??= here
          .where((f) => f.type == type && (preferLegacyLabels ? f.label == label : f.fid == fid))
          .firstOrNull
          ?.fid;
      if (local == null || resolved.contains(local)) {
        var number = 1;
        local = fid;
        while (used.contains(local)) {
          local = 'f${number++}';
        }
      }
      final target = local!;
      resolved.add(target);
      used.add(target);
      fields[fid] = target;
      out.add({...json, 'fid': target});
    }
    return out;
  }

  NotebookJson _receipt(_Scope scope, GroupNotebookStamp stamp, {required bool restored}) => {
    'group': scope.group,
    ...stamp.toJson(),
    if (restored) 'restored': true,
  };

  /// A newer signed change can release the matching snapshot in this group.
  /// Keep linked deletes and other groups' snapshots held.
  Future<bool> _restoreHeld(
    _Scope scope,
    _Package pkg,
    GroupNotebookVersion version,
    String me, {
    required String kind,
    String? parent,
  }) async {
    if (!version.deleted || notebooks is! NotebookRecovery) return false;
    final recovery = notebooks as NotebookRecovery;
    final matches = (await recovery.listDeletedBatches()).where(
      (batch) =>
          batch.objectId == version.local &&
          batch.kind == kind &&
          batch.parentId == parent &&
          scope.admits(pkg.aliases, private: batch.private) &&
          (!batch.private || pkg.restricted) &&
          switch (batch.attribution) {
            GroupDeleteAttribution(:final groupId, :final memberId) =>
              groupId == scope.group && memberId == version.stamp?.author,
            null => version.stamp?.author == me,
            _ => false,
          },
    );
    if (matches.length != 1 || !await _allowed(scope, pkg)) return false;
    await recovery.restoreDeletedBatch(matches.single.id);
    return true;
  }

  Future<void> _receiveEntry(
    GroupNotebookState state,
    _Scope scope,
    GroupNotebookCircleState local,
    _Package pkg,
    GroupNotebookBinding binding,
    Notebook book,
    String portable,
    NotebookJson row,
    GroupNotebookStamp stamp,
    String me,
  ) async {
    var version = binding.entries[portable];
    if (version == null) {
      final current = await notebooks.entry(portable);
      final elsewhere = state.circles.values.any(
        (circle) => circle.books.values.any(
          (other) => other.definition.local != book.id && other.entries.values.any((entry) => entry.local == portable),
        ),
      );
      final id = (current == null && !elsewhere) || current?.notebookId == book.id
          ? portable
          : groupDerivedUuid('group-local-entry', [state.photoSalt, book.id, portable]);
      version = GroupNotebookVersion(id);
      binding.entries[portable] = version;
    }
    if (!version.precedes(stamp)) return;
    var entry = await notebooks.entry(version.local);
    if (entry != null &&
        (entry.notebookId != book.id ||
            entry.rev != version.rev ||
            entry.draft ||
            !scope.admits(binding.aliases, private: entry.private, origin: entry.groupOrigin))) {
      return;
    }
    if (row['deleted'] == true) {
      if (entry != null && version.visible) {
        await _hold(state, scope, pkg, version, stamp, IncomingNotebookDeleteKind.entry, {entry.id: entry.rev});
      } else if (entry == null && binding.definition.visible && await _allowed(scope, pkg)) {
        version.stamp = stamp;
        version.deleted = true;
        version.restored = false;
      }
      return;
    }
    final data = optionalNotebookJson(row['data']);
    if (data == null ||
        data['draft'] == true ||
        (data['private'] == true && !pkg.restricted) ||
        !scope.admits(binding.aliases, private: data['private'] == true)) {
      return;
    }
    if (book.savedPlaces && NbPlace.fromJson(data['place']) == null) {
      local.conflicts.add('saved-place:${binding.uuid}:$portable');
      return;
    }
    await state.save();
    final saved = await GroupNotebookMedia.receive(
      wire: data,
      book: book,
      entry: version.local,
      salt: state.photoSalt,
      media: pkg.media,
      fields: binding.fieldMaps[pkg.author] ?? const {},
      store: (id, bytes) async {
        await storePhoto(id, bytes);
        if (!await (await notebooks.photoFile(id)).exists()) {
          throw StateError('Group notebook photo could not be stored');
        }
      },
      allowed: () => _allowed(scope, pkg),
    );
    if (saved == null || !await _allowed(scope, pkg)) return;
    final restored = row['restored'] == true;
    if (entry == null &&
        await _restoreHeld(scope, pkg, version, me, kind: book.savedPlaces ? 'place' : 'entry', parent: book.id)) {
      entry = await notebooks.entry(version.local);
      if (!await _allowed(scope, pkg)) return;
    }
    if (entry != null) {
      saved['files'] = [for (final file in entry.files) file.toJson()];
      // Privacy is a local restriction. A peer cannot clear it.
      saved['private'] = entry.private || saved['private'] == true;
    }
    final result = await core('group_sync_save_entry', {
      'entry': saved,
      'expected_rev': entry?.rev,
      'origin_group': scope.group,
      'receipt': _receipt(scope, stamp, restored: restored),
    });
    version.rev = result['rev'] as int;
    version.stamp = stamp;
    version.deleted = false;
    version.restored = restored;
    version.private = saved['private'] == true;
    version.visible = true;
  }

  Future<void> _deleteBook(
    GroupNotebookState state,
    _Scope scope,
    GroupNotebookCircleState local,
    _Package pkg,
    GroupNotebookBinding binding,
    Notebook book,
    GroupNotebookStamp stamp,
  ) async {
    final entries = await notebooks.entries(book.id);
    final known = {for (final version in binding.entries.values) version.local: version};
    final visible = _visibleEntries(scope, binding, entries).toList();
    if (visible.length != entries.length ||
        entries.any((entry) {
          final version = known[entry.id];
          return version == null || version.rev != entry.rev || !version.precedes(stamp);
        })) {
      local.conflicts.add('definition-delete:${binding.uuid}');
      return;
    }
    await _hold(state, scope, pkg, binding.definition, stamp, IncomingNotebookDeleteKind.notebook, {
      for (final entry in entries) entry.id: entry.rev,
    });
  }

  Future<void> _hold(
    GroupNotebookState state,
    _Scope scope,
    _Package pkg,
    GroupNotebookVersion version,
    GroupNotebookStamp stamp,
    IncomingNotebookDeleteKind kind,
    Map<String, int> expected,
  ) async {
    final hold = holdDelete;
    if (hold == null) return;
    version.holding = stamp;
    await state.save();
    if (!await _allowed(scope, pkg)) {
      version.holding = null;
      return;
    }
    final batch = await hold(
      version.local,
      kind: kind,
      expectedEntries: expected,
      attribution: GroupDeleteAttribution(
        memberId: pkg.author,
        memberName: pkg.memberName,
        groupId: scope.group,
        groupName: pkg.groupName,
      ),
    );
    version.holding = null;
    version.stamp = stamp;
    version.deleted = true;
    version.restored = false;
    version.rev = 0;
    version.visible = false;
    await notebooks.reload();
    await state.save();
    log?.call(batch.incomingDeleteLog);
    final text = batch.incomingDeleteActivity;
    if (text != null) activity?.call(text, batch.key);
  }
}
