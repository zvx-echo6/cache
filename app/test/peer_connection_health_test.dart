import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/sharing/sharing_state.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/screens/settings/widgets.dart' show Tone;
import 'package:flutter_test/flutter_test.dart';

import 'browse/fakes.dart' show testPolicy;
import 'support/sync_fake.dart';

// Each status response is a snapshot: changing the fake cannot mutate already-read UI state.
class SnapshotStatusSync extends FakeSync {
  int statusReads = 0;

  @override
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, Object?> args = const {},
  ]) async {
    final result = await super.call(method, args);
    if (method != 'status') return result;
    statusReads++;
    return jsonDecode(jsonEncode(result)) as Map<String, dynamic>;
  }
}

Map<String, dynamic> peer(String state) => {
  'connection_state': state,
  'via': 'bluetooth',
  'last_seen': DateTime.now().millisecondsSinceEpoch,
  'live': true,
  'error': 'an outbound sync task failed',
};

void main() {
  test('authenticated working fallback wins over a sync-work error', () {
    final status = peerStatus(peer('connected'));
    expect(status.first.text, 'Bluetooth');
    expect(status.first.tone, Tone.ok);
  });

  test('unresolved routes reconnect without declaring peer failure', () {
    final status = peerStatus(peer('checking'));
    expect(status.first.text, 'Reconnecting…');
    expect(status.first.tone, isNot(Tone.warn));
    expect(
      status.map((part) => part.text).join(),
      isNot(contains('Not reachable')),
    );
  });

  test(
    'aggregate unreachable state declares failure even without sync error',
    () {
      final p = peer('unreachable')..['error'] = null;
      expect(peerStatus(p).first.text, 'Not reachable');
      expect(peerStatus(p).first.tone, Tone.warn);
    },
  );

  test('idle is past contact, not a connection failure or a live route', () {
    final text = peerStatus(peer('idle')).map((part) => part.text).join();
    expect(text, endsWith('via Bluetooth'));
    expect(text, isNot(contains('Not reachable')));
  });

  test('idle unknown attachment omits historical carrier and preserves legacy behavior', () {
    final p = peer('idle')..['via'] = null;
    final text = peerStatus(p).single.text;
    expect(text, startsWith('Last seen '));
    expect(text, isNot(contains('via')));
    expect(text, isNot(contains('direct')));
    p.remove('connection_state');
    p['live'] = false;
    p['error'] = null;
    expect(peerStatus(p).single.text, endsWith('via direct'));
  });

  test('idle known relay retains its actual carrier and host', () {
    final p = peer('idle')..['via'] = 'entry:gateway';
    expect(peerStatus(p, entryHost: (id) => id == 'gateway' ? 'relay.example.net' : null).single.text,
        endsWith('via relay relay.example.net'));
  });

  test('candidate failure keeps healthy carrier until authoritative promotion on any route kind', () {
    const labels = <String, String>{
      'bluetooth': 'Bluetooth', 'wifi': 'Same Wi-Fi', 'direct': 'Connected directly',
      'relay': 'Connected through a relay', 'entry:gateway': 'Relay through relay.example.net',
    };
    const transitions = [('bluetooth', 'wifi'), ('wifi', 'entry:gateway'),
      ('entry:gateway', 'relay'), ('relay', 'direct'), ('direct', 'bluetooth')];
    for (final (oldVia, promotedVia) in transitions) {
      final p = peer('connected')..['via'] = oldVia;
      String? host(String id) => id == 'gateway' ? 'relay.example.net' : null;
      expect(peerStatus(p, entryHost: host).first.text, labels[oldVia]);
      p['error'] = 'a candidate attempt failed';
      expect(peerStatus(p, entryHost: host).first.text, labels[oldVia]);
      expect(peerStatus(p, entryHost: host).first.tone, Tone.ok);
      // The backend alone publishes this snapshot after an authenticated route success.
      p['via'] = promotedVia;
      p['last_seen'] = (p['last_seen'] as int) + 1;
      expect(peerStatus(p, entryHost: host).first.text, labels[promotedVia]);
      expect(peerStatus(p, entryHost: host).first.tone, Tone.ok);
    }
  });

  test('unknown health is unresolved rather than fabricated connectivity', () {
    final p = peer('future_state')..['error'] = null;
    expect(peerStatus(p).first.text, 'Reconnecting…');
  });

  test(
    'contradictory or missing authenticated contact is not shown connected',
    () {
      expect(
        peerStatus(peer('connected')..['live'] = false).first.text,
        'Checking connection…',
      );
      expect(
        peerStatus(peer('connected')..['last_seen'] = null).first.text,
        'Checking connection…',
      );
    },
  );

  test('unknown attachment does not become a fabricated direct route', () {
    for (final via in [null, '', 'entry:', 'future_carrier']) {
      final p = peer('connected')..['via'] = via;
      expect(peerStatus(p).first.text, 'Connected');
    }
  });

  test('legacy cores retain their existing peer-error contract', () {
    final p = peer('connected')..remove('connection_state');
    expect(peerStatus(p).first.text, 'Not reachable');
    p['error'] = null;
    expect(peerStatus(p).first.text, 'Bluetooth');
  });

  testWidgets('existing two-second status poll refreshes visible route health', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1170, 6000);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final directory = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('peer-health-ui'),
    ))!;
    addTearDown(() => directory.deleteSync(recursive: true));
    final sync = SnapshotStatusSync()
      ..peers.add({
        'id': 'p1',
        'name': 'Desk',
        'linked': 1,
        ...peer('unreachable'),
      });
    final sharing = SharingState(
      policy: testPolicy(wifi: true),
      supportDir: () async => directory,
      kinds: const [],
      deviceName: 'Test phone',
      opener: (_) async => sync,
    );
    void Function(Timer)? phonePoll;
    Duration? requestedInterval;
    // Keep real filesystem setup in runAsync, but drive only its existing 2s poll
    // from the widget clock. No production timer or refresh behavior is replaced.
    final ticker = Timer.periodic(
      const Duration(seconds: 2),
      (timer) => phonePoll?.call(timer),
    );
    try {
      await tester.runAsync(
        () => runZoned(
          sharing.setUp,
          zoneSpecification: ZoneSpecification(
            createPeriodicTimer: (self, parent, zone, duration, callback) {
              if (duration != const Duration(seconds: 2)) {
                return parent.createPeriodicTimer(zone, duration, callback);
              }
              expect(phonePoll, isNull);
              requestedInterval = duration;
              phonePoll = (timer) => zone.runUnaryGuarded(callback, timer);
              return ticker;
            },
          ),
        ),
      );
      expect(requestedInterval, const Duration(seconds: 2));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.light),
          home: SharingPage(sharing: sharing),
        ),
      );
      await tester.pump();
      expect(find.textContaining('Not reachable'), findsOneWidget);
      final before = sync.statusReads;
      sync.peers.single['connection_state'] = 'connected';
      await tester.pump(const Duration(milliseconds: 1999));
      expect(sync.statusReads, before);
      expect(find.textContaining('Not reachable'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(sync.statusReads, before + 1);
      expect(find.textContaining('Not reachable'), findsNothing);
      expect(find.textContaining('Bluetooth'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      ticker.cancel();
      sharing.dispose();
    }
  });
}
