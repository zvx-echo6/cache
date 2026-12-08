import 'dart:io';

import 'package:cache/platform/connection_keep.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_rig.dart';

void main() {
  group('connectionKeepWanted', () {
    bool wanted({bool android = true, bool reticulum = true, bool running = true, int linked = 1}) =>
        connectionKeepWanted(android: android, reticulum: reticulum, sharingRunning: running, linkedDevices: linked);

    test('on while sharing runs with a linked device', () {
      expect(wanted(), isTrue);
      expect(wanted(linked: 3), isTrue);
    });

    test('off when sharing is off or not running', () {
      expect(wanted(running: false), isFalse);
    });

    test('off with no linked device', () {
      expect(wanted(linked: 0), isFalse);
    });

    test('off where there is no such service, or no Reticulum', () {
      expect(wanted(android: false), isFalse);
      expect(wanted(reticulum: false), isFalse);
    });
  });

  group('ConnectionKeep', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('co.cache/connection_keep');
    final sent = <String>[];
    Object? answer = true;

    setUp(() {
      sent.clear();
      answer = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        sent.add(call.method);
        return answer;
      });
    });
    tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    test('starts once, stops once, and says nothing for the same answer twice', () async {
      final k = ConnectionKeep();
      await k.apply(false);
      await k.apply(true);
      await k.apply(true);
      await k.apply(false);
      await k.apply(false);
      expect(sent, ['start', 'stop']);
    });

    test('a start Android refused is asked again at the next change', () async {
      final k = ConnectionKeep();
      answer = false;
      await k.apply(true);
      expect(k.on, isFalse);
      answer = true;
      await k.apply(true);
      expect(sent, ['start', 'start']);
      expect(k.on, isTrue);
    });
  });

  testWidgets('Cache going to the back does not stop Reticulum while sharing is on', (tester) async {
    final r = await SettingsRig.create(tester);
    final sharing = SharingState(
      policy: r.policy,
      supportDir: () async => r.dir,
      kinds: const [],
      log: (_) {},
      opener: (_) async => r.sync,
    );
    await tester.runAsync(sharing.setUp);
    expect(sharing.running, isTrue);
    r.sync.calls.clear();

    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));

    expect(sharing.running, isTrue, reason: 'the engine is still open in the back');
    expect(r.sync.closed, isFalse);
    expect(r.sync.calls, isNot(contains('close')));

    // Back in front: the engine is told to look at its links at once.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.runAsync(sharing.onFront);
    expect(r.sync.calls, contains('network_changed'));
    sharing.dispose();
    await r.dispose(tester);
  });

  test('the app starts the connection service from sharing, and the only back handlers do not touch sharing', () {
    // The wiring is in main.dart: sharing changes feed the service; leaving does not stop sharing.
    // (A source check kept to the two facts: the listener exists, and the hide handler names no sharing stop.)
    final src = readMain();
    expect(src, contains('sharing.addListener(_onSharingForConnection)'));
    final hide = src.substring(src.indexOf("logInfo('App: to the back')"), src.indexOf("logInfo('App: to the front')"));
    expect(hide, isNot(contains('sharing.')));
  });
}

String readMain() => File('lib/main.dart').readAsStringSync();
