import 'package:cache/screens/settings/sharing_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Map<String, dynamic> peer() => {
    'via': 'bluetooth',
    'speed': 'medium',
    'live': true,
    'last_seen': DateTime.now().millisecondsSinceEpoch,
  };

  test('a known Bluetooth route is not described as Wi-Fi or direct IP', () {
    final p = peer();
    expect(peerRoute(p).kind, RouteKind.bluetooth);
    expect(peerStatus(p).first.text, 'Bluetooth');
  });

  test('a known slow relay keeps its connector label', () {
    final p = peer()..['via'] = 'relay'..['speed'] = 'slow';
    expect(peerRoute(p).kind, RouteKind.relay);
    expect(peerStatus(p).first.text, 'Connected through a relay');
  });

  test('a configured relay identifies its host in current and past states', () {
    final p = peer()..['via'] = 'entry:gateway'..['speed'] = 'slow';
    String? host(String id) => id == 'gateway' ? 'prns.cached.info' : null;
    expect(peerRoute(p, entryHost: host).kind, RouteKind.entry);
    expect(peerStatus(p, entryHost: host).first.text, 'Relay through prns.cached.info');
    p['live'] = false;
    expect(peerStatus(p, entryHost: host).single.text, endsWith('via relay prns.cached.info'));
  });

  test('a past Bluetooth connection is reported as past, with its actual carrier', () {
    final p = peer()..['live'] = false;
    expect(peerStatus(p).single.text, endsWith('via Bluetooth'));
  });

  test('slow Bluetooth keeps its carrier name rather than becoming an unknown slow route', () {
    final p = peer()..['speed'] = 'slow';
    expect(peerRoute(p).kind, RouteKind.bluetooth);
    expect(peerStatus(p).first.text, 'Bluetooth');
  });
}
