import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'group_place_references.dart';
import 'settings_log.dart';

typedef GroupPreferenceCall =
    Future<Map<String, dynamic>> Function(
      String method,
      Map<String, dynamic> args,
    );

/// The active store belongs to the key's provider. Recovery slots and change
/// fingerprints live in private storage and have no browser or share route.
class GroupKeyVault {
  const GroupKeyVault({
    required this.names,
    required this.read,
    required this.write,
    required this.readPrivate,
    required this.writePrivate,
    required this.deletePrivate,
    this.heldSlots,
    this.modifiedAt,
  });

  final Iterable<String> Function() names;
  final Future<String?> Function(String name) read;
  final Future<bool> Function(
    String name,
    String? value,
    String? expected, {
    Future<bool> Function()? current,
  })
  write;
  final Future<String?> Function(String slot) readPrivate;
  final Future<void> Function(String slot, String value) writePrivate;
  final Future<void> Function(String slot) deletePrivate;
  final Future<Iterable<String>> Function()? heldSlots;
  final FutureOr<int?> Function(String name)? modifiedAt;
}

typedef _Row = Map<String, dynamic>;

Iterable<_Row> _rows(Object? value) => value is List
    ? value.whereType<Map>().map((row) => row.cast<String, dynamic>())
    : const [];
Set<String> _names(Object? value) =>
    value is List ? value.whereType<String>().toSet() : {};
Map<String, int> _times(Object? map) => {
  if (map is Map)
    for (final e in map.entries)
      if (e.key is String && e.value is int) e.key as String: e.value as int,
};
List<String> _ids(Object? value) =>
    value is List ? value.whereType<String>().toList() : [];

class _Version implements Comparable<_Version> {
  const _Version(this.at, this.writer);
  final int at;
  final String writer;

  static _Version from(Object? json) {
    final row = json is Map ? json : const {};
    return _Version(row['at'] as int? ?? 0, row['writer'] as String? ?? '');
  }

  _Row toJson() => {'at': at, 'writer': writer};

  @override
  int compareTo(_Version other) {
    final time = at.compareTo(other.at);
    return time == 0 ? writer.compareTo(other.writer) : time;
  }
}

class _KeyVersion {
  const _KeyVersion(
    this.version,
    this.fingerprint,
    this.authored, {
    this.fromGroup = false,
  });
  final _Version version;
  final String? fingerprint;
  final bool authored;
  final bool fromGroup;

  factory _KeyVersion.from(_Row row) => _KeyVersion(
    _Version.from(row),
    row['fingerprint'] as String?,
    row['authored'] == true,
    fromGroup: row['from_group'] == true,
  );
  _Row toJson() => {
    ...version.toJson(),
    'fingerprint': fingerprint,
    'authored': authored,
    if (fromGroup) 'from_group': true,
  };
}

class _Projection {
  _Projection(this.membership);
  final String membership;
  String mode = 'Off';
  final Map<String, _Row> events = {};
  final Map<String, _Row> placeEvents = {};
  final Set<String> keyTicks = {};
  final Map<String, _Version> keySeeds = {};

  factory _Projection.from(_Row row) {
    final projection = _Projection(row['membership'] as String);
    projection.mode = row['mode'] as String? ?? 'Off';
    projection.keyTicks.addAll(_names(row['key_ticks']));
    final events = row['events'] as Map? ?? const {};
    for (final e in events.entries) {
      projection.events[e.key as String] = (e.value as Map)
          .cast<String, dynamic>();
    }
    for (final e in (row['place_events'] as Map? ?? const {}).entries) {
      projection.placeEvents[e.key as String] = (e.value as Map)
          .cast<String, dynamic>();
    }
    final seeds = row['key_seeds'] as Map? ?? const {};
    for (final e in seeds.entries) {
      projection.keySeeds[e.key as String] = _Version.from(e.value);
    }
    return projection;
  }

  _Row toJson() => {
    'membership': membership,
    'mode': mode,
    'events': events,
    'place_events': placeEvents,
    'key_ticks': keyTicks.toList()..sort(),
    // A seed records consent for that exact key version. It is not a secret.
    'key_seeds': keySeeds.map((k, v) => MapEntry(k, v.toJson())),
  };
}

/// A projection of the ordinary local settings store for each current group.
/// The same code runs in Flutter and in the Linux helper. The linked log and
/// per-peer key choices have their own storage and are never passed in here.
class GroupSettingsSync {
  GroupSettingsSync({
    required this.call,
    required this.fields,
    required this.read,
    required this.write,
    required this.statePath,
    required this.retentionDays,
    this.groupSettingApplied,
    this.vault,
    this.placeReferences,
    this.changed,
    this.log,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final GroupPreferenceCall call;
  final Set<String> fields;
  final Future<String?> Function(String field) read; // Canonical JSON.
  final Future<bool> Function(
    String field,
    Object? value,
    int at,
    String writer,
  )
  write;
  final Future<void> Function(
    String field,
    String before,
    String value,
    int at,
    String writer,
  )?
  groupSettingApplied;
  final Future<String?> Function() statePath;
  final int Function() retentionDays;
  final GroupKeyVault? vault;
  final GroupPlaceReferencesFor? placeReferences;
  final void Function()? changed;
  final void Function(String)? log;
  final DateTime Function() _now;

  static const _files = IoSettingsLogFiles();
  static const _vaultState = 'state';
  static const _watchPlaces = 'weather.watch_places';
  static const _shortcuts = 'home.shortcuts';
  final _settings = SettingsLogState();
  final _settingAuthors = <String, String>{};
  final _incomingSettings = <String, _Version>{};
  final _pendingSettings = <String, _Row>{};
  final _listWriters = <String, Map<String, String>>{};
  final _localEdits = <String, _Row>{};
  final _projections = <String, _Projection>{};
  final _places = <String, Future<GroupPlaceReferences>>{};
  final _keyVersions = <String, _KeyVersion>{};
  final _groupKeyHistory = <String, Map<String, _Version>>{};
  final _pending = <String, _Row>{};
  final _discardingHolds = <String>{};
  final _holdTimes = <String, int>{};
  final _linkedGrants = <String, Map<String, _Version>>{};
  Future<void> _tail = Future.value();
  bool _ticking = false;
  bool _loaded = false;
  bool _vaultLoaded = false;
  Future<void>? _vaultLoading;
  bool _keyBaseline = false;
  String? _path;
  String _writer = '';
  String? _savedSettings;
  String? _savedPrivate;
  List<_Row> _policies = const [];

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  int _revision(int previous) =>
      max(_now().millisecondsSinceEpoch, previous + 1);

  static bool _sends(String mode) => mode == 'Match' || mode == 'SendMine';
  static bool _takes(String mode) => mode == 'Match' || mode == 'TakeTheirs';

  Future<void> _loadSettings() async {
    if (_loaded) return;
    final path = await statePath();
    if (path == null) return;
    _path = path;
    final text = await _files.read(path);
    _savedSettings = text;
    if (text != null) {
      final state = jsonDecode(text) as Map;
      _settings.load(state['settings']);
      _settingAuthors.addAll(
        (state['authors'] as Map? ?? const {}).cast<String, String>(),
      );
      for (final e in (state['incoming'] as Map? ?? const {}).entries) {
        _incomingSettings[e.key as String] = _Version.from(e.value);
      }
      for (final e in (state['pending_settings'] as Map? ?? const {}).entries) {
        _pendingSettings[e.key as String] = (e.value as Map)
            .cast<String, dynamic>();
      }
      for (final e in (state['list_writers'] as Map? ?? const {}).entries) {
        _listWriters[e.key as String] = (e.value as Map).cast<String, String>();
      }
      for (final e in (state['local_edits'] as Map? ?? const {}).entries) {
        _localEdits[e.key as String] = (e.value as Map).cast<String, dynamic>();
      }
      final projections = state['projections'] as Map? ?? const {};
      for (final e in projections.entries) {
        _projections[e.key as String] = _Projection.from(
          (e.value as Map).cast<String, dynamic>(),
        );
      }
    }
    _loaded = true;
  }

  Future<void> _loadVault() async {
    final secure = vault;
    if (_vaultLoaded || secure == null) return;
    final load = _vaultLoading ??= _readVault(secure);
    try {
      await load;
    } finally {
      if (identical(_vaultLoading, load)) _vaultLoading = null;
    }
  }

  Future<void> _readVault(GroupKeyVault secure) async {
    final text = await secure.readPrivate(_vaultState);
    _savedPrivate = text;
    if (text != null) {
      final state = jsonDecode(text) as Map;
      _keyBaseline = state['baseline'] == true;
      _discardingHolds.addAll(_names(state['discarding_holds']));
      _holdTimes.addAll(_times(state['hold_times']));
      for (final e in (state['versions'] as Map? ?? const {}).entries) {
        _keyVersions[e.key as String] = _KeyVersion.from(
          (e.value as Map).cast<String, dynamic>(),
        );
      }
      for (final e
          in (state['group_key_history'] as Map? ?? const {}).entries) {
        _groupKeyHistory[e.key as String] = {
          for (final seen in (e.value as Map).entries)
            seen.key as String: _Version.from(seen.value),
        };
      }
      for (final entry in _keyVersions.entries) {
        final key = entry.value;
        final fingerprint = key.fingerprint;
        if (key.fromGroup && fingerprint != null) {
          _groupKeyHistory
              .putIfAbsent(entry.key, () => {})
              .putIfAbsent(fingerprint, () => key.version);
        }
      }
      for (final e in (state['pending'] as Map? ?? const {}).entries) {
        _pending[e.key as String] = (e.value as Map).cast<String, dynamic>();
      }
      for (final e in (state['linked_grants'] as Map? ?? const {}).entries) {
        _linkedGrants[e.key as String] = {
          for (final grant in (e.value as Map).entries)
            grant.key as String: _Version.from(grant.value),
        };
      }
    }
    _vaultLoaded = true;
  }

  Future<void> _saveSettings() async {
    final path = _path;
    if (path == null) return;
    final state = jsonEncode({
      'settings': _settings.toJson(),
      'authors': _settingAuthors,
      'incoming': _incomingSettings,
      if (_pendingSettings.isNotEmpty) 'pending_settings': _pendingSettings,
      'list_writers': _listWriters,
      if (_localEdits.isNotEmpty) 'local_edits': _localEdits,
      'projections': _projections,
    });
    if (state != _savedSettings) {
      await _files.writeAtomic(path, state);
      _savedSettings = state;
    }
  }

  Future<void> _savePrivate() async {
    final state = jsonEncode({
      'versions': _keyVersions,
      if (_groupKeyHistory.isNotEmpty) 'group_key_history': _groupKeyHistory,
      'pending': _pending,
      'discarding_holds': _discardingHolds.toList()..sort(),
      if (_holdTimes.isNotEmpty) 'hold_times': _holdTimes,
      'baseline': _keyBaseline,
      'linked_grants': _linkedGrants,
    });
    if (state != _savedPrivate) {
      await vault!.writePrivate(_vaultState, state);
      _savedPrivate = state;
    }
  }

  static bool _active(_Row status) =>
      status['enabled'] == true && status['groups_on'] != false;

  static bool _willPublish(_Row status, String field) =>
      _active(status) &&
      _rows(status['circles']).any(
        (policy) =>
            _sends(policy['mode'] as String) &&
            _names(policy['fields']).contains(field),
      );

  Future<String?> ownGroupWriter(String field) async {
    try {
      final status = await call('group_preference_status', {});
      return _willPublish(status, field) ? status['writer'] as String : null;
    } catch (_) {
      return null;
    }
  }

  /// A Linked import is an edit of the local group projection. Keep the
  /// original change time and publish through this device's own group scope.
  Future<void> linkedSettingApplied(
    String name,
    String? before,
    String? value,
    int at,
  ) => _serial(() async {
    if (value == null) return;
    try {
      final status = await call('group_preference_status', {});
      if (!_active(status)) return;
      _writer = status['writer'] as String;
      await _loadSettings();
      final version = _Version(at, _willPublish(status, name) ? _writer : '');
      if (version.compareTo(_incomingSettings[name] ?? const _Version(0, '')) >
          0) {
        _incomingSettings[name] = version;
      }
      _recordSetting(name, _settings.last[name] ?? before, value, editedAt: at);
      await _saveSettings();
    } catch (_) {
      log?.call('Could not record group setting $name');
    }
  });

  /// Detect a save even between two group timer passes. The platform adapters
  /// still apply their usual Linked listeners and write the same local files.
  void settingEdited(String name, String? before, String value) {
    final at = _now().millisecondsSinceEpoch;
    unawaited(
      _serial(() async {
        try {
          final status = await call('group_preference_status', {});
          if (!_active(status)) return;
          _writer = status['writer'] as String;
          await _loadSettings();
          if (_settings.last[name] == value) return;
          final selected = max(at, (_settings.localAt[name] ?? 0) + 1);
          _recordSetting(
            name,
            _settings.last[name] ?? before,
            value,
            editedAt: selected,
          );
          await _saveSettings();
        } catch (_) {
          log?.call('Could not record group setting $name');
        }
      }),
    );
  }

  void _recordSetting(
    String name,
    String? before,
    String value, {
    int? editedAt,
  }) {
    _settings.last[name] = value;
    if (before == null || before == value) return;
    final at = editedAt ?? _revision(_settings.localAt[name] ?? 0);
    _settings.localAt[name] = max(at, _settings.localAt[name] ?? 0);
    _settingAuthors[name] = _writer;
    final next = <String, dynamic>{'revision': at, 'value': jsonDecode(value)};
    if (kIdListSettings.contains(name)) {
      final oldIds = _ids(jsonDecode(before)).toSet();
      final newIds = _ids(jsonDecode(value)).toSet();
      trackIdChange(_settings, name, oldIds, newIds, at);
      final writers = _listWriters.putIfAbsent(name, () => {});
      for (final id in {
        ...oldIds.difference(newIds),
        ...newIds.difference(oldIds),
      }) {
        writers[id] = _writer;
      }
      final pending = _localEdits[name];
      final history = SettingsLogState();
      history.removed[name] = _times(pending?['removed']);
      history.added[name] = _times(pending?['added']);
      trackIdChange(history, name, oldIds, newIds, at);
      final stamps = idStamps(history, name, newIds);
      if (stamps.removed != null) next['removed'] = stamps.removed;
      if (stamps.added != null) next['added'] = stamps.added;
    }
    _localEdits[name] = next;
  }

  /// A Linked relay of a group key keeps the newest matching group revision.
  /// Decide before writing the provider so an older relay cannot interrupt it.
  Future<bool> takeLinkedKey(
    String name,
    String value,
    Future<bool> Function() keep,
  ) => _serial(() async {
    final secure = vault;
    if (secure == null) return keep();
    final status = await call('group_preference_status', {});
    if (!_active(status)) return keep();
    await _loadVault();
    await _finishPending();
    final fingerprint = _fingerprint(value)!;
    final old = _keyVersions[name];
    final active = await secure.read(name);
    if (active == value && old?.fingerprint == fingerprint) return false;
    // The engine may already have verified the matching row between ticks.
    // Read its revision now without acknowledging or applying the row here.
    _policies = _rows(status['circles']).toList();
    final inbox = await call('group_preference_inbox', {'keys': true});
    var observed = false;
    for (final row in _rows(inbox['deliveries'])) {
      if (row['name'] == name &&
          _locallyTakes(row) &&
          await _allows(row['id'] as String)) {
        observed = _rememberGroupKey(row) || observed;
      }
    }
    if (observed) await _savePrivate();
    final matched = _groupKeyHistory[name]?[fingerprint];
    final version =
        matched ??
        _Version(_now().millisecondsSinceEpoch, status['writer'] as String);
    if (matched != null) {
      final current = old != null && old.fingerprint == _fingerprint(active)
          ? old.version
          : _Version(
              await secure.modifiedAt?.call(name) ?? 0,
              status['writer'] as String,
            );
      if (current.compareTo(version) > 0) {
        await _holdLinkedRelay(name, value);
        return false;
      }
    }
    if (!await keep()) return false;
    _keyVersions[name] = _KeyVersion(version, fingerprint, true);
    await _savePrivate();
    return true;
  });

  Future<void> _holdLinkedRelay(String name, String value) async {
    final id = _newHoldId();
    _pending[id] = {'name': name, 'relay': true};
    _holdTimes[id] = _now().millisecondsSinceEpoch;
    await _savePrivate();
    await vault!.writePrivate('held.$id', value);
    await _finishLinkedRelay(id, name);
  }

  Future<void> _finishLinkedRelay(String id, String name) async {
    if (await vault!.readPrivate('held.$id') == null) {
      await _discardLostHold(id, name, slotMissing: true);
      _pending.remove(id);
      await _savePrivate();
      return;
    }
    final prepared = await call('group_preference_hold_local', {
      'id': id,
      'name': name,
      'days': retentionDays(),
    });
    if (prepared['allowed'] != true) return;
    final result = await call('group_preference_hold_commit', {'id': id});
    if (result['present'] == true) {
      changed?.call();
    } else {
      await _discardLostHold(id, name, slotMissing: false);
    }
    _pending.remove(id);
    await _savePrivate();
  }

  static String _newHoldId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  /// Existing Linked ticks keep their choices. A group replacement needs an
  /// explicit Linked inclusion before that exact version may use the link.
  Future<bool> mayOfferLinkedKey(String peer, String name, String value) async {
    if (vault == null) return true;
    try {
      await _loadVault();
      final key = _keyVersions[name];
      if (_pending.values.any(
        (entry) =>
            entry['name'] == name &&
            (entry['next'] as Map?)?['fingerprint'] == _fingerprint(value),
      )) {
        return false;
      }
      if (key == null ||
          !key.fromGroup ||
          key.fingerprint != _fingerprint(value)) {
        return true;
      }
      return _linkedGrants[peer]?[name]?.compareTo(key.version) == 0;
    } catch (_) {
      return false;
    }
  }

  Future<void> allowLinkedKeys(String peer, Iterable<String> names) =>
      _serial(() async {
        if (vault == null) return;
        try {
          if (!_active(await call('group_preference_status', {}))) return;
          await _loadVault();
          var granted = false;
          for (final name in names) {
            final key = _keyVersions[name];
            if (key?.fromGroup == true) {
              _linkedGrants.putIfAbsent(peer, () => {})[name] = key!.version;
              granted = true;
            }
          }
          if (granted) await _savePrivate();
        } catch (_) {
          log?.call('Could not record the linked key choice');
        }
      });

  Future<void> tick() async {
    if (_ticking) return;
    _ticking = true;
    try {
      await _serial(_tick);
    } catch (_) {
      // RPCs or the secure store can fail during a settings pass. None of
      // their exception strings are safe to retain.
      log?.call('Group preferences will retry');
    } finally {
      _ticking = false;
    }
  }

  Future<void> _tick() async {
    final status = await call('group_preference_status', {});
    if (!_active(status)) {
      _policies = const [];
      return;
    }
    _writer = status['writer'] as String;
    _policies = _rows(status['circles']).toList();
    _places.clear();
    await _loadSettings();
    await _resumeSettingWrites();
    Map<String, String?>? keyValues;
    if (vault != null) {
      try {
        await _loadVault();
        await _finishPending();
        final observed = await _observeKeys();
        await _savePrivate();
        keyValues = observed;
      } catch (_) {
        log?.call('API key storage will retry');
      }
    }

    if (vault == null || keyValues != null) {
      final inventory = <String, dynamic>{
        'fields': fields.toList()..sort(),
        'key_names':
            (keyValues?.entries ?? const <MapEntry<String, String?>>[])
                .where((entry) => entry.value != null)
                .map((entry) => entry.key)
                .toList()
              ..sort(),
      };
      // Re-register after a core reopen even if its persistent device ID stayed.
      await call('group_preference_inventory', inventory);
    }

    for (final field in fields) {
      final value = await read(field);
      if (value != null) _recordSetting(field, _settings.last[field], value);
    }
    if (vault == null || keyValues != null) await _publish(keyValues ?? {});
    await _saveSettings();
    await _takeSettings();
    if (keyValues != null) {
      await _takeKeys();
      await _purgeKeys(expired: true);
    }
  }

  Future<void> _publish(Map<String, String?> keyValues) async {
    final edits = Map<String, _Row>.of(_localEdits);
    final active = _policies.map((row) => row['group'] as String).toSet();
    _projections.removeWhere((group, _) => !active.contains(group));
    for (final policy in _policies) {
      final group = policy['group'] as String;
      final membership = policy['membership'] as String;
      final mode = policy['mode'] as String;
      final projection = _projections[group];
      final next = projection?.membership == membership
          ? projection!
          : _Projection(membership);
      _projections[group] = next;
      if (!_sends(mode)) {
        next.mode = mode;
        next.events.clear();
        next.placeEvents.clear();
        next.keyTicks.clear();
        next.keySeeds.clear();
        continue;
      }
      final selected = _names(policy['fields']).intersection(fields);
      final ticks = _names(policy['key_names']);
      next.events.removeWhere((name, _) => !selected.contains(name));
      next.placeEvents.removeWhere((name, _) => !selected.contains(name));
      if (next.mode != mode) next.placeEvents.clear();
      next.keySeeds.removeWhere((name, _) => !ticks.contains(name));
      for (final name in selected) {
        final value = _settings.last[name];
        if (value == null) continue;
        final previous = next.events[name];
        final edit = edits[name];
        if (previous == null || next.mode != mode) {
          // Like a Linked seed: the current value, without older excluded
          // history. An already shared list retains its own removal stamps.
          final at = _revision(_settings.localAt[name] ?? 0);
          final ids = _ids(jsonDecode(value));
          next.events[name] = {
            'revision': at,
            'value': jsonDecode(value),
            if (kIdListSettings.contains(name) && ids.isNotEmpty)
              'added': {for (final id in ids) id: at},
            if (previous?['removed'] != null) 'removed': previous!['removed'],
          };
          _settings.localAt[name] = at;
          _settingAuthors[name] = _writer;
        } else if (edit != null) {
          next.events[name] = _projectEdit(name, previous, edit);
        }
      }
      final outgoing = <String, _Row>{};
      for (final name in ticks) {
        final key = _keyVersions[name];
        if (key == null) continue;
        final value = keyValues[name];
        if (!next.keyTicks.contains(name) && value != null) {
          next.keySeeds[name] = key.version;
        }
        final seed = next.keySeeds[name];
        if (!key.authored &&
            (seed == null || seed.compareTo(key.version) != 0)) {
          continue;
        }
        // Deleting a ticked, previously shared key is a tombstone. A key that
        // has never been sent has no deletion to publish.
        if (value == null && (key.fingerprint != null || seed == null)) {
          continue;
        }
        outgoing[name] = {'revision': key.version.at, 'value': value};
      }
      next.mode = mode;
      next.keyTicks
        ..clear()
        ..addAll(ticks);
      try {
        final hasPlaceFields =
            selected.contains(_watchPlaces) || selected.contains(_shortcuts);
        final places = policy['places'] == true && hasPlaceFields
            ? await _placeReferences(group)
            : const GroupPlaceReferences({});
        await call('group_preference_publish', {
          'group': group,
          'roster': policy['roster'],
          'settings_generation': policy['settings_generation'],
          'keys_generation': policy['keys_generation'],
          'places_generation': places.generation,
          'events': _wireEvents(next, places),
          'keys': outgoing,
        });
      } catch (_) {
        // A roster or a choice changed while reading the local stores.
        // The engine keeps the old generation fenced until the next pass.
      }
    }
    _localEdits.removeWhere((name, edit) => identical(edits[name], edit));
  }

  static bool _placeShortcut(Object? row) =>
      row is Map && row['kind'] == 'place';

  Future<GroupPlaceReferences> _placeReferences(String group) =>
      _places.putIfAbsent(group, () async {
        try {
          return await placeReferences?.call(group) ??
              const GroupPlaceReferences({});
        } catch (_) {
          return const GroupPlaceReferences({});
        }
      });

  Map<String, _Row> _wireEvents(
    _Projection projection,
    GroupPlaceReferences places,
  ) {
    final events = Map<String, _Row>.of(projection.events);
    final watch = events.remove(_watchPlaces);
    final shortcuts = events.remove(_shortcuts);
    if (watch != null && places.generation != null) {
      final keys = places.keys;
      Map<String, int> portableStamps(String kind) => {
        for (final stamp in _times(watch[kind]).entries)
          ?keys[stamp.key]: stamp.value,
      };
      final removed = portableStamps('removed');
      final added = portableStamps('added');
      events[_watchPlaces] = _placeEvent(projection, _watchPlaces, watch, {
        'value': [for (final id in _ids(watch['value'])) ?keys[id]],
        if (removed.isNotEmpty) 'removed': removed,
        if (added.isNotEmpty) 'added': added,
      });
    }
    if (shortcuts != null && shortcuts['value'] is List) {
      events[_shortcuts] = _placeEvent(projection, _shortcuts, shortcuts, {
        'value': [
          for (final row in shortcuts['value'] as List)
            if (!_placeShortcut(row) || places.includesShortcut(row)) row,
        ],
        if (places.generation != null) 'places': true,
      });
    }
    return events;
  }

  _Row _placeEvent(
    _Projection projection,
    String name,
    _Row source,
    _Row wire,
  ) {
    final before = projection.placeEvents[name];
    if (before != null &&
        canonical(Map<String, dynamic>.of(before)..remove('revision')) ==
            canonical(wire)) {
      return before;
    }
    final event = {
      ...wire,
      'revision': max(
        source['revision'] as int,
        (before?['revision'] as int? ?? 0) + 1,
      ),
    };
    return projection.placeEvents[name] = event;
  }

  _Row _projectEdit(String name, _Row previous, _Row edit) {
    final at = edit['revision'] as int;
    if (at <= (previous['revision'] as int)) return previous;
    final value = edit['value'];
    if (!kIdListSettings.contains(name)) {
      return {'revision': at, 'value': value};
    }
    final history = SettingsLogState();
    history.removed[name] = _times(previous['removed']);
    history.added[name] = _times(previous['added']);
    mergeGroupIdList(
      history,
      SettingsEvent(
        at: at,
        dev: _writer,
        key: name,
        value: value,
        removed: _times(edit['removed']),
        added: _times(edit['added']),
      ),
      _ids(previous['value']),
      {},
    );
    final stamps = idStamps(history, name, _ids(value));
    return {
      'revision': at,
      'value': value,
      if (stamps.removed != null) 'removed': stamps.removed,
      if (stamps.added != null) 'added': stamps.added,
    };
  }

  List<_Row> _orderedDeliveries(Object? deliveries) {
    final rows = _rows(deliveries).toList();
    rows.sort((a, b) => _incomingVersion(b).compareTo(_incomingVersion(a)));
    return rows;
  }

  _Version _incomingVersion(_Row row) =>
      _Version(row['delivery']['revision'] as int, row['writer'] as String);
  Future<bool> _allows(String id) async =>
      (await call('group_preference_check', {'id': id}))['allowed'] == true;
  Future<void> _ack(String id) async =>
      call('group_preference_ack', {'id': id});

  Future<void> _resumeSettingWrites() async {
    for (final entry in _pendingSettings.entries.toList()) {
      final name = entry.key;
      final pending = entry.value;
      final current = await read(name);
      if (current == null) continue;
      if (current == pending['value']) {
        final version = _Version.from(pending);
        _settings.last[name] = current;
        if (pending['newer'] == true) {
          _settings.localAt[name] = version.at;
          _settingAuthors[name] = version.writer;
        }
        if (version.compareTo(
              _incomingSettings[name] ?? const _Version(0, ''),
            ) >
            0) {
          _incomingSettings[name] = version;
        }
        await groupSettingApplied?.call(
          name,
          pending['before'] as String,
          current,
          version.at,
          version.writer,
        );
      }
      _pendingSettings.remove(name);
      await _saveSettings();
    }
  }

  Future<void> _takeSettings() async {
    final incoming = await call('group_preference_inbox', {'keys': false});
    final newest = <String>{};
    for (final row in _orderedDeliveries(incoming['deliveries'])) {
      final name = row['name'] as String;
      final id = row['id'] as String;
      if (!fields.contains(name) || !_locallyTakes(row, name)) {
        await _ack(id);
        continue;
      }
      if (!await _allows(id)) continue;
      final version = _incomingVersion(row);
      final fromLocal = _Version(
        _settings.localAt[name] ?? 0,
        _settingAuthors[name] ?? '',
      );
      final fromGroup = _incomingSettings[name] ?? const _Version(0, '');
      final takesOnly = _policies.any(
        (p) => p['group'] == row['group'] && p['mode'] == 'TakeTheirs',
      );
      final local = takesOnly || fromGroup.compareTo(fromLocal) > 0
          ? fromGroup
          : fromLocal;
      final isList = kIdListSettings.contains(name);
      if (!isList && newest.contains(name)) {
        await _ack(id);
        continue;
      }
      final from = '${row['group']}/${row['writer']}';
      if (_settings.isUnseen(from, name, version.at)) {
        final body = (row['delivery'] as Map).cast<String, dynamic>();
        final previous = await read(name);
        if (previous == null) continue;
        // A host edit that occurred during the read is newer local work.
        if (_settings.last[name] != previous) {
          _recordSetting(name, _settings.last[name], previous);
          continue;
        }
        final newer = version.compareTo(local) > 0;
        var value = body['value'];
        var placePending = false;
        final beforeRemovals = {...?_settings.removed[name]};
        final beforeAdds = {...?_settings.added[name]};
        final beforeWriters = {...?_listWriters[name]};
        if (isList) {
          final places = await _placeReferences(row['group'] as String);
          final byPortable = places.keys.map(
            (local, portable) => MapEntry(portable, local),
          );
          final added = _times(body['added']);
          final removed = _times(body['removed']);
          placePending = {
            ...added.keys,
            ...removed.keys,
          }.any((id) => !byPortable.containsKey(id));
          Map<String, int> localIds(Map<String, int> stamps) => {
            for (final entry in stamps.entries)
              ?byPortable[entry.key]: entry.value,
          };
          value = mergeGroupIdList(
            _settings,
            SettingsEvent(
              at: version.at,
              dev: version.writer,
              key: name,
              value: value,
              removed: localIds(removed),
              added: localIds(added),
            ),
            _ids(jsonDecode(previous)),
            _listWriters.putIfAbsent(name, () => {}),
          );
        } else if (name == _shortcuts && value is List) {
          final current = jsonDecode(previous);
          if (current is List) {
            final places = body['places'] == true
                ? await _placeReferences(row['group'] as String)
                : const GroupPlaceReferences({});
            value = [
              ...value.where(
                (row) => !_placeShortcut(row) || body['places'] == true,
              ),
              ...current.where(
                (row) =>
                    _placeShortcut(row) &&
                    !places.includesShortcut(row) &&
                    !value.any((next) => canonical(next) == canonical(row)),
              ),
            ];
          }
        }
        final apply = (isList || newer) && canonical(value) != previous;
        if (apply) {
          var applied = false;
          try {
            if (await _allows(id)) {
              // A write that landed before a stop keeps its group revision.
              _pendingSettings[name] = {
                ...version.toJson(),
                'before': previous,
                'value': canonical(value),
                'newer': newer,
              };
              await _saveSettings();
              if (await _allows(id)) {
                applied = await write(name, value, version.at, version.writer);
              }
            }
          } catch (_) {
            log?.call('Could not apply group setting $name');
          }
          if (!applied) {
            _settings.removed[name] = beforeRemovals;
            _settings.added[name] = beforeAdds;
            _listWriters[name] = beforeWriters;
            continue;
          }
          _settings.last[name] = await read(name) ?? canonical(value);
          log?.call('Group settings applied: $name');
          changed?.call();
        }
        if (apply || newer) {
          await groupSettingApplied?.call(
            name,
            previous,
            _settings.last[name] ?? previous,
            version.at,
            version.writer,
          );
        }
        if (newer) {
          _settings.localAt[name] = version.at;
          _settingAuthors[name] = version.writer;
        }
        if (version.compareTo(fromGroup) > 0) _incomingSettings[name] = version;
        if (!placePending) _settings.markSeen(from, name, version.at);
        _pendingSettings.remove(name);
        await _saveSettings();
        if (placePending) continue;
      }
      await _ack(id);
      if (!isList) newest.add(name);
    }
  }

  bool _locallyTakes(_Row row, [String? field]) => _policies.any(
    (policy) =>
        policy['group'] == row['group'] &&
        _takes(policy['mode'] as String) &&
        (field == null || _names(policy['fields']).contains(field)),
  );

  static String? _fingerprint(String? value) =>
      value == null ? null : sha256.convert(utf8.encode(value)).toString();

  Future<Map<String, String?>> _observeKeys() async {
    final secure = vault;
    if (secure == null) return {};
    final values = <String, String?>{};
    final names = {...secure.names(), ..._keyVersions.keys};
    for (final name in names) {
      final value = await secure.read(name);
      if (value?.startsWith('keystore://') == true) continue;
      final fingerprint = _fingerprint(value);
      final old = _keyVersions[name];
      values[name] = value;
      if (old?.fingerprint == fingerprint) continue;
      // Existing keys on upgrade have no reliable modification date. For
      // keys observed subsequently, keep their original change revision even
      // when they are ticked for another group later.
      final modified = await secure.modifiedAt?.call(name);
      final at =
          modified ??
          (old == null && !_keyBaseline ? 1 : _revision(old?.version.at ?? 0));
      _keyVersions[name] = _KeyVersion(
        _Version(at, _writer),
        fingerprint,
        true,
      );
    }
    _keyBaseline = true;
    return values;
  }

  Future<void> _takeKeys() async {
    final incoming = await call('group_preference_inbox', {'keys': true});
    final attempted = <String>{};
    var observed = false;
    for (final row in _orderedDeliveries(incoming['deliveries'])) {
      final id = row['id'] as String;
      final name = row['name'] as String;
      if (_pending.containsKey(id) ||
          !_locallyTakes(row) ||
          !await _allows(id)) {
        continue;
      }
      try {
        observed = _rememberGroupKey(row) || observed;
        if (attempted.add(name) && await _applyKey(row)) {
          await _savePrivate();
          await _ack(id);
        }
      } catch (_) {
        log?.call('Could not keep API key $name');
      }
    }
    if (observed) await _savePrivate();
  }

  bool _rememberGroupKey(_Row row) {
    final fingerprint = _fingerprint(row['delivery']['value'] as String?);
    if (fingerprint == null) return false;
    final seen = _groupKeyHistory.putIfAbsent(row['name'] as String, () => {});
    final version = _incomingVersion(row);
    if (version.compareTo(seen[fingerprint] ?? const _Version(0, '')) <= 0) {
      return false;
    }
    seen[fingerprint] = version;
    return true;
  }

  Future<bool> _applyKey(_Row row) async {
    final secure = vault!;
    final name = row['name'] as String;
    final id = row['id'] as String;
    final value = row['delivery']['value'] as String?;
    final version = _incomingVersion(row);
    final before = await secure.read(name);
    final old = _keyVersions[name];
    if (_fingerprint(before) != old?.fingerprint) return false;
    if (old != null && old.version.compareTo(version) >= 0) return true;
    if (before == value) {
      if (!await _allows(id)) return false;
      _keyVersions[name] = _KeyVersion(
        version,
        _fingerprint(value),
        false,
        fromGroup: old?.fromGroup ?? false,
      );
      await _savePrivate();
      return true;
    }
    final next = _KeyVersion(
      version,
      _fingerprint(value),
      false,
      fromGroup: true,
    );
    return _replaceKey(
      id,
      name,
      value,
      before,
      next,
      current: () => _allows(id),
    );
  }

  Future<bool> _replaceKey(
    String id,
    String name,
    String? value,
    String? before,
    _KeyVersion next, {
    Future<bool> Function()? current,
    String? restoring,
  }) async {
    final secure = vault!;
    final hold = before != null && before != value;
    final pending = <String, dynamic>{
      'name': name,
      'hold': hold,
      'before': _fingerprint(before),
      'next': next.toJson(),
      'restoring': ?restoring,
    };
    _pending[id] = pending;
    if (hold) _holdTimes[id] = _now().millisecondsSinceEpoch;
    await _savePrivate();
    if (hold) await secure.writePrivate('held.$id', before);
    var admitted = current == null || await current();
    if (hold && admitted) {
      final result = await call(
        restoring == null
            ? 'group_preference_hold'
            : 'group_preference_hold_local',
        {
          'id': id,
          'days': retentionDays(),
          if (restoring != null) 'name': name,
        },
      );
      admitted = result['allowed'] == true;
    }
    if (admitted && (current == null || await current())) {
      pending['attempted'] = true;
      await _savePrivate();
      pending['written'] = await secure.write(
        name,
        value,
        before,
        current: current,
      );
      await _savePrivate();
    }
    final finished = await _finishKey(id, pending);
    if (finished) changed?.call();
    return finished;
  }

  Future<void> _finishPending() async {
    for (final id in _discardingHolds.toList()) {
      try {
        await _discardHold(id);
      } catch (_) {
        log?.call('API key recovery cleanup will retry');
      }
    }
    for (final entry in _pending.entries.toList()) {
      try {
        if (entry.value['relay'] == true) {
          await _finishLinkedRelay(entry.key, entry.value['name'] as String);
        } else if (await _finishKey(entry.key, entry.value)) {
          changed?.call();
        }
      } catch (_) {
        log?.call('API key recovery will retry: ${entry.value['name']}');
      }
    }
  }

  Future<void> _discardHold(String id, {bool slotMissing = false}) async {
    _discardingHolds.add(id);
    await _savePrivate();
    if (!slotMissing) await vault!.deletePrivate('held.$id');
    await call('group_preference_hold_remove', {'id': id});
    _holdTimes.remove(id);
    _discardingHolds.remove(id);
    await _savePrivate();
  }

  Future<bool> _finishKey(String id, _Row pending) async {
    final name = pending['name'] as String;
    final next = _KeyVersion.from(
      (pending['next'] as Map).cast<String, dynamic>(),
    );
    final fingerprint = _fingerprint(await vault!.read(name));
    final written = pending['written'] as bool?;
    final attempted = pending['attempted'] == true;
    final applied =
        attempted && written != false && fingerprint == next.fingerprint;
    if (pending['hold'] == true) {
      if (written == true ||
          (attempted && written == null && fingerprint != pending['before'])) {
        final valueExists = await vault!.readPrivate('held.$id') != null;
        final present =
            valueExists &&
            (await call('group_preference_hold_commit', {
                  'id': id,
                }))['present'] ==
                true;
        if (!present) {
          await _discardLostHold(id, name, slotMissing: !valueExists);
        }
      } else {
        pending['written'] = false;
        await _discardHold(id);
      }
    }
    if (applied) {
      _keyVersions[name] = next;
      final restoring = pending['restoring'] as String?;
      if (restoring == null) {
        log?.call('Group API key applied: $name');
      } else {
        await _discardHold(restoring);
        log?.call('API key restored: $name');
      }
    }
    _pending.remove(id);
    await _savePrivate();
    return applied;
  }

  Future<void> _discardLostHold(
    String id,
    String name, {
    required bool slotMissing,
  }) async {
    log?.call('API key hold discarded: $name');
    await _discardHold(id, slotMissing: slotMissing);
  }

  /// A3's safe preview. The engine intersects the draft with current local
  /// inventory and the requested circle. It returns names only.
  Future<Map<String, dynamic>> preview(Map<String, dynamic> draft) =>
      _serial(() async {
        final status = await call('group_preference_status', {});
        if (status['enabled'] != true) return {'enabled': false};
        await call('group_preference_inventory', {
          'fields': fields.toList(),
          'key_names': vault?.names().toList() ?? const <String>[],
        });
        return call('group_settings_preview', draft);
      });

  Future<List<Map<String, dynamic>>> recoveryRows() => _serial(_recoveryRows);

  Future<List<_Row>> _recoveryRows() async {
    final reply = await call('group_recovery_list', {'includeExpired': true});
    return _rows(
      reply['items'],
    ).where((row) => row['kind'] == 'API key').toList();
  }

  Future<bool> restoreKey(String id) => _serial(() async {
    try {
      final secure = vault;
      if (secure == null) return false;
      await _loadVault();
      final row = (await _recoveryRows())
          .where((row) => row['id'] == id)
          .firstOrNull;
      if (row == null ||
          (row['expiresAt'] as int) <= _now().millisecondsSinceEpoch) {
        return false;
      }
      final name = row['title'] as String;
      final value = await secure.readPrivate('held.$id');
      if (value == null) {
        await _discardLostHold(id, name, slotMissing: true);
        changed?.call();
        return false;
      }
      final last = max(
        _keyVersions[name]?.version.at ?? 0,
        await secure.modifiedAt?.call(name) ?? 0,
      );
      final next = _KeyVersion(
        _Version(_revision(last), _writer),
        _fingerprint(value),
        true,
      );
      return await _replaceKey(
        _newHoldId(),
        name,
        value,
        await secure.read(name),
        next,
        restoring: id,
      );
    } catch (_) {
      log?.call('Could not restore the API key');
      return false;
    }
  });

  Future<int> purgeKeys({required bool expired}) =>
      _serial(() => _purgeKeys(expired: expired));

  Future<int> _purgeKeys({required bool expired}) async {
    final secure = vault;
    if (secure == null) return 0;
    await _loadVault();
    var count = 0;
    for (final row in await _recoveryRows()) {
      if (expired &&
          (row['expiresAt'] as int) > _now().millisecondsSinceEpoch) {
        continue;
      }
      final id = row['id'] as String;
      await _discardHold(id);
      count++;
    }
    return count + await _purgeOrphanHolds(secure);
  }

  Future<int> _purgeOrphanHolds(GroupKeyVault secure) async {
    final slots = await secure.heldSlots?.call();
    if (slots == null) return 0;
    final reply = await call('group_preference_hold_ids', {});
    if (reply['ids'] is! List) return 0;
    final catalogueIds = _names(reply['ids']);
    final held = slots
        .where((slot) => slot.startsWith('held.'))
        .map((slot) => slot.substring(5))
        .toSet();
    final now = _now().millisecondsSinceEpoch;
    final retention = Duration(days: retentionDays()).inMilliseconds;
    var count = 0;
    for (final id in held) {
      if (catalogueIds.contains(id) || _pending.containsKey(id)) continue;
      final since = _holdTimes.putIfAbsent(id, () => now);
      if (now - since < retention) continue;
      await secure.deletePrivate('held.$id');
      _holdTimes.remove(id);
      count++;
    }
    _holdTimes.removeWhere(
      (id, _) => !held.contains(id) && !_pending.containsKey(id),
    );
    await _savePrivate();
    return count;
  }
}
