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
  final seen = {..._list(preferences['seenSavedPlaces']).whereType<String>(), id};
  preferences['seenSavedPlaces'] = seen.toList()..sort();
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
