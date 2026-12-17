import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../notebook_model.dart';
import '../notebook_store.dart';
import 'group_notebook_state.dart';

typedef StoreGroupNotebookPhoto = Future<void> Function(String id, Uint8List bytes);

Map<String, dynamic>? portablePlace(NbPlace? place) => place == null ? null : (place.toJson()..remove('key'));

class GroupNotebookMedia {
  GroupNotebookMedia(this.store);

  final NotebookStore store;
  final Map<String, (String, String)?> _sources = {};

  static Set<Object?> digests(NotebookJson row, {required Object? fields}) {
    final data = optionalNotebookJson(row['data']);
    if (data == null) return {};
    final photoFields = {
      for (final f in (fields is List ? fields : const []).whereType<Map>())
        if (f['type'] == 'photo') f['fid'],
    };
    final values = optionalNotebookJson(data['values']) ?? const {};
    return {
      for (final photo in (data['photos'] as List? ?? const []).whereType<Map>()) photo['digest'],
      for (final field in photoFields)
        if (values[field] case final List photos) ...photos,
    };
  }

  /// Reject a claim without its corresponding content before importing even
  /// the definition. The bundle owns its files independently of local photos.
  static Future<bool> complete(
    NotebookJson definition,
    NotebookJson entries,
    Map<String, String> media, {
    required bool signedEntries,
  }) async {
    final required = {
      for (final row in entries.values.map(optionalNotebookJson).nonNulls)
        ...digests(row, fields: signedEntries ? row['fields'] : definition['fields']),
    };
    if (required.length != media.length) return false;
    for (final digest in required) {
      final path = media[digest];
      if (!groupNotebookDigest(digest) || path == null) return false;
      final file = File(path);
      if (!await file.exists() || (await sha256.bind(file.openRead()).first).toString() != digest) return false;
    }
    return true;
  }

  Future<String?> _digest(String id) async {
    if (!_sources.containsKey(id)) {
      final file = await store.photoFile(id);
      if (await file.exists()) {
        final hash = (await sha256.bind(file.openRead()).first).toString();
        _sources[id] = (hash, file.path);
      } else {
        _sources[id] = null;
      }
    }
    return _sources[id]?.$1;
  }

  /// Only a positive attachment ownership row for this entry gives access.
  /// A mentioned photo ID is never enough, even if its bytes are present.
  Future<({NotebookJson data, Map<String, String> paths})?> project(
    Notebook book,
    NbEntry entry,
    Map<String, String> owners,
  ) async {
    final used = <String, String>{};
    Future<String?> attach(String id) async {
      if (!groupNotebookEntryId(id) || owners[id] != entry.id) return null;
      final digest = await _digest(id);
      if (digest != null) used[digest] = _sources[id]!.$2;
      return digest;
    }

    final photos = <NotebookJson>[];
    for (final p in entry.photos) {
      final digest = await attach(p.id);
      if (digest == null) return null;
      photos.add({'digest': digest, 'width': ?p.width, 'height': ?p.height, 'bytes': ?p.bytes});
    }
    final values = <String, dynamic>{};
    for (final field in book.def.fields) {
      final value = entry.values[field.fid];
      if (value == null) continue;
      if (field.type == FieldType.photo) {
        if (value is! List) return null;
        final digests = <String>[];
        for (final id in value) {
          if (id is! String) return null;
          final digest = await attach(id);
          if (digest == null) return null;
          digests.add(digest);
        }
        values[field.fid!] = digests;
      } else if (field.type == FieldType.place) {
        values[field.fid!] = portablePlace(NbPlace.fromJson(value));
      } else {
        values[field.fid!] = value;
      }
    }
    return (
      paths: used,
      data: {
        'occurred_at': entry.occurredAt,
        'title': ?entry.title,
        'body': ?entry.body,
        'private': entry.private,
        'values': values,
        'place': ?portablePlace(entry.place),
        'photos': photos,
        'props': entry.props,
      },
    );
  }

  /// Store no bytes until every referenced file is present and verified. IDs
  /// are local to this entry and cannot name a pre-existing peer-selected file.
  static Future<NotebookJson?> receive({
    required NotebookJson wire,
    required Notebook book,
    required String entry,
    required String salt,
    required Map<String, String> media,
    required Map<String, String> fields,
    required StoreGroupNotebookPhoto store,
    required Future<bool> Function() allowed,
  }) async {
    final pending = <String, Uint8List>{};
    final bytesByDigest = <String, Uint8List>{};
    Future<String?> attach(Object? digest, String slot) async {
      if (!groupNotebookDigest(digest) || !media.containsKey(digest)) return null;
      final hash = digest as String;
      final cached = bytesByDigest[hash];
      final bytes = cached ?? await File(media[hash]!).readAsBytes();
      if (cached == null && sha256.convert(bytes).toString() != hash) return null;
      bytesByDigest[hash] = bytes;
      final id = groupDerivedUuid('group-photo', [salt, book.id, entry, slot, hash]);
      pending[id] = bytes;
      return id;
    }

    final photos = <NotebookJson>[];
    final wirePhotos = wire['photos'];
    if (wirePhotos is! List) return null;
    for (final p in wirePhotos) {
      if (p is! Map) return null;
      final id = await attach(p['digest'], 'photo ${photos.length}');
      if (id == null) return null;
      photos.add({'id': id, 'width': p['width'], 'height': p['height'], 'bytes': p['bytes']});
    }
    final values = <String, dynamic>{};
    for (final value in notebookJson(wire['values']).entries) {
      final fid = fields[value.key];
      final field = book.def.fields.where((f) => f.fid == fid).firstOrNull;
      if (field == null) return null;
      if (field.type == FieldType.photo) {
        if (value.value is! List) return null;
        final photos = <String>[];
        for (final digest in value.value as List) {
          final id = await attach(digest, '$fid ${photos.length}');
          if (id == null) return null;
          photos.add(id);
        }
        values[fid!] = photos;
      } else if (field.type == FieldType.place) {
        values[fid!] = portablePlace(NbPlace.fromJson(value.value));
      } else {
        values[fid!] = value.value;
      }
    }
    if (!await allowed()) return null;
    for (final photo in pending.entries) {
      await store(photo.key, photo.value);
    }
    return {
      'id': entry,
      'notebook_id': book.id,
      'occurred_at': wire['occurred_at'],
      'title': wire['title'],
      'body': wire['body'],
      'private': wire['private'] == true,
      'values': values,
      'place': portablePlace(NbPlace.fromJson(wire['place'])),
      'photos': photos,
      'props': wire['props'],
    };
  }
}
