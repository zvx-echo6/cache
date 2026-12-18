import 'dart:async';
import 'dart:convert';

import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/sharing/link_inbox.dart';
import 'package:cache/sharing/link_url.dart' show kNewerCode;
import 'package:cache/sharing/settings_sync.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:cache/update/app_update.dart' show AppUpdate, AppUpdateSource;
import 'package:cache/update/update_ui.dart' show AppUpdates, currentAppUpdates;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_rig.dart';

/// The wait after a code is given (typed, pasted or scanned): "Linking…" with Cancel, a failure that stays, and a timeout.
void main() {
  const code = 'CACHE1-TESTCODE';
  const shortCode = 'CACHE-7KQF-M2XD-P4WN-R7TA-H3JC-V6YB-Q5LE-W2FS-ZQ';
  const shortDestination = 'faa0566ae37f2cd8fe603ed22afb0187';
  const unrelatedDestination = '00000000000000000000000000000000';
  const base32 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

  String longCodeFor(String id, {String name = 'Desk'}) {
    final bytes = utf8.encode(jsonEncode({'a': {'id': id, 'addrs': <String>[]}, 't': 'TEST', 'n': name}));
    var bits = 0, acc = 0;
    final out = StringBuffer('CACHE1-');
    for (final byte in bytes) {
      acc = (acc << 8) | byte;
      bits += 8;
      while (bits >= 5) {
        bits -= 5;
        out.write(base32[(acc >> bits) & 31]);
      }
      acc &= (1 << bits) - 1;
    }
    if (bits > 0) out.write(base32[(acc << (5 - bits)) & 31]);
    return out.toString();
  }

  Future<SettingsRig> open(WidgetTester tester, {Duration timeout = const Duration(seconds: 75), bool slow = true, bool withSettingsSync = false}) async {
    tester.view.physicalSize = const Size(1080, 3000);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final r = await SettingsRig.create(tester);
    await tester.runAsync(() => r.sharing.setUp());
    if (slow) r.sync.linkGate = Completer<void>();
    final settingsSync = withSettingsSync
        ? SettingsSync(
            sharing: r.sharing,
            settings: const [],
            keys: () => const [],
            storeKey: (_, _) async => false,
            dir: () async => r.dir,
            every: const Duration(hours: 1),
          )
        : null;
    if (settingsSync != null) addTearDown(settingsSync.dispose);
    await r.show(
      tester,
      SharingPage(
        sharing: r.sharing,
        settingsSync: settingsSync,
        inbox: LinkInbox(channel: const MethodChannel('co.cache/link-wait-test')),
        linkTimeout: timeout,
      ),
    );
    await tester.pump();
    return r;
  }

  Future<void> enterCode(WidgetTester tester, String value) async {
    await tester.tap(find.text('Enter a link code'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), value);
    await tester.tap(find.text('Link'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> giveCode(WidgetTester tester) => enterCode(tester, code);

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

  testWidgets('Cancel puts the page back to normal and a late success is reported and asked about', (tester) async {
    final r = await open(tester, withSettingsSync: true);
    await giveCode(tester);
    await tester.tap(find.byKey(const ValueKey('link-cancel')));
    await tester.pump();
    expect(find.text('Linking…'), findsNothing);
    expect(find.byKey(const ValueKey('link-error')), findsNothing);
    await tester.tap(find.text('Enter a link code'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    r.sync.linkGate!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Linked with Desk'), findsOneWidget);
    expect(find.text('Linking…'), findsNothing);
    expect(find.byKey(const ValueKey('link-error')), findsNothing);
    expect(find.byKey(const ValueKey('ask-settings-link')), findsOneWidget);
    expect(r.sync.argsOf['link']!.length, 1, reason: 'one link only');
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(const ValueKey('ask-off')));
    await tester.pumpAndSettle();
    await r.dispose(tester);
  });

  testWidgets('a failure stays on the page, and Try again reopens the filled code', (tester) async {
    final r = await open(tester, slow: false);
    r.sync.linkError = Exception('The code has expired.');
    await giveCode(tester);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(const ValueKey('link-error')), findsOneWidget);
    expect(find.text("Couldn't link. Check the code on the other device and try again."), findsOneWidget);
    expect(find.textContaining('The code has expired.'), findsNothing);
    await tester.pump(const Duration(seconds: 10));
    expect(find.byKey(const ValueKey('link-error')), findsOneWidget, reason: 'not gone with the snackbar');
    r.sync.linkError = null;
    await tester.tap(find.byKey(const ValueKey('link-retry')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, code);
    expect(r.sync.argsOf['link']!.length, 1, reason: 'opening the code dialog does not re-send a one-use code');
    r.sync.linkError = null;
    await tester.tap(find.text('Link'));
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

  testWidgets('a late success after timeout clears the failure and asks about settings', (tester) async {
    final r = await open(tester, timeout: const Duration(seconds: 2), withSettingsSync: true);
    await giveCode(tester);
    await tester.pump(const Duration(seconds: 3));
    expect(find.textContaining("The other device didn't answer"), findsOneWidget);
    expect(find.byKey(const ValueKey('link-error')), findsOneWidget);
    r.sync.linkGate!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Linked with Desk'), findsOneWidget);
    expect(find.byKey(const ValueKey('link-error')), findsNothing);
    expect(find.byKey(const ValueKey('ask-settings-link')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ask-off')));
    await tester.pumpAndSettle();
    await r.dispose(tester);
  });

  testWidgets('a peer that appears during a failing attempt is reported as linked', (tester) async {
    final r = await open(tester, withSettingsSync: true);
    await enterCode(tester, longCodeFor('peer-late'));
    r.sync.peers.add({
      'id': 'peer-late',
      'name': 'Desk',
      'linked': DateTime.now().millisecondsSinceEpoch,
      'last_seen': null,
      'via': null,
      'error': null,
      'link': {'mode': 'off', 'ask': true},
      'link_t': 0,
    });
    await tester.runAsync(() => r.sharing.refresh());
    r.sync.linkError = Exception('engine detail that must not be shown');
    r.sync.linkGate!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Linked with Desk'), findsOneWidget);
    expect(find.byKey(const ValueKey('link-error')), findsNothing);
    expect(find.byKey(const ValueKey('ask-settings-link')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ask-off')));
    await tester.pumpAndSettle();
    await r.dispose(tester);
  });

  Map<String, Object?> peerStatus(String id, String name, {String? destination, bool olderEngine = false}) => {
    'id': id,
    'name': name,
    'linked': 1,
    'last_seen': null,
    'via': null,
    'error': null,
    'link': {'mode': 'off', 'ask': true},
    'link_t': 0,
    if (!olderEngine) 'rns_dest': destination,
  };

  for (final (caseName, peers, accepted) in [
    ('the matching destination among new peers', [
      peerStatus('unrelated-short-peer', 'Unrelated', destination: unrelatedDestination),
      peerStatus('short-peer', 'Short Desk', destination: shortDestination),
    ], true),
    ('one peer whose destination is null', [peerStatus('short-peer', 'Short Desk')], false),
    ('one peer whose older status omits the destination', [peerStatus('short-peer', 'Short Desk', olderEngine: true)], true),
  ]) {
    testWidgets('a short code ${accepted ? 'accepts' : 'does not accept'} $caseName', (tester) async {
      final r = await open(tester);
      await enterCode(tester, shortCode);
      r.sync.peers = peers;
      expect(r.sharing.peers, isEmpty);
      await tester.runAsync(() => r.sharing.refresh());
      r.sync.linkError = Exception('late pairing response');
      r.sync.linkGate!.complete();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Linked with Short Desk'), accepted ? findsOneWidget : findsNothing);
      expect(find.byKey(const ValueKey('link-error')), accepted ? findsNothing : findsOneWidget);
      await r.dispose(tester);
    });
  }

  testWidgets('a short code does not accept one peer with a different Reticulum destination', (tester) async {
    final r = await open(tester);
    await enterCode(tester, shortCode);
    r.sync.peers = [peerStatus('unrelated-short-peer', 'Unrelated', destination: unrelatedDestination)];
    await tester.runAsync(() => r.sharing.refresh());
    r.sync.linkError = Exception('late pairing response');
    r.sync.linkGate!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('Linked with'), findsNothing);
    expect(find.byKey(const ValueKey('link-error')), findsOneWidget);
    await r.dispose(tester);
  });

  testWidgets('a short code does not guess when multiple peers appear without destinations', (tester) async {
    final r = await open(tester);
    await enterCode(tester, shortCode);
    r.sync.peers = [for (final id in ['peer-one', 'peer-two']) peerStatus(id, id)];
    await tester.runAsync(() => r.sharing.refresh());
    r.sync.linkError = Exception('late pairing response');
    r.sync.linkGate!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('Linked with'), findsNothing);
    expect(find.byKey(const ValueKey('link-error')), findsOneWidget);
    await r.dispose(tester);
  });

  testWidgets('an unrelated peer during a failed long-code attempt is not announced', (tester) async {
    final r = await open(tester);
    await enterCode(tester, longCodeFor('expected-peer'));
    r.sync.peers.add({
      'id': 'unrelated-peer',
      'name': 'Unrelated',
      'linked': DateTime.now().millisecondsSinceEpoch,
      'last_seen': null,
      'via': null,
      'error': null,
      'link': {'mode': 'off', 'ask': true},
      'link_t': 0,
    });
    await tester.runAsync(() => r.sharing.refresh());
    r.sync.linkError = const CacheSearchException('link_no_reach', 'engine detail');
    r.sync.linkGate!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('Linked with'), findsNothing);
    expect(find.byKey(const ValueKey('link-error')), findsOneWidget);
    expect(find.text("Couldn't reach the other device. Check both are on and on the same network, then try again."), findsOneWidget);
    await r.dispose(tester);
  });

  testWidgets('an unrelated peer after Cancel is not announced when the page wait expires', (tester) async {
    final r = await open(tester, timeout: const Duration(seconds: 2));
    await enterCode(tester, longCodeFor('expected-peer'));
    await tester.tap(find.byKey(const ValueKey('link-cancel')));
    await tester.pump();
    r.sync.peers.add({
      'id': 'unrelated-peer',
      'name': 'Unrelated',
      'linked': DateTime.now().millisecondsSinceEpoch,
      'last_seen': null,
      'via': null,
      'error': null,
      'link': {'mode': 'off', 'ask': true},
      'link_t': 0,
    });
    await tester.runAsync(() => r.sharing.refresh());
    await tester.pump(const Duration(seconds: 3));
    expect(find.textContaining('Linked with'), findsNothing);
    expect(find.byKey(const ValueKey('link-error')), findsNothing);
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

  testWidgets('Update Cache is offered only for a link code from a newer Cache', (tester) async {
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
    expect(find.byKey(const ValueKey('link-retry')), findsNothing);
    await r.dispose(tester);
  });

  testWidgets('link failures map stable engine kinds and do not show raw error text', (tester) async {
    final r = await open(tester, slow: false);
    final cases = <(String, String)>[
      ('link_code_not_a_code', "That isn't a Cache link code; check the code and try again."),
      ('link_code_older', 'This link code is from an older Cache; ask for a new one.'),
      ('link_code_newer', kNewerCode),
      ('sync', "Couldn't link. Check the code on the other device and try again."),
    ];
    for (final (kind, expected) in cases) {
      r.sync.linkError = CacheSearchException(kind, 'raw engine detail is not for the screen');
      await giveCode(tester);
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text(expected), findsOneWidget, reason: kind);
      expect(find.textContaining('raw engine detail'), findsNothing, reason: kind);
      await tester.tap(find.byKey(const ValueKey('link-dismiss')));
      await tester.pump();
    }
    await r.dispose(tester);
  });

  testWidgets('an already-linked long code entered in the dialog keeps its clear app message', (tester) async {
    final r = await open(tester, slow: false);
    r.sync.peers.add({'id': 'peer-1', 'name': 'Desk', 'linked': 1, 'last_seen': null, 'via': null, 'error': null, 'link': {'mode': 'match'}, 'link_t': 1});
    await tester.runAsync(() => r.sharing.refresh());
    await enterCode(tester, longCodeFor('peer-1'));
    expect(find.text('Already linked with Desk'), findsOneWidget);
    expect(find.byKey(const ValueKey('link-error')), findsOneWidget);
    expect(r.sync.calls.where((c) => c == 'link'), isEmpty);
    await r.dispose(tester);
  });

  for (final (kind, sentence) in <(String, String)>[
    ('link_no_reach', "Couldn't reach the other device. Check both are on and on the same network, then try again."),
    ('link_no_reticulum', 'Linking needs Reticulum running on both devices. Turn on a Reticulum entry point under Settings → Sharing and sync → Ways to connect on both devices, then try again.'),
    ('link_code_used', "That link code isn't valid any more. Ask for a new one."),
    ('link_code_wrong', "That link code isn't right. Check it and try again."),
  ]) {
    testWidgets('$kind has a clear one-sentence message', (tester) async {
      final r = await open(tester, slow: false);
      r.sync.linkError = CacheSearchException(kind, 'raw engine wording that must stay in the log');
      await giveCode(tester);
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text(sentence), findsOneWidget);
      expect(find.textContaining('raw engine wording'), findsNothing);
      await r.dispose(tester);
    });
  }

  testWidgets('a late success clears a newer attempt failure too', (tester) async {
    final r = await open(tester, timeout: const Duration(seconds: 2), slow: false);
    r.sync.linkGatesByCall[1] = Completer<void>();
    await giveCode(tester);
    await tester.pump(const Duration(seconds: 3));
    expect(find.byKey(const ValueKey('link-error')), findsOneWidget);

    r.sync.linkErrorsByCall[2] = const CacheSearchException('link_no_reach', 'attempt two failed');
    await tester.tap(find.byKey(const ValueKey('link-retry')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Link'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text("Couldn't reach the other device. Check both are on and on the same network, then try again."), findsOneWidget);

    r.sync.linkGatesByCall[1]!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Linked with Desk'), findsOneWidget);
    expect(find.byKey(const ValueKey('link-error')), findsNothing);
    await r.dispose(tester);
  });

  testWidgets('Try again is disabled while another sharing action is busy', (tester) async {
    final r = await open(tester, slow: false);
    r.sync.linkError = Exception('hidden engine detail');
    await giveCode(tester);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(const ValueKey('link-retry')), findsOneWidget);
    r.sync.linkError = null;
    r.sync.linkCodeGate = Completer<void>();
    await tester.tap(find.byKey(const ValueKey('show-code')));
    await tester.pump();
    expect(tester.widget<TextButton>(find.byKey(const ValueKey('link-retry'))).onPressed, isNull);
    r.sync.linkCodeGate!.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 500));
    await r.dispose(tester);
  });
}

class _NoUpdate implements AppUpdateSource {
  @override
  Future<AppUpdate?> check() async => null;
}
