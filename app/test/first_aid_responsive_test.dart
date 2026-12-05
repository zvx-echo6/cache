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
  final record = TcccRecord.empty();
  @override
  Future<TcccListing> list() async => TcccListing([record], []);
}

void main() {
  testWidgets('tools and guides share a desktop row; guide actions sit beside the signs', (tester) async {
    final prefs = CprPrefs();
    addTearDown(prefs.dispose);
    await show(tester, FirstAidScreen(prefs: prefs, canCall: false));
    final tool = tester.getRect(key('first-aid-cpr'));
    final stroke = key('first-aid-guide-Stroke');
    expect(tool.right, lessThan(tester.getRect(stroke).left));
    await tester.tap(stroke);
    await tester.pumpAndSettle();
    final guide = firstAidGuides.firstWhere((g) => g.title == 'Stroke');
    expect(tester.getRect(find.text(guide.emergency)).right,
        lessThan(tester.getRect(find.text(guide.actionsHeading)).left));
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
    expect(tester.getRect(key('cpr-count')).right, lessThan(tester.getRect(key('cpr-stop')).left));
    tester.view.physicalSize = phone;
    await tester.pump();
    expect(m.running, isTrue);
    expect(tester.getRect(key('cpr-time')).bottom, lessThan(tester.getRect(key('cpr-count')).top));
    clock.advance(const Duration(seconds: 16));
    tester.view.physicalSize = desktop;
    await tester.pump();
    expect(tester.getRect(key('cpr-breaths-left')).right, lessThan(tester.getRect(key('cpr-continue')).left));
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
    expect(tester.getRect(key('tccc-new')).right, lessThan(tester.getRect(find.text(store.record.title)).left));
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
