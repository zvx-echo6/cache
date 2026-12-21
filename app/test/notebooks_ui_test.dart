import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/notebook/notebook_map.dart';
import 'package:cache/layout/layout_state.dart';
import 'package:cache/notebook/notebook_model.dart';
import 'package:cache/notebook/notebook_state.dart';
import 'package:cache/notebook/places.dart';
import 'package:cache/notebook/templates.dart';
import 'package:cache/screens/notebooks/notebook_editor.dart';
import 'package:cache/screens/notebooks/notebook_screen.dart';
import 'package:cache/screens/notebooks/notebooks_screen.dart';
import 'package:cache/screens/notebooks/quick_add_sheet.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/notebook_fake.dart';

final DateTime _now = DateTime(2026, 10, 29, 16, 12);

Templates _templates() => Templates.parse(File('assets/notebook/templates.json').readAsStringSync(), File('assets/notebook/starters.json').readAsStringSync());

const PlaceChoices _places = PlaceChoices(here: _home, saved: _saved);
Future<({double lat, double lon})?> _home() async => (lat: 43.615, lon: -116.202);
Future<List<NbPlace>> _saved() async => const [NbPlace(lat: 43.6151, lon: -116.2021, label: 'Home', key: 'home')];

class _Rig {
  _Rig({FakeNotebookBackend? backend, Future<void> Function()? reloadRecoveryLayers}) : store = backend ?? FakeNotebookBackend() {
    nb = fakeNotebook(store, reloadRecoveryLayers: reloadRecoveryLayers);
  }

  final FakeNotebookBackend store;
  late final NotebookState nb;
  NotebookDeps get deps => NotebookDeps(notebook: nb, places: _places, now: () => _now);

  Future<void> pump(WidgetTester tester, Widget home) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await nb.start();
    await tester.pumpWidget(MaterialApp(key: UniqueKey(), theme: buildTheme(CacheThemeId.dark), home: home));
    await tester.pumpAndSettle();
  }

  Future<Notebook> generator({bool withEntry = true, String when = '2026-10-25T16:12:00-06:00'}) async {
    final t = _templates().starters.firstWhere((s) => s.id == 'starter.generator_test');
    final log = await nb.saveNotebook(template: t.template, def: t.def, templateRef: t.ref, map: false);
    if (withEntry) await nb.saveEntry(notebookId: log.id, occurredAt: when, values: {'f1': 20, 'f2': true, 'f3': 'Half'});
    return nb.notebook(log.id)!;
  }
}

class _DelayedDelete extends FakeNotebookBackend {
  final deleting = Completer<void>();
  final finish = Completer<void>();

  @override
  Future<Map<String, dynamic>> call(String op, [Map<String, dynamic> a = const {}]) async {
    if (op == 'entry_delete') {
      deleting.complete();
      await finish.future;
    }
    return super.call(op, a);
  }
}

void main() {
  testWidgets('notebook actions wait for the first recovered list', (tester) async {
    final opening = Completer<void>();
    final store = FakeNotebookBackend();
    final notebook = NotebookState(
      backend: store,
      mediaDir: () async => Directory.systemTemp,
      beforeFirstRead: () => opening.future,
    );
    final deps = NotebookDeps(notebook: notebook, places: _places);
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.dark),
      home: NotebooksScreen(deps: deps, templates: _templates()),
    ));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    final add = find.byKey(const ValueKey('notebooks-add'));
    final search = find.byKey(const ValueKey('notebooks-search'));
    expect(tester.widget<IconButton>(add).onPressed, isNull);
    expect(tester.widget<IconButton>(search).onPressed, isNull);
    await tester.tap(add);
    expect(store.calls, isEmpty);
    opening.complete();
    await tester.pumpAndSettle();
    expect(find.text('Journal'), findsOneWidget);
    expect(tester.widget<IconButton>(add).onPressed, isNotNull);
    await tester.pumpWidget(const SizedBox());
    notebook.dispose();
  });

  testWidgets('a fresh install shows the Journal and New notebook, nothing else', (tester) async {
    final r = _Rig();
    await r.pump(tester, NotebooksScreen(deps: r.deps, templates: _templates()));
    expect(find.text('Notebooks'), findsOneWidget);
    expect(find.text('Journal'), findsOneWidget);
    expect(find.text('Journal · 0 entries'), findsOneWidget);
    // + opens New notebook and Add from a file (the same sheet as Maps > Layers > My layers).
    await tester.tap(find.byKey(const ValueKey('notebooks-add')));
    await tester.pumpAndSettle();
    expect(find.text('New notebook'), findsOneWidget);
    expect(find.text('Add from a file'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('Log again'), findsNothing);
    expect(find.text('on map'), findsNothing, reason: 'no entry has a place yet');
  });

  testWidgets('a journal can pin its new entry action from the existing notebook menu', (tester) async {
    final r = _Rig();
    final directory = Directory.systemTemp.createTempSync('journal-pin');
    addTearDown(() => directory.deleteSync(recursive: true));
    final layout = LayoutState(settingsDirOverride: directory);
    await tester.runAsync(layout.init);
    await r.nb.start();
    final book = r.nb.journal!;
    await r.pump(tester, NotebookScreen(deps: NotebookDeps(notebook: r.nb, places: _places, layout: layout), notebookId: book.id));
    await tester.tap(find.byKey(const ValueKey('notebook-menu')));
    await tester.pumpAndSettle();
    expect(find.text('Add to Home'), findsOneWidget);
    await tester.tap(find.text('Add new entry shortcut to Home'));
    await tester.pumpAndSettle();
    expect(layout.hasShortcut(Shortcut.journalEntry(id: book.id, name: book.name)), isTrue);
    expect(layout.hasShortcut(Shortcut.notebook(id: book.id, name: book.name)), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    layout.dispose();
  });

  testWidgets('New notebook offers the templates and the starter logs; a starter is made at once and opens its quick add', (tester) async {
    final r = _Rig();
    await r.pump(tester, NotebooksScreen(deps: r.deps, templates: _templates()));
    await tester.tap(find.byKey(const ValueKey('notebooks-add')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('New notebook'));
    await tester.pumpAndSettle();
    for (final t in ['Journal', 'Log', 'Notes', 'Places', 'Repeaters']) {
      await tester.ensureVisible(find.byKey(ValueKey('template-${t.toLowerCase()}')));
      expect(find.byKey(ValueKey('template-${t.toLowerCase()}')), findsOneWidget);
    }
    expect(find.textContaining('Quick add, last done, due again.'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Starter logs'), 300, scrollable: find.byType(Scrollable).last);
    expect(find.text('Starter logs'), findsOneWidget);
    await tester.tap(find.text('Starter logs'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('HOME'), 300, scrollable: find.byType(Scrollable).last);
    await tester.scrollUntilVisible(find.text('Run time · Under load · Fuel level'), 100, scrollable: find.byType(Scrollable).last);
    await tester.tap(find.text('Generator test'));
    await tester.pumpAndSettle();
    final log = r.nb.logs.single;
    expect((log.name, log.isLog, log.def.dueEvery, log.templateRef), ('Generator test', true, 'month', 'starters/starter.generator_test@1'));
    // the quick add sheet over the new log's screen; with no entries the fields start empty
    expect(find.byKey(const ValueKey('quick-save')), findsOneWidget);
    expect(find.text('Run time'), findsWidgets);
    expect(find.textContaining('last:'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('quick-save')));
    await tester.pumpAndSettle();
    expect(find.text('Saved to Generator test'), findsOneWidget);
    expect(r.store.entries.single['notebook_id'], log.id);
    expect(find.text('LAST DONE'), findsOneWidget);
  });

  testWidgets('quick add starts from the last entry: numbers, choices and Yes/No, with "last:" captions', (tester) async {
    final r = _Rig();
    final g = await r.generator();
    await r.pump(tester, NotebooksScreen(deps: r.deps, templates: _templates()));
    expect(find.text('Log again'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('again-${g.id}')));
    await tester.pumpAndSettle();
    expect(find.text('last: 20 min'), findsOneWidget);
    expect(find.text('last: Yes'), findsOneWidget);
    expect(find.text('last: Half'), findsOneWidget);
    expect(find.widgetWithText(TextField, '20'), findsOneWidget);
    expect(find.text('Values start from your last entry. Change nothing and tap Save.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('quick-save')));
    await tester.pumpAndSettle();
    final latest = r.store.entries.last;
    expect(latest['values'], {'f1': 20, 'f2': true, 'f3': 'Half'});
    // Undo takes it back out
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(r.store.entries.length, 1);
    expect(r.store.calls, contains('entry_delete_permanent'));
    expect(r.store.calls, isNot(contains('entry_delete')));
  });

  testWidgets('a log\'s screen: Last done, Due again, entries by month; overdue on the shelf in words', (tester) async {
    final r = _Rig();
    final g = await r.generator();
    await r.pump(tester, NotebookScreen(deps: r.deps, notebookId: g.id));
    expect(find.text('LAST DONE'), findsOneWidget);
    expect(find.text('4 days ago'), findsOneWidget);
    expect(find.text('Sun 25 Oct · 20 min · Under load: Yes · Fuel level: Half'), findsOneWidget);
    expect(find.text('Due again in 4 weeks (every month)'), findsOneWidget);
    expect(find.text('OCTOBER'), findsOneWidget);
    expect(find.text('Add entry'), findsOneWidget);

    final r2 = _Rig();
    await r2.generator(when: '2026-09-24T16:12:00-06:00');
    await r2.pump(tester, NotebooksScreen(deps: r2.deps, templates: _templates()));
    expect(find.text('Log · Overdue by 5 days'), findsOneWidget);
  });

  testWidgets('Journal: empty state, the editor saves as you type, closing keeps an unfinished entry, Done finishes it', (tester) async {
    final r = _Rig();
    await r.nb.start();
    await r.pump(tester, NotebookScreen(deps: r.deps, notebookId: r.nb.journal!.id));
    expect(find.text('Nothing here yet.'), findsOneWidget);
    await tester.tap(find.text('Write an entry'));
    await tester.pumpAndSettle();
    // only what applies: a journal has no fields, and nothing is attached or checked yet
    expect(find.text('Documents'), findsNothing);
    expect(find.text('Checklist'), findsNothing);
    expect(find.text('Place: Home'), findsOneWidget, reason: 'Here, named from the saved place 15 m away');
    await tester.enterText(find.byKey(const ValueKey('editor-text')), 'Swapped six jugs at the shed.');
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(r.store.entries.single['draft'], isTrue);
    await tester.tap(find.byKey(const ValueKey('editor-close')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Unfinished entry · Thu 4:12 PM'), findsOneWidget);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('editor-done')));
    await tester.pumpAndSettle();
    expect(r.store.entries.single['draft'], isFalse);
    expect(find.textContaining('Unfinished entry'), findsNothing);
    expect(find.text('THIS WEEK'), findsOneWidget);
    expect(find.text('Swapped six jugs at the shed.'), findsOneWidget);
    expect(find.text('Thu 29 Oct · Home'), findsOneWidget);
  });

  testWidgets('swipe to delete has Undo; once the time is up the entry is gone', (tester) async {
    final r = _Rig();
    await r.nb.start();
    final j = r.nb.journal!;
    await r.nb.saveEntry(notebookId: j.id, occurredAt: '2026-10-28T09:00:00-06:00', title: 'Rally point', body: 'Meet at the lot.');
    await r.pump(tester, NotebookScreen(deps: r.deps, notebookId: j.id));
    await tester.drag(find.text('Rally point'), const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(find.text('Entry deleted'), findsOneWidget);
    expect(find.text('Rally point'), findsNothing);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(find.text('Rally point'), findsOneWidget);
    expect(r.store.entries, hasLength(1));
    await tester.drag(find.text('Rally point'), const Offset(-600, 0));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 7));
    await tester.pumpAndSettle();
    expect(r.store.entries, isEmpty);
    expect(r.store.recovery, hasLength(1));
  });

  testWidgets('rapid swipes show Undo for the latest exact batch and keep older batches', (tester) async {
    final r = _Rig();
    await r.nb.start();
    final book = r.nb.journal!;
    for (final name in ['First', 'Second', 'Failed']) {
      await r.nb.saveEntry(notebookId: book.id, occurredAt: '2026-10-28T09:00:00-06:00', title: name);
    }
    await r.pump(tester, NotebookScreen(deps: r.deps, notebookId: book.id));
    await tester.drag(find.text('First'), const Offset(-600, 0));
    await tester.pumpAndSettle();
    await tester.drag(find.text('Second'), const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(r.store.recovery.values.map((item) => item.summary['title']).toSet(), {'First', 'Second'});
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(find.text('First'), findsNothing);
    expect(find.text('Second'), findsOneWidget);
    expect(find.text('Undo'), findsNothing);
    expect(r.store.recovery.values.single.summary['title'], 'First');
  });

  testWidgets('swipe hides the row while recovery saves and brings it back after failure', (tester) async {
    final backend = _DelayedDelete();
    final r = _Rig(backend: backend);
    await r.nb.start();
    final book = r.nb.journal!;
    await r.nb.saveEntry(notebookId: book.id, occurredAt: '2026-10-28T09:00:00-06:00', title: 'Pending');
    await r.pump(tester, NotebookScreen(deps: r.deps, notebookId: book.id));
    await tester.drag(find.text('Pending'), const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(backend.deleting.isCompleted, isTrue);
    expect(find.text('Pending'), findsNothing);
    expect(find.text('Undo'), findsNothing);
    backend.failNext = 'no_space';
    backend.finish.complete();
    await tester.pumpAndSettle();
    expect(find.text('Pending'), findsOneWidget);
    expect(find.text('Could not delete entry (failed)'), findsOneWidget);
    expect(r.store.recovery, isEmpty);
  });

  testWidgets('the entry editor and quick editor both save recovery before closing', (tester) async {
    final r = _Rig();
    await r.nb.start();
    final journal = r.nb.journal!;
    final entry = await r.nb.saveEntry(notebookId: journal.id, occurredAt: '2026-10-28T09:00:00-06:00', title: 'Editable');
    await r.pump(tester, NotebookScreen(deps: r.deps, notebookId: journal.id));
    await tester.tap(find.text('Editable'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('editor-menu')));
    await tester.pumpAndSettle();
    r.store.failNext = 'no_space';
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('editor-menu')), findsOneWidget);
    expect(r.store.entries, hasLength(1));
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('editor-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(r.store.recovery.values.single.summary['object_id'], entry.id);
    expect(find.byKey(const ValueKey('editor-menu')), findsNothing);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();

    final log = await r.generator();
    final saved = (await r.nb.entries(log.id)).single;
    await r.pump(tester, Builder(builder: (context) => Scaffold(body: TextButton(
      onPressed: () => showQuickAdd(context, notebook: r.nb, log: log, places: _places, entry: saved),
      child: const Text('Edit log entry'),
    ))));
    await tester.tap(find.text('Edit log entry'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('quick-delete')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('quick-delete')), findsNothing);
    expect(r.store.recovery.values.single.summary['object_id'], saved.id);
    expect(find.text('Entry deleted'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(await r.nb.entry(saved.id), isNotNull);
  });

  testWidgets('Quick add times out checking an imported source and can be retried', (tester) async {
    final r = _Rig();
    await r.nb.start();
    final log = await r.generator();
    final saved = (await r.nb.entries(log.id)).single;
    final pending = Completer<String?>();
    var calls = 0;
    await r.pump(tester, Builder(builder: (context) => Scaffold(body: TextButton(
      onPressed: () => showQuickAdd(context, notebook: r.nb, log: log, places: _places, entry: saved,
        importSource: (_) { calls++; return calls == 1 ? pending.future : Future<String?>.value('Obsidian'); }),
      child: const Text('Edit imported log'),
    ))));
    await tester.tap(find.text('Edit imported log'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('quick-delete')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 31));
    expect(find.text('Could not check where this entry was imported from. Try again.'), findsOneWidget);
    expect(find.byKey(const ValueKey('quick-delete')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('quick-delete')));
    await tester.pumpAndSettle();
    expect(calls, 2, reason: 'the failed check leaves quick add available for retry');
    expect(find.byKey(const ValueKey('delete-imported')), findsOneWidget);
  });

  testWidgets('a Notes entry shows its checklist (Markdown) and documents; the row counts them', (tester) async {
    final r = _Rig();
    await r.nb.start();
    final notes = await r.nb.saveNotebook(template: 'notes', def: const NotebookDef(name: 'Family plan', fields: [], sort: NotebookSort.recent), map: false);
    await r.nb.saveEntry(
      notebookId: notes.id,
      occurredAt: '2026-10-27T10:00:00-06:00',
      title: 'Medical info: Dad',
      body: 'Blood type O+.\n\n- [x] 30-day supply in go-bag\n- [ ] Spare glasses',
      files: const [NbFile(id: 'd1', name: 'Prescription.pdf', mime: 'application/pdf')],
      private: true,
    );
    await r.pump(tester, NotebookScreen(deps: r.deps, notebookId: notes.id));
    expect(find.text('Medical info: Dad'), findsOneWidget);
    expect(find.text('Blood type O+.'), findsOneWidget);
    expect(find.text('Tue 27 Oct · 1 of 2 done · 1 document · Private'), findsOneWidget);
    await tester.tap(find.text('Medical info: Dad'));
    await tester.pumpAndSettle();
    // the checklist is Markdown in the text, formatted as typed (no separate checklist or formatting buttons)
    final text = tester.widget<TextField>(find.byKey(const ValueKey('editor-text'))).controller!.text;
    expect(text, 'Blood type O+.\n\n- [x] 30-day supply in go-bag\n- [ ] Spare glasses');
    expect(find.text('Checklist'), findsNothing);
    expect(find.byKey(const ValueKey('add-checklist')), findsNothing);
    expect(find.byKey(const ValueKey('markdown-help')), findsOneWidget);
    expect(find.text('Documents'), findsOneWidget);
    expect(find.text('Prescription.pdf'), findsOneWidget);
    expect(find.textContaining('Place:'), findsOneWidget);
  });

  testWidgets('the notebook editor: Create needs a name, names are unique, the fields are shown and cannot be changed', (tester) async {
    final r = _Rig();
    final g = await r.generator();
    final t = _templates().byId('log')!;
    await r.pump(tester, NotebookEditor(notebook: r.nb, template: t));
    expect(find.text('Due again'), findsOneWidget, reason: 'a log');
    expect(find.text('Show on map'), findsNothing, reason: 'no entries with places');
    await tester.enterText(find.byKey(const ValueKey('notebook-name')), '');
    await tester.pump();
    expect(tester.widget<TextButton>(find.byKey(const ValueKey('notebook-save'))).onPressed, isNull);
    await tester.enterText(find.byKey(const ValueKey('notebook-name')), 'generator test');
    await tester.pump();
    expect(find.text('You already have a notebook with this name.'), findsOneWidget);
    expect(tester.widget<TextButton>(find.byKey(const ValueKey('notebook-save'))).onPressed, isNull);

    expect(find.byKey(const ValueKey('add-field')), findsNothing, reason: '1.1: a notebook keeps the fields it is made with');

    await r.pump(tester, NotebookEditor(notebook: r.nb, existing: g));
    // The fields, read only: no Add field, nothing to drag, nothing opens.
    expect(find.text('FIELDS'), findsOneWidget);
    expect(find.text('Run time'), findsOneWidget);
    expect(find.text('Number · min'), findsOneWidget);
    expect(find.text('Under load'), findsOneWidget);
    expect(find.text('Fuel level'), findsOneWidget);
    expect(find.byKey(const ValueKey('add-field')), findsNothing);
    expect(find.byIcon(Icons.drag_handle), findsNothing);
    await tester.tap(find.text('Run time'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('field-label')), findsNothing, reason: 'no field sheet');
    expect(find.text('Hide field'), findsNothing);
    // A rename saves, and the fields stay as they were, byte for byte.
    final before = jsonEncode(g.def.toJson()['fields']);
    await tester.enterText(find.byKey(const ValueKey('notebook-name')), 'Generator check');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('notebook-save')));
    await tester.pumpAndSettle();
    expect(r.nb.notebook(g.id)!.name, 'Generator check');
    expect(jsonEncode(r.nb.notebook(g.id)!.def.toJson()['fields']), before);

    final notes = _templates().byId('notes')!;
    await r.pump(tester, NotebookEditor(notebook: r.nb, template: notes));
    expect(find.text('Due again'), findsNothing, reason: 'only a log has Due again');
    await tester.tap(find.byKey(const ValueKey('notebook-save')));
    await tester.pumpAndSettle();
    expect(r.nb.notebooks.map((n) => n.name), contains('Notes'));
  });

  testWidgets('search across notebooks groups the hits by notebook', (tester) async {
    final r = _Rig();
    await r.nb.start();
    await r.nb.saveEntry(notebookId: r.nb.journal!.id, occurredAt: '2026-10-27T16:12:00-06:00', title: 'Water cache restocked', body: 'Six jugs at the shed.');
    await r.pump(tester, NotebooksScreen(deps: r.deps, templates: _templates()));
    await tester.tap(find.byKey(const ValueKey('notebooks-search')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('search-field')), 'jugs');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('JOURNAL'), findsOneWidget);
    expect(find.text('Water cache restocked'), findsOneWidget);
  });

  testWidgets('deleting a notebook asks once, with its entry count', (tester) async {
    var layerReloads = 0;
    final r = _Rig(reloadRecoveryLayers: () async { layerReloads++; });
    final g = await r.generator();
    final directory = Directory.systemTemp.createTempSync('notebook-restore-layout');
    addTearDown(() => directory.deleteSync(recursive: true));
    final layout = LayoutState(settingsDirOverride: directory);
    addTearDown(layout.dispose);
    await tester.runAsync(layout.init);
    layout.addShortcut(Shortcut.notebook(id: g.id, name: g.name, log: g.isLog));
    final before = layout.shortcutsJson;
    await r.pump(tester, NotebooksScreen(deps: NotebookDeps(notebook: r.nb, places: _places, layout: layout), templates: _templates()));
    await tester.tap(find.byKey(ValueKey('notebook-${g.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('notebook-menu')));
    await tester.pumpAndSettle();
    expect(find.text('Show on map'), findsNothing, reason: 'no entries with places');
    await tester.tap(find.text('Delete notebook'));
    await tester.pumpAndSettle();
    expect(find.text('Delete Generator test and its 1 entry? You can restore it from Settings → Storage for 30 days.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('confirm-delete')));
    await tester.pumpAndSettle();
    expect(r.nb.notebook(g.id), isNull);
    expect(r.store.entries, isEmpty);
    expect(layout.shortcutsJson, isEmpty);
    expect(find.text('Journal'), findsOneWidget);
    expect(find.text('Notebook deleted'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(r.nb.notebook(g.id), isNotNull);
    expect(r.store.entries, hasLength(1));
    expect(layout.shortcutsJson, before);
    expect(layerReloads, 1);
  });

  test('My layers are the notebooks with places, by their own names; pins carry their entry', () async {
    final r = _Rig();
    await r.nb.start();
    final rally = await r.nb.saveNotebook(template: 'places', def: const NotebookDef(name: 'Rally points', fields: [], sort: NotebookSort.distance));
    expect(myLayers(r.nb.notebooks), isEmpty);
    await r.nb.saveEntry(notebookId: rally.id, occurredAt: '2026-10-27T16:12:00-06:00', title: 'Rally point 1', place: const NbPlace(lat: 42.59, lon: -114.4, label: 'Shoshone Falls lot'));
    expect([for (final n in myLayers(r.nb.notebooks)) n.name], ['Rally points']);
    final pins = notebookPinsGeoJson(await r.nb.pins());
    expect(pins['features'], [
      {
        'type': 'Feature',
        'geometry': {'type': 'Point', 'coordinates': [-114.4, 42.59]},
        'properties': {'entry': r.store.entries.last['id'], 'notebook': rally.id, 'title': 'Rally point 1'},
      },
    ]);
    await r.nb.setOnMap(r.nb.notebook(rally.id)!, false);
    expect(await r.nb.pins(), isEmpty);
    expect(myLayers(r.nb.notebooks).single.map, isFalse, reason: 'still listed, switched off');
  });
}
