// Library settings: Dark pages (it moved here from Appearance), Watched folders and Hidden books. Appearance no longer has Dark pages.

import 'package:cache/library/library_settings_page.dart';
import 'package:cache/screens/settings/appearance_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_rig.dart';

void main() {
  testWidgets('Appearance has the theme and the module icons, and no Dark pages', (tester) async {
    final r = await SettingsRig.create(tester);
    await r.show(tester, AppearancePage(app: r.app));
    expect(find.text('Parchment'), findsOneWidget);
    expect(find.text('MODULE ICONS'), findsOneWidget);
    expect(find.byKey(const ValueKey('pdf-dark-pages')), findsNothing);
    expect(find.text('Dark pages'), findsNothing);
    await r.dispose(tester);
  });

  testWidgets('Library settings: the Dark pages switch is the app\'s own; Hidden books says how many and opens its page', (tester) async {
    final r = await SettingsRig.create(tester);
    var hidden = 0;
    var opened = 0;
    await r.show(tester, LibrarySettingsPage(changes: ValueNotifier(0), hiddenBooks: () => hidden, onOpenHidden: () => opened++, app: r.app));
    expect(find.text('Library settings'), findsOneWidget);
    expect(r.app.darkPdfPages, isFalse);
    expect(find.text('Off: pages look as printed, dimmed in a dark theme'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('pdf-dark-pages')));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pump();
    expect(r.app.darkPdfPages, isTrue);
    expect(find.textContaining('On: in a dark theme'), findsOneWidget);
    expect(find.text('None hidden'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('library-settings-hidden')));
    expect(opened, 1);
    hidden = 3;
    await r.show(tester, LibrarySettingsPage(changes: ValueNotifier(1), hiddenBooks: () => hidden, onOpenHidden: () {}, app: r.app));
    expect(find.text('3 hidden from Bookshelves'), findsOneWidget);
    await r.dispose(tester);
  });
}
