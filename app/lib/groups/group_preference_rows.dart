import 'package:flutter/material.dart';

import '../screens/settings/widgets.dart';
import '../sharing/group_share_choices.dart';
import '../sharing/groups_models.dart';
import '../sharing/settings_sync.dart';

/// The names-only details for the two preference circles.
class GroupPreferenceRows extends StatelessWidget {
  const GroupPreferenceRows({
    super.key,
    required this.groupName,
    required this.preview,
    required this.preferences,
    required this.settings,
    required this.pending,
    required this.busy,
    required this.onMode,
    required this.onTick,
  });

  final String groupName;
  final GroupSharePreview preview;
  final GroupSettingsPreview preferences;
  final SettingsSync settings;
  final bool pending, busy;
  final ValueChanged<GroupSettingsMode> onMode;
  final void Function(String name, bool selected) onTick;

  bool get _keys => preview.kind == GroupSyncKind.apiKeys;

  String _label(String name) => _keys
      ? settings.keyLabel(name)
      : settings.settings
                .where((field) => field.key == name)
                .firstOrNull
                ?.label ??
            name;

  String _summary() {
    final mode = preferences.mode;
    if (_keys) {
      final count = preferences.outgoingKeys.length;
      return '$count API ${count == 1 ? 'key' : 'keys'} to send to $groupName';
    }
    final receive = preview.draft.settings
        .intersection(preferences.availableFields)
        .length;
    final send = preferences.outgoingFields.length;
    return [
      if (mode.sends) 'Send $send ${send == 1 ? 'setting' : 'settings'}',
      if (mode.receives)
        'Take $receive ${receive == 1 ? 'setting' : 'settings'}',
    ].join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final mode = preferences.mode;
    final available = _keys
        ? preferences.availableKeys
        : preferences.availableFields;
    final chosen = preview.draft.enabled
        ? (_keys ? preview.draft.keyNames : preview.draft.settings)
        : const <String>{};
    final names = {...available, ...chosen}.toList()
      ..sort(
        (a, b) => _label(a).toLowerCase().compareTo(_label(b).toLowerCase()),
      );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!_keys)
          SettingsGroup(
            rows: [
              for (final choice in GroupSettingsMode.values)
                SettingsRow(
                  key: ValueKey('group-setting-mode-${choice.wire}'),
                  title: choice.label,
                  leading: Icon(
                    choice == mode
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                  ),
                  selected: choice == mode,
                  chevron: false,
                  onTap: busy || choice == mode ? null : () => onMode(choice),
                ),
            ],
          ),
        if (_keys && !mode.sends)
          const NoteText(
            'To send API keys, set Settings to Match or Send mine.',
          ),
        if (pending) NoteText(_summary()),
        if (pending && !_keys && preferences.outgoingKeys.isNotEmpty)
          NoteText(
            'API keys to send to $groupName: ${preferences.outgoingKeys.map(settings.keyLabel).join(', ')}',
          ),
        if (_keys || mode != GroupSettingsMode.off)
          if (names.isEmpty)
            NoteText(_keys ? 'No API keys yet.' : 'No settings available.')
          else
            SettingsGroup(
              rows: [
                for (final name in names)
                  _tickRow(
                    name,
                    available: available.contains(name),
                    selected: chosen.contains(name),
                  ),
              ],
            ),
      ],
    );
  }

  Widget _tickRow(
    String name, {
    required bool available,
    required bool selected,
  }) {
    final label = _label(name);
    final mayEdit =
        !busy &&
        (selected || (available && (!_keys || preferences.mode.sends)));
    return SettingsRow(
      title: label,
      titleLines: 2,
      status: available ? null : [const Part('Unavailable', Tone.quiet)],
      onTap: mayEdit ? () => onTick(name, !selected) : null,
      trailing: Semantics(
        label: label,
        child: Checkbox(
          key: ValueKey('group-share-tick-$name'),
          value: selected,
          onChanged: mayEdit ? (value) => onTick(name, value == true) : null,
        ),
      ),
    );
  }
}
