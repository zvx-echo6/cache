import 'dart:convert';
import 'dart:typed_data';

import '../app_fs_base.dart';

// Shared by the device and the Linux helper. Recovery changes only the
// preferences removed alongside the notebook or place.

Map<String, dynamic>? captureNotebookShortcuts(
    Map<String, dynamic> layout, String notebookId) {
  final shortcuts = _list(layout['shortcuts']);
  final held = [
    for (var i = 0; i < shortcuts.length; i++)
      if (_notebookOf(shortcuts[i]) == notebookId)
        {'index': i, 'value': shortcuts[i]},
  ];
  return held.isEmpty
      ? null
      : {'notebook_id': notebookId, 'shortcuts': held};
}

bool applyNotebookShortcuts(
    Map<String, dynamic> layout, Map payload, bool restore) {
  final before = _list(layout['shortcuts']);
  final shortcuts = [...before];
  if (restore) {
    for (final item in _list(payload['shortcuts']).whereType<Map>()) {
      final shortcut = item['value'];
      if (_notebookOf(shortcut) != payload['notebook_id']) continue;
      final isJournalEntry = (shortcut as Map)['data']['newEntry'] == true;
      if (shortcuts.any((s) =>
          _notebookOf(s) == payload['notebook_id'] &&
          ((s as Map)['data']['newEntry'] == true) == isJournalEntry)) {
        continue;
      }
      final index = (item['index'] as int? ?? shortcuts.length)
          .clamp(0, shortcuts.length);
      shortcuts.insert(index, shortcut);
    }
  } else {
    shortcuts.removeWhere((s) => _notebookOf(s) == payload['notebook_id']);
  }
  if (shortcuts.length == before.length) return false;
  layout['shortcuts'] = shortcuts;
  return true;
}

Map<String, dynamic> capturePlacePreferences(
    Map preferences, Map alerts, String key) {
  final watch = preferences['weatherWatch'];
  final watched = watch is Map && watch['format'] == 1
      ? _list(watch['places']).contains(key)
      : _list(preferences['watchedPlaces']).contains('place:$key');
  return {
    'place_key': key,
    'watched': watched,
    'alert_rule': alerts['place:$key'],
  };
}

void applyPlaceWatch(Map<String, dynamic> preferences, Map payload, bool restore) {
  final key = payload['place_key'] as String;
  final id = 'place:$key';
  final rawWatch = preferences['weatherWatch'];
  final oldWatch = rawWatch is Map && rawWatch['format'] == 1 ? rawWatch : null;
  final legacy = _list(preferences['watchedPlaces']).whereType<String>();
  final places = (oldWatch != null
          ? _list(oldWatch['places']).whereType<String>()
          : legacy.where((s) => s.startsWith('place:')).map((s) => s.substring(6)))
      .toSet();
  if (restore && payload['watched'] == true) {
    places.add(key);
  } else {
    places.remove(key);
  }
  final here = oldWatch != null
      ? oldWatch['here'] != false
      : preferences['watchedPlaces'] == null || legacy.contains('here');
  final regions = oldWatch != null
      ? _list(oldWatch['regions']).whereType<String>().toList()
      : legacy.where((s) => s.startsWith('region:')).map((s) => s.substring(7)).toList();
  preferences['weatherWatch'] = {
    ...?oldWatch,
    'format': 1, 'here': here, 'regions': regions, 'places': places.toList()..sort(),
  };
  preferences['watchedPlaces'] = [
    if (here) 'here',
    for (final region in regions) 'region:$region',
    for (final place in places) 'place:$place',
  ]..sort();
  // Weather's discovery of places must not override the restored watch choice.
  if (preferences['seenSavedPlaces'] is List) {
    final seen = {..._list(preferences['seenSavedPlaces']).whereType<String>(), id};
    preferences['seenSavedPlaces'] = seen.toList()..sort();
  }
}

bool applyPlaceAlert(Map<String, dynamic> alerts, Map payload, bool restore) {
  final id = 'place:${payload['place_key']}';
  final rule = payload['alert_rule'];
  if (restore && rule is Map) {
    alerts[id] = rule;
    return true;
  }
  return alerts.remove(id) != null;
}

List<dynamic> _list(Object? value) => value is List ? value : const [];
String? _notebookOf(Object? value) {
  if (value is! Map || value['kind'] != 'notebook' || value['data'] is! Map) return null;
  final id = value['data']['id'];
  return id is String ? id : null;
}

const recoveryPreferencesFiles = {
  'layout.json', 'preferences.json', 'place_alerts.json',
};

/// Only reads that hydrate a settings model replace the baseline of its saves.
/// Raw file reads can also occur for inspection or copying.
abstract interface class ModelSettingsReader {
  Future<Uint8List?> readModelSettings(String file);
}

Future<Uint8List?> readSettingsBytes(AppFs fs, String file) =>
    fs is ModelSettingsReader
        ? (fs as ModelSettingsReader).readModelSettings(file)
        : fs.readBytes(AppRoot.support, file);

Future<String?> readSettingsString(AppFs fs, String file) async {
  if (fs is! ModelSettingsReader) return fs.readString(AppRoot.support, file);
  final bytes = await (fs as ModelSettingsReader).readModelSettings(file);
  return bytes == null ? null : utf8.decode(bytes);
}

String mergeSettingsSave(String file, String? base, String next, String? current) {
  if (base == current) return next;
  return jsonEncode(mergeRecoveryPreferences(
    file, decodeRecoveryPreferences(base), decodeRecoveryPreferences(next), decodeRecoveryPreferences(current),
  ));
}

/// A device can commit a recovery edit even if its model already has the
/// requested value and a background writer changed it on disk.
abstract interface class RecoveryPreferenceWriter {
  void writeRecoveryEffect(
    String file,
    Map<String, dynamic> inMemory,
    void Function(Map<String, dynamic>) edit,
  );
}

Map<String, dynamic> decodeRecoveryPreferences(String? text) {
  if (text == null) return {};
  try {
    final data = jsonDecode(text);
    if (data is Map<String, dynamic>) return data;
  } on FormatException {
    // The reader preserves the unreadable copy before saving defaults.
  }
  return {};
}

/// Applies the changes a browser made against its last snapshot to the
/// current host settings. Another tab or recovery may have changed the file
/// since that snapshot was read.
Map<String, dynamic> mergeRecoveryPreferences(
    String file, Map<String, dynamic> before, Map<String, dynamic> next,
    Map<String, dynamic> current) {
  if (file == 'preferences.json') {
    before = _withWatchDefaults(before);
    next = _withWatchDefaults(next);
    current = _withWatchDefaults(current);
  }
  return _mergeMap(before, next, current);
}

Map<String, dynamic> _withWatchDefaults(Map<String, dynamic> input) {
  final watch = input['weatherWatch'];
  if (watch is Map && watch['format'] == 1) return input;
  final ids = _list(input['watchedPlaces']).whereType<String>();
  final here = input['watchedPlaces'] == null || ids.contains('here');
  return {
    ...input,
    'watchedPlaces': input['watchedPlaces'] ?? [if (here) 'here'],
    'weatherWatch': {
      'format': 1, 'here': here,
      'places': [for (final id in ids) if (id.startsWith('place:')) id.substring(6)],
      'regions': [for (final id in ids) if (id.startsWith('region:')) id.substring(7)],
    },
  };
}

bool _same(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length && a.keys.every((key) => b.containsKey(key) && _same(a[key], b[key]));
  }
  if (a is List && b is List) {
    return a.length == b.length && List.generate(a.length, (i) => i).every((i) => _same(a[i], b[i]));
  }
  return a == b;
}

Map<String, dynamic> _mergeMap(Map before, Map next, Map current) {
  final out = current.cast<String, dynamic>().map((k, v) => MapEntry(k, v));
  for (final key in {...before.keys, ...next.keys}.whereType<String>()) {
    final old = before[key];
    final value = next[key];
    final now = current[key];
    if (_same(old, value) && before.containsKey(key) == next.containsKey(key)) continue;
    if (!next.containsKey(key)) {
      out.remove(key);
    } else if (key == 'weatherWatch' && value is Map && now is Map) {
      out[key] = _mergeMap(old is Map ? old : const {}, value, now);
    } else if (const {'watchedPlaces', 'places', 'regions', 'seenSavedPlaces', 'shortcuts'}.contains(key) &&
        value is List && now is List) {
      out[key] = _mergeList(_list(old), value, now);
    } else {
      out[key] = value;
    }
  }
  return out;
}

Object? _rowKey(Object? row) {
  if (row is! Map || row['data'] is! Map) return row;
  final data = row['data'] as Map;
  return switch (row['kind']) {
    'notebook' => (row['kind'], data['id'], data['newEntry'] == true),
    'module' => (row['kind'], data['module']),
    'page' => (row['kind'], data['address']),
    _ => (row['kind'], data['id']),
  };
}

List<dynamic> _mergeList(List before, List next, List current) {
  if (_same(before, current)) return next;
  final old = {for (final row in before) _rowKey(row): row};
  final incoming = {for (final row in next) _rowKey(row): row};
  final merged = {for (final row in current) _rowKey(row): row};
  merged.removeWhere((key, _) => old.containsKey(key) && !incoming.containsKey(key));
  final added = <Object?>{};
  for (final e in incoming.entries) {
    if (!_same(old[e.key], e.value) || !old.containsKey(e.key)) {
      if (!merged.containsKey(e.key)) added.add(e.key);
      merged[e.key] = e.value;
    }
  }
  final order = merged.keys.where((key) => !added.contains(key)).toList();
  final requested = incoming.keys.toList();
  final retained = requested.where((key) => old.containsKey(key) && merged.containsKey(key)).toList();
  if (!_same(retained, old.keys.where(retained.contains).toList())) {
    // Keep the positions of items only the host knows, and reorder the
    // shared positions as requested by the tab.
    var index = 0;
    for (var i = 0; i < order.length; i++) {
      if (retained.contains(order[i])) order[i] = retained[index++];
    }
  }
  for (final key in added) {
    final i = requested.indexOf(key);
    final subsequent = requested.skip(i + 1).firstWhere(order.contains, orElse: () => null);
    final at = order.indexOf(subsequent);
    order.insert(at < 0 ? order.length : at, key);
  }
  return [for (final key in order) merged[key]];
}
