import 'dart:io';

import '../notebook/notebook_model.dart';
import '../notebook/sync/group_notebook_state.dart';

typedef GroupPlaceReferencesFor =
    Future<GroupPlaceReferences> Function(String group);

/// The intersection of the local saved-place index and the entries already
/// visible in this group's notebook projection.
class GroupPlaceReferences {
  const GroupPlaceReferences(
    this.keys, {
    this.places = const [],
    this.generation,
  });

  /// Device-local saved-place key to E6 portable entry ID.
  final Map<String, String> keys;
  final List<NbEntry> places;
  final String? generation;

  bool includesShortcut(Object? row) {
    if (row is! Map || row['data'] is! Map) return false;
    final data = row['data'] as Map;
    final lat = data['lat'];
    final lon = data['lon'];
    if (lat is! num || lon is! num) return false;
    return places.any((entry) {
      final place = entry.place!;
      return (entry.title == row['title'] || place.label == row['title']) &&
          (place.lat - lat).abs() < 0.000001 &&
          (place.lon - lon).abs() < 0.000001;
    });
  }

  static Future<GroupPlaceReferences> read({
    required Directory directory,
    required String group,
    required Future<List<NbEntry>> Function(String notebook) entries,
    required Future<Map<String, dynamic>> Function(
      String method,
      Map<String, dynamic> args,
    )
    exchange,
  }) async {
    final notebookStatus = await exchange('group_notebook_status', {});
    final policies = (notebookStatus['circles'] as List? ?? const [])
        .whereType<Map>();
    final policy = policies.where((row) => row['group'] == group).firstOrNull;
    if (policy == null) return const GroupPlaceReferences({});
    final choices = (policy['choices'] as Map? ?? const {})
        .cast<String, bool>();
    final state = GroupNotebookState(File('${directory.path}/group-v1.json'));
    await state.load();
    final binding = state.circles[group]?.books.values
        .where((book) => book.places && book.definition.visible)
        .firstOrNull;
    if (binding == null || binding.aliases.any((id) => choices[id] == false)) {
      return const GroupPlaceReferences({});
    }
    final included = binding.aliases.any((id) => choices[id] == true);
    final byLocal = {
      for (final record in binding.entries.entries)
        if (record.value.visible && !record.value.deleted)
          record.value.local: record,
    };
    final out = <String, String>{};
    final visible = <NbEntry>[];
    for (final entry in await entries(binding.definition.local)) {
      final record = byLocal[entry.id];
      final key = entry.place?.key;
      if (record == null ||
          record.value.rev != entry.rev ||
          key == null ||
          entry.draft ||
          (!included &&
              (entry.private ||
                  binding.private ||
                  (entry.groupOrigin != null && entry.groupOrigin != group)))) {
        continue;
      }
      out[key] = record.key;
      visible.add(entry);
    }
    return GroupPlaceReferences(
      out,
      places: visible,
      generation: policy['generation'] as String?,
    );
  }
}
