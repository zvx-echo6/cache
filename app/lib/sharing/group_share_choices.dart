import 'groups_models.dart';

extension GroupShareKindWire on GroupSyncKind {
  String get shareWireName => this == GroupSyncKind.apiKeys ? 'api_keys' : name;
}

enum GroupSettingsMode {
  match('Match', 'Match', sends: true, receives: true),
  sendMine('SendMine', 'Send mine', sends: true),
  takeTheirs('TakeTheirs', 'Take theirs', receives: true),
  off('Off', 'Off');

  const GroupSettingsMode(
    this.wire,
    this.label, {
    this.sends = false,
    this.receives = false,
  });

  final String wire, label;
  final bool sends, receives;

  static GroupSettingsMode fromWire(Object? value) => values.firstWhere(
    (mode) => mode.wire == value,
    orElse: () => throw const FormatException('Invalid group Settings mode'),
  );

  bool isWithin(GroupSettingsMode other) =>
      (!sends || other.sends) && (!receives || other.receives);
}

/// Only names and directions cross from the preference preview into the UI.
class GroupSettingsPreview {
  GroupSettingsPreview.fromJson(Map<String, dynamic> json)
    : mode = GroupSettingsMode.fromWire(json['preview_mode']),
      availableFields = _names(json['available_fields']),
      availableKeys = _names(json['available_key_names']),
      outgoingFields = _names(json['fields']),
      outgoingKeys = _names(json['key_names']);

  static Set<String> _names(Object? value) =>
      Set.unmodifiable((value as List).cast<String>());

  final GroupSettingsMode mode;
  final Set<String> availableFields,
      availableKeys,
      outgoingFields,
      outgoingKeys;
}

/// A complete proposed choice for one kind. Seed edits from the current kind's
/// draft so that choices outside the edited row are preserved.
class GroupShareDraft {
  GroupShareDraft({
    required this.enabled,
    Map<String, bool> items = const {},
    Iterable<String> includePrivate = const [],
    this.settingsMode = 'Off',
    Iterable<String> settings = const [],
    Iterable<String> keyNames = const [],
    this.removeKey,
  }) : items = Map.unmodifiable(items),
       includePrivate = Set.unmodifiable(includePrivate),
       settings = Set.unmodifiable(settings),
       keyNames = Set.unmodifiable(keyNames);

  final bool enabled;
  final Map<String, bool> items;
  final Set<String> includePrivate, settings, keyNames;
  final String settingsMode;

  /// An explicit untick when disabling API keys. Plain Off keeps prior ticks.
  final String? removeKey;

  GroupSettingsMode get effectiveMode => enabled
      ? GroupSettingsMode.fromWire(settingsMode)
      : GroupSettingsMode.off;

  /// Carries a key removal only when it is supplied for this edit.
  GroupShareDraft copyWith({
    bool? enabled,
    Map<String, bool>? items,
    Iterable<String>? includePrivate,
    String? settingsMode,
    Iterable<String>? settings,
    Iterable<String>? keyNames,
    String? removeKey,
  }) => GroupShareDraft(
    enabled: enabled ?? this.enabled,
    items: items ?? this.items,
    includePrivate: includePrivate ?? this.includePrivate,
    settingsMode: settingsMode ?? this.settingsMode,
    settings: settings ?? this.settings,
    keyNames: keyNames ?? this.keyNames,
    removeKey: removeKey,
  );

  GroupShareDraft withItem(GroupShareItem item, bool on) {
    final private = {...includePrivate};
    if (!on) private.remove(item.id);
    if (on && item.private) private.add(item.id);
    return copyWith(items: {...items, item.id: on}, includePrivate: private);
  }

  bool allowsPublicNotebook(
    String group,
    String id,
    String? origin, {
    bool linkedOrigin = false,
  }) =>
      items[id] != false &&
      ((!linkedOrigin && (origin == null || origin == group)) ||
          items[id] == true ||
          includePrivate.contains(id));

  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'items': items,
    'include_private': includePrivate.toList(),
    'settings_mode': settingsMode,
    'settings': settings.toList(),
    'key_names': keyNames.toList(),
    'remove_key': ?removeKey,
  };

  /// Apply only changes from [original] to this draft onto [current].
  GroupShareDraft rebase(GroupShareDraft original, GroupShareDraft current) {
    // Keep a new removal for a retry. An applied removal is already in current.
    if (removeKey != null && removeKey != original.removeKey) return this;
    final rebasedItems = Map.of(current.items);
    for (final id in {...original.items.keys, ...items.keys}) {
      final choice = items[id];
      if (choice == original.items[id]) continue;
      if (choice == null) {
        rebasedItems.remove(id);
      } else {
        rebasedItems[id] = choice;
      }
    }
    return GroupShareDraft(
      enabled: enabled == original.enabled ? current.enabled : enabled,
      items: rebasedItems,
      includePrivate: _rebaseSet(
        original.includePrivate,
        includePrivate,
        current.includePrivate,
      ),
      settingsMode: settingsMode == original.settingsMode
          ? current.settingsMode
          : settingsMode,
      settings: _rebaseSet(original.settings, settings, current.settings),
      keyNames: _rebaseSet(original.keyNames, keyNames, current.keyNames),
    );
  }

  static Set<String> _rebaseSet(
    Set<String> original,
    Set<String> edited,
    Set<String> current,
  ) => current
      .difference(original.difference(edited))
      .union(edited.difference(original));
}

class GroupShareItem {
  GroupShareItem.fromJson(Map json)
    : id = json['id'] as String,
      name = json['name'] as String,
      size = json['size'] as int,
      sizeEstimated = json['size_estimated'] as bool,
      private = json['private'] as bool,
      privateIncluded = json['private_included'] as bool,
      savedPlaces = json['saved_places'] as bool,
      selected = json['selected'] as bool,
      wouldSend = json['would_send'] as bool;

  final String id, name;
  final int size;
  final bool sizeEstimated,
      private,
      privateIncluded,
      savedPlaces,
      selected,
      wouldSend;
}

List<GroupShareItem> _items(Object? json) =>
    List.unmodifiable((json as List).cast<Map>().map(GroupShareItem.fromJson));

class GroupShareKindChoices {
  GroupShareKindChoices.fromJson(Map json)
    : generation = json['selection_generation'] as String,
      inventoryAvailable = json['inventory_available'] as bool,
      items = _items(json['items']),
      draft = GroupShareDraft(
        enabled: json['enabled'] as bool,
        items: (json['item_choices'] as Map).cast<String, bool>(),
        includePrivate: (json['include_private'] as List).cast<String>(),
        settingsMode: json['settings_mode'] as String,
        settings: (json['settings'] as List).cast<String>(),
        keyNames: (json['key_names'] as List).cast<String>(),
      );

  final String generation;
  final bool inventoryAvailable;
  final List<GroupShareItem> items;
  final GroupShareDraft draft;
}

class GroupShareChoices {
  GroupShareChoices.fromJson(Map<String, dynamic> json)
    : group = json['group'] as String,
      rosterVersion = json['roster_version'] as int,
      kinds = Map.unmodifiable({
        for (final kind in (json['kinds'] as List).cast<Map>())
          GroupSyncKind.fromWire(kind['kind']): GroupShareKindChoices.fromJson(
            kind,
          ),
      });

  final String group;
  final int rosterVersion;
  final Map<GroupSyncKind, GroupShareKindChoices> kinds;
}

/// The exact immutable draft and opaque token corresponding to what the UI shows.
class GroupSharePreview {
  GroupSharePreview.fromJson(
    this.group,
    this.kind,
    this.draft,
    Map<String, dynamic> json, {
    required this.basis,
  }) : token = json['preview'] as String,
       widening = json['widening'] as bool,
       rosterVersion = json['roster_version'] as int,
       generation = json['selection_generation'] as String,
       items = _items(json['items']),
       totalBytes = json['total_bytes'] as int,
       newItemsIncluded = json['new_items_included'] as bool,
       placesWarning = json['places_warning'] as bool {
    if (json['group'] != group ||
        json['kind'] != kind.shareWireName ||
        json['enabled'] != draft.enabled ||
        token.isEmpty) {
      throw const FormatException('Invalid group share preview');
    }
  }

  final String group, generation, token;
  final GroupSyncKind kind;
  final GroupShareDraft draft;
  final GroupShareKindChoices basis;
  final int rosterVersion, totalBytes;
  final bool widening, newItemsIncluded, placesWarning;
  final List<GroupShareItem> items;
}

enum GroupShareOutcome {
  applied,
  stale,
  noProof,
  refreshRequired,
  unavailable,
  busy,
}

class GroupShareResult {
  const GroupShareResult(this.outcome, {this.choices, this.preview});

  final GroupShareOutcome outcome;
  final GroupShareChoices? choices;
  final GroupSharePreview? preview;
}
