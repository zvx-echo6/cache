import 'package:cache/firstaid/cpr_metronome.dart';
import 'package:cache/firstaid/cpr_prefs.dart';
import 'package:cache/firstaid/first_aid_guides.dart';
import 'package:cache/firstaid/first_aid_layout.dart';
import 'package:cache/firstaid/first_aid_screen.dart';
import 'package:cache/firstaid/tccc_details.dart';
import 'package:cache/firstaid/tccc_model.dart';
import 'package:cache/firstaid/tccc_screen.dart';
import 'package:cache/firstaid/tccc_store.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/cpr_fakes.dart';

const desktop = Size(1920, 1080);
const phone = Size(390, 844);

Finder key(String value) => find.byKey(ValueKey(value));

Future<void> show(WidgetTester tester, Widget child) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = desktop;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: child));
}

class _Cards extends TcccStore {
  final record = TcccRecord.empty()
    ..fields['name'] = 'First sample'
    ..marks.addAll([
      TcccMark(id: 'a1', side: 'front', x: .5, y: .55, mechanisms: ['GSW']),
      TcccMark(id: 'a2', side: 'back', x: .5, y: .3),
    ]);
  final second = TcccRecord.empty()..fields['name'] = 'Second sample';
  @override
  Future<TcccListing> list() async => TcccListing([record, second], []);
}

void main() {
  // Chrome CI can omit Flutter's console dump. Preserve the original error in
  // the test report as well, including the assertion location.
  final originalReporter = reportTestException;
  setUpAll(() {
    reportTestException = (details, description) {
      printOnFailure('${details.exceptionAsString()}\n${details.stack}');
      originalReporter(details, description);
    };
  });
  tearDownAll(() => reportTestException = originalReporter);

  /// The guide tiles of the home, in reading order (top to bottom, then left to right).
  List<String> homeOrder(WidgetTester tester) {
    final entries = <(String, Rect)>[
      for (final g in firstAidGuides) (g.title, tester.getRect(key('first-aid-guide-${g.title}'))),
      ('Casualty cards', tester.getRect(key('tccc-cards'))),
    ]..sort((a, b) => (a.$2.top - b.$2.top).abs() > 4 ? a.$2.top.compareTo(b.$2.top) : a.$2.left.compareTo(b.$2.left));
    return [for (final e in entries) e.$1];
  }

  testWidgets('the home lists the same guides in the same order and names at a narrow and a wide width', (tester) async {
    final prefs = CprPrefs();
    addTearDown(prefs.dispose);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final orders = <List<String>>[];
    for (final size in [const Size(390, 3000), desktop]) {
      tester.view.physicalSize = size;
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: FirstAidScreen(prefs: prefs, canCall: false)));
      await tester.pumpAndSettle();
      orders.add(homeOrder(tester));
      expect(find.text('Start CPR'), findsOneWidget);
      expect(find.text('Casualty cards'), findsOneWidget);
      expect(find.textContaining('TCCC'), findsNothing);
    }
    expect(orders[0], orders[1]);
    expect(orders[0], [...firstAidHomeGuides().map((g) => g.title), 'Casualty cards', 'First-aid kit']);
    expect(orders[0].first, 'Choking: adults and children');
  });

  testWidgets('the emergency number is text on web and desktop, with the phone line, and nothing is dialled', (tester) async {
    final prefs = CprPrefs();
    addTearDown(prefs.dispose);
    await show(tester, FirstAidScreen(prefs: prefs, canCall: false));
    await tester.pumpAndSettle();
    expect((tester.widget<Text>(key('emergency-number')).textSpan!.toPlainText()), 'Emergency number: 911');
    expect(find.text(kUseAPhoneText), findsOneWidget);
    expect(key('first-aid-call'), findsNothing);
    // At 1280 x 720 the emergency block and every guide are on the first screen, with no scrolling.
    tester.view.physicalSize = const Size(1280, 720);
    await tester.pumpAndSettle();
    for (final g in firstAidGuides) {
      expect(key('first-aid-guide-${g.title}').hitTestable(), findsOneWidget, reason: g.title);
    }
    expect(key('tccc-cards').hitTestable(), findsOneWidget);
    await tester.tap(key('first-aid-guide-Stroke'));
    await tester.pumpAndSettle();
    expect(key('emergency-number'), findsOneWidget);
    expect(find.text(kUseAPhoneText), findsOneWidget);
  });

  testWidgets('a guide that names a tool offers it in its bottom bar, beside the source', (tester) async {
    expect(firstAidGuides.where((g) => g.linkedTool == kLinkedToolCpr).map((g) => g.title),
        ['Heart attack', 'Choking: adults and children', 'Choking: infants']);
    var opened = 0;
    final guide = firstAidGuides.firstWhere((g) => g.title == 'Heart attack');
    await show(tester, FirstAidGuideScreen(guide: guide, canCall: false, onStartCpr: () => opened++));
    expect(key('guide-start-cpr'), findsOneWidget);
    expect(key('guide-source'), findsOneWidget);
    await tester.tap(key('guide-start-cpr'));
    expect(opened, 1);
    final bleeding = firstAidGuides.firstWhere((g) => g.title == 'Severe bleeding');
    await show(tester, FirstAidGuideScreen(guide: bleeding, canCall: false, onStartCpr: () => opened++));
    await tester.pumpAndSettle();
    expect(key('guide-start-cpr'), findsNothing);
    expect(key('guide-source'), findsOneWidget);
  });

  testWidgets('guide steps come first with hanging numbers; signs sit below them on a phone, except for choking and stroke', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.view.physicalSize = phone;
    for (final (title, signsFirst) in [('Heart attack', false), ('Stroke', true), ('Choking: infants', true)]) {
      final guide = firstAidGuides.firstWhere((g) => g.title == title);
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: FirstAidGuideScreen(guide: guide, canCall: false)));
      await tester.pumpAndSettle();
      final steps = tester.getTopLeft(find.text(guide.actionsHeading)).dy;
      final signs = tester.getTopLeft(find.text('Signs')).dy;
      expect(signs < steps, signsFirst, reason: title);
      final one = tester.getRect(key('guide-step-number-0'));
      expect(tester.getTopLeft(find.text(guide.actions.first)).dx, greaterThan(one.right - 1), reason: 'the number hangs beside the text');
    }
    tester.view.physicalSize = desktop;
    final guide = firstAidGuides.firstWhere((g) => g.title == 'Heart attack');
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: FirstAidGuideScreen(guide: guide, canCall: false)));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('Signs')).left, greaterThan(tester.getRect(find.text(guide.actionsHeading)).right), reason: 'signs are the narrower side panel');
  });

  testWidgets('desktop index opens each choking audience and keeps the stroke alert above its steps', (tester) async {
    final prefs = CprPrefs();
    addTearDown(prefs.dispose);
    await show(tester, FirstAidScreen(prefs: prefs, canCall: false));
    final stroke = key('first-aid-guide-Stroke');
    expect(key('first-aid-guide-First-aid kit').hitTestable(), findsOneWidget);
    for (final guide in firstAidGuides.where((g) => g.chokingAudience != null)) {
      await tester.tap(key('first-aid-guide-${guide.title}'));
      await tester.pumpAndSettle();
      expect(find.text(guide.title), findsOneWidget);
      expect(find.text(guide.emergency), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
    }
    await tester.tap(stroke);
    await tester.pumpAndSettle();
    final guide = firstAidGuides.firstWhere((g) => g.title == 'Stroke');
    expect(tester.getRect(find.text(guide.emergency)).bottom,
        lessThan(tester.getRect(find.text(guide.actionsHeading)).top));
    expect(find.text(guide.actions.first), findsNothing);
    expect(find.text(guide.actions[1]), findsOneWidget);
    tester.view.physicalSize = phone;
    await tester.pumpAndSettle();
    final actions = find.text(guide.actionsHeading);
    await tester.scrollUntilVisible(actions, 160);
    expect(tester.getRect(actions).width, lessThan(phone.width));
  });

  testWidgets('Sound and Vibration change while CPR runs, without stopping it', (tester) async {
    final clock = FakeClock();
    final feedback = FakeFeedback(clock);
    final m = CprMetronome(feedback: feedback, now: () => clock.now, timer: clock.timer);
    final prefs = CprPrefs();
    addTearDown(prefs.dispose);
    await show(tester, CprScreen(prefs: prefs, canCall: false, canVibrate: true, metronome: m));
    expect(key('cpr-time'), findsNothing);
    await tester.tap(key('cpr-start'));
    await tester.pump();
    expect(key('cpr-time'), findsOneWidget, reason: 'the elapsed time is in the top bar once running');
    expect(tester.getRect(key('cpr-time')).bottom, lessThanOrEqualTo(kToolbarHeight));
    clock.advance(const Duration(seconds: 3));
    await tester.pump();
    final beats = m.totalBeats;
    await tester.tap(key('cpr-sound'));
    await tester.pump();
    await tester.tap(key('cpr-vibration'));
    await tester.pump();
    expect(m.running, isTrue);
    expect(m.sound, isFalse);
    expect(m.vibration, isFalse);
    expect(prefs.sound, isFalse);
    clock.advance(const Duration(seconds: 2));
    await tester.pump();
    expect(m.running, isTrue);
    expect(m.totalBeats, greaterThan(beats), reason: 'the count and timer carried on');
    await tester.tap(key('cpr-sound'));
    await tester.pump();
    expect(m.sound, isTrue);
    await tester.tap(key('cpr-stop'));
    await tester.pump();
    expect(m.running, isFalse);
  });

  testWidgets('the CPR circle grows with the window height', (tester) async {
    final clock = FakeClock();
    final m = CprMetronome(feedback: FakeFeedback(clock), now: () => clock.now, timer: clock.timer, mode: CprMode.withBreaths);
    final prefs = CprPrefs();
    addTearDown(prefs.dispose);
    await show(tester, CprScreen(prefs: prefs, canCall: false, canVibrate: false, metronome: m));
    await tester.tap(key('cpr-start'));
    await tester.pump();
    final beat = find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('beat-'));
    final big = tester.getSize(beat).height;
    expect(big, closeTo(1080 * .55, 40));
    tester.view.physicalSize = const Size(1280, 720);
    await tester.pump();
    expect(tester.getSize(beat).height, closeTo(720 * .55, 40));
  });

  testWidgets('session controls and cues reflow without restarting a running 30:2 session', (tester) async {
    final clock = FakeClock();
    final feedback = FakeFeedback(clock);
    final m = CprMetronome(feedback: feedback, now: () => clock.now, timer: clock.timer, mode: CprMode.withBreaths);
    final prefs = CprPrefs();
    addTearDown(prefs.dispose);
    await show(tester, CprScreen(prefs: prefs, canCall: false, canVibrate: false, metronome: m));
    final start = tester.getRect(key('cpr-start'));
    expect(start.width, lessThan(600));
    expect(start.height, greaterThanOrEqualTo(120));
    expect(tester.getRect(find.text('compressions per minute')).right, lessThan(start.left));
    await tester.tap(key('cpr-start'));
    await tester.pump();
    expect(tester.getCenter(key('cpr-count')).dx, closeTo(desktop.width / 2, 2));
    expect(tester.getRect(key('cpr-count')).bottom, lessThan(tester.getRect(key('cpr-stop')).top));
    tester.view.physicalSize = phone;
    await tester.pump();
    expect(m.running, isTrue);
    expect(tester.getRect(key('cpr-time')).bottom, lessThan(tester.getRect(key('cpr-count')).top));
    clock.advance(const Duration(seconds: 16));
    tester.view.physicalSize = desktop;
    await tester.pump();
    expect(tester.getRect(key('cpr-breaths-left')).bottom, lessThan(tester.getRect(key('cpr-continue')).top));
    expect(feedback.begins, 1);
    await tester.tap(key('cpr-continue'));
    await tester.pump();
    await tester.tap(key('cpr-stop'));
    await tester.pump();
    expect(m.running, isFalse);
  });

  testWidgets('saved cards, injury map and mark inspector use the desktop width', (tester) async {
    final store = _Cards();
    await show(tester, TcccCardsScreen(store: store));
    await tester.pumpAndSettle();
    final first = key('tccc-record-${store.record.id}');
    final preview = key('tccc-preview-${store.record.id}');
    expect(tester.getRect(first).right, lessThan(tester.getRect(preview).left));
    expect(find.byTooltip('Delete card'), findsNothing, reason: 'delete is in the preview menu, not on each row');
    expect(key('tccc-preview-menu'), findsOneWidget);
    expect(key('tccc-thumb-front-${store.record.id}'), findsOneWidget);
    expect(key('tccc-thumb-back-${store.record.id}'), findsOneWidget);
    expect(find.text('1'), findsWidgets, reason: 'the marks are numbered on the thumbnails');
    expect(find.text('1 Front, groin: GSW'), findsOneWidget, reason: 'one line per mark');
    expect(find.text('2 Back, upper back: No details yet'), findsOneWidget);
    expect(tester.getRect(key('tccc-open-selected')).top, tester.getRect(key('tccc-export-selected')).top, reason: 'Open and Export sit together');
    await tester.tap(key('tccc-record-${store.second.id}'));
    await tester.pumpAndSettle();
    expect(key('tccc-preview-${store.second.id}'), findsOneWidget);
    expect(preview, findsNothing);
    await tester.tap(key('tccc-open-selected'));
    await tester.pumpAndSettle();
    expect(key('tccc-map'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(key('tccc-new'));
    await tester.pumpAndSettle();
    final map = key('tccc-map');
    final before = tester.getRect(map);
    await tester.tapAt(before.center);
    await tester.pumpAndSettle();
    final after = tester.getRect(map);
    expect(after, before);
    expect(after.right, lessThan(tester.getRect(key('tccc-close-mark')).left));
    tester.view.physicalSize = phone;
    await tester.pumpAndSettle();
    expect(tester.getRect(map).bottom, lessThanOrEqualTo(tester.getRect(key('tccc-close-mark')).top));
  });

  testWidgets('marks are numbered on the diagram and in their chips, and the tabs count them', (tester) async {
    final store = _Cards();
    await show(tester, TcccEditor(store: store, record: store.record));
    await tester.pumpAndSettle();
    expect(find.text('1 Front, groin: GSW'), findsOneWidget);
    expect(find.text('2 Back, upper back: No details yet'), findsOneWidget);
    expect(find.textContaining('Mark 1'), findsNothing);
    expect(find.text('Front (1)'), findsOneWidget);
    expect(find.text('Back (1)'), findsOneWidget);
    expect(find.descendant(of: key('tccc-mark-a1'), matching: find.text('1')), findsOneWidget);
    expect(key('tccc-mark-a2'), findsNothing, reason: 'the back mark shows on the back');
    await tester.tap(find.text('Back (1)'));
    await tester.pumpAndSettle();
    expect(find.descendant(of: key('tccc-mark-a2'), matching: find.text('2')), findsOneWidget);
    expect(find.text('Save card'), findsOneWidget, reason: 'one fixed Save');
    tester.view.physicalSize = phone;
    await tester.pumpAndSettle();
    expect(find.text('Save card'), findsOneWidget);
    expect(tester.getRect(key('tccc-save')).bottom, lessThanOrEqualTo(phone.height));
    final map = tester.getRect(key('tccc-map'));
    expect(map.left, greaterThanOrEqualTo(0));
    expect(map.right, lessThanOrEqualTo(phone.width));
    expect(map.bottom, lessThanOrEqualTo(tester.getRect(key('tccc-save')).top));
    expect(tester.getRect(key('tccc-mark-a2')).left, greaterThanOrEqualTo(map.left), reason: 'a mark is not cut off at the edge');
  });

  testWidgets('card details keep a field edit across group changes and resizing', (tester) async {
    final record = TcccRecord.empty();
    await show(tester, TcccDetailsScreen(record: record));
    final field = key('tccc-field-name');
    final patientGroup = key('tccc-group-Patient & evacuation');
    expect(tester.getRect(patientGroup).right, lessThan(tester.getRect(field).left));
    await tester.enterText(field, 'Sample');
    await tester.tap(key('tccc-group-Observation 1'));
    await tester.pumpAndSettle();
    expect(key('tccc-field-v1_time'), findsOneWidget);
    await tester.tap(patientGroup);
    await tester.pumpAndSettle();
    tester.view.physicalSize = phone;
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, 'Sample');
    expect(record.value('name'), isEmpty);
  });
}
