// flutter test test_shots/recently_deleted_renders_test.dart --update-goldens
import 'dart:io';

import 'package:cache/linux_ui.dart';
import 'package:cache/notebook/notebook_model.dart';
import 'package:cache/notebook/places.dart';
import 'package:cache/screens/notebooks/entry_editor.dart';
import 'package:cache/screens/settings/storage_page.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/notebook_fake.dart';
import '../test/support/settings_rig.dart';
import 'shot_kit.dart';

void main() {
  setUpAll(loadShotFonts);

  for (final desktop in [false, true]) {
    testWidgets('Storage with recently deleted items at ${desktop ? 'desktop' : 'phone'} width', (tester) async {
      final backend = FakeNotebookBackend();
      final notebook = fakeNotebook(backend);
      final r = await SettingsRig.create(tester, recoveryNotebooks: notebook, hostedStorage: desktop);
      await notebook.start();
      const when = '2026-12-15T16:30:00-07:00';
      var deleted = DateTime.now().subtract(const Duration(days: 2)).millisecondsSinceEpoch;
      backend.recoveryNow = () => deleted += Duration.millisecondsPerHour;
      final heldBook = await notebook.saveNotebook(template: 'notes',
        def: const NotebookDef(name: 'Field notes', fields: [], sort: NotebookSort.recent));
      await notebook.saveEntry(notebookId: heldBook.id, occurredAt: when, title: 'Bridge inspection');
      await notebook.saveEntry(notebookId: heldBook.id, occurredAt: when, title: 'Trail repairs');
      await notebook.deleteNotebookToBatch(heldBook.id);
      final places = await notebook.ensureSavedPlaces();
      final place = await notebook.saveEntry(notebookId: places.id, occurredAt: when, title: 'Ridge campsite',
        place: const NbPlace(lat: 44.1, lon: -114.3));
      await notebook.deleteEntryToBatch(place.id);
      final entry = await notebook.saveEntry(notebookId: notebook.journal!.id, occurredAt: when, title: 'Private field notes', private: true);
      await notebook.deleteEntryToBatch(entry.id);
      final chat = r.store.create(title: 'Planning the weekend hike');
      await r.chat.deleteConversation(chat.id);
      File('${r.libraryDir.path}/library.zim').openSync(mode: FileMode.write)
        ..truncateSync(1900 << 20)
        ..closeSync();
      File('${r.modelsDir.path}/assistant.gguf').openSync(mode: FileMode.write)
        ..truncateSync(3700 << 20)
        ..closeSync();
      await tester.runAsync(r.storage.measure);
      debugLinuxUi = desktop;
      addTearDown(() => debugLinuxUi = null);
      phone(tester, size: desktop ? const Size(1440, 900) : const Size(390, 844), ratio: 1);
      await tester.pumpWidget(shotApp(StoragePage(deps: r.deps), desktop: desktop, theme: CacheThemeId.light));
      for (var i = 0; i < 4; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(find.text('Private entry'), findsOneWidget);
      expect(r.storage.measured, isTrue);
      await snap(tester, 'recently_deleted', desktop ? 'storage-desktop' : 'storage-phone');
      await r.dispose(tester);
    });
  }

  testWidgets('deleting an imported Obsidian entry explains how the original is restored', (tester) async {
    final notebook = fakeNotebook(FakeNotebookBackend());
    await notebook.start();
    final book = notebook.journal!;
    final entry = await notebook.saveEntry(notebookId: book.id, occurredAt: '2026-12-15T16:30:00-07:00',
        title: 'Trail notes', body: 'An imported Obsidian note.');
    phone(tester, size: const Size(390, 844), ratio: 1);
    await tester.pumpWidget(shotApp(EntryEditor(
      notebook: notebook, book: book, places: PlaceChoices.none, entry: entry, deviceImportSource: (_) async => 'Obsidian',
    )));
    await tester.tap(find.byKey(const ValueKey('editor-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('delete-imported')), findsOneWidget);
    await snap(tester, 'recently_deleted', 'imported-entry-confirmation');
  });
}
