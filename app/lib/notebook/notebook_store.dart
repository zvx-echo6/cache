import 'dart:io';
import 'dart:typed_data';

import 'notebook_model.dart';

enum IncomingNotebookDeleteKind { entry, notebook }

/// The authenticated origin of an incoming delete. Null device details mean
/// the share could not identify the writer. A local delete has no attribution.
sealed class DeleteAttribution {
  const DeleteAttribution();

  static DeleteAttribution? fromJson(Object? json) => switch (json) {
    {'type': 'device', 'device_id': final String? id, 'device_name': final String? name} => DeviceDeleteAttribution(id: id, name: name),
    {'type': 'group', 'member_id': final String member, 'member_name': final String name,
      'group_id': final String group, 'group_name': final String groupName} => GroupDeleteAttribution(
        memberId: member, memberName: name, groupId: group, groupName: groupName),
    _ => null,
  };

  Map<String, Object?> toJson();

  String get parentText => switch (this) {
    DeviceDeleteAttribution(name: final name?) => 'Deleted by $name',
    DeviceDeleteAttribution() => 'Deleted on another device',
    GroupDeleteAttribution(:final memberName, :final groupName) => 'Deleted by $memberName · $groupName',
  };

  String activityText(String item) => switch (this) {
    DeviceDeleteAttribution(name: final name?) => '$name deleted $item · Restore it from Recently deleted',
    DeviceDeleteAttribution() => 'Another device deleted $item · Restore it from Recently deleted',
    GroupDeleteAttribution(:final memberName, :final groupName) => '$memberName deleted $item in $groupName · Restore it from Recently deleted',
  };
}

final class DeviceDeleteAttribution extends DeleteAttribution {
  const DeviceDeleteAttribution({this.id, this.name});

  final String? id, name;

  @override
  Map<String, Object?> toJson() => {'type': 'device', 'device_id': id, 'device_name': name};
}

final class GroupDeleteAttribution extends DeleteAttribution {
  const GroupDeleteAttribution({required this.memberId, required this.memberName, required this.groupId, required this.groupName});

  final String memberId, memberName, groupId, groupName;

  @override
  Map<String, Object?> toJson() => {
    'type': 'group', 'member_id': memberId, 'member_name': memberName, 'group_id': groupId, 'group_name': groupName,
  };
}

/// The information Storage needs without loading the retained content.
class DeletedNotebookBatch {
  DeletedNotebookBatch.fromJson(Map json)
      : id = json['id'] as String,
        kind = json['kind'] as String,
        objectId = json['object_id'] as String,
        parentId = json['parent_id'] as String?,
        title = json['title'] as String?,
        parentTitle = json['parent_title'] as String?,
        attribution = DeleteAttribution.fromJson(json['attribution']),
        private = json['private'] as bool,
        withLaterEdit = json['with_later_edit'] == true,
        deletedAt = DateTime.fromMillisecondsSinceEpoch(json['deleted_at'] as int, isUtc: true),
        expiresAt = DateTime.fromMillisecondsSinceEpoch(json['expires_at'] as int, isUtc: true),
        entryCount = json['entry_count'] as int,
        bytes = json['bytes'] as int;

  final String id, kind, objectId;
  final String? title, parentId, parentTitle;
  final DeleteAttribution? attribution;
  final bool private;
  final bool withLaterEdit;
  final DateTime deletedAt, expiresAt;
  final int entryCount, bytes;

  String get key => 'notebook:$id';

  String? get incomingDeleteActivity {
    final label = switch ((private, kind)) {
      (true, 'notebook') => 'a private notebook',
      (true, _) => 'a private entry',
      (false, _) when title?.trim().isNotEmpty == true => title!,
      (false, 'notebook') => 'a notebook',
      (false, 'place') => 'a saved place',
      _ => 'an entry',
    };
    return attribution?.activityText(label);
  }

  String get incomingDeleteLog {
    final origin = switch (attribution) {
      DeviceDeleteAttribution(:final id) => 'by=${id ?? '-'} member=- group=-',
      GroupDeleteAttribution(:final memberId, :final groupId) => 'by=- member=$memberId group=$groupId',
      _ => 'by=- member=- group=-',
    };
    return 'delete held: key=linked:$id kind=$kind $origin '
        'deleted_at=${deletedAt.toIso8601String()} expires_at=${expiresAt.toIso8601String()}';
  }
}

/// The app and host share the recovery call and result shapes. Each owner
/// supplies its local policy and updates its own state after a live change.
mixin NotebookRecovery {
  Future<Map<String, dynamic>> recoveryCall(String op, Map<String, dynamic> args);

  Future<({Set<String> entries, Set<String> notebooks, Set<String> attachments, Map<String, String> sharedPhotos, Map<String, Notebook> heldBooks})> heldSyncIds() async {
    final ids = await recoveryCall('recovery_sync_ids', const {});
    Set<String> getIds(String key) => (ids[key] as List? ?? const []).cast<String>().toSet();
    final books = (ids['notebook_defs'] as List? ?? const []).cast<Map>().map(Notebook.fromJson);
    return (
      entries: getIds('entries'), notebooks: getIds('notebooks'), attachments: getIds('attachments'),
      sharedPhotos: (ids['shared_photos'] as Map? ?? const {}).cast<String, String>(),
      heldBooks: {for (final book in books) book.name: book},
    );
  }

  Future<({String batchId, Notebook book, NbEntry entry, DateTime? expiresAt})?> heldSyncEntry(String id) async {
    final row = await recoveryCall('recovery_sync_entry', {'id': id});
    if (row['entry'] is! Map) return null;
    return (
      batchId: row['batch_id'] as String,
      book: Notebook.fromJson(row['notebook'] as Map),
      entry: NbEntry.fromJson(row['entry'] as Map),
      expiresAt: row['expires_at'] is int ? DateTime.fromMillisecondsSinceEpoch(row['expires_at'] as int, isUtc: true) : null,
    );
  }

  Future<DeletedNotebookBatch> deleteEntryToBatch(String id) => _deleteToBatch('entry_delete', id);
  Future<DeletedNotebookBatch> deleteNotebookToBatch(String id) => _deleteToBatch('notebook_delete', id);
  Future<DeletedNotebookBatch> deleteSavedPlaceToBatch(String key) => _deleteToBatch('place_delete', key);

  /// Shared by linked-device and group sync after their conflict checks.
  /// When supplied, [expectedEntries] guards the observed entry revisions in
  /// the same transaction that moves the item to recovery.
  Future<DeletedNotebookBatch> holdIncomingDelete(String id, {
    required IncomingNotebookDeleteKind kind,
    required DeleteAttribution attribution,
    Map<String, int>? expectedEntries,
  }) => _deleteToBatch(kind == IncomingNotebookDeleteKind.notebook ? 'notebook_delete' : 'entry_delete', id,
      attribution: attribution, expectedEntries: expectedEntries);

  Future<DeletedNotebookBatch> _deleteToBatch(String op, String id, {DeleteAttribution? attribution, Map<String, int>? expectedEntries}) async =>
      DeletedNotebookBatch.fromJson((await recoveryCall(op, {
        'id': id,
        if (attribution != null) 'attribution': attribution.toJson(),
        'expected_entries': ?expectedEntries,
      }))['batch'] as Map);

  Future<List<DeletedNotebookBatch>> listDeletedBatches() async => (await deletedBatchStatus()).batches;

  Future<({List<DeletedNotebookBatch> batches, bool filesPending, DateTime? serverNow})> deletedBatchStatus() async {
    final result = await recoveryCall('recovery_list', const {});
    return (
      batches: [for (final json in result['batches'] as List) DeletedNotebookBatch.fromJson(json as Map)],
      filesPending: (result['files_pending'] as int? ?? 0) > 0,
      serverNow: result['server_now'] is int ? DateTime.fromMillisecondsSinceEpoch(result['server_now'] as int, isUtc: true) : null,
    );
  }

  /// A conflict or expired deadline is reported by the core as a
  /// CacheSearchException with a specific reason. The batch remains held.
  Future<DeletedNotebookBatch> restoreDeletedBatch(String id) async =>
      DeletedNotebookBatch.fromJson((await recoveryCall('recovery_restore', {'id': id}))['restored'] as Map);

  Future<int> purgeDeletedBatch(String id) => _purge('recovery_purge', {'id': id});
  Future<int> purgeAllDeletedBatches() => _purge('recovery_purge_all');
  Future<int> purgeExpiredDeletedBatches() => _purge('recovery_purge_expired');

  Future<int> _purge(String op, [Map<String, dynamic> args = const {}]) async =>
      (await recoveryCall(op, args))['purged'] as int;
}

/// Explicit permanent removal, for example an unused Discover starter.
abstract interface class PermanentNotebookDeletion {
  Future<void> deleteEntryPermanently(String id);
  Future<void> deleteNotebookPermanently(String id);
}

/// Metadata written atomically with a local draft of an incoming sync edit.
typedef HeldSyncEdit = ({
  String entryId, String batchId, String? title, bool fullContent, bool completePhotos,
});

Map<String, dynamic> heldSyncEditJson(HeldSyncEdit edit) => {
  'id': edit.entryId, 'batch_id': edit.batchId, 'title': edit.title,
  'full_content': edit.fullContent, 'complete_photos': edit.completePhotos,
};

/// What the notebook sync engine needs of the app's notebooks, and nothing of Flutter: the phone's [NotebookState] implements it,
/// and the Dart helper on a server gives the engine one backed by the core. The engine's reads (`notebooks`, `notebook`, `journal`,
/// `nameTaken`, `entries`, `entry`) answer from what the store has now, after [reload]; its writes go through [saveNotebook],
/// [ensureSavedPlaces], [saveEntry] and [deleteEntry]. The private notebooks "Include in sync and sharing" switches are not here:
/// the engine is told them when it is made.
abstract class NotebookStore {
  /// Every notebook, as of the last [reload] or write.
  List<Notebook> get notebooks;

  /// Notebook [id], or null.
  Notebook? notebook(String id);

  /// The Journal notebook (the most recently used one of the Journal template), or null.
  Notebook? get journal;

  /// Whether a notebook already has this name ([exceptId] excepted), spaces and case ignored.
  bool nameTaken(String name, {String? exceptId});

  /// Reads the notebooks again from the store.
  Future<void> reload();

  /// Saves a notebook (a new one when [id] is null) and returns it as stored.
  /// [linkedImport] records the origin when Linked creates the notebook.
  Future<Notebook> saveNotebook({String? id, String? template, required NotebookDef def, bool? private, bool? map, String? templateRef, bool linkedImport = false});

  /// Notebook [id] as the store has it now (not the list read last); null when there is none.
  Future<Notebook?> storedNotebook(String id);

  /// Deletes notebook [id] and its entries (notebook sync: a notebook deleted on another device, once it holds no entries).
  Future<void> deleteNotebook(String id);

  /// The saved places' notebook, made the first time.
  Future<Notebook> ensureSavedPlaces({bool linkedImport = false});

  /// A notebook's entries, drafts included: all of them.
  Future<List<NbEntry>> entries(String notebookId);

  /// Entry [id], or null.
  Future<NbEntry?> entry(String id);

  /// Saves the whole entry (a new one when [id] is null) and returns it as stored.
  Future<NbEntry> saveEntry({
    String? id,
    required String notebookId,
    required String occurredAt,
    String? title,
    String? body,
    Map<String, dynamic> values = const {},
    NbPlace? place,
    List<NbPhoto> photos = const [],
    List<NbFile> files = const [],
    bool draft = false,
    bool private = false,
    Map<String, dynamic> props = const {},
    HeldSyncEdit? syncEdit,
    ({String format, List<String> lines})? syncExtra,
  });

  Future<void> deleteEntry(String id);

  /// Where the photo [id] is, or would be, on this device.
  Future<File> photoFile(String id);

  /// A photo's bytes, null when it is not on this device.
  Future<Uint8List?> photoBytes(String id);

  /// Gives photo [to] its own copy of photo [from]'s bytes and thumbnail (a photo belongs to one entry). False when [from] is not
  /// on this device.
  Future<bool> copyPhoto(String from, String to);
}
