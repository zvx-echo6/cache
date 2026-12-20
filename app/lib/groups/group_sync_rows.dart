import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';

import '../screens/settings/widgets.dart';
import '../sharing/group_share_choices.dart';
import '../sharing/groups_models.dart';
import '../sharing/share_items.dart';
import '../sharing/sharing_state.dart';
import '../video/format.dart';
import 'group_preference_rows.dart';
import 'groups_env.dart';

/// The same scoped controls wherever a group is shown. Each draft belongs to
/// one group and kind. Opening another row abandons the unconfirmed draft.
class GroupSyncRows extends StatefulWidget {
  const GroupSyncRows({
    super.key,
    required this.env,
    required this.group,
    this.label,
  });

  final GroupsEnv env;
  final Group group;
  final String? label;

  @override
  State<GroupSyncRows> createState() => _GroupSyncRowsState();
}

const _fileKinds = [
  GroupSyncKind.maps,
  GroupSyncKind.library,
  GroupSyncKind.models,
  GroupSyncKind.videos,
  GroupSyncKind.notebooks,
];

const _preferenceKinds = [GroupSyncKind.settings, GroupSyncKind.apiKeys];

class _GroupSyncRowsState extends State<GroupSyncRows> {
  GroupShareChoices? _choices;
  GroupSyncKind? _open;
  GroupSharePreview? _preview;
  GroupSettingsPreview? _preferences;
  bool _pending = false, _busy = false;
  String? _notice;

  GroupsEnv get _env => widget.env;
  Group get _group => widget.group;
  String get _id => _group.id;
  SharingState get _sharing => _env.groups.sharing;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() => _run(() async {
    _choices = await _sharing.groupShareChoices(_id);
  });

  Future<void> _run(Future<void> Function() operation) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await operation();
    } on CacheSearchException catch (error) {
      if (mounted) {
        if (error.code == 'unknown_item' || error.code == 'not_member') {
          await _refreshAfterRefusal();
        } else {
          _notice =
              _open == GroupSyncKind.notebooks &&
                  error.code == 'notebooks_unconfigured'
              ? 'No notebooks yet.'
              : 'Sharing choices are unavailable.';
        }
      }
    } catch (_) {
      if (mounted) _notice = 'Sharing choices are unavailable.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _expand(GroupSyncKind? kind) {
    _open = kind;
    _preview = null;
    _preferences = null;
    _pending = false;
  }

  Future<void> _refreshAfterRefusal() async {
    _expand(null);
    _choices = null;
    try {
      _choices = await _sharing.groupShareChoices(_id);
      _notice = 'Sharing changed. Open the choices again.';
    } catch (_) {
      _notice = 'Sharing choices are unavailable.';
    }
  }

  Future<GroupShareKindChoices?> _openKind(GroupSyncKind kind) async {
    _expand(kind);
    if (_sharing.groupWideningBlockedReason != null) {
      await _sharing.refreshGroupWideningAvailability();
      if (!mounted) return null;
    }
    _choices = await _sharing.groupShareChoices(_id);
    return mounted ? _choices?.kinds[kind] : null;
  }

  Future<void> _showKind(GroupSyncKind kind) => _run(() async {
    if (_open == kind) {
      _expand(null);
      return;
    }
    final basis = await _openKind(kind);
    if (basis == null) return;
    await _showPreview(
      kind,
      basis,
      _preferenceKinds.contains(kind)
          ? basis.draft
          : basis.draft.copyWith(enabled: true),
      pending: false,
    );
  });

  Future<void> _toggleKind(
    GroupSyncKind kind,
    GroupShareKindChoices basis,
    bool on,
  ) => _run(() async {
    if (!on && !basis.draft.enabled) {
      _expand(null);
    } else if (!on) {
      _expand(null);
      await _narrow(kind, basis, GroupShareDraft(enabled: false));
    } else {
      final current = await _openKind(kind);
      if (current == null) return;
      final draft = current.draft;
      final mayEnable = switch (kind) {
        GroupSyncKind.settings =>
          draft.settingsMode != GroupSettingsMode.off.wire,
        GroupSyncKind.apiKeys =>
          draft.keyNames.isNotEmpty &&
              _choices
                      ?.kinds[GroupSyncKind.settings]
                      ?.draft
                      .effectiveMode
                      .sends ==
                  true,
        _ => true,
      };
      await _showPreview(
        kind,
        current,
        draft.copyWith(enabled: mayEnable),
        pending: mayEnable,
      );
    }
  });

  Future<void> _showPreview(
    GroupSyncKind kind,
    GroupShareKindChoices basis,
    GroupShareDraft draft, {
    required bool pending,
  }) async {
    final preview = await _sharing.previewGroupShare(
      _id,
      kind,
      draft,
      basis: basis,
    );
    final preferences = await _readPreferences(preview);
    if (!mounted) return;
    _preferences = preferences;
    _preview = preview;
    _pending =
        pending && (preview.widening || preview.generation != basis.generation);
  }

  Future<GroupSettingsPreview?> _readPreferences(
    GroupSharePreview preview,
  ) async {
    if (!_preferenceKinds.contains(preview.kind)) return null;
    final draft = preview.draft;
    final reply = await _env.settingsSync!.groupSettingsPreview({
      'group': _id,
      if (preview.kind == GroupSyncKind.settings) ...{
        'mode': draft.effectiveMode.wire,
        'fields': draft.enabled ? draft.settings.toList() : <String>[],
      } else
        'key_names': draft.enabled ? draft.keyNames.toList() : <String>[],
    });
    if (reply['enabled'] != true) {
      throw const CacheSearchException(
        'unavailable',
        'Group Settings preview is unavailable',
      );
    }
    return GroupSettingsPreview.fromJson(reply);
  }

  Future<void> _changeMode(GroupSharePreview shown, GroupSettingsMode mode) {
    final basis = shown.basis;
    if (mode == GroupSettingsMode.off) {
      return _toggleKind(shown.kind, basis, false);
    }
    final current = basis.draft.effectiveMode;
    return _editPreference(
      shown,
      (draft) => draft.copyWith(
        enabled: true,
        settingsMode: mode.wire,
        settings: draft.settingsMode == GroupSettingsMode.off.wire
            ? _preferences!.availableFields
            : draft.settings,
      ),
      narrow: mode != current && mode.isWithin(current),
    );
  }

  Future<void> _changePreferenceTick(
    GroupSharePreview shown,
    String name,
    bool on,
  ) {
    final keys = shown.kind == GroupSyncKind.apiKeys;
    Set<String> names(GroupShareDraft draft) =>
        keys ? draft.keyNames : draft.settings;
    return _editPreference(
      shown,
      (draft) {
        final changed = {if (!keys || draft.enabled) ...names(draft)};
        if (on) {
          changed.add(name);
        } else {
          changed.remove(name);
        }
        if (!keys) return draft.copyWith(settings: changed);
        return changed.isEmpty
            ? GroupShareDraft(enabled: false, removeKey: name)
            : draft.copyWith(enabled: true, keyNames: changed);
      },
      narrow:
          !on &&
          shown.basis.draft.enabled &&
          names(shown.basis.draft).contains(name),
    );
  }

  Future<void> _editPreference(
    GroupSharePreview shown,
    GroupShareDraft Function(GroupShareDraft) edit, {
    required bool narrow,
  }) => _run(() async {
    if (narrow) {
      await _narrowWithDraft(shown, edit);
      return;
    }
    await _showPreview(
      shown.kind,
      shown.basis,
      edit(shown.draft),
      pending: true,
    );
  });

  Future<void> _narrowWithDraft(
    GroupSharePreview shown,
    GroupShareDraft Function(GroupShareDraft) edit,
  ) async {
    final kind = shown.kind;
    final narrowed = edit(shown.basis.draft);
    final pending = _pending ? edit(shown.draft) : null;
    final saved = await _narrow(kind, shown.basis, narrowed, pending: pending);
    if (saved == null) return;
    _open = kind;
    await _showPreview(
      kind,
      saved,
      pending?.rebase(narrowed, saved.draft) ?? saved.draft,
      pending: pending != null,
    );
  }

  Future<void> _changeItem(
    GroupSharePreview shown,
    GroupShareItem item,
    bool on,
  ) => _run(() async {
    final kind = shown.kind;
    final basis = shown.basis;
    final wasSelected = basis.items.any((saved) => saved.id == item.id);
    if (!on && wasSelected) {
      await _narrowWithDraft(shown, (draft) => draft.withItem(item, false));
      return;
    }

    // When the kind is off, an individual tick can start a draft for just
    // that item. The kind's usual policy for future local items still applies.
    final draft = basis.draft.enabled || _pending
        ? shown.draft
        : shown.draft.copyWith(
            items: {
              ...shown.draft.items,
              for (final other in shown.items)
                if (other.id != item.id) other.id: false,
            },
          );
    await _showPreview(kind, basis, draft.withItem(item, on), pending: true);
  });

  Future<GroupShareKindChoices?> _narrow(
    GroupSyncKind kind,
    GroupShareKindChoices basis,
    GroupShareDraft draft, {
    GroupShareDraft? pending,
  }) async {
    var result = await _sharing.narrowGroupShare(
      _id,
      kind,
      draft,
      basis: basis,
    );
    if (!mounted) return null;
    final current = result.choices?.kinds[kind];
    if (result.outcome == GroupShareOutcome.stale &&
        pending != null &&
        current != null) {
      _choices = result.choices;
      final replacement = await _sharing.previewGroupShare(
        _id,
        kind,
        pending.rebase(basis.draft, current.draft),
        basis: current,
      );
      if (!mounted) return null;
      result = GroupShareResult(
        result.outcome,
        choices: result.choices,
        preview: replacement,
      );
    }
    await _showResult(result);
    if (!mounted) return null;
    return result.outcome == GroupShareOutcome.applied
        ? _choices?.kinds[kind]
        : null;
  }

  Future<void> _add(GroupSharePreview preview) => _run(() async {
    if (preview.widening && _sharing.groupWideningBlockedReason != null) {
      await _sharing.refreshGroupWideningAvailability();
      if (!mounted) return;
    }
    final result = await _sharing.commitGroupShare(
      preview,
      askOwner: () async {
        if (!mounted) return null;
        return _env.confirmShare(context, _group.name);
      },
    );
    if (!mounted) return;
    await _showResult(result, fromAdd: true);
    if (!mounted) return;
    if (result.outcome == GroupShareOutcome.applied) {
      final basis = _choices?.kinds[preview.kind];
      if (basis != null && basis.draft.enabled) {
        _open = preview.kind;
        await _showPreview(preview.kind, basis, basis.draft, pending: false);
      }
    }
  });

  Future<void> _showResult(
    GroupShareResult result, {
    bool fromAdd = false,
  }) async {
    if (result.outcome == GroupShareOutcome.refreshRequired) {
      await _refreshAfterRefusal();
      return;
    }
    _choices = result.choices ?? _choices;
    final replacement = result.preview;
    _notice = switch (result.outcome) {
      GroupShareOutcome.applied => null,
      GroupShareOutcome.stale =>
        replacement == null
            ? 'Sharing changed. Open the choices again.'
            : 'Sharing changed. Review the updated choices before adding.',
      GroupShareOutcome.noProof =>
        replacement == null
            ? _sharing.groupWideningBlockedReason
            : 'Confirm the owner check again to add these choices.',
      GroupShareOutcome.refreshRequired ||
      GroupShareOutcome.unavailable => 'Sharing choices are unavailable.',
      GroupShareOutcome.busy => 'Another sharing change is in progress.',
    };
    final keepDraft = switch (result.outcome) {
      GroupShareOutcome.noProof => true,
      GroupShareOutcome.unavailable || GroupShareOutcome.busy => fromAdd,
      _ => false,
    };
    if (replacement == null && keepDraft) return;
    _expand(replacement?.kind);
    final preferences = replacement == null
        ? null
        : await _readPreferences(replacement);
    if (!mounted) return;
    _preview = replacement;
    _preferences = preferences;
    _pending = replacement != null;
  }

  Widget _kindRow(GroupSyncKind kind) {
    final label = groupShareKindLabel(kind);
    final basis = _choices?.kinds[kind];
    final open = _open == kind;
    final pending = open && _pending;
    final on = basis?.draft.enabled ?? false;
    final canEdit = !_busy && basis != null;
    return SettingsRow(
      key: ValueKey('group-share-${kind.shareWireName}'),
      title: label,
      status: [
        Part(
          pending
              ? 'Preview'
              : kind == GroupSyncKind.settings && basis != null
              ? basis.draft.effectiveMode.label
              : on
              ? 'On'
              : 'Off',
        ),
      ],
      onTap: canEdit ? () => _showKind(kind) : null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(open ? Icons.expand_less : Icons.expand_more, size: 20),
          const SizedBox(width: 6),
          Semantics(
            label: 'Share $label',
            child: Switch(
              key: ValueKey('group-share-switch-${kind.shareWireName}'),
              value: pending ? _preview!.draft.enabled : on,
              onChanged: canEdit
                  ? (value) => _toggleKind(kind, basis, value)
                  : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _details(GroupSyncKind kind, GroupSharePreview preview) {
    final enabled = _pending || preview.basis.draft.enabled;
    final offered = preview.items.where((item) => item.wouldSend).toList();
    final estimated = offered.any((item) => item.sizeEstimated);
    final items = preview.items.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_pending) ...[
          NoteText(
            '${offered.length} ${offered.length == 1 ? 'item' : 'items'} to send to ${_group.name} · '
            '${estimated ? 'about ' : ''}${formatBytes(preview.totalBytes)}',
          ),
          if (preview.placesWarning)
            NoteText(
              "Places: your saved places will be merged with ${_group.name}'s, and anyone in ${_group.name} can change or delete them.",
            ),
        ],
        if (items.isEmpty)
          NoteText(
            kind == GroupSyncKind.notebooks
                ? 'No notebooks yet.'
                : 'No items yet.',
          )
        else
          SettingsGroup(
            rows: [
              for (final item in items)
                SettingsRow(
                  key: ValueKey('group-share-item-${item.id}'),
                  title: item.name,
                  titleLines: 2,
                  statusLines: 2,
                  status: [
                    if (item.savedPlaces && item.name != 'Places')
                      const Part('Saved Places · '),
                    if (item.private) const Part('Private · '),
                    Part(
                      '${item.sizeEstimated ? 'About ' : ''}${formatBytes(item.size)}',
                    ),
                    if (enabled && item.selected && !item.wouldSend)
                      const Part(' · Not ready to send', Tone.quiet),
                  ],
                  onTap: _busy
                      ? null
                      : () => _changeItem(
                          preview,
                          item,
                          !(enabled && item.selected),
                        ),
                  trailing: Semantics(
                    label: item.name,
                    child: Checkbox(
                      key: ValueKey('group-share-tick-${item.id}'),
                      value: enabled && item.selected,
                      onChanged: _busy
                          ? null
                          : (value) =>
                                _changeItem(preview, item, value == true),
                    ),
                  ),
                ),
            ],
          ),
        if (_pending && preview.newItemsIncluded)
          NoteText(
            kind == GroupSyncKind.notebooks
                ? 'New public notebooks are included.'
                : 'New items on this device are included.',
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    final preferences = _preferences;
    final settings = _env.settingsSync;
    final reason = _sharing.groupWideningBlockedReason;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GroupLabel(widget.label ?? 'Shared with ${_group.name}'),
        for (final kind in [
          ..._fileKinds,
          if (settings != null) ..._preferenceKinds,
        ]) ...[
          _kindRow(kind),
          if (_open == kind) ...[
            if (preview != null)
              if (preferences != null && settings != null)
                GroupPreferenceRows(
                  groupName: _group.name,
                  preview: preview,
                  preferences: preferences,
                  settings: settings,
                  pending: _pending,
                  busy: _busy,
                  onMode: (mode) => _changeMode(preview, mode),
                  onTick: (name, on) =>
                      _changePreferenceTick(preview, name, on),
                )
              else
                _details(kind, preview),
            if (_notice != null) NoteText(_notice!),
            if (_pending && reason != null && reason != _notice)
              NoteText(reason),
            if (_pending && preview != null)
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: FilledButton(
                  key: const ValueKey('group-share-add'),
                  onPressed:
                      _busy ||
                          (kind == GroupSyncKind.apiKeys &&
                              preview.widening &&
                              preferences?.mode.sends != true)
                      ? null
                      : () => _add(preview),
                  child: const Text('Add'),
                ),
              ),
          ],
        ],
        if (_open == null && _notice != null) NoteText(_notice!),
      ],
    );
  }
}
