import 'dart:async';

import 'package:cache/groups/groups_background_location.dart';
import 'package:cache/settings/location_access.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';

import 'support/settings_rig.dart';

Position _pos(double lat) => Position(
      latitude: lat,
      longitude: -116.2,
      timestamp: DateTime(2026, 12, 9, 15),
      accuracy: 8,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<(GroupsBackgroundLocation, List<LocationSettings>, StreamController<Position>, Object?)> make({required FakeAccess access, required bool Function() wanted, bool android = true}) async {
    final made = <LocationSettings>[];
    final ctl = StreamController<Position>.broadcast();
    final b = GroupsBackgroundLocation(access: access, wanted: wanted, positions: (s) { made.add(s); return ctl.stream; }, android: android, ios: !android);
    return (b, made, ctl, null);
  }

  test('runs only while sharing is on and the phone gave all the time', () async {
    var on = false;
    final access = FakeAccess(LocationAccess.whileUsing);
    final (b, made, ctl, _) = await make(access: access, wanted: () => on);
    await b.apply();
    expect(b.running, isFalse);
    on = true;
    await b.apply();
    expect(b.running, isFalse, reason: 'while using is not enough');
    access.value = LocationAccess.always;
    await b.apply();
    expect(b.running, isTrue);
    expect(made, hasLength(1));
    on = false;
    await b.apply();
    expect(b.running, isFalse);
    await ctl.close();
  });

  test('Android group settings request a 100 m filter and consume provider timestamps', () async {
    final access = FakeAccess(LocationAccess.always);
    final (b, made, ctl, _) = await make(access: access, wanted: () => true);
    await b.apply();
    final s = made.single as AndroidSettings;
    expect(s.distanceFilter, 100);
    expect(s.intervalDuration, const Duration(seconds: 30));
    ctl.add(_pos(43.6));
    await Future<void>.delayed(Duration.zero);
    expect(b.fix?.lat, 43.6);
    expect(b.fix?.time, _pos(43.6).timestamp);
    b.dispose();
    await ctl.close();
  });

  test('iPhone: background updates with a 100 m distance filter and automatic pause', () async {
    final access = FakeAccess(LocationAccess.always);
    final (b, made, ctl, _) = await make(access: access, wanted: () => true, android: false);
    await b.apply();
    final s = made.single as AppleSettings;
    expect(s.distanceFilter, 100);
    expect(s.allowBackgroundLocationUpdates, isTrue);
    expect(s.pauseLocationUpdatesAutomatically, isTrue);
    b.dispose();
    await ctl.close();
  });
}
