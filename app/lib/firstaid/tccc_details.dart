import 'package:flutter/material.dart';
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
  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Card details')),
    bottomNavigationBar: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: FilledButton(
          key: const ValueKey('tccc-apply-details'),
          onPressed: () {
            for (final e in _controllers.entries) {
              _draft.fields[e.key] = e.value.text;
            }
            Navigator.pop(context, _draft);
          },
          child: const Text('Apply to card'),
        ),
      ),
    ),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'Fill in what is known. Leave other details blank. Injury and application times are entered separately from when a card is saved.',
        ),
        for (final group in tcccGroups.entries)
          ExpansionTile(
            key: ValueKey('tccc-group-${group.key}'),
            initiallyExpanded: widget.openGroup == group.key,
            title: Text(group.key),
            children: [
              for (final f in group.value)
                Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: f.flag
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
                        ),
                ),
            ],
          ),
      ],
    ),
  );
}
