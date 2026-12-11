import 'package:flutter/material.dart';

import '../../settings/app_settings.dart';
import '../../weather/catalogue.dart' show isAllowedAddress;
import '../../weather/weather_state.dart';
import 'widgets.dart';

/// Asks for the address of the source list; Use the default puts the published one back. An address that is not https is refused.
Future<void> changeSourceList(BuildContext context, WeatherState w) async {
  final r = await showDialog<(String, String)>(context: context, builder: (_) => _SourceListDialog(initial: w.catalogueUrl));
  if (r == null) return;
  if (r.$1 == 'save') {
    final u = Uri.tryParse(r.$2);
    if (u == null || !isAllowedAddress(u)) {
      if (context.mounted) say(context, 'Enter an address that starts with https://');
      return;
    }
  }
  await w.setCatalogueUrl(r.$1 == 'default' ? null : r.$2);
}

/// Weather settings > Advanced: the Source list address, where the list of weather and alerts sources comes from.
List<Widget> sourceListSection(BuildContext context, AppSettings settings, WeatherState w) => [
  SettingsGroup(
    label: 'Advanced',
    rows: [
      SettingsRow(
        key: const ValueKey('source-list-address'),
        icon: Icons.link,
        title: 'Source list address',
        status: [
          Part(settings.catalogueUrl == null ? 'Default · ${w.catalogueUrl}' : w.catalogueUrl),
          if (w.catalogueErrors[w.catalogueUrl] case final e?) Part(' · $e', Tone.warn),
        ],
        statusLines: 3,
        onTap: () => changeSourceList(context, w),
      ),
    ],
  ),
  const NoteText('Where Cache gets the list of weather and alerts sources. Change it only if someone gives you another address.'),
];

/// Asks for the source list's address. Answers ("save", address) or ("default", ""), or nothing when cancelled.
class _SourceListDialog extends StatefulWidget {
  const _SourceListDialog({required this.initial});

  final String initial;

  @override
  State<_SourceListDialog> createState() => _SourceListDialogState();
}

class _SourceListDialogState extends State<_SourceListDialog> {
  late final TextEditingController _ctl = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Source list address'),
    content: TextField(key: const ValueKey('source-list-field'), controller: _ctl, keyboardType: TextInputType.url, autocorrect: false, style: const TextStyle(fontFamily: 'monospace', fontSize: 14)),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      TextButton(key: const ValueKey('source-list-default'), onPressed: () => Navigator.pop(context, ('default', '')), child: const Text('Use the default')),
      TextButton(key: const ValueKey('source-list-save'), onPressed: () => Navigator.pop(context, ('save', _ctl.text.trim())), child: const Text('Save')),
    ],
  );
}
