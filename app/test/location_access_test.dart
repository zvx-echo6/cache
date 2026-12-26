// Asking for "Allow all the time": Android 11 and later (SDK 30+) drops a background permission that is asked together with the
// foreground ones, so it is asked alone, by MainActivity, on the co.cache/network_access channel. Native code is not tested here
// (it needs a phone); these tests use a fake channel.

import 'package:cache/settings/location_access.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('co.cache/network_access');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  /// A probe whose phone is at [now]; [native] answers "backgroundLocation" (and moves the phone to "always" when it says granted).
  ({GeolocatorAccessProbe probe, List<String> asked, List<String> combined}) rig({required bool android, required String? native}) {
    TestWidgetsFlutterBinding.ensureInitialized();
    var now = LocationPermission.whileInUse;
    final asked = <String>[], combined = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      asked.add(call.method);
      if (native == 'granted') now = LocationPermission.always;
      if (native == null) throw MissingPluginException();
      return native;
    });
    final probe = GeolocatorAccessProbe(
      channel: channel,
      android: android,
      check: () async => now,
      requestCombined: () async {
        combined.add('requestPermission');
        return now;
      },
    );
    return (probe: probe, asked: asked, combined: combined);
  }

  test('Android 11 and later: "all the time" is asked on its own through the activity, never with the combined request', () async {
    final r = rig(android: true, native: 'granted');
    expect(await r.probe.upgrade(), LocationAccess.always);
    expect(r.asked, ['backgroundLocation']);
    expect(r.combined, isEmpty);
  });

  test('Android 11 and later: a person who declines leaves it at "while using", and it is asked once', () async {
    final r = rig(android: true, native: 'denied');
    expect(await r.probe.upgrade(), LocationAccess.whileUsing);
    expect(r.asked, ['backgroundLocation']);
    expect(r.combined, isEmpty);
  });

  test('below Android 11 the activity says so and the old combined request is used', () async {
    final r = rig(android: true, native: 'unsupported');
    expect(await r.probe.upgrade(), LocationAccess.whileUsing);
    expect(r.asked, ['backgroundLocation']);
    expect(r.combined, ['requestPermission']);
  });

  test('an Android without the channel falls back to the old combined request', () async {
    final r = rig(android: true, native: null);
    await r.probe.upgrade();
    expect(r.combined, ['requestPermission']);
  });

  test('iPhone and others: the combined request, and the channel is not used', () async {
    final r = rig(android: false, native: 'granted');
    await r.probe.upgrade();
    expect(r.asked, isEmpty);
    expect(r.combined, ['requestPermission']);
  });

  test('nothing is asked unless "while using" is already given', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final asked = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      asked.add(call.method);
      return 'granted';
    });
    var combined = 0;
    final probe = GeolocatorAccessProbe(channel: channel, android: true, check: () async => LocationPermission.denied, requestCombined: () async {
      combined++;
      return LocationPermission.denied;
    });
    expect(await probe.upgrade(), LocationAccess.denied);
    expect(asked, isEmpty);
    expect(combined, 0);
  });
}
