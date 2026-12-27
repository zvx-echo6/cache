// A FieldInput keeps its text with its own field when the list of fields changes while an editor is open, and keeps what the
// person typed when the same field is rebuilt.

import 'package:cache/notebook/notebook_model.dart';
import 'package:cache/notebook/places.dart';
import 'package:cache/screens/notebooks/field_inputs.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/notebook_fake.dart';

Future<({double lat, double lon})?> _noHere() async => null;
Future<List<NbPlace>> _noPlaces() async => const [];

LogField _f(String fid, String label) => LogField(fid: fid, label: label, type: FieldType.text);

/// An editor-like column: one FieldInput per field, built in a loop, values kept by field id as the editors keep them.
class _Harness extends StatefulWidget {
  const _Harness({super.key, required this.fields, required this.values, this.keyed = true});

  final List<LogField> fields;
  final Map<String, Object?> values;
  final bool keyed;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  late List<LogField> fields = widget.fields;
  late final Map<String, Object?> values = {...widget.values};

  void setFields(List<LogField> f) => setState(() => fields = f);

  @override
  Widget build(BuildContext context) {
    final nb = fakeNotebook(FakeNotebookBackend());
    return MaterialApp(
      theme: buildTheme(CacheThemeId.light),
      home: Scaffold(
        body: Column(
          children: [
            for (final f in fields)
              FieldInput(
                key: widget.keyed ? ValueKey('field-input-${f.fid}') : null,
                field: f,
                value: values[f.fid],
                notebook: nb,
                places: const PlaceChoices(here: _noHere, saved: _noPlaces),
                onChanged: (v) => setState(() => values[f.fid!] = v),
              ),
          ],
        ),
      ),
    );
  }
}

String _shown(WidgetTester tester, String fid) => tester.widget<TextField>(find.byKey(ValueKey('field-$fid'))).controller!.text;

void main() {
  final a = _f('f1', 'A'), b = _f('f2', 'B'), c = _f('f3', 'C');
  const values = <String, Object?>{'f1': 'one', 'f2': 'two', 'f3': 'three'};

  testWidgets('inserting a field at the front and removing one leaves each field its own text', (tester) async {
    final key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: key, fields: [b, c], values: values));
    expect([_shown(tester, 'f2'), _shown(tester, 'f3')], ['two', 'three']);
    key.currentState!.setFields([a, b, c]);
    await tester.pump();
    expect([_shown(tester, 'f1'), _shown(tester, 'f2'), _shown(tester, 'f3')], ['one', 'two', 'three']);
    key.currentState!.setFields([a, c]);
    await tester.pump();
    expect([_shown(tester, 'f1'), _shown(tester, 'f3')], ['one', 'three']);
  });

  testWidgets('without keys, a different field in the same place shows its own value', (tester) async {
    final key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: key, fields: [a, b], values: values, keyed: false));
    expect([_shown(tester, 'f1'), _shown(tester, 'f2')], ['one', 'two']);
    key.currentState!.setFields([c, a]);
    await tester.pump();
    expect([_shown(tester, 'f3'), _shown(tester, 'f1')], ['three', 'one']);
    key.currentState!.setFields([b]);
    await tester.pump();
    expect(_shown(tester, 'f2'), 'two');
  });

  testWidgets('typing in a field and rebuilding with the same field keeps the typed text', (tester) async {
    final key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: key, fields: [a, b], values: values));
    await tester.enterText(find.byKey(const ValueKey('field-f1')), 'one and more');
    await tester.pump();
    expect(_shown(tester, 'f1'), 'one and more');
    key.currentState!.setFields([a, b]);
    await tester.pump();
    expect(_shown(tester, 'f1'), 'one and more');
    expect(_shown(tester, 'f2'), 'two');
  });
}
