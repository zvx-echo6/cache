import 'dart:io';

import 'package:cache/app_state.dart' show ModelEntry;
import 'package:cache/layout/layout_state.dart';
import 'package:cache/screens/settings/api_keys_page.dart';
import 'package:cache/screens/settings/assistant_page.dart';
import 'package:cache/nav/notification_access.dart';
import 'package:cache/screens/settings/notifications_page.dart';
import 'package:cache/screens/settings/storage_page.dart';
import 'package:cache/screens/settings_screen.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/settings/web_search_setup.dart';
import 'package:cache/theme.dart';
import 'package:cache/version.dart';
import 'package:cache/video/format.dart' show formatBytes;
import 'package:cache/location/position_source.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_rig.dart';

Finder rowWith(String title) => find.ancestor(of: find.text(title), matching: find.byType(InkWell)).first;

Switch switchIn(WidgetTester tester, String title) =>
    tester.widget<Switch>(find.descendant(of: rowWith(title), matching: find.byType(Switch)));

void main() {
  group('the Settings home: whole-app rows only, each with its state, from the real state', () {
    testWidgets('a fresh phone: the rows in their order, each with its state in one line', (tester) async {
      final r = await SettingsRig.create(tester);
      final layout = LayoutState(settingsDirOverride: r.dir);
      await tester.runAsync(layout.init);
      layout.seedModules({});
      r.layout = layout;
      await r.show(tester, SettingsScreen(deps: r.deps));
      await tester.pump();
      final titles = ['Appearance', 'Notifications', 'Storage', 'Sharing and sync', 'More modules', 'Help', 'Advanced'];
      for (final title in titles) {
        expect(find.text(title), findsOneWidget, reason: title);
      }
      // in this order, top to bottom
      final ys = [for (final t in titles) tester.getTopLeft(find.text(t)).dy];
      expect([...ys]..sort(), ys, reason: 'the rows are in the decided order');
      // Everything that belongs to one module moved to that module's settings; there is no Location row and no text size.
      for (final gone in [
        'Cache model and web search', 'Maps', 'Weather and alerts', 'API keys', 'Library', 'Videos', 'Set up Cache', 'Assistant', 'Location', 'Text size',
        'Credits and licenses', "What's new in $kAppVersion", 'Run setup again', 'Search by voice from the car',
      ]) {
        expect(find.text(gone), findsNothing, reason: '$gone is not a Settings row');
      }
      expect(find.text('Serious alerts · quiet 10 PM–6 AM'), findsOneWidget);
      expect(find.textContaining('41.0 GB free'), findsOneWidget);
      expect(find.text('No linked devices'), findsOneWidget, reason: 'Sharing and sync is always on: it says who is linked, never on or off');
      expect(find.text('Off'), findsNothing);
      expect(find.text('Dark'), findsOneWidget, reason: 'Appearance: the theme is its line');
      expect(find.text('3 more, all off'), findsOneWidget);
      expect(find.text('API keys, logs, indexing speed'), findsOneWidget);
      expect(find.textContaining('The Cache guide'), findsOneWidget);
      layout.dispose();
      await r.dispose(tester);
    });

    testWidgets('after the person changes things', (tester) async {
      final r = await SettingsRig.create(tester);
      File('${r.sources.zimsDir!.path}/a.zim').openSync(mode: FileMode.write)
        ..truncateSync(3 << 20)
        ..closeSync();
      File('${r.sources.zimsDir!.path}/b.zim').openSync(mode: FileMode.write)
        ..truncateSync(2 << 20)
        ..closeSync();
      await tester.runAsync(r.sources.refresh);
      await tester.runAsync(r.storage.measure);
      await r.show(tester, SettingsScreen(deps: r.deps));
      expect(find.text('5.0 MB used · 41.0 GB free'), findsOneWidget);
      expect(r.storage.bytesOf('library'), 5 << 20);

      r.settings.setPopUpFor(PopUpFor.all);
      r.settings.setQuiet(const QuietHours(on: true, from: 23 * 60, to: 5 * 60 + 30));
      await tester.runAsync(() => r.app.setTheme(CacheThemeId.tactical));
      await tester.pump();
      expect(find.text('All alerts · quiet 11 PM–5:30 AM'), findsOneWidget);
      expect(find.text('Tactical'), findsOneWidget);
      r.settings.setQuiet(r.settings.quiet.copyWith(on: false));
      await tester.pump();
      expect(find.text('All alerts'), findsOneWidget);
      r.settings.setPopUpFor(PopUpFor.none);
      await tester.pump();
      expect(find.text('No pop-ups'), findsOneWidget);
      await r.dispose(tester);
    });

    testWidgets('Sharing and sync is always on, says who is linked, and opens its page', (tester) async {
      final r = await SettingsRig.create(tester);
      await r.show(tester, SettingsScreen(deps: r.deps));
      expect(find.text('No linked devices'), findsOneWidget, reason: 'sharing is not set up yet');
      await tester.tap(find.text('Sharing and sync'));
      await tester.pumpAndSettle();
      expect(find.text('Set up sharing'), findsOneWidget);
      await r.dispose(tester);
    });

    testWidgets('a row opens its page', (tester) async {
      final r = await SettingsRig.create(tester);
      await r.show(tester, SettingsScreen(deps: r.deps));
      await tester.tap(find.text('Appearance'));
      await tester.pumpAndSettle();
      expect(find.text('Parchment'), findsOneWidget);
      await tester.tap(find.text('Light'));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      expect(r.app.theme, CacheThemeId.light);
      await r.dispose(tester);
    });

    testWidgets('Advanced holds API keys as one list, with the saved count; Help holds the guide', (tester) async {
      final r = await SettingsRig.create(tester);
      await r.show(tester, SettingsScreen(deps: r.deps));
      await tester.tap(find.text('Advanced'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('settings-api-keys')), findsOneWidget);
      expect(find.text('No keys yet'), findsOneWidget);
      expect(find.text('BACKGROUND INDEXING SPEED'), findsOneWidget);
      expect(find.text('Source list address'), findsNothing, reason: 'that is in Weather settings now');
      await r.webSearch.saveKey('abc');
      await tester.pump();
      expect(find.text('1 key saved'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('settings-api-keys')));
      await tester.pumpAndSettle();
      expect(find.text('API keys'), findsWidgets);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Help'));
      await tester.pumpAndSettle();
      expect(find.text('The Cache guide'), findsOneWidget);
      await r.dispose(tester);
    });
  });

  group('Assistant: the model row in each state', () {
    final model = ModelEntry(path: '/models/Gemma-4-E2B-it-Q4_K_M.gguf', size: 3 * 1024 * 1024 * 1024);

    testWidgets('resting (not loaded after a cold start): the chosen model, on this device, loads when Ask opens', (tester) async {
      final r = await SettingsRig.create(tester);
      r.app.resting = model;
      await r.show(tester, AssistantPage(deps: r.deps));
      expect(find.text(r.app.displayName(model)), findsOneWidget);
      expect(find.text('On this device · ${formatBytes(model.size)} · Loads when you open Ask'), findsOneWidget);
      expect(find.text('Choose a model'), findsNothing);
      expect(find.textContaining('No model chosen'), findsNothing);
      await r.dispose(tester);
    });

    testWidgets('loaded: Ready, as before', (tester) async {
      final r = await SettingsRig.create(tester);
      r.app.active = model;
      await r.show(tester, AssistantPage(deps: r.deps));
      expect(find.text(r.app.displayName(model)), findsOneWidget);
      expect(find.text('On this device · ${formatBytes(model.size)} · Ready'), findsOneWidget);
      expect(find.textContaining('Loads when you open Ask'), findsNothing);
      await r.dispose(tester);
    });

    testWidgets('no model at all: No model chosen, as before', (tester) async {
      final r = await SettingsRig.create(tester);
      await r.show(tester, AssistantPage(deps: r.deps));
      expect(find.text('Choose a model'), findsOneWidget);
      expect(find.text('No model chosen'), findsOneWidget);
      await r.dispose(tester);
    });
  });

  group('Assistant: the search service and its key', () {
    testWidgets('the web search switch is always usable; with no key the Kagi row says Not set and Ask stays quiet', (tester) async {
      final r = await SettingsRig.create(tester);
      await r.show(tester, AssistantPage(deps: r.deps));
      expect(find.text('Search service'), findsNothing);
      expect(find.text('Kagi API key'), findsOneWidget);
      expect(find.text('Not set'), findsOneWidget);
      expect(switchIn(tester, 'Search the web when online').onChanged, isNotNull);
      await tester.tap(find.descendant(of: rowWith('Search the web when online'), matching: find.byType(Switch)));
      await tester.pumpAndSettle();
      expect(r.settings.webSearchOn, isTrue);
      expect(r.webCalls.last.$1, isNull, reason: 'no key: the core is told nothing, web search stays silent');
      await r.dispose(tester);
    });

    testWidgets('the Kagi row opens the API keys list at Kagi, open; Back returns', (tester) async {
      final r = await SettingsRig.create(tester);
      await r.show(tester, AssistantPage(deps: r.deps));
      await tester.tap(find.byKey(const ValueKey('key-shortcut-kagi')));
      await tester.pumpAndSettle();
      expect(find.text('API keys'), findsWidgets);
      expect(find.byKey(const ValueKey('api-key-open-kagi')), findsOneWidget);
      expect(find.byKey(const ValueKey('key-field')), findsNothing, reason: 'the sheet is not opened by itself');
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Ask settings'), findsOneWidget);
      await r.dispose(tester);
    });

    testWidgets('Check and save in the list: stores the key, turns nothing on, tells the core only once the switch is on, never shows the key again', (tester) async {
      final r = await SettingsRig.create(tester);
      await r.show(tester, ApiKeysScreen(deps: r.deps, openId: 'kagi'));
      await tester.tap(find.byKey(const ValueKey('add-kagi')));
      await tester.pumpAndSettle();
      expect(find.text('Add your Kagi key'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('get-key')));
      await tester.pump();
      expect(r.opened, ['https://kagi.com/api/keys']);
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('check-and-save'))).onPressed, isNull, reason: 'disabled while the field is empty');
      await tester.enterText(find.byKey(const ValueKey('key-field')), '  kagi-secret-123  ');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('check-and-save')));
      await tester.pumpAndSettle();
      expect(r.keysChecked, ['kagi-secret-123'], reason: 'checked once, trimmed');
      expect(r.secrets.values[WebSearchSetup.keyName], 'kagi-secret-123', reason: 'in secure storage');
      expect(r.webSearch.hasKey, isTrue);
      expect(r.settings.webSearchOn, isFalse, reason: 'saving turns nothing on');
      expect(find.byKey(const ValueKey('key-field')), findsNothing);
      expect(find.textContaining('kagi-secret-123'), findsNothing);
      expect(File('${r.dir.path}/preferences.json').readAsStringSync(), isNot(contains('kagi-secret-123')));
      r.settings.setWebSearchOn(true);
      await tester.runAsync(() => r.webSearch.setEnabled(true));
      expect(r.webCalls.last, ('kagi', 'kagi-secret-123', true));
      await r.dispose(tester);
    });

    testWidgets('a key that fails the check is not saved, the typed key stays, and the error says why', (tester) async {
      final r = await SettingsRig.create(tester);
      r.searchContent = '{"ok":false,"error":{"type":"key_missing","detail":"That source isn\'t available right now."}}';
      await r.show(tester, ApiKeysScreen(deps: r.deps, openId: 'kagi'));
      await tester.tap(find.byKey(const ValueKey('add-kagi')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('key-field')), 'not-a-key');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('check-and-save')));
      await tester.pumpAndSettle();
      expect(find.text("Kagi didn't accept this key. Check you copied all of it."), findsOneWidget);
      expect(tester.widget<TextField>(find.byKey(const ValueKey('key-field'))).controller!.text, 'not-a-key');
      expect(find.byKey(const ValueKey('save-unchecked')), findsNothing);
      expect(r.secrets.values, isEmpty);
      expect(r.webSearch.hasKey, isFalse);
      expect(r.webCalls.last, (null, null, false), reason: 'the core is put back as it was: no key');
      await r.dispose(tester);
    });

    testWidgets('remove forgets the key and turns nothing off: the switch stays as it is', (tester) async {
      final r = await SettingsRig.create(tester);
      r.settings.setWebSearchOn(true);
      await tester.runAsync(() => r.webSearch.saveKey('kagi-secret-123'));
      await r.show(tester, ApiKeysScreen(deps: r.deps, openId: 'kagi'));
      await tester.tap(find.byKey(const ValueKey('remove-kagi')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Web search for Ask goes back to the data on this device'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('confirm-remove-key')));
      await tester.pumpAndSettle();
      expect(r.secrets.values, isEmpty);
      expect(r.webSearch.hasKey, isFalse);
      expect(r.settings.webSearchOn, isTrue, reason: 'removing a key turns nothing off');
      expect(r.webCalls.last, (null, null, false), reason: 'with no key the core is told nothing');
      await r.dispose(tester);
    });

    testWidgets('the switch turns web search on and off for the core', (tester) async {
      final r = await SettingsRig.create(tester);
      r.settings.setWebSearchOn(true);
      await tester.runAsync(() => r.webSearch.saveKey('k'));
      await r.show(tester, AssistantPage(deps: r.deps));
      await tester.tap(find.descendant(of: rowWith('Search the web when online'), matching: find.byType(Switch)));
      await tester.pumpAndSettle();
      expect(r.settings.webSearchOn, isFalse);
      expect(r.webCalls.last.$1, isNull);
      await tester.tap(find.descendant(of: rowWith('Search the web when online'), matching: find.byType(Switch)));
      await tester.pumpAndSettle();
      expect(r.settings.webSearchOn, isTrue);
      expect(r.webCalls.last.$1, 'kagi');
      await r.dispose(tester);
    });

    testWidgets('a key already saved is found at start and given to the core; offline is passed on', (tester) async {
      final r = await SettingsRig.create(tester);
      r.settings.setWebSearchOn(true);
      await tester.runAsync(() => r.webSearch.saveKey('k1'));
      r.probe.kind = ConnectionKind.none;
      final again = WebSearchSetup(
        settings: r.settings,
        secrets: r.secrets,
        setWeb: (p, k, o) async => r.webCalls.add((p, k, o)),
        probe: r.probe,
      );
      await tester.runAsync(again.init);
      expect(again.hasKey, isTrue);
      expect(r.webCalls.last, ('kagi', 'k1', false));
      again.dispose();
      await r.dispose(tester);
    });

    testWidgets('saved conversations are counted, open as a list, and delete-all asks first', (tester) async {
      final r = await SettingsRig.create(tester);
      r.store.create(title: 'Treating burns');
      r.store.create(title: 'Water purification');
      final held = r.store.create(title: 'Held');
      await r.store.delete(held.id);
      r.chat.historyRevision.value++;
      await r.show(tester, AssistantPage(deps: r.deps));
      expect(find.text('2 on this device'), findsOneWidget);
      await tester.tap(find.text('Saved conversations'));
      await tester.pumpAndSettle();
      expect(find.text('Treating burns'), findsOneWidget);
      expect(find.text('Water purification'), findsOneWidget);
      await tester.tap(find.text('Water purification'));
      await tester.pumpAndSettle();
      expect(r.opened, contains('ask'), reason: 'Ask is brought forward');
      await tester.tap(find.text('Delete all conversations'));
      await tester.pumpAndSettle();
      expect(find.text('Delete all conversations?'), findsOneWidget);
      expect(find.textContaining('including recently deleted chats'), findsOneWidget);
      expect(r.store.list(), hasLength(2), reason: 'nothing deleted yet');
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(r.store.list(), hasLength(2));
      await tester.tap(find.text('Delete all conversations'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete all'));
      await tester.pumpAndSettle();
      expect(r.store.list(), isEmpty);
      expect(r.store.conversationCountForWipe, 0);
      await r.dispose(tester);
    });
  });

  group('Notifications', () {
    testWidgets('the phone permission is shown (allowed, not asked, not allowed) and not allowed says where to turn it on', (tester) async {
      for (final (p, text, help) in [
        (NotificationPermission.allowed, 'Allowed', false),
        (NotificationPermission.notAsked, 'Not asked yet', false),
        (NotificationPermission.notAllowed, 'Not allowed', true),
      ]) {
        final r = await SettingsRig.create(tester);
        r.notificationAccess = _FixedAccess(p);
        await r.show(tester, NotificationsPage(deps: r.deps));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('notification-permission')), findsOneWidget);
        expect(find.text(text), findsOneWidget);
        expect(find.byKey(const ValueKey('notification-permission-help')), help ? findsOneWidget : findsNothing);
        if (help) expect(find.textContaining('Allow notifications for Cache in iOS Settings'), findsOneWidget);
        await r.dispose(tester);
      }
      final r = await SettingsRig.create(tester);
      await r.show(tester, NotificationsPage(deps: r.deps));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('notification-permission')), findsNothing, reason: 'no line where the phone cannot say');
      await r.dispose(tester);
    });

    testWidgets('one "Pop up for" choice with !!, ! and dash; None warns once; quiet hours are stored', (tester) async {
      final r = await SettingsRig.create(tester);
      await r.show(tester, NotificationsPage(deps: r.deps));
      expect(find.text('Pop up for'.toUpperCase()), findsOneWidget);
      expect(find.text('Serious only'), findsOneWidget);
      expect(find.text('!!'), findsOneWidget);
      expect(find.text('!'), findsOneWidget);
      expect(find.byIcon(Icons.remove), findsOneWidget);
      expect(find.text('10 PM–6 AM · serious still ring'), findsOneWidget);
      expect(find.text('Every alert is listed in Weather either way.'), findsOneWidget);
      expect(find.byType(Switch), findsNothing, reason: 'no pop-up switch and no ring-through switch');
      expect(r.settings.popUpFor, PopUpFor.serious);
      await tester.tap(find.text('All alerts'));
      await tester.pump();
      expect(r.settings.popUpFor, PopUpFor.all);
      // None: a one-time warning that Cache will not interrupt for evacuations.
      await tester.tap(find.text('None'));
      await tester.pumpAndSettle();
      expect(find.textContaining('not even an evacuation order'), findsOneWidget);
      await tester.tap(find.text('Keep pop-ups'));
      await tester.pumpAndSettle();
      expect(r.settings.popUpFor, PopUpFor.all, reason: 'kept');
      await tester.tap(find.text('None'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('confirm-no-popups')));
      await tester.pumpAndSettle();
      expect(r.settings.popUpFor, PopUpFor.none);
      await tester.tap(find.text('Serious only'));
      await tester.pump();
      await tester.tap(find.text('None'));
      await tester.pumpAndSettle();
      expect(find.textContaining('not even an evacuation order'), findsNothing, reason: 'the warning is shown once');
      expect(r.settings.popUpFor, PopUpFor.none);
      // Quiet hours page: switch, from, to.
      await tester.tap(find.text('Quiet hours'));
      await tester.pumpAndSettle();
      expect(find.text('10 PM'), findsOneWidget);
      expect(find.text('6 AM'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('quiet-from')));
      await tester.pumpAndSettle();
      expect(find.text('Quiet hours start'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.keyboard_outlined));
      await tester.pumpAndSettle();
      final fields = find.byType(TextField);
      await tester.enterText(fields.at(0), '9');
      await tester.enterText(fields.at(1), '30');
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(r.settings.quiet.from, 21 * 60 + 30);
      expect(find.text('9:30 PM'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('quiet-to')));
      await tester.pumpAndSettle();
      expect(find.text('Quiet hours end'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(r.settings.quiet.to, 6 * 60, reason: 'cancel changes nothing');
      // The switch.
      await tester.tap(find.byType(Switch));
      await tester.pump();
      expect(r.settings.quiet.on, isFalse);
      // All of it is on disk.
      final again = AppSettings(settingsDirOverride: r.dir);
      await tester.runAsync(again.init);
      expect(again.popUpFor, PopUpFor.none);
      expect(again.quiet.from, 21 * 60 + 30);
      expect(again.quiet.on, isFalse);
      await r.dispose(tester);
    });

    testWidgets('Notifications has no location row', (tester) async {
      final r = await SettingsRig.create(tester);
      await r.show(tester, NotificationsPage(deps: r.deps));
      expect(find.text('Location access'), findsNothing);
      await r.dispose(tester);
    });
  });

  group('Use my location', () {
    testWidgets('one switch in Ask settings, the same as Ask\'s; it never asks', (tester) async {
      final r = await SettingsRig.create(tester);
      await r.show(tester, AssistantPage(deps: r.deps));
      expect(find.text('Ask settings'), findsOneWidget);
      await tester.scrollUntilVisible(find.byKey(const ValueKey('use-my-location-row')), 200);
      expect(switchIn(tester, 'Use my location').value, isTrue);
      await tester.runAsync(() async {
        tester.widget<Switch>(find.descendant(of: rowWith('Use my location'), matching: find.byType(Switch))).onChanged!(false);
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      expect(r.location.enabled, isFalse);
      expect(r.position.asked, 0);
      await r.dispose(tester);
    });

    testWidgets('when the phone blocks it, the row says so and opens the phone settings', (tester) async {
      final r = await SettingsRig.create(tester, permission: LocationPermissionState.deniedForever);
      await tester.runAsync(r.location.init);
      await r.show(tester, AssistantPage(deps: r.deps));
      await tester.scrollUntilVisible(find.byKey(const ValueKey('use-my-location-row')), 200);
      expect(find.text("Blocked in the device's settings"), findsOneWidget);
      await tester.tap(find.text('Device settings'));
      await tester.pump();
      expect(r.position.settingsOpened, 1);
      expect(r.position.asked, 0);
      await r.dispose(tester);
    });
  });

  group('Storage', () {
    testWidgets('sizes come from the files by kind, the line adds them up, Clean up, the one mobile-data switch and the space kept free', (tester) async {
      final r = await SettingsRig.create(tester);
      void file(Directory d, String name, int bytes) => File('${d.path}/$name').openSync(mode: FileMode.write)
        ..truncateSync(bytes)
        ..closeSync();
      Directory('${r.libraryDir.path}/idx').createSync();
      file(r.libraryDir, 'a.zim', 5 << 20);
      file(Directory('${r.libraryDir.path}/idx'), 'a.idx', 1 << 20);
      file(r.mapsDir, 'tiles.sqlite', 3 << 20);
      file(r.modelsDir, 'other.gguf', 2 << 20);
      await tester.runAsync(r.app.refreshModels);
      file(r.videosDir, 'v.mp4', 1 << 20);
      final leftovers = Directory('${r.dir.path}/leftovers')..createSync();
      file(leftovers, 'x.part', 1 << 20);
      await r.show(tester, StoragePage(deps: r.deps));
      for (var i = 0; i < 40 && !r.storage.measured; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      expect(r.storage.measured, isTrue);
      await tester.pump();
      expect(find.text('12.0 MB used by Cache · 41.0 GB free on this device'), findsOneWidget);
      Finder kindText(String id, String s) => find.descendant(of: find.byKey(ValueKey('kind-$id')), matching: find.textContaining(s));
      expect(kindText('library', '6.0 MB'), findsOneWidget);
      expect(kindText('regions', '3.0 MB'), findsOneWidget);
      expect(kindText('models', '1 · 2.0 MB'), findsOneWidget);
      expect(kindText('videos', '1.0 MB'), findsOneWidget);
      // The space kept for the phone is information: 10% of a 128 GB phone.
      expect(find.text('Kept free for the device'), findsOneWidget);
      expect(find.text('10% of storage, 5 to 20 GB'), findsOneWidget);
      expect(find.text('12.8 GB'), findsOneWidget);
      // Clean up empties the unfinished downloads.
      expect(find.text('Clean up · 1.0 MB'), findsOneWidget);
      await tester.tap(find.widgetWithText(OutlinedButton, 'Clean up'));
      for (var i = 0; i < 40 && leftovers.listSync().isNotEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      }
      await tester.pump();
      expect(leftovers.listSync(), isEmpty);
      expect(File('${r.libraryDir.path}/a.zim').existsSync(), isTrue, reason: 'nothing kept is touched');
      // One mobile-data switch, for big downloads; off by default.
      expect(find.text('Use mobile data for updates'), findsNothing);
      expect(switchIn(tester, 'Mobile data downloads').value, isFalse);
      expect(find.text('Off: big downloads wait for Wi-Fi'), findsOneWidget);
      await tester.tap(find.descendant(of: rowWith('Mobile data downloads'), matching: find.byType(Switch)));
      await tester.pump();
      expect(r.settings.mobileForDownloads, isTrue);
      final again = AppSettings(settingsDirOverride: r.dir);
      await tester.runAsync(again.init);
      expect(again.mobileForDownloads, isTrue);
      await r.dispose(tester);
    });

    testWidgets('each kind opens the list where its items are removed', (tester) async {
      final r = await SettingsRig.create(tester);
      await r.show(tester, StoragePage(deps: r.deps));
      await tester.tap(find.byKey(const ValueKey('kind-library')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-zims')), findsOneWidget, reason: 'the Library, its ZIM Collections first');
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('kind-models')));
      await tester.pumpAndSettle();
      expect(find.text('Models'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('kind-videos')));
      await tester.pumpAndSettle();
      expect(find.text('Saved videos'), findsOneWidget);
      await r.dispose(tester);
    });
  });
}

class _FixedAccess implements NotificationAccess {
  _FixedAccess(this.p);

  final NotificationPermission p;

  @override
  Future<bool> request() async => p == NotificationPermission.allowed;

  @override
  Future<NotificationPermission?> status() async => p;
}
