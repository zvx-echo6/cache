// Pictures of the real First aid screens (the owner's review renders): the CPR metronome ready, running, in the breaths pause and
// hands-only, drawn by the app's own widgets on the phone's theme.
// flutter test test_shots/first_aid_renders_test.dart --update-goldens   (pictures in test_shots/first_aid/)
import 'dart:io';

import 'package:cache/firstaid/cpr_metronome.dart';
import 'package:cache/firstaid/cpr_prefs.dart';
import 'package:cache/firstaid/first_aid_guides.dart';
import 'package:cache/firstaid/first_aid_screen.dart';
import 'package:cache/firstaid/tccc_details.dart';
import 'package:cache/firstaid/tccc_model.dart';
import 'package:cache/firstaid/tccc_screen.dart';
import 'package:cache/firstaid/tccc_store.dart';
import 'package:cache/linux_ui.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/cpr_fakes.dart';
import 'shot_kit.dart';

const _folder = 'first_aid';

class _SampleCards extends TcccStore {
  final record = TcccRecord.empty()..fields.addAll({'name': 'Sample patient', 'roster': 'Example 01', 'unit': 'Training group'});
  @override
  Future<TcccListing> list() async => TcccListing([record], []);
}

void main() {
  setUpAll(() async {
    await loadShotFonts();
    final font = FontLoader('Libre Baskerville')
      ..addFont(rootBundle.load('assets/fonts/LibreBaskerville-Variable.ttf'));
    await font.load();
  });

  testWidgets('First aid pictures', (tester) async {
    final dir = Directory.systemTemp.createTempSync('cpr-shot');
    final prefs = CprPrefs(settingsDirOverride: dir);
    await tester.runAsync(prefs.init);

    Future<void> shot(String name, {required CprMode mode, Duration after = Duration.zero, bool start = false, bool dark = false, bool soundOff = false}) async {
      final clock = FakeClock();
      final m = CprMetronome(feedback: FakeFeedback(clock), mode: mode, now: () => clock.now, timer: clock.timer);
      if (soundOff) m.setSound(false);
      phone(tester, size: const Size(1080 / 2.625, 2400 / 2.625), ratio: 2.625);
      await tester.pumpWidget(shotApp(CprScreen(prefs: prefs, metronome: m, canCall: true), theme: dark ? CacheThemeId.dark : CacheThemeId.parchment, insets: const EdgeInsets.only(top: 54, bottom: 34)));
      if (start) {
        await m.start();
        clock.advance(after);
      }
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump(const Duration(milliseconds: 40));
      }
      await snap(tester, _folder, name);
      await tester.pumpWidget(const SizedBox());
    }

    await shot('03-ready', mode: CprMode.handsOnly);
    await shot('03b-ready-breaths', mode: CprMode.withBreaths);
    await shot('03c-ready-sound-off', mode: CprMode.handsOnly, soundOff: true);
    await shot('04-running-30-2', mode: CprMode.withBreaths, start: true, after: Duration(microseconds: (16 * kCprBeatMicros).round() + 1000));
    await shot('05-breaths', mode: CprMode.withBreaths, start: true, after: Duration(microseconds: (29 * kCprBeatMicros).round() + 1000 + 1000000));
    await shot('06-handsonly', mode: CprMode.handsOnly, start: true, after: const Duration(seconds: 134));
    prefs.dispose();
    dir.deleteSync(recursive: true);
  });

  testWidgets('First aid at 1920 by 1080 with the Linux desktop theme', (tester) async {
    final previous = debugLinuxUi;
    debugLinuxUi = true;
    addTearDown(() => debugLinuxUi = previous);
    phone(tester, size: const Size(1920, 1080), ratio: 1);
    final prefs = CprPrefs();
    addTearDown(prefs.dispose);

    Future<void> show(Widget page) async {
      await tester.pumpWidget(shotApp(page, desktop: true, theme: CacheThemeId.dark, insets: EdgeInsets.zero));
      await tester.pumpAndSettle();
    }

    await show(FirstAidScreen(prefs: prefs, canCall: false));
    await snap(tester, _folder, 'desktop-home');
    await show(FirstAidGuideScreen(guide: firstAidGuides[1], canCall: false));
    await snap(tester, _folder, 'desktop-guide');

    final clock = FakeClock();
    final m = CprMetronome(feedback: FakeFeedback(clock), mode: CprMode.withBreaths, now: () => clock.now, timer: clock.timer);
    await show(CprScreen(prefs: prefs, metronome: m, canCall: false, canVibrate: false));
    await snap(tester, _folder, 'desktop-cpr-ready');
    await m.start();
    clock.advance(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await snap(tester, _folder, 'desktop-cpr-running');
    clock.advance(const Duration(seconds: 12));
    await tester.pumpAndSettle();
    await snap(tester, _folder, 'desktop-cpr-breaths');

    final cards = _SampleCards();
    await show(TcccCardsScreen(store: cards));
    await snap(tester, _folder, 'desktop-saved-cards');
    final cardsContext = tester.element(find.byType(TcccCardsScreen));
    await tester.runAsync(() => precacheImage(const AssetImage('assets/firstaid/tccc-front.png'), cardsContext));
    await show(TcccEditor(store: cards, record: cards.record));
    final bodyImage = find.descendant(
      of: find.byKey(const ValueKey('tccc-map')),
      matching: find.byType(RawImage),
    );
    expect(tester.widget<RawImage>(bodyImage).image, isNotNull);
    await tester.tapAt(tester.getCenter(find.byKey(const ValueKey('tccc-map'))));
    await tester.pumpAndSettle();
    await snap(tester, _folder, 'desktop-mark-editor');
    await show(TcccDetailsScreen(record: cards.record));
    await snap(tester, _folder, 'desktop-card-details');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
