// A text field's optional "format" hint ("tel" or "email"): it parses, round-trips, is ignored when unknown, and a Phone or Email
// value shows as tappable links under its input.

import 'dart:convert';

import 'package:cache/net/web_link.dart';
import 'package:cache/notebook/notebook_model.dart';
import 'package:cache/notebook/places.dart';
import 'package:cache/notebook/templates_model.dart';
import 'package:cache/screens/notebooks/field_inputs.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/notebook_fake.dart';

void main() {
  group('field format hint', () {
    test('tel and email parse and round-trip through toJson', () {
      for (final format in ['tel', 'email']) {
        final f = LogField.fromJson({'fid': 'f1', 'label': 'X', 'type': 'text', 'format': format})!;
        expect(f.format, format);
        final back = LogField.fromJson(jsonDecode(jsonEncode(f.toJson())))!;
        expect(back.format, format);
        expect(f.toJson()['format'], format);
        expect(f.toTemplate()['format'], format);
      }
    });

    test('an unknown format, or one on a field that is not text, means plain text and is not written', () {
      final unknown = LogField.fromJson({'label': 'X', 'type': 'text', 'format': 'url'})!;
      expect(unknown.format, isNull);
      expect(unknown.toJson().containsKey('format'), isFalse);
      expect(LogField.fromJson({'label': 'X', 'type': 'text', 'format': 5})!.format, isNull);
      expect(LogField.fromJson({'label': 'X', 'type': 'number', 'format': 'tel'})!.format, isNull);
    });

    test('a definition without format loads as before and writes no format key', () {
      final f = LogField.fromJson({'fid': 'f1', 'label': 'Vehicle', 'type': 'text'})!;
      expect(f.format, isNull);
      expect(f.toJson(), {'fid': 'f1', 'label': 'Vehicle', 'type': 'text'});
      expect(f.copyWith(label: 'Car').format, isNull);
    });

    test('a definition keeps the format through NotebookDef toJson and fromJson, and copyWith keeps it', () {
      const def = NotebookDef(name: 'Contacts', fields: [LogField(fid: 'f1', label: 'Phone', type: FieldType.text, format: 'tel')]);
      final back = NotebookDef.fromJson(jsonDecode(jsonEncode(def.toJson())) as Map);
      expect(back.fields.single.format, 'tel');
      expect(back.fields.single.copyWith(label: 'Mobile').format, 'tel');
    });

    test('the Contacts template gives Phone tel and Email email, and the other fields none', () {
      final text = '{"format":"cache-notebook-templates","templates":[{"id":"contacts","name":"Contacts","fields":['
          '{"label":"Phone","type":"text","format":"tel"},{"label":"Email","type":"text","format":"email"},{"label":"Call sign","type":"text"}]}]}';
      final t = parseTemplates(text).single;
      expect([for (final f in t.def.fields) f.format], ['tel', 'email', null]);
    });

    test('contactLinks makes one link per comma-separated item and skips what cannot be called or written', () {
      final tel = contactLinks('tel', '(208) 555-0100, +1 208-555-0199, none');
      expect([for (final l in tel) l.uri], ['tel:2085550100', 'tel:+12085550199']);
      expect([for (final l in tel) l.text], ['(208) 555-0100', '+1 208-555-0199']);
      final mail = contactLinks('email', 'a@example.org, b@example.org');
      expect([for (final l in mail) l.uri], ['mailto:a@example.org', 'mailto:b@example.org']);
      expect(contactLinks(null, '2085550100'), isEmpty);
      expect(contactLinks('url', '2085550100'), isEmpty);
      expect(contactLinks('tel', null), isEmpty);
    });
  });

  group('a Phone or Email value shows as links', () {
    final opened = <String>[];
    setUp(() {
      opened.clear();
      WebLinks.open = (u) async => opened.add(u);
    });

    Widget field(LogField f, Object? value) {
      final nb = fakeNotebook(FakeNotebookBackend());
      return MaterialApp(
        theme: buildTheme(CacheThemeId.light),
        home: Scaffold(
          body: FieldInput(
            field: f,
            value: value,
            notebook: nb,
            places: const PlaceChoices(here: _noHere, saved: _noPlaces),
            onChanged: (_) {},
          ),
        ),
      );
    }

    testWidgets('a tel value is a link that opens tel:', (tester) async {
      await tester.pumpWidget(field(const LogField(fid: 'f1', label: 'Phone', type: FieldType.text, format: 'tel'), '(208) 555-0100'));
      await tester.tap(find.byKey(const ValueKey('contact-link-tel:2085550100')));
      await tester.pump();
      expect(opened, ['tel:2085550100']);
    });

    testWidgets('several emails are several links, each opening mailto:', (tester) async {
      await tester.pumpWidget(field(const LogField(fid: 'f2', label: 'Email', type: FieldType.text, format: 'email'), 'a@example.org, b@example.org'));
      await tester.tap(find.byKey(const ValueKey('contact-link-mailto:b@example.org')));
      await tester.pump();
      expect(opened, ['mailto:b@example.org']);
      expect(find.byKey(const ValueKey('contact-link-mailto:a@example.org')), findsOneWidget);
    });

    testWidgets('a plain text field, and an empty tel field, show no link', (tester) async {
      await tester.pumpWidget(field(const LogField(fid: 'f3', label: 'Call sign', type: FieldType.text), '2085550100'));
      expect(find.byKey(const ValueKey('contact-link-tel:2085550100')), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(field(const LogField(fid: 'f1', label: 'Phone', type: FieldType.text, format: 'tel'), null));
      expect(find.byWidgetPredicate((w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('contact-link-')), findsNothing);
    });

    testWidgets('the phone and email keyboards are used for tel and email', (tester) async {
      await tester.pumpWidget(field(const LogField(fid: 'f1', label: 'Phone', type: FieldType.text, format: 'tel'), null));
      expect(tester.widget<TextField>(find.byKey(const ValueKey('field-f1'))).keyboardType, TextInputType.phone);
      await tester.pumpWidget(field(const LogField(fid: 'f2', label: 'Email', type: FieldType.text, format: 'email'), null));
      expect(tester.widget<TextField>(find.byKey(const ValueKey('field-f2'))).keyboardType, TextInputType.emailAddress);
    });
  });
}

Future<({double lat, double lon})?> _noHere() async => null;
Future<List<NbPlace>> _noPlaces() async => const [];
