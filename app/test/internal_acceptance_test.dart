import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/screens/settings/internal_acceptance_page.dart';
import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'browse/fakes.dart' show testPolicy;
import 'support/sync_fake.dart';

Map<String, dynamic> action(
  String state, {
  bool active = false,
  int observed = 1000,
  int expires = 46000,
  int armedAt = 1000,
  int tx = 0,
  int rx = 0,
  int afterBytes = 0,
  int observedBytes = 0,
  bool activated = true,
}) {
  final hasArm = activated && state != 'waiting';
  final terminal = state != 'waiting' && state != 'armed';
  return {
    'actionId': 17,
    'targetAlias': 7,
    'state': state,
    'remainingMs': terminal
        ? 0
        : ((hasArm ? expires : 60500) - observed).clamp(0, 60000),
    'clock': {'id': 7, 'unixAnchorMs': 100000, 'monotonicAnchorMs': 0},
    'requestedAtUnixMs': 100500,
    'requestedAtMonotonicMs': 500,
    'afterBytes': afterBytes,
    'observedBytes': observedBytes,
    'waitingExpiresAtMonotonicMs': 60500,
    'durationMs': 45000,
    'armedAtUnixMs': hasArm ? 100000 + armedAt : null,
    'armedAtMonotonicMs': hasArm ? armedAt : null,
    'expiresAtMonotonicMs': hasArm ? expires : null,
    'observedAtMonotonicMs': observed,
    'endedAtMonotonicMs': !terminal
        ? null
        : state == 'expired'
        ? (hasArm ? expires : 60500)
        : observed,
    'txDrops': tx,
    'rxDrops': rx,
  };
}

Map<String, dynamic> status({
  Map<String, dynamic>? active,
  Map<String, dynamic>? receipt,
}) {
  final result = <String, dynamic>{
    'schemaVersion': 1,
    'enabled': true,
    'ok': true,
    'targets': [
      {'alias': 7, 'kind': 'bluetooth'},
    ],
    'active': active,
  };
  if (receipt != null) result['receipt'] = receipt;
  return result;
}

Map<String, dynamic> reject(String code) => {
  'schemaVersion': 1,
  'enabled': code != 'not_compiled',
  'ok': false,
  'code': code,
};
Map<String, dynamic> clone(Map<String, dynamic> value) =>
    jsonDecode(jsonEncode(value)) as Map<String, dynamic>;

class Driver {
  final calls = <Map<String, Object?>>[];
  Future<Map<String, dynamic>> Function(Map<String, Object?>)? handler;
  Future<Map<String, dynamic>> call(Map<String, Object?> args) async {
    calls.add(Map.of(args));
    return handler == null ? status() : handler!(args);
  }
}

class FaultSync extends FakeSync {
  FaultSync(this.driver);
  final Driver driver;
  Map<String, dynamic>? transfer;
  @override
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, Object?> args = const {},
  ]) async {
    if (method == 'internal_fault') return driver.call(args);
    final result = await super.call(method, args);
    if (method == 'status') result['transfer'] = transfer;
    return result;
  }
}

Future<void> show(WidgetTester tester, Driver driver) async {
  tester.view.physicalSize = const Size(1170, 6000);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: InternalAcceptancePage(key: UniqueKey(), call: driver.call),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> selectTarget(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('acceptance-target')));
  await tester.pumpAndSettle();
  await tester.tap(find.text('#7 · Bluetooth').last);
  await tester.pumpAndSettle();
}

bool armEnabled(WidgetTester tester) =>
    tester
        .widget<FilledButton>(find.byKey(const ValueKey('acceptance-arm')))
        .onPressed !=
    null;

void main() {
  test('closed native reply preserves actual arm clocks and byte counters', () {
    final reply = InternalFaultReply.parse(
      status(active: action('armed', active: true, tx: 8, rx: 13)),
    );
    expect(reply.ready, isTrue);
    expect(reply.targets.single, (alias: 7, kind: 'bluetooth'));
    expect(reply.active!.clockId, 7);
    expect(reply.active!.unixAnchorMs, 100000);
    expect(reply.active!.armedUnixMs, 101000);
    expect(reply.active!.armedMonoMs, 1000);
    expect(reply.active!.expiresMonoMs, 46000);
    expect(reply.active!.txDrops, 8);
    expect(reply.active!.rxDrops, 13);
  });
  test(
    'all finite native refusals remain disabled; unknown prose is rejected',
    () {
      for (final code in [
        'not_compiled',
        'invalid_action',
        'invalid_target',
        'invalid_duration',
        'stale_action',
        'capacity',
      ]) {
        final reply = InternalFaultReply.parse(reject(code));
        expect(reply.code, code);
        expect(reply.ready, isFalse);
      }
      expect(
        () => InternalFaultReply.parse(reject('PRIVATE_ERROR_TEXT')),
        throwsFormatException,
      );
    },
  );
  test('mode schema private fields and invalid aliases fail closed', () {
    for (final value in [0, -1, 1.5, 9007199254740992, 'PRIVATE_PEER']) {
      final reply = clone(status());
      (reply['targets'] as List).single['alias'] = value;
      expect(() => InternalFaultReply.parse(reply), throwsFormatException);
    }
    expect(
      () => InternalFaultReply.parse(status()..['schemaVersion'] = 2),
      throwsFormatException,
    );
    expect(
      () => InternalFaultReply.parse(status()..['enabled'] = false),
      throwsFormatException,
    );
    expect(
      () =>
          InternalFaultReply.parse(status()..['peerIdentity'] = 'PRIVATE_KEY'),
      throwsFormatException,
    );
    final unknownKind = clone(status());
    (unknownKind['targets'] as List).single['kind'] = 'PRIVATE_ADDRESS';
    expect(() => InternalFaultReply.parse(unknownKind), throwsFormatException);
    final duplicate = clone(status());
    (duplicate['targets'] as List).add({'alias': 7, 'kind': 'bluetooth'});
    expect(() => InternalFaultReply.parse(duplicate), throwsFormatException);
    final tooMany = clone(status())
      ..['targets'] = [
        for (var i = 1; i <= 17; i++) {'alias': i, 'kind': 'bluetooth'},
      ];
    expect(() => InternalFaultReply.parse(tooMany), throwsFormatException);
  });
  test(
    'expiry and retirement are native receipts, never a restarted local clock',
    () {
      for (final state in ['expired', 'released', 'target_retired']) {
        final receipt = InternalFaultReply.parse(
          status(receipt: action(state, observed: 47000, tx: 9)),
        ).receipt!;
        expect(receipt.armedMonoMs, 1000);
        expect(receipt.expiresMonoMs, 46000);
        expect(receipt.endedMonoMs, state == 'expired' ? 46000 : 47000);
        expect(receipt.txDrops, 9);
      }
      expect(
        () => InternalFaultReply.parse(
          status(active: action('armed', active: true, expires: 62000)),
        ),
        throwsFormatException,
      );
      final badClock = clone(action('armed', active: true));
      (badClock['clock'] as Map)['monotonicAnchorMs'] = 0.0;
      expect(
        () => InternalFaultReply.parse(status(active: badClock)),
        throwsFormatException,
      );
    },
  );

  test('waiting is not activation and keeps the requested native deadline', () {
    final waiting = InternalFaultReply.parse(
      status(
        active: action(
          'waiting',
          active: true,
          observed: 700,
          afterBytes: 65536,
          observedBytes: 32768,
        ),
      ),
    ).active!;
    expect(waiting.armedMonoMs, isNull);
    expect(waiting.expiresMonoMs, isNull);
    expect(waiting.requestedMonoMs, 500);
    expect(waiting.waitingExpiresMonoMs, 60500);
    expect(waiting.observedBytes, 32768);
    final expired = InternalFaultReply.parse(
      status(
        receipt: action(
          'expired',
          observed: 61000,
          activated: false,
          afterBytes: 65536,
          observedBytes: 32768,
        ),
      ),
    ).receipt!;
    expect(expired.armedMonoMs, isNull);
    expect(expired.expiresMonoMs, isNull);
    expect(expired.endedMonoMs, 60500);
    expect(expired.remainingMs, 0);
    expect(
      () => InternalFaultReply.parse(
        status(
          active: action(
            'waiting',
            active: true,
            observed: 700,
            afterBytes: 65536,
            tx: 1,
          ),
        ),
      ),
      throwsFormatException,
    );
    expect(
      () => InternalFaultReply.parse(
        status(
          active: action(
            'armed',
            active: true,
            afterBytes: 65536,
            observedBytes: 1,
          ),
        ),
      ),
      throwsFormatException,
    );

    for (final bytes in [-1, 67108865, 1.5]) {
      final invalid = action(
        'waiting',
        active: true,
        observed: 700,
        afterBytes: 65536,
      );
      invalid['afterBytes'] = bytes;
      expect(
        () => InternalFaultReply.parse(status(active: invalid)),
        throwsFormatException,
      );
    }
  });

  testWidgets(
    'compile flag gates real Sharing link and never acquires another engine',
    (tester) async {
      tester.view.physicalSize = const Size(1170, 6000);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('acceptance-ui'),
      ))!;
      final driver = Driver();
      final sync = FaultSync(driver)
        ..peers.add({
          'id': 'p1',
          'name': 'PRIVATE_PEER',
          'last_seen': DateTime.now().millisecondsSinceEpoch,
          'live': true,
          'via': 'bluetooth',
          'connection_state': 'connected',
          'error': 'old work error',
        });
      var opens = 0;
      final sharing = SharingState(
        policy: testPolicy(wifi: true),
        supportDir: () async => dir,
        kinds: const [],
        opener: (_) async {
          opens++;
          return sync;
        },
      );
      try {
        await tester.runAsync(sharing.setUp);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(CacheThemeId.light),
            home: SharingPage(sharing: sharing),
          ),
        );
        await tester.pumpAndSettle();
        final link = find.byKey(
          const ValueKey('internal-connection-acceptance'),
        );
        if (!internalAcceptanceEnabled) {
          expect(link, findsNothing);
          expect(driver.calls, isEmpty);
        } else {
          expect(link, findsOneWidget);
          await tester.ensureVisible(link);
          await tester.tap(link);
          await tester.pumpAndSettle();
          expect(driver.calls, [
            {'action': 'status'},
          ]);
          expect(find.text('Sharing last reports: Bluetooth'), findsOneWidget);
          expect(find.textContaining('PRIVATE_PEER'), findsNothing);
          sync.transfer = {
            'done': 65536,
            'size': 1048576,
            'share': 'models',
            'path': 'PRIVATE_PATH',
            'from': ['PRIVATE_PEER'],
          };
          sync.peers.single['connection_state'] = 'checking';
          sync.peers.single['via'] = null;
          await tester.runAsync(sharing.refresh);
          await tester.pump();
          expect(find.text('Sharing last reports: Checking'), findsOneWidget);
          expect(find.textContaining('PRIVATE_PATH'), findsNothing);
          expect(find.textContaining('PRIVATE_PEER'), findsNothing);
          expect(
            find.text(
              'App-reported transfer bytes: 65536 / 1048576 (not verified completion)',
            ),
            findsOneWidget,
          );
          expect(
            driver.calls,
            hasLength(1),
            reason: 'Sharing poll updates do not resubmit native faults',
          );
        }
        expect(opens, 1);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        sharing.dispose();
        await tester.runAsync(() => dir.delete(recursive: true));
      }
    },
  );

  if (!internalAcceptanceEnabled) {
    testWidgets('OFF direct page has no controls and makes zero native calls', (
      tester,
    ) async {
      final driver = Driver();
      await show(tester, driver);
      expect(find.byKey(const ValueKey('acceptance-arm')), findsNothing);
      expect(driver.calls, isEmpty);
    });
  } else {
    testWidgets(
      'explicit target arm and release preserve native receipt provenance',
      (tester) async {
        final driver = Driver();
        driver.handler = (args) async => switch (args['action']) {
          'arm' => status(
            active: action('armed', active: true),
            receipt: action('armed'),
          ),
          'release' => status(
            receipt: action('released', observed: 2000, tx: 9, rx: 11),
          ),
          _ => status(),
        };
        await show(tester, driver);
        expect(armEnabled(tester), isFalse);
        await selectTarget(tester);
        expect(armEnabled(tester), isTrue);
        await tester.tap(find.byKey(const ValueKey('acceptance-arm')));
        await tester.pumpAndSettle();
        expect(driver.calls.last, {
          'action': 'arm',
          'targetAlias': 7,
          'durationMs': 45000,
          'afterBytes': 0,
        });
        expect(find.textContaining('Receipt: armed'), findsOneWidget);
        expect(
          find.textContaining('Armed unix ms 101000 · armed monotonic ms 1000'),
          findsOneWidget,
        );
        expect(armEnabled(tester), isFalse);
        await tester.tap(find.byKey(const ValueKey('acceptance-release')));
        await tester.pumpAndSettle();
        expect(driver.calls.last, {'action': 'release', 'actionId': 17});
        expect(find.textContaining('Receipt: released'), findsOneWidget);
        expect(
          find.text('TX bytes dropped: 9 · RX bytes dropped: 11'),
          findsOneWidget,
        );
        expect(
          find.textContaining('Expires monotonic ms 46000'),
          findsOneWidget,
        );
      },
    );
    testWidgets(
      'ciphertext gate waits and records actual activation without restarting request clock',
      (tester) async {
        final driver = Driver();
        var armed = false, polls = 0;
        driver.handler = (args) async {
          if (args['action'] == 'arm') {
            armed = true;
            return status(
              active: action(
                'waiting',
                active: true,
                observed: 700,
                afterBytes: 65536,
              ),
              receipt: action('waiting', observed: 700, afterBytes: 65536),
            );
          }
          if (!armed) return status();
          if (++polls == 1) {
            return status(
              active: action(
                'waiting',
                active: true,
                observed: 800,
                afterBytes: 65536,
                observedBytes: 32768,
              ),
            );
          }
          return status(
            active: action(
              'armed',
              active: true,
              observed: 1300,
              armedAt: 1200,
              expires: 46200,
              afterBytes: 65536,
              observedBytes: 65536,
              tx: 40,
              rx: 5,
            ),
          );
        };
        await show(tester, driver);
        await selectTarget(tester);
        await tester.tap(find.byKey(const ValueKey('acceptance-after-bytes')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('64 KiB accepted ciphertext').last);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('acceptance-arm')));
        await tester.pumpAndSettle();
        expect(driver.calls.last, {
          'action': 'arm',
          'targetAlias': 7,
          'durationMs': 45000,
          'afterBytes': 65536,
        });
        expect(find.textContaining('Receipt: waiting'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('acceptance-arm-clock')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('acceptance-no-loss')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const ValueKey('acceptance-refresh')));
        await tester.pumpAndSettle();
        expect(
          find.text('Accepted ciphertext since request: 32768 / 65536 bytes'),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('acceptance-arm-clock')),
          findsNothing,
        );
        await tester.tap(find.byKey(const ValueKey('acceptance-refresh')));
        await tester.pumpAndSettle();
        expect(find.textContaining('Receipt: armed'), findsOneWidget);
        expect(
          find.text('Requested native unix ms: 100500 · monotonic ms: 500'),
          findsOneWidget,
        );
        expect(
          find.text('Armed unix ms 101200 · armed monotonic ms 1200'),
          findsOneWidget,
        );
        expect(find.text('Expires monotonic ms 46200'), findsOneWidget);
        expect(
          find.text('TX bytes dropped: 40 · RX bytes dropped: 5'),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('acceptance-no-loss')), findsNothing);
      },
    );
    testWidgets('unactivated gate expiry never becomes a loss receipt', (
      tester,
    ) async {
      final driver = Driver();
      var waiting = false;
      driver.handler = (args) async {
        if (args['action'] == 'arm') {
          waiting = true;
          return status(
            active: action(
              'waiting',
              active: true,
              observed: 700,
              afterBytes: 65536,
            ),
            receipt: action('waiting', observed: 700, afterBytes: 65536),
          );
        }
        return waiting
            ? status(
                receipt: action(
                  'expired',
                  observed: 61000,
                  activated: false,
                  afterBytes: 65536,
                  observedBytes: 100,
                ),
              )
            : status();
      };
      await show(tester, driver);
      await selectTarget(tester);
      await tester.tap(find.byKey(const ValueKey('acceptance-after-bytes')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('64 KiB accepted ciphertext').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('acceptance-arm')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('acceptance-refresh')));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Waiting gate expired without activation: no loss confirmed.',
        ),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('acceptance-arm-clock')), findsNothing);
    });
    testWidgets(
      'mode mismatch unknown schema and every refusal disable actions',
      (tester) async {
        for (final raw in [
          reject('not_compiled'),
          for (final code in [
            'invalid_action',
            'invalid_target',
            'invalid_duration',
            'stale_action',
            'capacity',
          ])
            reject(code),
          status()..['schemaVersion'] = 2,
        ]) {
          final driver = Driver()..handler = (_) async => raw;
          await show(tester, driver);
          expect(armEnabled(tester), isFalse);
          expect(driver.calls, [
            {'action': 'status'},
          ]);
        }
      },
    );
    testWidgets(
      'expiry requires refreshed native status and never renews first arm clock',
      (tester) async {
        final driver = Driver();
        var armed = false;
        driver.handler = (args) async {
          if (args['action'] == 'arm') {
            armed = true;
            return status(
              active: action('armed', active: true),
              receipt: action('armed'),
            );
          }
          return armed
              ? status(receipt: action('expired', observed: 47000, tx: 22))
              : status();
        };
        await show(tester, driver);
        await selectTarget(tester);
        await tester.tap(find.byKey(const ValueKey('acceptance-arm')));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 60));
        expect(find.textContaining('Receipt: armed'), findsOneWidget);
        expect(driver.calls, hasLength(2));
        await tester.tap(find.byKey(const ValueKey('acceptance-refresh')));
        await tester.pumpAndSettle();
        expect(find.textContaining('Receipt: expired'), findsOneWidget);
        expect(
          find.textContaining('Expires monotonic ms 46000'),
          findsOneWidget,
        );
        expect(find.textContaining('TX bytes dropped: 22'), findsOneWidget);
      },
    );
    testWidgets('clock restart or counter rollback disables actions', (
      tester,
    ) async {
      for (final changeClock in [true, false]) {
        final driver = Driver();
        var calls = 0;
        driver.handler = (_) async {
          calls++;
          return status(
            active: action(
              'armed',
              active: true,
              expires: calls == 1 || !changeClock ? 46000 : 47000,
              armedAt: calls == 1 || !changeClock ? 1000 : 2000,
              observed: 2000,
              tx: calls == 1 ? 10 : 0,
            ),
          );
        };
        await show(tester, driver);
        await tester.tap(find.byKey(const ValueKey('acceptance-refresh')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('acceptance-error')), findsOneWidget);
        expect(armEnabled(tester), isFalse);
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(const ValueKey('acceptance-release')),
              )
              .onPressed,
          isNull,
        );
      }
    });
    testWidgets(
      'missing terminal receipt cannot prove expiry or permit rearming',
      (tester) async {
        final driver = Driver();
        var calls = 0;
        driver.handler = (_) async => ++calls == 1
            ? status(active: action('armed', active: true))
            : status();
        await show(tester, driver);
        await tester.tap(find.byKey(const ValueKey('acceptance-refresh')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('acceptance-error')), findsOneWidget);
        expect(armEnabled(tester), isFalse);
        expect(find.textContaining('Receipt: expired'), findsNothing);
      },
    );
    testWidgets(
      'pending capability cannot arm; errors never expose unrestricted text',
      (tester) async {
        final gate = Completer<Map<String, dynamic>>();
        final driver = Driver()..handler = (_) => gate.future;
        await show(tester, driver);
        expect(armEnabled(tester), isFalse);
        expect(driver.calls, hasLength(1));
        gate.completeError(StateError('PRIVATE_KEY_PAYLOAD'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('acceptance-error')), findsOneWidget);
        expect(find.textContaining('PRIVATE_KEY_PAYLOAD'), findsNothing);
        expect(armEnabled(tester), isFalse);
        expect(driver.calls, hasLength(1));
      },
    );
  }
}
