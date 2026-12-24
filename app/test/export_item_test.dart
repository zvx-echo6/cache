// Export on an item's menu: a saved place gives a GPX waypoint, an entry gives Markdown, a Contacts entry a vCard. The file goes to
// the share sheet (replaced here by a recorder).

import 'dart:convert';
import 'dart:io';

import 'package:cache/notebook/export_item.dart';
import 'package:cache/notebook/notebook_model.dart';
import 'package:cache/notebook/places.dart';
import 'package:cache/notebook/templates_model.dart';
import 'package:cache/screens/notebooks/entry_editor.dart';
import 'package:cache/screens/notebooks/notebook_screen.dart';
import 'package:cache/screens/notebooks/notebooks_screen.dart';
import 'package:cache/screens/notebooks/places_screen.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

import 'support/notebook_fake.dart';

Templates _templates() => Templates.parse(File('assets/notebook/templates.json').readAsStringSync(), File('assets/notebook/starters.json').readAsStringSync());

Future<({double lat, double lon})?> _noHere() async => null;

NbEntry _entry({String? title, String? body, NbPlace? place, Map<String, dynamic> values = const {}}) =>
    NbEntry(id: 'e1', notebookId: 'b1', occurredAt: '2026-10-27T10:00:00-06:00', title: title, body: body, place: place, values: values);

Notebook _book(String template, NotebookDef def) => Notebook(id: 'b1', template: template, def: def);

void main() {
  late ExportFile? shared;
  final original = shareExportFile;
  setUp(() {
    shared = null;
    shareExportFile = (context, f) async => shared = f;
  });
  tearDown(() => shareExportFile = original);

  group('file names', () {
    test('characters Windows and iOS reject are dropped', () {
      expect(exportFileName('a/b\\c:d*e?f"g<h>i|j', 'gpx'), 'a b c d e f g h i j.gpx');
    });
    test('empty, blank and reserved names fall back to Cache export', () {
      expect(exportFileName('', 'md'), 'Cache export.md');
      expect(exportFileName(null, 'md'), 'Cache export.md');
      expect(exportFileName('  /:*  ', 'vcf'), 'Cache export.vcf');
      expect(exportFileName('CON', 'gpx'), 'Cache export.gpx');
      expect(exportFileName('...', 'gpx'), 'Cache export.gpx');
    });
    test('trailing dots and spaces go, long names are cut', () {
      expect(exportFileName('Camp. ', 'gpx'), 'Camp.gpx');
      expect(exportFileName('x' * 200, 'md').length, 83);
    });
  });

  group('files', () {
    test('a place gives valid GPX with an escaped name and its coordinates', () {
      final f = exportPlace(_entry(title: 'Tom & Jerry\'s <cache>', body: 'Water "here" & shade', place: const NbPlace(lat: 42.531, lon: -113.661)));
      expect((f.name, f.mime), ('Tom & Jerry\'s cache.gpx', 'application/gpx+xml'));
      final doc = XmlDocument.parse(utf8.decode(f.bytes));
      final wpt = doc.findAllElements('wpt').single;
      expect((wpt.getAttribute('lat'), wpt.getAttribute('lon')), ('42.531', '-113.661'));
      expect(wpt.getElement('name')!.innerText, 'Tom & Jerry\'s <cache>');
      expect(wpt.getElement('desc')!.innerText, 'Water "here" & shade');
      expect(wpt.getElement('ele'), isNull, reason: 'no elevation is known for a saved place');
    });

    test('GPX has an elevation when one is given and no description when there is none', () {
      final x = gpxForPlace(name: 'Peak', lat: 1.5, lon: 2.5, ele: 3000.5);
      final wpt = XmlDocument.parse(x).findAllElements('wpt').single;
      expect(wpt.getElement('ele')!.innerText, '3000.5');
      expect(wpt.getElement('desc'), isNull);
    });

    test('an entry gives Markdown with its text and field values', () {
      const def = NotebookDef(name: 'Hikes', fields: [LogField(fid: 'f1', label: 'Trail', type: FieldType.text)]);
      final f = exportEntryMarkdown(_entry(title: 'Ridge day', body: 'Dry and windy.', values: {'f1': 'North ridge'}), _book('log', def));
      expect((f.name, f.mime), ('Ridge day.md', 'text/markdown'));
      final text = utf8.decode(f.bytes);
      expect(text, startsWith('---\n'));
      expect(text, contains('notebook: Hikes'));
      expect(text, contains('trail: North ridge'));
      expect(text, contains('Dry and windy.'));
    });

    test('a Contacts entry gives a vCard named after the contact', () {
      final t = _templates().byId('contacts')!;
      final def = NotebookDef(name: 'People', fields: [for (var i = 0; i < t.def.fields.length; i++) LogField(fid: 'f$i', label: t.def.fields[i].label, type: t.def.fields[i].type)]);
      final f = exportEntry(_entry(title: 'Sam Rivera', body: 'Neighbour.', values: {'f1': 'sam@example.org', 'f2': 'K7ABC'}), _book('contacts', def));
      expect((f.name, f.mime), ('Sam Rivera.vcf', 'text/vcard'));
      final text = utf8.decode(f.bytes);
      expect(text, contains('BEGIN:VCARD'));
      expect(text, contains('FN:Sam Rivera'));
      expect(text, contains('EMAIL:sam@example.org'));
      expect(text, contains('X-CALLSIGN:K7ABC'));
    });

    test('a place entry in a Places notebook gives GPX; any other entry gives Markdown', () {
      const def = NotebookDef(name: 'Places', fields: []);
      final p = exportEntry(_entry(title: 'Spring', place: const NbPlace(lat: 1, lon: 2)), _book('places', def));
      expect(p.mime, 'application/gpx+xml');
      final n = exportEntry(_entry(title: 'Spring', place: const NbPlace(lat: 1, lon: 2)), _book('journal', def));
      expect(n.mime, 'text/markdown');
    });
  });

  group('menus', () {
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    NotebookDeps depsFor(FakeNotebookBackend store, [PlaceNotebookDeps? pd]) => NotebookDeps(notebook: fakeNotebook(store), places: const PlaceChoices(here: _noHere, saved: _noSaved), placesDeps: pd);

    testWidgets('saved place detail: Export in the menu shares a GPX file', (tester) async {
      final store = FakeNotebookBackend();
      final nb = fakeNotebook(store);
      await tester.runAsync(nb.start);
      final book = await tester.runAsync(nb.ensureSavedPlaces);
      final e = await tester.runAsync(() => nb.saveEntry(notebookId: book!.id, occurredAt: '2026-10-27T10:00:00-06:00', title: 'North gate', body: 'Locked at night.', place: const NbPlace(lat: 42.531, lon: -113.661)));
      final deps = NotebookDeps(notebook: nb, places: const PlaceChoices(here: _noHere, saved: _noSaved));
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: PlaceView(deps: deps, book: book!, entryId: e!.id)));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('place-menu')));
      await tester.pumpAndSettle();
      expect(find.text('Export'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('place-export')));
      await settle(tester);
      expect(shared, isNotNull);
      expect(shared!.name, 'North gate.gpx');
      expect(utf8.decode(shared!.bytes), contains('<name>North gate</name>'));
    });

    testWidgets('entry editor: Export shares Markdown, and a vCard in a Contacts notebook', (tester) async {
      final store = FakeNotebookBackend();
      final nb = fakeNotebook(store);
      await tester.runAsync(nb.start);
      final t = _templates().byId('contacts')!;
      final people = await tester.runAsync(() => nb.saveNotebook(template: t.template, def: t.def.copyWith(name: 'People'), templateRef: t.ref, map: false));
      final sam = await tester.runAsync(() => nb.saveEntry(notebookId: people!.id, occurredAt: '2026-10-25T16:12:00-06:00', title: 'Sam Rivera', body: 'Neighbour.'));
      final journal = nb.journal!;
      final day = await tester.runAsync(() => nb.saveEntry(notebookId: journal.id, occurredAt: '2026-10-25T16:12:00-06:00', title: 'A day', body: 'Dry.'));
      tester.view.physicalSize = const Size(900, 3000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      Future<void> exportFrom(Notebook book, NbEntry entry) async {
        shared = null;
        await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: EntryEditor(key: ValueKey(entry.id), notebook: nb, book: book, places: PlaceChoices.none, entry: entry)));
        await settle(tester);
        await tester.tap(find.byKey(const ValueKey('editor-menu')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('editor-export')));
        await settle(tester);
      }

      await exportFrom(nb.notebooks.firstWhere((n) => n.id == people!.id), sam!);
      expect(shared!.name, 'Sam Rivera.vcf');
      expect(utf8.decode(shared!.bytes), contains('FN:Sam Rivera'));

      await exportFrom(journal, day!);
      expect(shared!.name, 'A day.md');
      expect(utf8.decode(shared!.bytes), contains('Dry.'));
    });

    testWidgets('a failing share says so and does not crash', (tester) async {
      final store = FakeNotebookBackend();
      final nb = fakeNotebook(store);
      await tester.runAsync(nb.start);
      final journal = nb.journal!;
      final day = await tester.runAsync(() => nb.saveEntry(notebookId: journal.id, occurredAt: '2026-10-25T16:12:00-06:00', title: 'A day', body: 'Dry.'));
      shareExportFile = (context, f) async => throw const FileSystemException('full');
      tester.view.physicalSize = const Size(900, 3000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: EntryEditor(notebook: nb, book: journal, places: PlaceChoices.none, entry: day)));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('editor-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('editor-export')));
      await settle(tester);
      expect(find.text('The file could not be exported.'), findsOneWidget);
    });

    testWidgets('the New notebook picker shows a contact card icon for Contacts', (tester) async {
      final store = FakeNotebookBackend();
      final deps = depsFor(store);
      tester.view.physicalSize = const Size(900, 3000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: NewNotebookScreen(deps: deps, templates: _templates())));
      await tester.pump();
      expect(templateIcon('contact'), Icons.contact_page_outlined);
      final card = find.byKey(const ValueKey('template-contacts'));
      expect(card, findsOneWidget);
      expect(find.descendant(of: card, matching: find.byIcon(Icons.contact_page_outlined)), findsOneWidget);
    });
  });
}

Future<List<NbPlace>> _noSaved() async => const [];
