import 'dart:async';
import 'dart:io';

import 'package:cache/discover/discover_state.dart';
import 'package:cache/downloads/download_row.dart' show DlPhase, DlState;
import 'package:cache/regions/regions_state.dart' show RegionPhase;
import 'package:cache/discover/ui/activity_page.dart';
import 'package:cache/discover/ui/discover_screen.dart';
import 'package:cache/discover/ui/progress_page.dart';
import 'package:cache/discover/ui/kit.dart' show BigCard;
import 'package:cache/discover/ui/wizard.dart' show openSetupAgain;
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/discover_fakes.dart';

Widget _app(Widget home) => MaterialApp(theme: buildTheme(CacheThemeId.light), home: home);

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  late FakeDiscoverDevice dev;

  setUp(() {
    dev = FakeDiscoverDevice();
    // sizes as the live catalogue would give them
    dev.sizes['library:wikipedia_en_medicine:maxi'] = 1400 << 20;
  });

  Future<void> tapKey(WidgetTester tester, String key) async {
    final f = find.byKey(ValueKey(key));
    await tester.ensureVisible(f);
    await tester.tap(f);
    await _settle(tester);
  }

  group('the wizard', () {
    testWidgets('Next through five steps with the defaults, then Start adds the picked activities and shows their progress', (tester) async {
      // tall enough that the summary's full list is built without scrolling
      tester.view.physicalSize = const Size(390, 2400) * 2;
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      final d = await makeDiscover(dev, firstRunDone: false);
      var asked = 0;
      await tester.pumpWidget(_app(DiscoverScreen(
        discover: d,
        links: DiscoverLinks(askLocation: (_) async => asked++),
      )));
      await _settle(tester);

      expect(find.text('1 of 5'), findsOneWidget);
      expect(find.text('Welcome to Cache'), findsOneWidget);
      await tapKey(tester, 'wizard-next');

      expect(find.text('2 of 5'), findsOneWidget);
      expect(find.text('Where are you?'), findsOneWidget);
      expect(find.text('Use my current location'), findsOneWidget);
      expect(find.text('Where I am now'), findsNothing);
      await tapKey(tester, 'wizard-next');
      expect(asked, 1, reason: 'Use my current location (the default) asks for the location on Next');

      expect(find.text('3 of 5'), findsOneWidget);
      // Ready and Backcountry are picked by default; Backcountry's size is what it adds on top of Ready
      expect(find.textContaining('selected'), findsOneWidget);
      expect(find.textContaining('+'), findsOneWidget);
      await tapKey(tester, 'wizard-activity-homestead');
      await tapKey(tester, 'wizard-activity-homestead');
      await tapKey(tester, 'wizard-next');

      expect(find.text('4 of 5'), findsOneWidget);
      expect(find.text('Not now'), findsOneWidget);
      await tapKey(tester, 'wizard-next');

      expect(find.text('5 of 5'), findsOneWidget);
      expect(find.text('Ready to start'), findsOneWidget);
      expect(find.text('to download · 38.0 GB free'), findsOneWidget);
      expect(find.text('National Weather Service'), findsOneWidget, reason: 'outside sources by name');
      expect(find.text('Field manuals · 7.7 GB'), findsNothing, reason: 'the full list is behind See everything');
      await tapKey(tester, 'wizard-see-everything');
      expect(find.textContaining('Field manuals · 7.7 GB'), findsOneWidget);
      expect(dev.added, isEmpty, reason: 'nothing installs before Start');

      await tapKey(tester, 'wizard-next');
      expect(d.ledger.activities.keys, ['ready', 'backcountry']);
      expect(d.firstRunDone, isTrue);
      expect(dev.added, contains('library:armypubs_en_all'));
      expect(dev.settings['live:nws-alerts-point'], true);
      expect(find.byType(ProgressPage), findsOneWidget);
      expect(find.text('Adding Ready and Backcountry'), findsOneWidget);
    });

    testWidgets('Skip skips a step; with no activity the summary adds nothing and Start only finishes first run', (tester) async {
      final d = await makeDiscover(dev, firstRunDone: false);
      await tester.pumpWidget(_app(DiscoverScreen(discover: d, links: const DiscoverLinks())));
      await _settle(tester);
      await tapKey(tester, 'wizard-skip');
      expect(find.text('2 of 5'), findsOneWidget);
      await tapKey(tester, 'wizard-skip');
      await tapKey(tester, 'wizard-skip'); // the activities step: none picked
      await tapKey(tester, 'wizard-skip');
      expect(find.text('5 of 5'), findsOneWidget);
      expect(find.text('Nothing to add'), findsOneWidget);
      await tapKey(tester, 'wizard-next');
      expect(d.firstRunDone, isTrue);
      expect(d.ledger.activities, isEmpty);
      expect(dev.added, isEmpty);
      expect(find.text('Discover'), findsWidgets, reason: 'the store once first run is done');
    });
  });

  testWidgets('Run setup again opens the wizard with what is added now picked, and Start adds only what is new', (tester) async {
    tester.view.physicalSize = const Size(390, 2400) * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final d = await makeDiscover(dev);
    await d.get(d.catalogue.activity('homestead')!);
    dev.added.clear();
    await tester.pumpWidget(_app(Builder(builder: (c) => TextButton(onPressed: () => openSetupAgain(c, d), child: const Text('again')))));
    await tester.tap(find.text('again'));
    await _settle(tester);
    await tapKey(tester, 'wizard-next');
    await tapKey(tester, 'wizard-next');
    expect(find.text('3 of 5'), findsOneWidget);
    bool picked(String id) => tester.widget<BigCard>(find.byKey(ValueKey('wizard-activity-$id'))).selected;
    expect(picked('homestead'), isTrue);
    expect(picked('ready'), isFalse);
    expect(picked('backcountry'), isFalse);
    await tapKey(tester, 'wizard-activity-ready');
    await tapKey(tester, 'wizard-next');
    await tapKey(tester, 'wizard-next');
    await tapKey(tester, 'wizard-next');
    expect(d.ledger.has('ready'), isTrue);
    expect(d.ledger.has('homestead'), isTrue);
    expect(dev.added, contains('library:armypubs_en_all'));
    expect(dev.added, isNot(contains('library:usda-2015_en')), reason: 'Homestead was there already');
  });

  group('Discover resource rows', () {
    Future<void> showStore(WidgetTester tester, DiscoverState d) async {
      tester.view.physicalSize = const Size(1150, 1700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_app(DiscoverScreen(discover: d)));
      await _settle(tester);
    }

    Finder inTile(String key, String label) => find.descendant(of: find.byKey(ValueKey(key)), matching: find.text(label));

    testWidgets('one tap downloads a sized library and its installed title opens the reader', (tester) async {
      final d = await makeDiscover(dev);
      final item = d.catalogue.libraries.firstWhere((i) => i.name == 'wikipedia_en_medicine');
      final key = 'tile-${item.key}';
      await showStore(tester, d);
      expect(find.descendant(of: find.byKey(ValueKey(key)), matching: find.textContaining('Kiwix')), findsOneWidget);
      expect(inTile(key, '1.4 GB · 38.0 GB free'), findsOneWidget);
      await tester.tap(inTile(key, 'Download'));
      await _settle(tester);
      expect(dev.own, [item.key]);
      expect(find.byType(AlertDialog), findsNothing);
      await tester.tap(inTile(key, d.titleOf(item)));
      await _settle(tester);
      expect(dev.opened, [item.key]);
    });

    testWidgets('an approved activity stays in Discover with progress on its tile', (tester) async {
      final d = await makeDiscover(dev);
      final a = d.catalogue.activity('backcountry')!;
      final lib = a.items.first;
      dev.downloads[lib.key] = const DlState(DlPhase.running, done: 5 << 20, total: 12 << 20);
      await showStore(tester, d);
      const key = 'tile-activity-backcountry';
      await tester.tap(inTile(key, 'Get'));
      await _settle(tester);
      expect(find.text('Add Backcountry'), findsOneWidget);
      await tapKey(tester, 'get-confirm');
      expect(find.byType(ProgressPage), findsNothing);
      expect(find.descendant(of: find.byKey(const ValueKey(key)), matching: find.textContaining('downloads done')), findsOneWidget);
      await tester.tap(inTile(key, a.title));
      await _settle(tester);
      expect(find.byType(ProgressPage), findsOneWidget);
    });

    testWidgets('unknown regional cost stays unknown and mobile data offers Wait for Wi-Fi', (tester) async {
      dev.blocked = true;
      dev.maps = const [MapOffer(id: 'valley', title: 'Valley', subtitle: 'Roads and places')];
      final d = await makeDiscover(dev);
      await showStore(tester, d);
      await tester.tap(inTile('tile-map-valley', 'Download'));
      await _settle(tester);
      expect(find.text('Size unknown'), findsOneWidget);
      expect(find.textContaining('0 B'), findsNothing);
      expect(dev.own, isEmpty);
      await tapKey(tester, 'wait-for-wifi');
      expect(dev.own, ['map:valley']);
    });

    testWidgets('the region plan fills in an unknown cost and enforces the on-device space', (tester) async {
      dev.maps = const [MapOffer(id: 'county', title: 'County', subtitle: 'Roads and places')];
      dev.plannedMapSize = (disk: 400 << 20, transfer: 200 << 20);
      dev.usable = 250 << 20;
      final d = await makeDiscover(dev);
      await showStore(tester, d);
      await tester.tap(inTile('tile-map-county', 'Download'));
      await _settle(tester);
      expect(find.text('Not enough space'), findsOneWidget);
      expect(find.textContaining('County needs 400 MB'), findsOneWidget);
      expect(dev.own, isEmpty);
    });

    testWidgets('paused, stopped and failed regions show their real state on the tile', (tester) async {
      dev.maps = const [
        MapOffer(id: 'paused', title: 'Paused county', subtitle: 'Roads', bytes: 100, phase: RegionPhase.paused),
        MapOffer(id: 'stopped', title: 'Stopped county', subtitle: 'Roads', bytes: 200, phase: RegionPhase.stopped),
        MapOffer(id: 'failed', title: 'Failed county', subtitle: 'Roads', bytes: 300, phase: RegionPhase.failed),
      ];
      final d = await makeDiscover(dev);
      await showStore(tester, d);
      expect(inTile('tile-map-paused', 'Paused'), findsOneWidget);
      await tester.tap(inTile('tile-map-stopped', 'Carry on'));
      await _settle(tester);
      await tester.tap(inTile('tile-map-failed', 'Try again'));
      await _settle(tester);
      expect(dev.own, ['map:stopped', 'map:failed']);
    });

    testWidgets('activity progress offers retry for a region that failed before it had a local record', (tester) async {
      final d = await makeDiscover(dev);
      final a = d.catalogue.activity('backcountry')!;
      await d.get(a);
      final item = a.items.firstWhere((i) => i.key == 'region:here');
      d.ledger.items[item.key]!.handle = {'region': 'valley', 'failed': 'download failed'};
      dev.downloads[item.key] = const DlState(DlPhase.waiting, waitLine: 'Waits for your place');
      dev.added.clear();
      await tester.pumpWidget(_app(ProgressPage(discover: d, activities: [a])));
      await _settle(tester);
      final retry = find.byKey(ValueKey('progress-${item.key}-retry')).hitTestable();
      await tester.dragUntilVisible(retry, find.byType(ListView), const Offset(0, -160));
      await _settle(tester);
      await tester.tap(retry);
      await _settle(tester);
      expect(dev.added, [item.key]);
      expect(d.ledger.items[item.key]!.handle.containsKey('failed'), isFalse);
    });
  });

  group('the Get sheet', () {
    Future<DiscoverState> listing(WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844) * 2;
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      final d = await makeDiscover(dev);
      final ready = d.catalogue.activity('ready')!;
      // Ready without the fire feed, so Backcountry has a source to turn on
      d.setLeftOut(ready, 'live:wfigs-incidents-near', true);
      await d.get(ready);
      dev.added.clear();
      dev.writes.clear();
      await tester.pumpWidget(_app(ActivityPage(discover: d, activity: d.catalogue.activity('backcountry')!)));
      await _settle(tester);
      return d;
    }

    testWidgets('names the size against free space, every outside source and the changes before anything installs', (tester) async {
      final d = await listing(tester);
      await tapKey(tester, 'activity-get');
      expect(find.byKey(const ValueKey('get-sheet')), findsOneWidget);
      expect(find.text('Add Backcountry'), findsOneWidget);
      final size = tester.widget<Text>(find.byKey(const ValueKey('sheet-size'))).data!;
      expect(size, endsWith('38.0 GB free'));
      final connects = tester.widget<Text>(find.descendant(of: find.byKey(const ValueKey('get-connects')), matching: find.byType(Text)).last).data!;
      expect(connects, contains('Kiwix'));
      expect(connects, contains('National Interagency Fire Center'));
      expect(find.text('Turns on weather and alerts'), findsOneWidget);

      await tapKey(tester, 'get-details');
      final lines = tester.widget<Text>(find.descendant(of: find.byKey(const ValueKey('get-downloads')), matching: find.byType(Text))).data!;
      // every item it adds, and not the ones Ready already brought
      for (final t in ['Military medicine', 'Medical encyclopedia · 1.4 GB', 'Outdoors Q&A', 'Knots', 'Hikes', 'Wildlife sightings']) {
        expect(lines, contains(t));
      }
      expect(lines, isNot(contains('Water treatment')));
      expect(lines, isNot(contains('Field and emergency medicine')));
      final changes = tester.widget<Text>(find.descendant(of: find.byKey(const ValueKey('get-change-lines')), matching: find.byType(Text))).data!;
      expect(changes, contains('Wildfires near you on'));

      await tapKey(tester, 'get-cancel');
      expect(dev.added, isEmpty, reason: 'Cancel adds nothing');
      expect(d.ledger.has('backcountry'), isFalse);

      await tapKey(tester, 'activity-get');
      await tapKey(tester, 'get-confirm');
      expect(d.ledger.has('backcountry'), isTrue);
      expect(dev.added, containsAll(['library:irp.fas.org_en_military-medicine', 'library:zimgit-knots_en']));
      expect(dev.added, isNot(contains('library:zimgit-water_en')), reason: 'shared with Ready: downloaded once');
      expect(find.byType(ProgressPage), findsNothing);
      expect(find.byType(ActivityPage), findsOneWidget);
    });

    testWidgets('Get is off when it does not fit the free space', (tester) async {
      dev.free = 100 << 20;
      await listing(tester);
      await tapKey(tester, 'activity-get');
      expect(find.byKey(const ValueKey('sheet-too-big')), findsOneWidget);
      expect(tester.widget<FilledButton>(find.descendant(of: find.byKey(const ValueKey('get-confirm')), matching: find.byType(FilledButton))).onPressed, isNull);
    });

    testWidgets('Remove on an added activity says what stays and removes only what nothing else holds', (tester) async {
      final d = await listing(tester);
      await d.get(d.catalogue.activity('backcountry')!);
      await _settle(tester);
      await tapKey(tester, 'activity-added');
      expect(find.byKey(const ValueKey('remove-sheet')), findsOneWidget);
      expect(find.text('Your notes, places and settings you changed'), findsOneWidget);
      await tapKey(tester, 'remove-confirm');
      expect(d.ledger.has('backcountry'), isFalse);
      expect(dev.dropped, contains('library:zimgit-knots_en'));
      expect(dev.dropped, isNot(contains('library:zimgit-water_en')), reason: 'Ready still holds it');
      expect(dev.settings['live:nws-alerts-point'], true, reason: 'Ready still holds it');
    });
  });

  test('discover.json keeps what was added and whether first run is done', () async {
    final dir = Directory.systemTemp.createTempSync('discover');
    addTearDown(() => dir.deleteSync(recursive: true));
    final d = await makeDiscover(dev, dir: dir);
    await d.get(d.catalogue.activity('homestead')!);
    final again = await makeDiscover(dev, dir: dir, firstRunDone: false);
    expect(again.firstRunDone, isTrue);
    expect(again.ledger.has('homestead'), isTrue);
    expect(again.ledger.items.keys, contains('library:usda-2015_en'));
  });

  group('first run done is told before init ends (Home shows the Discover card at once, not the Set up card first)', () {
    late Directory dir;
    late File file;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('discover');
      addTearDown(() => dir.deleteSync(recursive: true));
      file = File('${dir.path}/discover.json');
    });

    test('a device set up before Discover: told before discover.json is saved', () async {
      // the catalogue read is held, so init cannot end until the test lets it
      final held = Completer<String>();
      final d = DiscoverState(device: dev, settingsDirOverride: dir, bundled: () => held.future);
      // (first run done, started, discover.json is there) at each notice
      final seen = <(bool, bool, bool)>[];
      d.addListener(() => seen.add((d.firstRunDone, d.started, file.existsSync())));
      var ended = false;
      final init = d.init(setUpBefore: true).then((_) => ended = true);
      for (var i = 0; i < 400 && !file.existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(file.existsSync(), isTrue);
      expect(seen, isNotEmpty);
      expect(seen.first, (true, false, false), reason: 'told when the flag is set, before the save');
      expect(ended, isFalse);
      held.complete(bundledDiscover());
      await init;
      expect(d.started, isTrue);
      expect(d.firstRunDone, isTrue);
    });

    test('a device with discover.json: told when the file is read, before the catalogue', () async {
      await makeDiscover(dev, dir: dir);
      expect(file.existsSync(), isTrue);
      final held = Completer<String>();
      final d = DiscoverState(device: dev, settingsDirOverride: dir, bundled: () => held.future);
      final seen = <(bool, bool)>[];
      d.addListener(() => seen.add((d.firstRunDone, d.started)));
      var ended = false;
      final init = d.init().then((_) => ended = true);
      for (var i = 0; i < 400 && seen.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(seen, isNotEmpty);
      expect(seen.first, (true, false));
      expect(ended, isFalse);
      held.complete(bundledDiscover());
      await init;
      expect(d.started, isTrue);
    });
  });
}
