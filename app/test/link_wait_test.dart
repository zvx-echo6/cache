import 'dart:async';

import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/sharing/link_inbox.dart';
import 'package:cache/sharing/link_url.dart' show kNewerCode;
import 'package:cache/update/app_update.dart' show AppUpdate, AppUpdateSource;
import 'package:cache/update/update_ui.dart' show AppUpdates, currentAppUpdates;
import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_rig.dart';

/// The wait after a code is given (typed, pasted or scanned): "Linking…" with Cancel, a failure that stays, a timeout.
void main() {
  const code = 'CACHE1-TESTCODE';

  Future<SettingsRig> open(WidgetTester tester, {Duration timeout = kLinkWait, bool slow = true}) async {
    tester.view.physicalSize = const Size(1080, 3000);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final r = await SettingsRig.create(tester);
    await tester.runAsync(() => r.sharing.setUp());
    if (slow) r.sync.linkGate = Completer<void>();
    await r.show(
      tester,
      SharingPage(sharing: r.sharing, inbox: LinkInbox(channel: const MethodChannel('co.cache/link-wait-test')), linkTimeout: timeout),
    );
    await tester.pump();
    return r;
  }

  Future<void> giveCode(WidgetTester tester) async {
    await tester.tap(find.text('Enter a link code'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), code);
    await tester.tap(find.text('Link'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('while linking the page says so, with a spinner and Cancel', (tester) async {
    final r = await open(tester);
    await giveCode(tester);
    expect(find.text('Linking…'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byKey(const ValueKey('link-cancel')), findsOneWidget);
    r.sync.linkGate!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Linking…'), findsNothing);
    await r.dispose(tester);
  });

  testWidgets('Cancel puts the page back to normal and a late answer is ignored', (tester) async {
    final r = await open(tester);
    await giveCode(tester);
    await tester.tap(find.byKey(const ValueKey('link-cancel')));
    await tester.pump();
    expect(find.text('Linking…'), findsNothing);
    expect(find.byKey(const ValueKey('link-error')), findsNothing);
    // Not busy: the rows take taps again.
    await tester.tap(find.text('Enter a link code'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    // The engine answers after all: nothing is said, and nothing is asked.
    r.sync.linkGate!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('Linked with'), findsNothing);
    expect(find.text('Linking…'), findsNothing);
    expect(r.sync.argsOf['link']!.length, 1, reason: 'one link only');
    expect(tester.takeException(), isNull);
    await r.dispose(tester);
  });

  testWidgets('a failure stays on the page with the reason, and Try again links again', (tester) async {
    final r = await open(tester, slow: false);
    r.sync.linkError = Exception('The code has expired.');
    await giveCode(tester);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(const ValueKey('link-error')), findsOneWidget);
    expect(find.textContaining('The code has expired.'), findsWidgets);
    await tester.pump(const Duration(seconds: 10));
    expect(find.byKey(const ValueKey('link-error')), findsOneWidget, reason: 'not gone with the snackbar');
    r.sync.linkError = null;
    await tester.tap(find.byKey(const ValueKey('link-retry')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byKey(const ValueKey('link-error')), findsNothing);
    expect(r.sync.argsOf['link']!.length, 2);
    await r.dispose(tester);
  });

  testWidgets('Dismiss clears the failure', (tester) async {
    final r = await open(tester, slow: false);
    r.sync.linkError = Exception('nope');
    await giveCode(tester);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.byKey(const ValueKey('link-dismiss')));
    await tester.pump();
    expect(find.byKey(const ValueKey('link-error')), findsNothing);
    await r.dispose(tester);
  });

  testWidgets('no answer in time shows the failure and frees the page', (tester) async {
    final r = await open(tester, timeout: const Duration(seconds: 2));
    await giveCode(tester);
    expect(find.text('Linking…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Linking…'), findsNothing);
    expect(find.textContaining("The other device didn't answer"), findsWidgets);
    expect(find.byKey(const ValueKey('link-retry')), findsOneWidget);
    await tester.tap(find.text('Enter a link code'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget, reason: 'not busy');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    r.sync.linkGate!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await r.dispose(tester);
  });

  testWidgets('leaving the page while linking does not throw when the answer comes', (tester) async {
    final r = await open(tester);
    await giveCode(tester);
    await tester.pumpWidget(const SizedBox());
    r.sync.linkGate!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
    await r.dispose(tester);
  });

  testWidgets('Update Cache is offered on the failure for a code from a newer Cache, and on no other', (tester) async {
    final opened = <String>[];
    final before = currentAppUpdates;
    currentAppUpdates = AppUpdates(source: _NoUpdate(), openUrl: (u) async => opened.add(u), android: true);
    addTearDown(() => currentAppUpdates = before);
    final r = await open(tester, slow: false);
    r.sync.linkError = Exception('The code has expired.');
    await giveCode(tester);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(const ValueKey('link-error')), findsOneWidget);
    expect(find.byKey(const ValueKey('link-update')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('link-dismiss')));
    await tester.pump();

    r.sync.linkError = const CacheSearchException('link_code_newer', 'whatever words the engine uses');
    await giveCode(tester);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text(kNewerCode), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('link-update')));
    await tester.pump();
    expect(opened.single, startsWith('market://details?id='));
    await r.dispose(tester);
  });
}

class _NoUpdate implements AppUpdateSource {
  @override
  Future<AppUpdate?> check() async => null;
}
