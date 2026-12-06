import 'package:flutter/material.dart';
import 'first_aid_layout.dart';
import 'tccc_model.dart';

/// A separate editable copy: Back/Cancel never changes the card underneath.
class TcccDetailsScreen extends StatefulWidget {
  const TcccDetailsScreen({super.key, required this.record, this.openGroup});
  final TcccRecord record;
  final String? openGroup;
  @override
  State<TcccDetailsScreen> createState() => _TcccDetailsScreenState();
}

class _TcccDetailsScreenState extends State<TcccDetailsScreen> {
  late final TcccRecord _draft = widget.record.copy();
  late final _controllers = {
    for (final fs in tcccGroups.values)
      for (final f in fs)
        if (!f.flag && f.choices.isEmpty)
          f.key: TextEditingController(text: _draft.value(f.key)),
  };
  late String? _group = widget.openGroup;

  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _apply() {
    for (final entry in _controllers.entries) {
      _draft.fields[entry.key] = entry.value.text;
    }
    Navigator.pop(context, _draft);
  }

  Widget _field(TcccField f) => f.flag
      ? CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(f.label),
          value: _draft.value(f.key) == 'true',
          onChanged: (v) => setState(
            () =>
                _draft.fields[f.key] = v == true ? 'true' : '',
          ),
        )
      : f.choices.isNotEmpty
      ? DropdownButtonFormField<String>(
          initialValue: _draft.value(f.key),
          decoration: InputDecoration(labelText: f.label),
          items: [
            const DropdownMenuItem(
              value: '',
              child: Text('Not recorded'),
            ),
            for (final c in f.choices)
              DropdownMenuItem(value: c, child: Text(c)),
          ],
          onChanged: (v) => _draft.fields[f.key] = v ?? '',
        )
      : TextField(
          key: ValueKey('tccc-field-${f.key}'),
          controller: _controllers[f.key],
          onTap: () => _draft.canonicalTqEdited(f.key),
          onChanged: (_) => _draft.canonicalTqEdited(f.key),
          onSubmitted: (_) => _draft.canonicalTqEdited(f.key),
          minLines: f.lines,
          maxLines: f.lines == 1 ? 1 : null,
          decoration: InputDecoration(labelText: f.label),
        );

  Widget _older() => ExpansionTile(
    key: const ValueKey('tccc-older-details'),
    tilePadding: EdgeInsets.zero,
    title: const Text('Older card details'),
    subtitle: const Text('Saved earlier. Shown for reference only.'),
    children: [
      for (final (label, value) in _draft.olderDetails)
        ListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: Text(label),
          subtitle: Text(value),
        ),
    ],
  );

  static const _intro = Text(
    'Fill in what is known. Leave other details blank. Injury and application times are entered separately from when a card is saved.',
  );

  Widget _applyButton() => FilledButton(
    key: const ValueKey('tccc-apply-details'),
    onPressed: _apply,
    child: const Text('Apply to card'),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Card details')),
    body: SafeArea(top: false, child: FirstAidFrame(builder: (context, split) {
      final groups = tcccGroups;
      final selected = _group ?? groups.keys.first;
      if (!split) {
        return Column(children: [
          Expanded(child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              _intro,
              for (final group in groups.entries)
                ExpansionTile(
                  key: ValueKey('tccc-group-${group.key}'),
                  initiallyExpanded: _group == group.key,
                  onExpansionChanged: (open) {
                    if (open) _group = group.key;
                    if (!open && _group == group.key) _group = null;
                  },
                  title: Text(group.key),
                  children: [
                    for (final f in group.value)
                      Padding(padding: const EdgeInsets.only(bottom: 14), child: _field(f)),
                  ],
                ),
              if (_draft.olderDetails.isNotEmpty) _older(),
            ],
          )),
          Padding(padding: const EdgeInsets.all(16), child: SizedBox(width: double.infinity, child: _applyButton())),
        ]);
      }
      return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SizedBox(width: 248, child: ListView(children: [
          for (final name in groups.keys)
            ListTile(
              key: ValueKey('tccc-group-$name'),
              selected: selected == name,
              title: Text(name),
              onTap: () {
                FocusManager.instance.primaryFocus?.unfocus();
                setState(() => _group = name);
              },
            ),
        ])),
        const VerticalDivider(width: 40),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Expanded(child: ListView(
            key: PageStorageKey('tccc-fields-$selected'),
            children: [
              Text(selected, style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 8), _intro, const SizedBox(height: 24),
              FirstAidGrid(children: [for (final f in groups[selected]!) _field(f)]),
              if (_draft.olderDetails.isNotEmpty) _older(),
              const SizedBox(height: 20),
            ],
          )),
          Align(alignment: Alignment.centerRight, child: _applyButton()),
        ])),
      ]);
    })),
  );
}
