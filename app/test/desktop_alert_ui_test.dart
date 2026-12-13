import 'package:cache/screens/settings/notifications_page.dart';
import 'package:cache/weather/desktop_alert_client.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_rig.dart';

class _AlertHost implements CoreTransport {
  bool enabled = false;
  final writes = <bool>[];
  List<dynamic>? acknowledged;

  @override
  Future<dynamic> call(String op, Map<String, dynamic> args) async {
    if (op == 'desktopAlerts.set') {
      enabled = args['enabled'] as bool;
      writes.add(enabled);
    }
    if (op == 'desktopAlerts.check') return enabled ? 2 : null;
    if (op == 'desktopAlerts.claim') {
      return {'token': 'batch', 'notices': [
        {'title': 'Fire warning', 'payload': '{"place":"here","address":"live:alerts/here/a"}'},
      ]};
    }
    if (op == 'desktopAlerts.ack') acknowledged = args['shown'] as List;
    return {'enabled': enabled, 'available': true};
  }

  @override
  Future<void> close() async {}
}

void main() {
  test('the foreground tab gets an alert with its original tap destination and confirms delivery', () async {
    final host = _AlertHost()..enabled = true;
    String? payload;
    final client = DesktopAlertClient(host, canNotifyInTab: () => true, notifyInTab: (notice) {
      payload = notice['payload'] as String;
      return true;
    });
    expect(await client.check(), 1);
    expect(payload, '{"place":"here","address":"live:alerts/here/a"}');
    expect(host.acknowledged, [0]);
  });

  test('only a desktop loopback address offers Linux notification delivery', () {
    for (final host in ['localhost', '127.0.0.1', '[::1]']) {
      expect(isDesktopAlertOrigin(Uri.parse('https://$host:8443')), isTrue);
    }
    for (final host in ['bluefin', '192.168.1.2', 'localhost.example']) {
      expect(isDesktopAlertOrigin(Uri.parse('https://$host')), isFalse);
    }
  });

  testWidgets('the local person opts in and a foreground weather check delegates delivery once', (tester) async {
    final host = _AlertHost();
    final rig = await SettingsRig.create(tester, desktopAlerts: DesktopAlertClient(host, origin: Uri.parse('https://localhost:8443')));
    await rig.show(tester, NotificationsPage(deps: rig.deps));
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('desktop-alerts'));
    final toggle = find.descendant(of: row, matching: find.byType(Switch));
    expect(tester.widget<Switch>(toggle).value, isFalse);
    expect(host.writes, isEmpty);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(toggle).value, isTrue);
    expect(await rig.weather.checkAlerts(), 2);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(host.writes, [true, false]);
    await rig.dispose(tester);
  });
}
