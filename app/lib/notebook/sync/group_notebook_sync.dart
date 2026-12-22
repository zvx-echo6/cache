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
      choices = notebookJson(json['choices']).cast<String, bool>(),
      publicChoices = (json['public_choices'] as List? ?? const []).cast<String>().toSet();

  final String group, generation, roster;
  final Map<String, bool> choices;
  final Set<String> publicChoices;

  String get places => groupDerivedUuid('cache-saved-places-v1', [group]);

  NotebookJson get request => {'group': group, 'generation': generation, 'roster': roster};

  bool explicitlyIncludes(Iterable<String> ids) => ids.any((id) => choices[id] == true);

  bool admits(Iterable<String> ids, {required bool private, String? origin, bool linkedOrigin = false}) {
    final defaultPublic = !linkedOrigin && (origin == null || origin == group);
    return !ids.any((id) => choices[id] == false) &&
        ((!private && (defaultPublic || ids.any(publicChoices.contains))) || explicitlyIncludes(ids));
  }
}

class _Package {
  _Package(NotebookJson row, this.latest)
    : id = row['id'] as String,
      revision = row['revision'] as int,
      hash = row['hash'] as String,
      uuid = row['uuid'] as String,
      author = row['author'] as String,
      memberName = row['member_name'] as String,
      groupName = row['group_name'] as String,
      restricted = row['private'] == true,
      media = notebookJson(row['media']).cast<String, String>(),
      history = (row['history'] as List? ?? const []).map(notebookJson).toList(),
      body = notebookJson(jsonDecode(row['body'] as String));

  final String id, uuid, author, memberName, groupName, hash;
  final int revision, latest;
  final bool restricted;
  final Map<String, String> media;
  final List<NotebookJson> history;
  final NotebookJson body;

  bool get places => body['role'] == 'saved_places';
  bool get private => body['private'] == true;
  NotebookJson? get definition => optionalNotebookJson(body['definition']);
  NotebookJson get entries => notebookJson(body['entries']);
  Set<String> get aliases => {uuid, ...(body['aliases'] as List).cast<String>()};
  Set<String> get evidence => (body['linked_entries'] as List).cast<String>().toSet();
  NotebookJson get check => {'id': id, 'revision': revision, 'hash': hash};

  bool valid(_Scope scope) =>
      body['version'] == 2 &&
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

  GroupNotebookStamp? stamp(Object? at, {String? by}) =>
      at is int && at > 0 && at <= latest ? GroupNotebookStamp(at, by ?? author) : null;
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

  // A day accommodates clock skew but bounds how long a remote clock can
  // dominate. Reject the version rather than altering its signed stamp.
  static const _futureSkew = Duration(hours: 24);
  int get _latestIncoming => clock().add(_futureSkew).millisecondsSinceEpoch;

  Future<void> run() => _running ??= _pass().whenComplete(() => _running = null);

  Future<void> _pass() async {
    final status = await exchange('group_notebook_status', {});
    final scopes = [for (final row in status['circles'] as List) _Scope(notebookJson(row))];
    // Keep the last published visibility when the circle is suspended or
    // its selection changes. Absences are captured the next time it's active.
    if (scopes.isEmpty) return;
    final state = GroupNotebookState(File('${directory.path}/group-v1.json'));
    await state.load();

    final me = status['author'] as String;
    await notebooks.reload();
    var snapshot = await core('group_sync_identities', {});
    Map<String, NotebookJson> identities() => {
      for (final row in (snapshot['identities'] as List).cast<Map>()) row['local_id'] as String: notebookJson(row),
    };
    Map<(String, String), NotebookJson> applied() => {
      for (final row in (snapshot['applied'] as List? ?? const []).cast<Map>())
        (row['kind'] as String, row['local_id'] as String): notebookJson(row),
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
      final known = identities();
      await _capture(state, scope, local, me, known, applied());
      await _restrict(scope, local, known);
      await state.save();
      final inbox = await exchange('group_notebook_inbox', scope.request);
      for (final row in inbox['packages'] as List) {
        try {
          final incoming = _Package(notebookJson(row), _latestIncoming);
          if (incoming.valid(scope)) {
            await _receive(state, scope, local, incoming, known, me);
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
      await _publish(state, scope, local, me, identities(), applied());
      await state.save();
    }
  }

  void _markLocal(
    GroupNotebookVersion version,
    int rev,
    String me,
    String group,
    NotebookJson? applied, {
    GroupNotebookStamp? restoredWithBook,
  }) {
    final latest = _latestIncoming;
    final restored = version.deleted || restoredWithBook != null;
    final deletion = restoredWithBook ?? (version.deleted ? version.stamp : null);
    if (version.holding != null) {
      version.holding = null;
      if (!version.deleted) version.tombstone = null;
    }
    if (version.rev == rev && !restored) return;
    version.rev = rev;
    version.deleted = false;
    version.holding = null;
    version.tombstone = null;
    final receipt = applied?['rev'] == rev ? optionalNotebookJson(applied?['receipt']) : null;
    final stamp = GroupNotebookStamp.decode(receipt);
    if (stamp != null &&
        stamp.at <= latest &&
        receipt!['group'] == group &&
        (deletion == null || deletion.compareTo(stamp) < 0)) {
      version.stamp = stamp;
      version.restored = receipt['restored'] == true;
      version.conflictStamp = null;
      return;
    }
    final time = clock().millisecondsSinceEpoch;
    final previous = max(version.stamp?.at ?? 0, deletion?.at ?? 0);
    final conflict = version.conflictStamp?.at ?? 0;
    version.stamp = GroupNotebookStamp(max(time, max(previous, conflict <= latest ? conflict : 0) + 1), me);
    version.conflictStamp = null;
    version.restored = version.restored || restored;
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
    (entry) => entry.track == null && !entry.draft && scope.admits(binding.aliases, private: entry.private, origin: entry.groupOrigin),
  );

  void _markAbsent(GroupNotebookVersion version, String me, {required bool active, int after = 0}) {
    if (version.holding case final pending?) {
      version.stamp = pending;
      version.holding = null;
      version.deleted = true;
    } else if (active && version.visible && !version.deleted) {
      final now = clock().millisecondsSinceEpoch;
      final previous = version.stamp?.at ?? 0;
      version.stamp = GroupNotebookStamp(max(now, max(after, previous <= _latestIncoming ? previous : 0) + 1), me);
      version.deleted = true;
      version.tombstone = null;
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
    final latest = _latestIncoming;
    for (final binding in local.books.values) {
      binding.definition.clampFutureStamps(latest);
      for (final entry in binding.entries.values) {
        entry.clampFutureStamps(latest);
      }
    }
    final live = <String>{};
    for (final book in notebooks.notebooks.where((book) => !book.tracksBook)) {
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
      final eligible = scope.admits(
        binding.aliases,
        private: book.private,
        origin: book.groupOrigin,
        linkedOrigin: identities[book.id]?['linked_origin'] == true,
      );
      if (!eligible) {
        binding.definition.visible = false;
        for (final entry in binding.entries.values) {
          entry.visible = false;
        }
        continue;
      }
      final removed = binding.definition.deleted ? binding.definition.stamp : null;
      _markLocal(binding.definition, book.rev, me, scope.group, applied[('notebook', book.id)]);
      final restored = binding.definition.restored ? removed : null;
      final entries = await notebooks.entries(book.id);
      final visible = _visibleEntries(scope, binding, entries).toList();
      final ids = {for (final e in entries) e.id};
      final eligibleIds = {for (final e in visible) e.id};
      final byLocal = {for (final e in binding.entries.values) e.local: e};
      for (final entry in visible) {
        final version =
            byLocal[entry.id] ?? binding.entries.putIfAbsent(entry.id, () => GroupNotebookVersion(entry.id));
        _markLocal(version, entry.rev, me, scope.group, applied[('entry', entry.id)], restoredWithBook: restored);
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
            .map((entry) => entry.stamp?.at ?? 0)
            .where((at) => at <= _latestIncoming)
            .fold(0, max),
        active:
            !binding.places &&
            scope.admits(
              binding.aliases,
              private: binding.private,
              origin: identities[id]?['origin_group'] as String?,
              linkedOrigin: identities[id]?['linked_origin'] == true,
            ),
      );
    }
  }

  Future<void> _restrict(
    _Scope scope,
    GroupNotebookCircleState local,
    Map<String, NotebookJson> identities,
  ) async {
    final keep = <String>[];
    for (final b in local.books.values) {
      final origin = notebooks.notebook(b.definition.local)?.groupOrigin;
      final linkedOrigin = identities[b.definition.local]?['linked_origin'] == true;
      if (!b.private && scope.admits(b.aliases, private: false, origin: origin, linkedOrigin: linkedOrigin)) {
        keep.add(b.uuid);
      }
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
    Map<(String, String), NotebookJson> applied,
  ) async {
    final published = <String>{};
    for (final binding in local.books.values) {
      final book = notebooks.notebook(binding.definition.local);
      final identity = identities[binding.definition.local];
      final linkedOrigin = identity?['linked_origin'] == true;
      if (!scope.admits(
        binding.aliases,
        private: book?.private ?? binding.private,
        origin: identity?['origin_group'] as String?,
        linkedOrigin: linkedOrigin,
      )) {
        continue;
      }
      final definition = binding.definition;
      if (book == null && (!definition.deleted || definition.stamp?.author != me)) continue;
      final changes = {false: <String, NotebookJson>{}, true: <String, NotebookJson>{}};
      final media = {false: <String, String>{}, true: <String, String>{}};
      final projector = GroupNotebookMedia(notebooks);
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
          final stamp = version.stamp;
          if (stamp == null || stamp.at > _latestIncoming) continue;
          final wire = stamp.author == me ? null : _relayEntry(scope, version, applied[('entry', version.local)]);
          final restricted = binding.private || version.private || wire?['restricted'] == true;
          if (!scope.admits(binding.aliases, private: restricted)) continue;
          if (entry != null && entry.rev == version.rev && !version.deleted) {
            offered.add(version);
            if (stamp.author != me && wire == null) continue;
            final projection = await projector.project(book, entry, owners);
            if (projection == null) continue;
            final row =
                wire ??
                {
                  ..._authoredEntry(binding, stamp, restricted),
                  'data': projection.data,
                  'fields': [
                    for (final field in book.def.fields)
                      if ((projection.data['values'] as Map).containsKey(field.fid)) field.toJson(),
                  ],
                  if (version.restored) 'restored': true,
                };
            if (!binding.aliases.contains(row['origin'])) continue;
            final digests = GroupNotebookMedia.digests(row);
            if (!digests.every(projection.paths.containsKey)) continue;
            changes[restricted]![e.key] = row;
            for (final digest in digests.cast<String>()) {
              media[restricted]![digest] = projection.paths[digest]!;
            }
          } else if (entry == null && version.deleted) {
            final row = stamp.author == me ? {..._authoredEntry(binding, stamp, restricted), 'deleted': true} : wire;
            if (row != null && binding.aliases.contains(row['origin'])) changes[restricted]![e.key] = row;
          }
        }
      }
      if (book != null) {
        final currentBook = await notebooks.storedNotebook(book.id);
        if (currentBook == null ||
            currentBook.rev != book.rev ||
            !scope.admits(
              binding.aliases,
              private: currentBook.private,
              origin: currentBook.groupOrigin,
              linkedOrigin: linkedOrigin,
            )) {
          continue;
        }
        final current = {
          for (final e in _visibleEntries(scope, binding, await notebooks.entries(book.id))) e.id: e.rev,
        };
        if (offered.any((version) => current[version.local] != version.rev)) continue;
      }
      final display = book?.name == identity?['stored_name'] ? (identity?['display_name'] as String?) : book?.name;
      final body = {
        'version': 2,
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
        final rows = changes[restricted]!;
        final authored = {
          for (final row in rows.entries)
            if (!row.value.containsKey('signature')) row.key: row.value,
        };
        if (authored.isNotEmpty) {
          final result = await exchange('group_notebook_sign_entries', {
            ...scope.request,
            'uuid': binding.uuid,
            'private': restricted,
            'entries': authored,
          });
          final proofs = notebookJson(result['signatures']);
          for (final row in authored.entries) {
            row.value['signed_roster'] = result['signed_roster'] as String;
            row.value['signature'] = proofs[row.key] as String;
          }
        }
        await exchange('group_notebook_publish', {
          ...scope.request,
          'uuid': binding.uuid,
          'body': jsonEncode({...body, 'linked_entries': legacy[restricted]!..sort(), 'entries': rows}),
          'media': media[restricted],
          if (local.history.isNotEmpty) 'history': local.history,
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

  NotebookJson _authoredEntry(GroupNotebookBinding binding, GroupNotebookStamp stamp, bool restricted) => {
    ...stamp.toJson(),
    'origin': binding.uuid,
    'restricted': restricted,
  };

  NotebookJson? _relayEntry(_Scope scope, GroupNotebookVersion version, NotebookJson? applied) {
    if (version.deleted) return version.tombstone;
    if (applied?['rev'] != version.rev) return null;
    final receipt = optionalNotebookJson(applied?['receipt']);
    return receipt?['group'] == scope.group ? optionalNotebookJson(receipt?['wire']) : null;
  }

  Future<bool> _allowed(_Scope scope, _Package pkg) async =>
      (await exchange('group_notebook_check', {...scope.request, ...pkg.check}))['allowed'] == true;

  Future<Map<String, (NotebookJson, GroupNotebookStamp)>> _entryChanges(
    _Scope scope,
    GroupNotebookCircleState local,
    _Package pkg,
  ) async {
    if (pkg.entries.isEmpty) return {};
    final aliases = pkg.aliases;
    final history = {
      for (final row in [...local.history, ...pkg.history]) row['sig']: row,
    };
    final result = await exchange('group_notebook_verify_entries', {
      ...scope.request,
      'entries': pkg.entries,
      'history': history.values.toList(),
    });
    local.history = (result['history'] as List? ?? const []).map(notebookJson).toList();
    final verified = (result['verified'] as List).cast<String>().toSet();
    final changes = <String, (NotebookJson, GroupNotebookStamp)>{};
    for (final e in pkg.entries.entries) {
      final row = optionalNotebookJson(e.value);
      if (row == null ||
          !verified.contains(e.key) ||
          !aliases.contains(row['origin']) ||
          row['restricted'] is! bool ||
          (row['deleted'] != true && row['fields'] is! List) ||
          (row['restricted'] == true && !pkg.restricted)) {
        continue;
      }
      final stamp = pkg.stamp(row['at'], by: row['author'] as String);
      if (stamp != null) changes[e.key] = (row, stamp);
    }
    return changes;
  }

  Future<void> _receive(
    GroupNotebookState state,
    _Scope scope,
    GroupNotebookCircleState local,
    _Package pkg,
    Map<String, NotebookJson> ids,
    String me,
  ) async {
    final aliases = pkg.aliases;
    if (!scope.admits(aliases, private: pkg.restricted)) return;
    final definition = pkg.definition;
    if (definition == null) return;
    final deleting = definition['deleted'] == true;
    final data = optionalNotebookJson(definition['data']);
    final stamp = pkg.stamp(definition['at']);
    if (definition.containsKey('at') && stamp == null) return;
    if (deleting && (stamp == null || pkg.places) || !deleting && data == null) return;
    if (!await _allowed(scope, pkg)) return;
    if (!deleting && !await GroupNotebookMedia.complete(pkg.entries, pkg.media)) {
      return;
    }
    final changes = deleting
        ? const <String, (NotebookJson, GroupNotebookStamp)>{}
        : await _entryChanges(scope, local, pkg);
    final candidates = local.books.values.where((b) {
      if (b.places != pkg.places) return false;
      if (b.aliases.any(aliases.contains)) return true;
      final prior = state.legacyEntries[b.definition.local];
      return !deleting && !pkg.places && prior != null && prior.any(pkg.evidence.contains);
    }).toSet();
    if (candidates.length > 1) {
      local.conflicts.add('association:${pkg.uuid}');
      return;
    }
    var binding = candidates.firstOrNull;
    if (binding == null) {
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
    final combined = {...previousAliases, ...aliases};
    if (combined.length > 256) return;
    if (!binding.places &&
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
      linkedOrigin: ids[id]?['linked_origin'] == true,
    )) {
      return;
    }
    if (deleting) {
      if (associated &&
          book != null &&
          binding.definition.visible &&
          binding.definition.precedes(stamp!) &&
          book.rev == binding.definition.rev) {
        await _deleteBook(state, scope, local, pkg, binding, book, stamp);
      }
      return;
    }
    binding.aliases.addAll(aliases);

    final template = notebookJson(data!['def']);
    final recovery = notebooks is NotebookRecovery ? notebooks as NotebookRecovery : null;
    GroupNotebookStamp? change;
    if (!pkg.places && (book == null || stamp != null && binding.definition.precedes(stamp))) {
      final newerEntry = changes.values
          .where((change) => change.$1['deleted'] != true)
          .map((change) => change.$2)
          .fold<GroupNotebookStamp?>(null, (a, b) => a == null || a.compareTo(b) < 0 ? b : a);
      change = stamp ?? GroupNotebookStamp(0, pkg.author);
      if (binding.definition.deleted && newerEntry != null && change.compareTo(newerEntry) < 0) change = newerEntry;
      if (binding.definition.deleted && !binding.definition.precedes(change)) return;
      if (book != null && book.rev != binding.definition.rev) return;
      await state.save();
      if (!await _allowed(scope, pkg)) return;
      if (book == null && binding.definition.deleted && recovery != null) {
        final held = (await recovery.heldSyncIds()).heldBooks.values.where((n) => n.id == id).firstOrNull;
        if (held != null) {
          final restoring = definition['restored'] == true && stamp != null && binding.definition.precedes(stamp);
          if (!restoring || !await _restoreHeld(scope, pkg, binding.definition, me, kind: 'notebook')) {
            _fields(binding, pkg.author, template['fields'] as List, held, preferLegacyLabels: !associated);
            await _receiveEntries(state, scope, local, pkg, binding, held, changes, me, heldBook: true);
            return;
          }
          book = await notebooks.storedNotebook(id);
          final live = {for (final entry in await notebooks.entries(id)) entry.id: entry.rev};
          for (final version in binding.entries.values) {
            version.rev = live[version.local] ?? 0;
          }
        }
      }
    }
    final mapped = _fields(binding, pkg.author, template['fields'] as List, book, preferLegacyLabels: !associated);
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
      binding.definition.holding = null;
      binding.definition.deleted = false;
      binding.definition.restored = restored;
      binding.private = book.private;
    }
    if (book == null) return;
    binding.definition.visible = true;
    await _receiveEntries(state, scope, local, pkg, binding, book, changes, me);
  }

  Future<void> _receiveEntries(
    GroupNotebookState state,
    _Scope scope,
    GroupNotebookCircleState local,
    _Package pkg,
    GroupNotebookBinding binding,
    Notebook book,
    Map<String, (NotebookJson, GroupNotebookStamp)> changes,
    String me, {
    bool heldBook = false,
  }) async {
    for (final e in changes.entries) {
      try {
        final (row, stamp) = e.value;
        await _receiveEntry(state, scope, local, pkg, binding, book, e.key, row, stamp, me, heldBook: heldBook);
      } on Object catch (e) {
        log?.call('Group notebook entry deferred (${e.runtimeType})');
      }
    }
    await state.save();
  }

  List<NotebookJson> _fields(
    GroupNotebookBinding binding,
    String author,
    List templateFields,
    Notebook? book, {
    required bool preferLegacyLabels,
  }) {
    final fields = binding.fieldMaps.putIfAbsent(author, () => {});
    final here = book?.def.fields ?? const <LogField>[];
    final used = {
      for (final field in here)
        if (field.fid != null) field.fid!,
      ...fields.values,
    };
    final resolved = <String>{};
    final out = <NotebookJson>[];
    for (final raw in templateFields) {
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

  NotebookJson _receipt(_Scope scope, GroupNotebookStamp stamp, {required bool restored, NotebookJson? wire}) => {
    'group': scope.group,
    ...stamp.toJson(),
    if (restored) 'restored': true,
    'wire': ?wire,
  };

  /// A signed restore can release the matching snapshot in this group.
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
    String me, {
    required bool heldBook,
  }) async {
    var version = binding.entries[portable];
    final recovery = notebooks is NotebookRecovery ? notebooks as NotebookRecovery : null;
    if (version == null) {
      final current = await notebooks.entry(portable);
      final elsewhere = state.circles.values.any(
        (circle) => circle.books.values.any(
          (other) => other.definition.local != book.id && other.entries.values.any((entry) => entry.local == portable),
        ),
      );
      final heldElsewhere = current == null && !elsewhere ? await recovery?.heldSyncEntry(portable) : null;
      final id =
          (current == null && !elsewhere && (heldElsewhere == null || heldElsewhere.book.id == book.id)) ||
              current?.notebookId == book.id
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
        await _hold(state, scope, pkg, version, stamp, IncomingNotebookDeleteKind.entry, {
          entry.id: entry.rev,
        }, tombstone: row);
      } else if (entry == null && binding.definition.visible && await _allowed(scope, pkg)) {
        version.stamp = stamp;
        version.holding = null;
        version.tombstone = row;
        version.deleted = true;
        version.restored = false;
        version.private = version.private || row['restricted'] == true;
        version.rev = 0;
        version.visible = false;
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
    final draftId = groupDerivedUuid('group-held-entry-edit-v2', [
      scope.group,
      version.local,
      stamp.author,
      '${stamp.at}',
    ]);
    final priorDraft = await notebooks.entry(draftId);
    if (priorDraft?.private == true && priorDraft?.draft == true) return;
    final restored = row['restored'] == true;
    var held = entry == null ? await recovery?.heldSyncEntry(version.local) : null;
    // The recorded stamp also covers drafts created with a batch-dependent ID.
    if (entry == null && held == null && version.conflictStamp?.compareTo(stamp) == 0) return;
    if (heldBook && held == null) return;
    if (!heldBook &&
        restored &&
        held != null &&
        await _restoreHeld(scope, pkg, version, me, kind: book.savedPlaces ? 'place' : 'entry', parent: book.id)) {
      entry = await notebooks.entry(version.local);
      held = null;
    }
    if (held != null && (version.conflictStamp?.compareTo(stamp) ?? -1) >= 0) return;
    _fields(binding, stamp.author, row['fields'] as List, book, preferLegacyLabels: stamp.author != pkg.author);
    await state.save();
    if (!await _allowed(scope, pkg)) return;
    final destination = heldBook ? await _heldEditBook(book) : book;
    final saved = await GroupNotebookMedia.receive(
      wire: data,
      book: destination,
      entry: held == null ? version.local : draftId,
      salt: state.photoSalt,
      media: pkg.media,
      fields: binding.fieldMaps[stamp.author] ?? const {},
      store: (id, bytes) async {
        await storePhoto(id, bytes);
        if (!await (await notebooks.photoFile(id)).exists()) {
          throw StateError('Group notebook photo could not be stored');
        }
      },
      allowed: () => _allowed(scope, pkg),
    );
    if (saved == null || !await _allowed(scope, pkg)) return;
    if (held != null) {
      final label = held.entry.title?.trim();
      final title = label == null || label.isEmpty ? 'Edit to a deleted entry' : 'Edit to a deleted entry: $label';
      await notebooks.saveEntry(
        id: draftId,
        notebookId: destination.id,
        occurredAt: saved['occurred_at'] as String,
        title: String.fromCharCodes(title.runes.take(200)),
        body: saved['body'] as String?,
        values: notebookJson(saved['values']),
        place: NbPlace.fromJson(saved['place']),
        photos: [for (final photo in saved['photos'] as List) NbPhoto.fromJson(photo as Map)],
        draft: true,
        private: true,
        props: optionalNotebookJson(saved['props']) ?? const {},
        syncEdit: (
          entryId: version.local,
          batchId: held.batchId,
          title: saved['title'] as String?,
          fullContent: true,
          completePhotos: true,
        ),
      );
      version.conflictStamp = stamp;
      local.conflicts.add('held-entry:${binding.uuid}:$portable');
      return;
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
      'receipt': _receipt(scope, stamp, restored: restored, wire: row),
    });
    version.rev = result['rev'] as int;
    version.stamp = stamp;
    version.holding = null;
    version.tombstone = null;
    version.conflictStamp = null;
    version.deleted = false;
    version.restored = restored;
    version.private = saved['private'] == true;
    version.visible = true;
  }

  Future<Notebook> _heldEditBook(Notebook original) async {
    final id = groupDerivedUuid('group-held-notebook-edits', [original.id]);
    final known = await notebooks.storedNotebook(id);
    if (known != null) {
      if (!known.private) throw StateError('The group recovery draft notebook must be private');
      return known;
    }
    final base = '${String.fromCharCodes(original.name.runes.take(50))} (sync edits)';
    var name = base;
    for (var suffix = 2; notebooks.nameTaken(name); suffix++) {
      name = '$base $suffix';
    }
    return notebooks.saveNotebook(
      id: id,
      template: original.template,
      def: original.def.copyWith(name: name),
      private: true,
      map: false,
    );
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
    Map<String, int> expected, {
    NotebookJson? tombstone,
  }) async {
    final hold = holdDelete;
    if (hold == null) return;
    final previousTombstone = version.tombstone;
    version.holding = stamp;
    version.tombstone = tombstone;
    var committed = false;
    late final DeletedNotebookBatch batch;
    try {
      await state.save();
      final authorization = await exchange('group_notebook_check', {
        ...scope.request,
        ...pkg.check,
        if (stamp.author != pkg.author) 'entry_author': stamp.author,
      });
      if (authorization['allowed'] != true) return;
      batch = await hold(
        version.local,
        kind: kind,
        expectedEntries: expected,
        attribution: GroupDeleteAttribution(
          memberId: stamp.author,
          memberName: authorization['member_name'] as String? ?? pkg.memberName,
          groupId: scope.group,
          groupName: pkg.groupName,
        ),
      );
      version.stamp = stamp;
      version.tombstone = tombstone;
      version.deleted = true;
      version.restored = false;
      version.private = version.private || tombstone?['restricted'] == true;
      version.rev = 0;
      version.visible = false;
      committed = true;
    } finally {
      version.holding = null;
      if (!committed) version.tombstone = previousTombstone;
      await state.save();
    }
    await notebooks.reload();
    log?.call(batch.incomingDeleteLog);
    final text = batch.incomingDeleteActivity;
    if (text != null) activity?.call(text, batch.key);
  }
}
