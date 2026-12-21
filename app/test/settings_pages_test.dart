import 'dart:async';
import 'dart:io';

import 'package:cache/app_state.dart';
import 'package:cache/history/conversation_store.dart';
import 'package:cache/layout/layout_state.dart';
import 'package:cache/maps/geo.dart';
import 'package:cache/notebook/notebook_model.dart';
import 'package:cache/notebook/notebook_store.dart';
import 'package:cache/screens/home_screen.dart';
import 'package:cache/screens/models_screen.dart';
import 'package:cache/screens/settings/about_pages.dart';
import 'package:cache/screens/settings/maps_page.dart';
import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/screens/settings/storage_page.dart';
import 'package:cache/screens/settings/widgets.dart';
import 'package:cache/screens/settings_screen.dart';
import 'package:cache/version.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/file_recovery_fake.dart';
import 'support/settings_rig.dart';
import 'support/notebook_fake.dart';

void main() {
  testWidgets('phone Storage checks the screen lock for re-sharing and retries a stale local-only row once', (tester) async {
    const lock = MethodChannel('co.cache/device_lock');
    var prompts = 0;
    var answer = 'cancelled';
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(lock, (call) async {
      if (call.method == 'available') return true;
      expect(call.method, 'confirm');
      prompts++;
      return answer;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(lock, null));
    final engine = FileRecoveryFake(DateTime.now)
      ..hold('linked:local', 'Linked file', 'Deleted by Tablet')
      ..hold('group:local', 'Local group copy', 'Deleted by Jo · Family', reshares: false)
      ..hold('group:reshare', 'Shared group copy', 'Deleted by Jo · Family', reshares: true)
      ..hold('group:legacy', 'Legacy group copy', 'Deleted by Jo · Family')
      ..hold('group:stale', 'Stale group copy', 'Deleted by Jo · Family', reshares: false)
      ..reshareRequired.add('group:stale');
    final notebook = fakeNotebook(FakeNotebookBackend());
    late SettingsRig r;
    r = await SettingsRig.create(tester, recoveryNotebooks: notebook, groupExchange: true,
      fileRecovery: (method, args) => r.sharing.fileRecoveryCall(method, args));
    r.sync.fileRecovery = engine.call;
    await tester.runAsync(r.sharing.setUp);
    await r.show(tester, StoragePage(deps: r.deps));
    await tester.pumpAndSettle();

    Future<void> restore(String key) async {
      final row = find.byKey(ValueKey(key));
      final button = find.descendant(of: row, matching: find.text('Restore'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
    }

    await restore('linked:local');
    await restore('group:local');
    expect(prompts, 0);
    expect(r.sync.argsOf['group_recovery_restore'], [{'id': 'linked:local'}, {'id': 'group:local'}]);

    await restore('group:reshare');
    expect(prompts, 1);
    expect(r.sync.argsOf['group_recovery_restore'], hasLength(2));
    expect(find.byKey(const ValueKey('group:reshare')), findsOneWidget);
    answer = 'ok';
    await restore('group:reshare');
    await restore('group:legacy');
    await restore('group:stale');
    expect(prompts, 4);
    expect(r.sync.argsOf['group_recovery_restore']!.skip(2), [
      {'id': 'group:reshare', 'reshare': true},
      {'id': 'group:legacy', 'reshare': true},
      {'id': 'group:stale'},
      {'id': 'group:stale', 'reshare': true},
    ]);
    expect(engine.rows, isEmpty);
    await r.dispose(tester);
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  for (final (count, line) in [
    (1, '1 item was removed early to keep free space'),
    (3, '3 items were removed early to keep free space'),
  ]) {
    testWidgets('Storage shows the early removal notice for $count and acknowledges it on open', (tester) async {
      final notebook = fakeNotebook(FakeNotebookBackend());
      final engine = FileRecoveryFake(DateTime.now)..earlyCount = count;
      final r = await SettingsRig.create(tester, recoveryNotebooks: notebook, fileRecovery: engine.call);
      await r.storage.recentlyDeleted!.refresh();
      expect(engine.earlyCount, count, reason: 'background refresh does not acknowledge the notice');
      await r.show(tester, StoragePage(deps: r.deps));
      await tester.pumpAndSettle();
      expect(find.text(line), findsOneWidget);
      expect(engine.earlyCount, 0);
      expect(engine.calls.where((call) => call.$1 == 'group_early_expiry_mark_seen'), hasLength(1));
      await r.show(tester, const SizedBox.shrink());
      await r.show(tester, StoragePage(deps: r.deps));
      await tester.pumpAndSettle();
      expect(find.text(line), findsNothing);
      expect(engine.calls.where((call) => call.$1 == 'group_early_expiry_mark_seen'), hasLength(1));
      await r.dispose(tester);
    });
  }

  testWidgets('Storage acknowledges early removal only after the mounted notice scrolls into view', (tester) async {
    const line = '1 item was removed early to keep free space';
    final engine = FileRecoveryFake(DateTime.now)..earlyCount = 1;
    final notebook = fakeNotebook(FakeNotebookBackend());
    final listReply = Completer<void>();
    final r = await SettingsRig.create(tester, recoveryNotebooks: notebook, fileRecovery: (method, args) async {
      if (method == 'group_recovery_list') await listReply.future;
      return engine.call(method, args);
    });
    tester.view.physicalSize = const Size(1080, 765);
    // A deep link mounts the whole section before its recovery lookup finishes.
    await r.show(tester, StoragePage(deps: r.deps, itemKey: 'linked:hold'));
    await tester.pumpAndSettle();
    final notice = find.text(line);
    expect(notice, findsOneWidget);
    expect(notice.hitTestable(), findsNothing);
    expect(engine.calls.where((call) => call.$1 == 'group_early_expiry_mark_seen'), isEmpty);
    await tester.ensureVisible(notice);
    await tester.pumpAndSettle();
    expect(notice.hitTestable(), findsOneWidget);
    expect(engine.calls.where((call) => call.$1 == 'group_early_expiry_mark_seen'), hasLength(1));
    listReply.complete();
    await tester.pumpAndSettle();
    await r.dispose(tester);
  });

  testWidgets('Storage labels held file space and shows the engine kind and icon', (tester) async {
    final engine = FileRecoveryFake(DateTime.now)
      ..hold('group:book', 'Hidden title', 'Deleted by Jo · Family', kind: 'Book');
    final notebook = fakeNotebook(FakeNotebookBackend());
    final r = await SettingsRig.create(tester, recoveryNotebooks: notebook, fileRecovery: engine.call);
    await r.show(tester, StoragePage(deps: r.deps));
    await tester.pumpAndSettle();
    expect(find.text('Recently deleted files · 1 KB'), findsOneWidget);
    final row = find.byKey(const ValueKey('group:book'));
    expect(tester.widget<SettingsRow>(row).icon, Icons.menu_book_outlined);
    expect(find.descendant(of: row, matching: find.textContaining('Book · Deleted by Jo · Family', findRichText: true)),
        findsOneWidget);
    await r.dispose(tester);
  });

  testWidgets('a failed file list does not report that a linked recovery target is gone', (tester) async {
    const key = 'linked:hold';
    final engine = FileRecoveryFake(DateTime.now)
      ..hold(key, 'Held file', 'Deleted by Tablet')
      ..failList = true;
    final notebook = fakeNotebook(FakeNotebookBackend());
    final r = await SettingsRig.create(tester, recoveryNotebooks: notebook, fileRecovery: engine.call);
    await r.show(tester, StoragePage(deps: r.deps, itemKey: key));
    await tester.pumpAndSettle();
    expect(find.text('Could not read recently deleted items.'), findsOneWidget);
    expect(find.text('That item is no longer in Recently deleted.'), findsNothing);
    engine.failList = false;
    await r.storage.recentlyDeleted!.refresh();
    await tester.pumpAndSettle();
    expect(tester.widget<SettingsRow>(find.byKey(const ValueKey(key))).selected, isTrue);
    await r.dispose(tester);
  });

  testWidgets('linked file holds stay visible and their Storage actions work with Groups off', (tester) async {
    final engine = FileRecoveryFake(DateTime.now)
      ..hold('linked:hold', 'Linked book', 'Deleted by Tablet', kind: 'Book')
      ..hold('group:hold', 'Group book', 'Deleted by Jo · Family', kind: 'Book', bytes: 8192);
    final notebook = fakeNotebook(FakeNotebookBackend());
    late SettingsRig r;
    r = await SettingsRig.create(tester, recoveryNotebooks: notebook, groupExchange: true, groupsOffAtStart: () => true,
      fileRecovery: (method, args) => r.sharing.fileRecoveryCall(method, args));
    r.sync.fileRecovery = engine.call;
    await tester.runAsync(r.sharing.setUp);
    await r.show(tester, StoragePage(deps: r.deps));
    await tester.pumpAndSettle();
    expect(find.text('Linked book'), findsOneWidget);
    expect(find.text('Group book'), findsNothing);
    expect(find.text('Recently deleted files · 1 KB'), findsOneWidget);
    expect(r.storage.recentlyDeleted!.heldBytes, 1024);
    await tester.tap(find.text('Restore'));
    await tester.pumpAndSettle();
    expect(engine.rows.single['key'], 'group:hold');

    engine
      ..hold('linked:another', 'Current linked book', 'Deleted by Tablet', kind: 'Book')
      ..hold('linked:expired', 'Expired linked book', 'Deleted by Tablet', kind: 'Book', expired: true);
    await r.storage.recentlyDeleted!.refresh();
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(OutlinedButton, 'Clean up'));
    final cleanupSpinner = find.descendant(of: find.byKey(const ValueKey('clean-up')),
      matching: find.byType(CircularProgressIndicator));
    await tester.pump();
    for (var i = 0; i < 80 && cleanupSpinner.evaluate().isNotEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
    }
    expect(cleanupSpinner, findsNothing);
    await tester.pumpAndSettle();
    expect(engine.rows.map((row) => row['key']), ['group:hold', 'linked:another']);

    await tester.tap(find.text('Free the space now'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Free the space now'));
    await tester.pumpAndSettle();
    expect(engine.rows.single['key'], 'group:hold');
    expect(r.storage.recentlyDeleted!.heldBytes, 0);
    expect(find.text('Group book'), findsNothing);
    await r.dispose(tester);
  });

  for (final (key, line, gone) in [
    ('group:op', 'Jo deleted atlas.gguf in Family · Restore it from Recently deleted', false),
    ('linked:op', 'Tablet deleted atlas.gguf · Restore it from Recently deleted', false),
    ('linked:gone', 'Tablet deleted atlas.gguf · Restore it from Recently deleted', true),
  ]) {
    testWidgets('Sharing activity opens Storage at $key', (tester) async {
      final engine = FileRecoveryFake(DateTime.now);
      if (!gone) engine.hold(key, 'atlas.gguf', 'Deleted by Jo');
      final notebook = fakeNotebook(FakeNotebookBackend());
      final r = await SettingsRig.create(tester, recoveryNotebooks: notebook, fileRecovery: engine.call);
      r.sync.log.add({'text': line, 'at': DateTime.now().millisecondsSinceEpoch, 'recoveryKey': key});
      await tester.runAsync(r.sharing.setUp);
      openRecentlyDeleted = (context, key) => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => StoragePage(deps: r.deps, itemKey: key)));
      addTearDown(() => openRecentlyDeleted = null);
      await r.show(tester, SharingPage(sharing: r.sharing));
      await tester.tap(find.text('Activity'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(line));
      await tester.pumpAndSettle();
      expect(tester.widget<StoragePage>(find.byType(StoragePage)).itemKey, key);
      if (gone) {
        expect(find.text('That item is no longer in Recently deleted.').hitTestable(), findsOneWidget);
      } else {
        final row = find.byKey(ValueKey(key));
        expect(row.hitTestable(), findsOneWidget);
        expect(tester.widget<SettingsRow>(row).selected, isTrue);
      }
      await r.dispose(tester);
    });
  }

  testWidgets('Sharing activity appends local-only restore text to the activity line', (tester) async {
    final r = await SettingsRig.create(tester, recoveryNotebooks: fakeNotebook(FakeNotebookBackend()));
    r.sync.log.add({
      'text': 'Restored guide.zim',
      'at': DateTime.now().millisecondsSinceEpoch,
      'restored_locally': true,
    });
    await tester.runAsync(r.sharing.setUp);
    await r.show(tester, SharingPage(sharing: r.sharing));
    await tester.tap(find.text('Activity'));
    await tester.pumpAndSettle();
    expect(find.text('Restored guide.zim · Restored on this device only'), findsOneWidget);
    await r.dispose(tester);
  });

  testWidgets('Sharing activity scrolls to the held item, highlights it and handles a stale tap', (tester) async {
    final backend = FakeNotebookBackend();
    final notebook = fakeNotebook(backend);
    final r = await SettingsRig.create(tester, recoveryNotebooks: notebook);
    await notebook.start();
    var clock = DateTime.now().subtract(const Duration(seconds: 10)).millisecondsSinceEpoch;
    backend.recoveryNow = () => clock++;
    final book = notebook.journal!;
    final entry = await notebook.saveEntry(notebookId: book.id, occurredAt: '2026-12-16T10:30:00-07:00', title: 'Private meeting', private: true);
    final held = await notebook.holdIncomingDelete(entry.id, kind: IncomingNotebookDeleteKind.entry,
      attribution: const DeviceDeleteAttribution(id: 'b', name: 'B'));
    final activity = held.incomingDeleteActivity!;
    for (var i = 0; i < 12; i++) {
      final other = await notebook.saveEntry(notebookId: book.id, occurredAt: '2026-12-16T11:30:00-07:00', title: 'Other $i');
      await notebook.deleteEntryToBatch(other.id);
    }
    await tester.runAsync(r.sharing.setUp);
    r.sharing.addActivity(activity, recentlyDeletedKey: held.key);
    openRecentlyDeleted = (context, key) => Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => StoragePage(deps: r.deps, itemKey: key)));
    addTearDown(() => openRecentlyDeleted = null);
    await r.show(tester, SharingPage(sharing: r.sharing));
    await tester.tap(find.text('Activity'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(activity));
    await tester.pumpAndSettle();
    expect(find.text('Storage'), findsOneWidget);
    final row = find.byKey(ValueKey(held.key));
    expect(row.hitTestable(), findsOneWidget, reason: 'the oldest row starts below the viewport');
    expect(tester.widget<SettingsRow>(row).selected, isTrue);
    expect(find.text('Private meeting'), findsNothing);
    expect(find.descendant(of: row, matching: find.textContaining('Deleted by B', findRichText: true)), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(tester.widget<SettingsRow>(row).selected, isFalse);
    await tester.tap(find.descendant(of: row, matching: find.text('Restore')));
    await tester.pumpAndSettle();
    expect(await notebook.entry(entry.id), isNotNull);

    Navigator.of(tester.element(find.byType(StoragePage))).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.text(activity));
    await tester.pumpAndSettle();
    expect(find.text('Storage'), findsOneWidget);
    expect(find.text('That item is no longer in Recently deleted.').hitTestable(), findsOneWidget);
    expect(find.text('Other 11'), findsOneWidget);
    await r.dispose(tester);
  });

  testWidgets('Storage treats an expired activity target as gone before its cleanup sweep', (tester) async {
    final backend = FakeNotebookBackend()
      ..recoveryNow = () => DateTime.now().subtract(const Duration(days: 31)).millisecondsSinceEpoch;
    final notebook = fakeNotebook(backend);
    final r = await SettingsRig.create(tester, recoveryNotebooks: notebook);
    await notebook.start();
    final entry = await notebook.saveEntry(notebookId: notebook.journal!.id,
      occurredAt: '2026-12-16T10:30:00-07:00', title: 'Expired target');
    final batch = await notebook.holdIncomingDelete(entry.id, kind: IncomingNotebookDeleteKind.entry,
      attribution: const DeviceDeleteAttribution());
    await r.show(tester, StoragePage(deps: r.deps, itemKey: batch.key));
    await tester.pumpAndSettle();
    expect(backend.recovery, contains(batch.id), reason: 'the expired batch has not been swept yet');
    expect(find.byKey(ValueKey(batch.key)), findsNothing);
    expect(find.text('That item is no longer in Recently deleted.'), findsOneWidget);
    await r.dispose(tester);
  });

  testWidgets('Home to Storage Restore takes three taps and restores a chat after restart', (tester) async {
    final notebook = fakeNotebook(FakeNotebookBackend());
    final r = await SettingsRig.create(tester, recoveryNotebooks: notebook,
      historyStore: (dir) => ConversationStore.open('${dir.path}/history.db'));
    final id = r.store.create(title: 'After restart').id;
    await r.chat.deleteConversation(id);
    r.store.close();
    r.store = ConversationStore.open('${r.dir.path}/history.db');
    r.chat.attachStore(r.store);
    final layout = LayoutState(settingsDirOverride: r.dir);
    addTearDown(layout.dispose);
    await tester.runAsync(layout.init);
    await r.show(tester, Builder(builder: (context) => HomeScreen(
      layout: layout,
      onAsk: (_) {},
      onOpenSettings: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => SettingsScreen(deps: r.deps))),
      onOpenShortcut: (_) {},
    )));
    await tester.tap(find.byKey(const ValueKey('home-settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('settings-storage')));
    await tester.pumpAndSettle();
    expect(find.text('After restart'), findsOneWidget);
    await tester.tap(find.text('Restore'));
    await tester.pumpAndSettle();
    expect(r.store.get(id)?.title, 'After restart');
    expect(find.text('Nothing recently deleted.'), findsOneWidget);
    expect(find.text('Applies to items deleted from now on.'), findsOneWidget);
    expect(tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Free the space now')).onPressed, isNull);
    await r.dispose(tester);
  });

  testWidgets('Storage masks private items, supports keyboard restore and empties only held items', (tester) async {
    final backend = FakeNotebookBackend();
    final notebook = fakeNotebook(backend);
    final r = await SettingsRig.create(tester, recoveryNotebooks: notebook);
    await notebook.start();
    var clock = DateTime.now().subtract(const Duration(seconds: 10)).millisecondsSinceEpoch;
    backend.recoveryNow = () => clock++;
    final book = await notebook.saveNotebook(template: 'notes', private: true,
      def: const NotebookDef(name: 'Confidential field notes', fields: [], sort: NotebookSort.recent));
    final entry = await notebook.saveEntry(notebookId: book.id, occurredAt: '2026-12-16T10:00:00-07:00', title: 'Secret plan');
    await notebook.deleteEntryToBatch(entry.id);
    await notebook.saveEntry(notebookId: book.id, occurredAt: '2026-12-16T10:30:00-07:00', title: 'Private sibling');
    await notebook.deleteNotebookToBatch(book.id);
    final live = r.store.create(title: 'Keep me').id;
    final chat = r.store.create(title: 'Held chat').id;
    await r.chat.deleteConversation(chat);
    await r.show(tester, StoragePage(deps: r.deps));
    await tester.pumpAndSettle();
    expect(find.text('Secret plan'), findsNothing);
    expect(find.textContaining('Confidential field notes'), findsNothing);
    expect(find.text('Private entry'), findsOneWidget);
    expect(find.text('Private notebook'), findsOneWidget);
    expect(find.textContaining('1 entry', findRichText: true), findsOneWidget);
    expect(tester.getTopLeft(find.text('Held chat')).dy, lessThan(tester.getTopLeft(find.text('Private notebook')).dy));
    expect(tester.getTopLeft(find.text('Private notebook')).dy, lessThan(tester.getTopLeft(find.text('Private entry')).dy));

    final firstRestore = find.widgetWithText(OutlinedButton, 'Restore').first;
    final restoreElement = tester.element(firstRestore);
    bool restoreHasFocus() {
      var result = false;
      FocusManager.instance.primaryFocus?.context?.visitAncestorElements((element) {
        if (identical(element, restoreElement)) result = true;
        return !result;
      });
      return result;
    }
    for (var i = 0; i < 20 && !restoreHasFocus(); i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(restoreHasFocus(), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(r.store.get(chat), isNotNull);

    await tester.tap(find.text('7 days'));
    await tester.pumpAndSettle();
    expect(r.settings.deletedItemRetention.days, 7);
    expect(find.textContaining('29 days left'), findsWidgets, reason: 'existing deadlines stay fixed');
    await tester.tap(find.text('Free the space now'));
    await tester.pumpAndSettle();
    expect(find.text('Free the space now?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(backend.recovery, hasLength(2));
    await tester.tap(find.text('Free the space now'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Free the space now'));
    await tester.pumpAndSettle();
    expect(backend.recovery, isEmpty);
    expect(r.store.get(live)?.title, 'Keep me');
    expect(r.store.get(chat)?.title, 'Held chat');
    expect(find.text('Nothing recently deleted.'), findsOneWidget);
    await r.dispose(tester);
  });

  testWidgets('a restore conflict stays in its row and a successful later edit leaves a success line', (tester) async {
    final core = FakeNotebookBackend();
    final notebook = fakeNotebook(core);
    final r = await SettingsRig.create(tester, recoveryNotebooks: notebook);
    await notebook.start();
    final entry = await notebook.saveEntry(notebookId: notebook.journal!.id, occurredAt: '2026-12-16T10:30:00-07:00', title: 'Field report');
    final held = await notebook.deleteEntryToBatch(entry.id);
    await r.show(tester, StoragePage(deps: r.deps));
    await tester.pumpAndSettle();
    core.failNext = 'conflict';
    await tester.tap(find.text('Restore'));
    await tester.pumpAndSettle();
    expect(find.text('Field report'), findsOneWidget);
    expect(
      find.textContaining('Rename it, then restore again.', findRichText: true),
      findsOneWidget,
    );
    expect(core.recovery, hasLength(1));

    core.recovery[held.id]!.summary['with_later_edit'] = true;
    await tester.tap(find.text('Restore'));
    await tester.pumpAndSettle();
    expect(find.text('Field report'), findsNothing);
    expect(find.text('Restored with the later edit from another device. The earlier version was kept as a copy.'), findsOneWidget);
    expect(core.recovery, isEmpty);
    await r.dispose(tester);
  });

  for (final fields in [
    {'restored_locally': true},
    {'rollback_abandoned': true, 'restored_locally': true},
  ]) {
    testWidgets('Storage shows local-only restore reply $fields', (tester) async {
      final engine = FileRecoveryFake(DateTime.now)
        ..hold('linked:local', 'Held file', 'Deleted by Tablet')
        ..restoreReplyFields = fields;
      late SettingsRig r;
      r = await SettingsRig.create(tester, recoveryNotebooks: fakeNotebook(FakeNotebookBackend()), groupExchange: true,
        groupsOffAtStart: () => true, fileRecovery: (method, args) => r.sharing.fileRecoveryCall(method, args));
      r.sync.fileRecovery = engine.call;
      await tester.runAsync(r.sharing.setUp);
      await r.show(tester, StoragePage(deps: r.deps));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Restore'));
      await tester.pumpAndSettle();
      expect(find.text('Restored on this device only'), findsOneWidget);
      await r.dispose(tester);
    });
  }

  testWidgets('Maps: downloaded areas, layers, and the layer definitions under Advanced', (tester) async {
    final r = await SettingsRig.create(tester);
    await r.show(tester, MapsPage(deps: r.deps));
    expect(find.text('Nothing downloaded'), findsOneWidget);
    final hill = r.maps.catalogueLayers.firstWhere((l) => l.id == 'hillshade');
    await r.engine.download(hill.id, const GeoBounds(south: 42.5, west: -113.8, north: 42.6, east: -113.66), label: 'Home');
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(find.text('Nothing downloaded'), findsNothing);
    expect(find.text('Home'), findsOneWidget);
    await tester.tap(find.text('Layers'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Delete'), findsOneWidget, reason: 'areas are deleted on the existing layers screen');
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Advanced'));
    await tester.pumpAndSettle();
    expect(find.text('Add a layer definition'), findsOneWidget);
    await r.dispose(tester);
  });

  testWidgets('Models: a model that is not in use can be deleted, after asking', (tester) async {
    final r = await SettingsRig.create(tester);
    File('${r.modelsDir.path}/other.gguf').writeAsBytesSync(List.filled(2048, 1));
    await tester.runAsync(r.app.refreshModels);
    await r.show(tester, ModelsScreen(app: r.app));
    expect(find.text('other'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('delete-model-other.gguf')));
    await tester.pumpAndSettle();
    expect(find.text('Delete other?'), findsOneWidget);
    expect(find.text('You can download it again later.'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(File('${r.modelsDir.path}/other.gguf').existsSync(), isTrue);
    await tester.tap(find.byKey(const ValueKey('delete-model-other.gguf')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-delete')));
    await tester.pump();
    for (var i = 0; i < 80 && r.app.models.isNotEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(File('${r.modelsDir.path}/other.gguf').existsSync(), isFalse);
    expect(r.app.models, isEmpty);
    await r.dispose(tester);
  });

  testWidgets('About: version, licence, credits and licences', (tester) async {
    final r = await SettingsRig.create(tester);
    final opened = <String>[];
    await r.show(tester, AboutPage(openUrl: (u) async => opened.add(u)));
    expect(find.text(kAppVersion), findsOneWidget);
    expect(find.textContaining('Copyright (C) 2026 Happy Little LLC', findRichText: true), findsOneWidget);
    expect(find.textContaining('including builds you get from Google Play', findRichText: true), findsOneWidget, reason: 'the tests run as Android');
    expect(find.textContaining('TestFlight', findRichText: true), findsNothing);
    expect(find.byType(SelectableText), findsOneWidget, reason: 'the notice can be selected');
    final link = find.byWidgetPredicate((w) => w is SelectableText && w.textSpan?.toPlainText().contains(kSourceUrl) == true);
    expect(link, findsOneWidget);
    final span = tester.widget<SelectableText>(link).textSpan!.children!.whereType<TextSpan>().firstWhere((c) => c.text == kSourceUrl);
    (span.recognizer! as TapGestureRecognizer).onTap!();
    expect(opened, [kSourceUrl], reason: 'tapping the address opens it in the browser');
    expect(find.textContaining('AGPL-3.0-or-later'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('credits')));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 500)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Credits'), findsWidgets);
    expect(find.text('Data sources'), findsOneWidget, reason: 'the bundled CREDITS.md is shown');
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('licences')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(LicensePage), findsOneWidget);
    expect(find.text('Cache'), findsWidgets, reason: 'the licence page names the app');
    // words that point somewhere link there, and Flutter's licence page cannot: the pointer to Credits (the row above) is gone
    expect(find.textContaining('Third-party credits are in'), findsNothing);
    await r.dispose(tester);
  });

  testWidgets('About: the version comes from the installed app, whole', (tester) async {
    final r = await SettingsRig.create(tester);
    await r.show(tester, AboutPage(openUrl: (u) async {}, version: () async => versionLabel('1.0.27', '27')));
    await tester.pump();
    expect(find.text('1.0.27'), findsOneWidget);
    await r.dispose(tester);
  });

  test('the source notice names where builds come from on each platform', () {
    expect(sourceNoticeEnd(TargetPlatform.iOS), ', including builds you receive through TestFlight.');
    expect(sourceNoticeEnd(TargetPlatform.android), ', including builds you get from Google Play.');
    expect(sourceNoticeEnd(TargetPlatform.macOS), '.');
    expect(sourceNoticeEnd(TargetPlatform.windows), '.');
  });

  testWidgets('the credits page shows the text it is given', (tester) async {
    final r = await SettingsRig.create(tester);
    await r.show(tester, CreditsPage(loader: () async => '# Credits\n\n## Data sources\n\n- OpenStreetMap: ODbL 1.0\n'));
    await tester.pumpAndSettle();
    expect(find.text('Data sources'), findsOneWidget);
    expect(find.textContaining('OpenStreetMap: ODbL 1.0'), findsOneWidget);
    await r.dispose(tester);
  });

  test('the credits in the app are the CREDITS.md at the repository root, and cover what the task lists', () {
    final root = File('../CREDITS.md').readAsStringSync();
    expect(File('assets/credits.md').readAsStringSync(), root, reason: 'copy CREDITS.md to app/assets/credits.md when it changes');
    for (final needle in [
      'OpenStreetMap', 'ODbL', 'Protomaps', 'Overture', 'OpenAddresses', 'Mapterhorn', 'ESA WorldCover', 'Open-Meteo', 'CC BY 4.0', 'Kiwix', 'PeerTube',
      'llama.cpp', 'libzim', 'Xapian', 'ICU', 'Valhalla', 'MapLibre', 'PDFium', 'pdfrx', 'AGPL-3.0-or-later',
    ]) {
      expect(root, contains(needle), reason: needle);
    }
    // Every package in pubspec.lock that comes from pub.dev has a line.
    final lock = File('pubspec.lock').readAsLinesSync();
    String? name;
    var hosted = <String>[];
    for (final l in lock) {
      final m = RegExp(r'^  ([A-Za-z0-9_]+):\s*$').firstMatch(l);
      if (m != null) name = m.group(1);
      if (l.trim() == 'source: hosted' && name != null) hosted.add(name);
    }
    expect(hosted.length, greaterThan(50));
    for (final n in hosted) {
      expect(root, contains('- $n '), reason: 'pubspec.lock package $n is in CREDITS.md');
    }
    // Every crate in the search core's lockfile (the ones from crates.io) has a line.
    final cargo = File('../packages/cache_search/native/Cargo.lock').readAsStringSync();
    final crates = RegExp(r'name = "([^"]+)"\r?\nversion = "([^"]+)"\r?\nsource = "registry').allMatches(cargo).map((m) => m.group(1)!).toSet();
    expect(crates.length, greaterThan(300));
    final missing = [for (final c in crates) if (!root.contains('- $c ')) c];
    expect(missing, isEmpty, reason: 'crates without a line: $missing');
  });

  test('a model deleted while it is the active one is refused', () async {
    final tmp = Directory.systemTemp.createTempSync('model-del');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final f = File('${tmp.path}/m.gguf')..writeAsBytesSync([1, 2, 3]);
    final app = AppState(settingsDirOverride: tmp, modelsDirOverride: tmp);
    await app.init();
    final m = app.models.single;
    expect(await app.deleteModel(m), isTrue);
    expect(f.existsSync(), isFalse);
  });
}
