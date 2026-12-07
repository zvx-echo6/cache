import 'package:cache/settings/data_policy.dart';
import 'package:connectivity_plus/connectivity_plus.dart' show ConnectivityResult;
import 'package:cache/sharing/sharing_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Reticulum IP is allowed on every connection but none, mobile data included', () {
    expect(reticulumNetworkAllowed(ConnectionKind.wifi), isTrue);
    expect(reticulumNetworkAllowed(ConnectionKind.mobile), isTrue);
    expect(reticulumNetworkAllowed(ConnectionKind.other), isTrue);
    expect(reticulumNetworkAllowed(ConnectionKind.none), isFalse);
  });

  test('the metered policy is set on mobile data with Mobile data downloads off, and never on Wi-Fi, Ethernet or other', () {
    // Ethernet is read as wifi by the connection probe (ConnectivityProbe.kindOf).
    for (final downloads in [false, true]) {
      expect(reticulumMetered(ConnectionKind.wifi, downloads), isFalse);
      expect(reticulumMetered(ConnectionKind.other, downloads), isFalse);
      expect(reticulumMetered(ConnectionKind.none, downloads), isFalse);
    }
    expect(reticulumMetered(ConnectionKind.mobile, false), isTrue);
    expect(reticulumMetered(ConnectionKind.mobile, true), isFalse, reason: 'with the setting on, everything goes');
    expect(ConnectivityProbe.kindOf([ConnectivityResult.ethernet]), ConnectionKind.wifi);
  });
}
