import 'package:cache/settings/data_policy.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Reticulum IP is allowed on every connection but none, mobile data included', () {
    expect(reticulumNetworkAllowed(ConnectionKind.wifi), isTrue);
    expect(reticulumNetworkAllowed(ConnectionKind.mobile), isTrue);
    expect(reticulumNetworkAllowed(ConnectionKind.other), isTrue);
    expect(reticulumNetworkAllowed(ConnectionKind.none), isFalse);
  });
}
