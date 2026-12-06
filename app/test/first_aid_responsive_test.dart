import 'package:cache/firstaid/cpr_metronome.dart';
import 'package:cache/firstaid/cpr_prefs.dart';
import 'package:cache/firstaid/first_aid_guides.dart';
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
  final record = TcccRecord.empty()..fields['name'] = 'First sample';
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

  testWidgets('desktop index opens each choking audience and keeps the stroke alert above its steps', (tester) async {
    final prefs = CprPrefs();
    addTearDown(prefs.dispose);
    await show(tester, FirstAidScreen(prefs: prefs, canCall: false));
    final tool = tester.getRect(key('first-aid-cpr'));
    final stroke = key('first-aid-guide-Stroke');
    expect(tester.getRect(stroke).right, lessThan(tool.left));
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

  testWidgets('session controls and cues reflow without restarting a running 30:2 session', (tester) async {
    final clock = FakeClock();
    final feedback = FakeFeedback(clock);
    final m = CprMetronome(feedback: feedback, now: () => clock.now, timer: clock.timer, mode: CprMode.withBreaths);
    final prefs = CprPrefs();
    addTearDown(prefs.dispose);
    await show(tester, CprScreen(prefs: prefs, canCall: false, canVibrate: false, metronome: m));
    final start = tester.getRect(key('cpr-start'));
    expect(start.width, lessThan(600));
    expect(start.height, lessThan(80));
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
