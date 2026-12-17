import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../../files.dart' show writeStringAtomic;
import '../notebook_model.dart';
import 'formats.dart' show folderName;

typedef NotebookJson = Map<String, dynamic>;

final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
final _entry = RegExp(r'^[a-zA-Z0-9-]{1,64}$');
final _digest = RegExp(r'^[0-9a-f]{64}$');

bool groupNotebookUuid(Object? value) => value is String && _uuid.hasMatch(value);
bool groupNotebookEntryId(Object? value) => value is String && _entry.hasMatch(value);
bool groupNotebookDigest(Object? value) => value is String && _digest.hasMatch(value);

NotebookJson notebookJson(Object? value) => (value as Map).cast<String, dynamic>();
NotebookJson? optionalNotebookJson(Object? value) => value is Map ? notebookJson(value) : null;

String groupDerivedUuid(String namespace, List<String> values) {
  final digest = sha256.convert(utf8.encode(jsonEncode([namespace, ...values]))).toString();
  return '${digest.substring(0, 8)}-${digest.substring(8, 12)}-8${digest.substring(13, 16)}'
      '-8${digest.substring(17, 20)}-${digest.substring(20, 32)}';
}

String groupRandomUuid() {
  final random = Random.secure();
  final seed = List.generate(32, (_) => random.nextInt(256));
  return groupDerivedUuid('local', [base64UrlEncode(seed)]);
}

class GroupNotebookStamp implements Comparable<GroupNotebookStamp> {
  const GroupNotebookStamp(this.at, this.author);
  final int at;
  final String author;

  @override
  int compareTo(GroupNotebookStamp other) {
    final compared = at.compareTo(other.at);
    return compared == 0 ? author.compareTo(other.author) : compared;
  }

  NotebookJson toJson() => {'at': at, 'author': author};
  static GroupNotebookStamp? decode(Object? value) => switch (value) {
    {'at': final int at, 'author': final String author} => GroupNotebookStamp(at, author),
    _ => null,
  };
}

/// An entry or definition, with the last local revision accounted for.
class GroupNotebookVersion {
  GroupNotebookVersion(
    this.local, {
    this.rev = 0,
    this.visible = false,
    this.stamp,
    this.deleted = false,
    this.restored = false,
    this.holding,
    this.tombstone,
    this.conflictStamp,
    this.private = false,
  });

  final String local;
  int rev;
  bool visible;
  GroupNotebookStamp? stamp;
  bool deleted;
  bool restored;
  bool private;
  GroupNotebookStamp? holding;
  NotebookJson? tombstone;
  GroupNotebookStamp? conflictStamp;

  bool precedes(GroupNotebookStamp other) => stamp == null || stamp!.compareTo(other) < 0;

  void clampFutureStamps(int latest) {
    GroupNotebookStamp? clamp(GroupNotebookStamp? value) =>
        value != null && value.at > latest ? GroupNotebookStamp(latest, value.author) : value;
    stamp = clamp(stamp);
    holding = clamp(holding);
    conflictStamp = clamp(conflictStamp);
  }

  factory GroupNotebookVersion.fromJson(NotebookJson json) => GroupNotebookVersion(
    json['local'] as String,
    rev: json['rev'] as int,
    visible: json['visible'] == true,
    stamp: GroupNotebookStamp.decode(json['stamp']),
    deleted: json['deleted'] == true,
    restored: json['restored'] == true,
    holding: GroupNotebookStamp.decode(json['holding']),
    tombstone: optionalNotebookJson(json['tombstone']),
    conflictStamp: GroupNotebookStamp.decode(json['conflict_stamp']),
    private: json['private'] == true,
  );

  NotebookJson toJson() => {
    'local': local,
    'rev': rev,
    'visible': visible,
    'stamp': stamp?.toJson(),
    'deleted': deleted,
    if (restored) 'restored': true,
    'private': private,
    if (holding != null) 'holding': holding!.toJson(),
    if (tombstone != null) 'tombstone': tombstone,
    if (conflictStamp != null) 'conflict_stamp': conflictStamp!.toJson(),
  };
}

class GroupNotebookBinding {
  GroupNotebookBinding(
    this.definition,
    this.seed, {
    required this.places,
    Set<String>? aliases,
    Map<String, GroupNotebookVersion>? entries,
  }) : aliases = aliases ?? {seed},
       entries = entries ?? {};

  final GroupNotebookVersion definition;
  final String seed;
  final bool places;
  bool private = false;
  final Set<String> aliases;
  final Map<String, GroupNotebookVersion> entries;
  final Map<String, Map<String, String>> fieldMaps = {};

  String get uuid => (aliases.toList()..sort()).first;

  factory GroupNotebookBinding.fromJson(NotebookJson json) =>
      GroupNotebookBinding(
          GroupNotebookVersion.fromJson(notebookJson(json['definition'])),
          json['seed'] as String,
          places: json['places'] == true,
          aliases: (json['aliases'] as List).cast<String>().toSet(),
          entries: {
            for (final e in notebookJson(json['entries']).entries)
              e.key: GroupNotebookVersion.fromJson(notebookJson(e.value)),
          },
        )
        ..fieldMaps.addAll({
          for (final row in (optionalNotebookJson(json['field_maps']) ?? const <String, dynamic>{}).entries)
            row.key: notebookJson(row.value).cast<String, String>(),
        })
        ..private = json['private'] == true;

  NotebookJson toJson() => {
    'definition': definition.toJson(),
    'seed': seed,
    'places': places,
    'private': private,
    'aliases': aliases.toList()..sort(),
    'entries': {for (final e in entries.entries) e.key: e.value.toJson()},
    'field_maps': fieldMaps,
  };
}

class GroupNotebookCircleState {
  final Map<String, GroupNotebookBinding> books = {};
  final Set<String> conflicts = {};
  List<NotebookJson> history = const [];

  GroupNotebookCircleState();

  GroupNotebookCircleState.fromJson(NotebookJson json) {
    for (final e in notebookJson(json['books']).entries) {
      books[e.key] = GroupNotebookBinding.fromJson(notebookJson(e.value));
    }
    conflicts.addAll((json['conflicts'] as List).cast<String>());
    history = (json['history'] as List? ?? const []).map(notebookJson).toList();
  }

  NotebookJson toJson() => {
    'books': {for (final b in books.entries) b.key: b.value.toJson()},
    'conflicts': conflicts.toList()..sort(),
    if (history.isNotEmpty) 'history': history,
  };
}

class GroupNotebookState {
  GroupNotebookState(this.file);

  final File file;
  String photoSalt = groupRandomUuid();
  bool legacyChecked = false;
  final Map<String, GroupNotebookCircleState> circles = {};
  final Map<String, Set<String>> legacyEntries = {};
  final Map<String, String?> legacyDeletes = {};

  Future<void> load() async {
    if (!await file.exists()) return;
    final data = notebookJson(jsonDecode(await file.readAsString()));
    if (data['version'] != 1) throw const FormatException('Unsupported group notebook state');
    photoSalt = data['photo_salt'] as String;
    legacyChecked = data['legacy_checked'] == true;
    for (final scope in notebookJson(data['circles']).entries) {
      circles[scope.key] = GroupNotebookCircleState.fromJson(notebookJson(scope.value));
    }
    for (final row in notebookJson(data['legacy_entries']).entries) {
      legacyEntries[row.key] = (row.value as List).cast<String>().toSet();
    }
    legacyDeletes.addAll(notebookJson(data['legacy_deletes']).cast<String, String?>());
  }

  Future<void> save() async {
    await file.parent.create(recursive: true);
    await writeStringAtomic(
      file,
      jsonEncode({
        'version': 1,
        'photo_salt': photoSalt,
        'legacy_checked': legacyChecked,
        'circles': {for (final s in circles.entries) s.key: s.value.toJson()},
        'legacy_entries': {for (final row in legacyEntries.entries) row.key: row.value.toList()..sort()},
        'legacy_deletes': legacyDeletes,
      }),
    );
  }

  /// Reconciliation evidence comes from an actual local linked entry
  /// association. A folder name narrows the evidence but never identifies a book.
  Future<void> migrate(
    Directory? share,
    File linkedState,
    List<Notebook> books,
    Future<List<NbEntry>> Function(String) entries,
    Map<String, NotebookJson> identities,
  ) async {
    if (legacyChecked) return;
    if (share != null) {
      final definitions = await _read(File('${share.path}/.cache/notebooks.json'));
      final linked = await _read(linkedState);
      final known = {
        for (final row in (definitions?['notebooks'] as List? ?? const []).whereType<Map>())
          if (row['id'] is String && row['def'] is Map) row['id'] as String: (row['def'] as Map)['name'],
      };
      final items = optionalNotebookJson(linked?['items']) ?? const {};
      for (final book in books) {
        final name = known[book.id];
        final paths = {folderName(book.name), if (name is String) folderName(name)};
        final found = <String>{};
        for (final entry in await entries(book.id)) {
          final seen = optionalNotebookJson(items[entry.id]);
          final path = seen?['path'];
          if (path is String && paths.contains(path.split('/').first) && seen?['imp'] == null) {
            found.add(entry.id);
          }
        }
        if (found.isNotEmpty) legacyEntries[book.id] = found;
      }
      final markers = Directory('${share.path}/_deleted');
      if (await markers.exists()) {
        await for (final marker in markers.list(followLinks: false)) {
          if (marker is! File || !marker.uri.pathSegments.last.endsWith('.json')) continue;
          final name = marker.uri.pathSegments.last;
          final json = await _read(marker);
          final local = json?['notebook'];
          // Local legacy bookkeeping only. Old markers contain no proof of
          // authorization to delete anything in a group.
          legacyDeletes[name] = local is String && known.containsKey(local)
              ? (identities[local]?['sync_id'] as String?)
              : null;
          if (!name.startsWith('notebook-')) {
            final entry = name.substring(0, name.length - 5);
            final matches = legacyEntries.entries.where((book) => book.value.contains(entry)).toList();
            if (matches.length == 1) {
              legacyDeletes[name] = identities[matches.single.key]?['sync_id'] as String?;
            }
          }
        }
      }
    }
    legacyChecked = true;
    await save();
  }

  static Future<NotebookJson?> _read(File source) async {
    if (!await source.exists()) return null;
    try {
      return optionalNotebookJson(jsonDecode(await source.readAsString()));
    } on FormatException {
      return null;
    }
  }
}
