import 'dart:async';

import 'package:cache/groups/groups_background_location.dart';
import 'package:cache/settings/location_access.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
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

class _Retry implements Timer {
  _Retry(this.delay, this.run);

  final Duration delay;
  final void Function() run;
  bool _active = true;
  int _tick = 0;

  void fire() {
    if (!_active) return;
    _active = false;
    _tick = 1;
    run();
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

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

  test('iPhone keeps the background session active while stationary', () async {
    final access = FakeAccess(LocationAccess.always);
    final (b, made, ctl, _) = await make(access: access, wanted: () => true, android: false);
    await b.apply();
    final s = made.single as AppleSettings;
    expect(s.distanceFilter, 100);
    expect(s.allowBackgroundLocationUpdates, isTrue);
    expect(s.pauseLocationUpdatesAutomatically, isFalse);
    b.dispose();
    await ctl.close();
  });

  test('an error and a closed stream are both replaced', () async {
    final streams = <StreamController<Position>>[];
    final retries = <_Retry>[];
    final b = GroupsBackgroundLocation(
      access: FakeAccess(LocationAccess.always),
      wanted: () => true,
      positions: (_) {
        final stream = StreamController<Position>();
        streams.add(stream);
        return stream.stream;
      },
      retryTimer: (delay, run) {
        final retry = _Retry(delay, run);
        retries.add(retry);
        return retry;
      },
      android: true,
      ios: false,
    );
    await b.apply();
    streams.single.add(_pos(43.6));
    await _settle();
    expect(b.fix, isNotNull);
    streams.single.addError(StateError('phone location off'));
    await _settle();
    expect(b.running, isFalse);
    expect(b.fix, isNull);
    expect(streams, hasLength(1));
    expect(retries.single.delay, const Duration(seconds: 1));
    retries.single.fire();
    await _settle();
    expect(streams, hasLength(2));

    unawaited(streams.last.close());
    await _settle();
    expect(b.running, isFalse);
    expect(retries.last.delay, const Duration(seconds: 2));
    retries.last.fire();
    await _settle();
    expect(streams, hasLength(3));
    streams.last.add(_pos(43.7));
    await _settle();
    expect(b.fix?.lat, 43.7);
    b.dispose();
    for (final stream in streams) {
      await stream.close();
    }
  });

  test('a pending retry rechecks permission and is cancelled on detach', () async {
    final permission = FakeAccess(LocationAccess.always);
    final streams = <StreamController<Position>>[];
    late _Retry retry;
    final b = GroupsBackgroundLocation(
      access: permission,
      wanted: () => true,
      positions: (_) {
        streams.add(StreamController<Position>());
        return streams.last.stream;
      },
      retryTimer: (delay, run) => retry = _Retry(delay, run),
      android: false,
      ios: true,
    );
    await b.apply();
    streams.single.addError(StateError('stream failed'));
    await _settle();
    permission.value = LocationAccess.whileUsing;
    retry.fire();
    await _settle();
    expect(streams, hasLength(1));
    permission.value = LocationAccess.always;
    await b.apply();
    expect(streams, hasLength(2));
    streams.last.addError(StateError('stream failed again'));
    await _settle();
    b.detach();
    expect(retry.isActive, isFalse);
    retry.fire();
    await _settle();
    expect(streams, hasLength(2));
    b.dispose();
    for (final stream in streams) {
      await stream.close();
    }
  });

  test('an Android background start refusal waits for Cache to resume', () async {
    final streams = <StreamController<Position>>[];
    final retries = <_Retry>[];
    final b = GroupsBackgroundLocation(
      access: FakeAccess(LocationAccess.always),
      wanted: () => true,
      positions: (_) {
        streams.add(StreamController<Position>());
        return streams.last.stream;
      },
      retryTimer: (delay, run) {
        final retry = _Retry(delay, run);
        retries.add(retry);
        return retry;
      },
      android: true,
      ios: false,
    );
    await b.apply();
    streams.single.addError(PlatformException(code: 'group_location_resume_needed'));
    await _settle();
    expect(b.running, isFalse);
    expect(retries, isEmpty);
    await b.apply();
    b.didChangeAppLifecycleState(AppLifecycleState.paused);
    await _settle();
    expect(streams, hasLength(1));

    b.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await _settle();
    expect(streams, hasLength(2));
    streams.last.add(_pos(43.6));
    await _settle();
    expect(b.fix?.lat, 43.6);
    b.dispose();
    for (final stream in streams) {
      await stream.close();
    }
  });
}
