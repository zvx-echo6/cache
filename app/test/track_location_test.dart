import 'dart:async';

import 'package:cache/location/android_background_positions.dart';
import 'package:cache/location/position_owner.dart';
import 'package:cache/tracks/track_elevation.dart';
import 'package:cache/tracks/track_filter.dart';
import 'package:cache/tracks/track_model.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';

final start = DateTime.utc(2026, 12, 21);
Position fix(double lon, int seconds, {double accuracy = 5, double speed = 3}) => Position(
  latitude: 0, longitude: lon, timestamp: start.add(Duration(seconds: seconds)),
  accuracy: accuracy, altitude: 0, altitudeAccuracy: 4,
  speed: speed, speedAccuracy: 1, heading: 0, headingAccuracy: 0,
);

AndroidSettings demand(PositionUse use) => AndroidSettings(
  distanceFilter: switch (use) { PositionUse.groups => 100, PositionUse.screen => 25, PositionUse.recording => 5, _ => 0 },
  intervalDuration: Duration(seconds: switch (use) { PositionUse.groups => 30, PositionUse.recording => 3, _ => 1 }),
  foregroundNotificationConfig: use == PositionUse.screen ? null : ForegroundNotificationConfig(
    notificationTitle: use.name, notificationText: 'Open Cache',
    enableWakeLock: use == PositionUse.guidance, setOngoing: true,
  ),
);

Iterable<List<PositionUse>> permutations(List<PositionUse> values) sync* {
  if (values.isEmpty) yield [];
  for (final value in values) {
    for (final rest in permutations(values.where((v) => v != value).toList())) {
      yield [value, ...rest];
    }
  }
}

class _RetryTimer implements Timer {
  _RetryTimer(this.delay, this._callback);

  final Duration delay;
  final void Function() _callback;
  @override
  bool isActive = true;
  @override
  int tick = 0;

  @override
  void cancel() => isActive = false;

  void fire() {
    if (!isActive) return;
    cancel();
    tick++;
    _callback();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const uses = [PositionUse.groups, PositionUse.recording, PositionUse.guidance];
  final orders = permutations(uses).toList();

  test('all guidance, Groups and recorder transitions own one stream', () async {
    for (final on in orders) {
      for (final off in orders) {
        final settings = <AndroidSettings>[];
        var active = 0, high = 0;
        final owner = PositionOwner(source: (s) {
          settings.add(s as AndroidSettings);
          final wire = StreamController<Position>(
            onListen: () {
              active++;
              if (active > high) high = active;
            },
            onCancel: () async {
              await Future<void>.delayed(Duration.zero);
              active--;
            },
          );
          return wire.stream;
        });
        final subscriptions = <PositionUse, StreamSubscription<Position>>{};
        for (final use in on) {
          subscriptions[use] = owner.positions(use, demand(use)).listen((_) {});
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);
        }
        final running = settings.last;
        expect(running.distanceFilter, 0);
        expect(running.foregroundNotificationConfig!.notificationTitle, contains('Recording track'));
        expect(running.foregroundNotificationConfig!.notificationTitle, contains('Sharing location'));
        for (final use in off) {
          await subscriptions.remove(use)!.cancel();
        }
        expect(active, 0, reason: 'start $on and stop $off');
        expect(high, 1, reason: 'start $on and stop $off');
        await owner.close();
      }
    }
  });

  test('guidance and recording step down the Android request immediately while locked', () async {
    final streams = <StreamController<Position>>[];
    final applied = <AndroidSettings>[];
    final owner = PositionOwner(
      source: (settings) {
        applied.add(settings as AndroidSettings);
        final wire = StreamController<Position>();
        streams.add(wire);
        return wire.stream;
      },
      updateInPlace: (settings) async {
        applied.add(settings as AndroidSettings);
        return true;
      },
    );
    final received = <PositionUse, List<double>>{for (final use in uses) use: []};
    final subscribed = {
      for (final use in uses)
        use: owner.positions(use, demand(use)).listen((p) => received[use]!.add(p.longitude)),
    };
    await Future<void>.delayed(Duration.zero);
    expect(streams, hasLength(1));
    owner.setForeground(false);
    expect(applied.single.intervalDuration, const Duration(seconds: 1));
    expect(applied.single.toJson()['groupSharing'], isTrue);
    expect(applied.single.foregroundNotificationConfig!.enableWakeLock, isTrue);
    await subscribed[PositionUse.guidance]!.cancel();
    expect(applied.last.intervalDuration, const Duration(seconds: 3));
    expect(applied.last.foregroundNotificationConfig!.enableWakeLock, isFalse);
    expect(applied.last.foregroundNotificationConfig!.notificationTitle, contains('Recording track'));
    streams.single.add(fix(0, 0));
    streams.single.add(fix(.0001, 3));
    await Future<void>.delayed(Duration.zero);
    expect(received[PositionUse.guidance], isEmpty);
    expect(received[PositionUse.recording], [0, .0001]);
    expect(received[PositionUse.groups], [0]);
    await subscribed[PositionUse.recording]!.cancel();
    expect(applied.last.intervalDuration, const Duration(seconds: 30));
    expect(applied.last.distanceFilter, 100);
    expect(applied.last.foregroundNotificationConfig!.notificationTitle, 'groups');
    expect(streams, hasLength(1));
    await subscribed[PositionUse.groups]!.cancel();
    expect(streams.single.hasListener, isFalse);
    await owner.close();
  });

  test('Groups keeps the shared Apple request from automatically pausing during guidance', () async {
    final settings = <AppleSettings>[];
    final owner = PositionOwner(source: (s) {
      settings.add(s as AppleSettings);
      return StreamController<Position>().stream;
    });
    final guidance = owner.positions(PositionUse.guidance, AppleSettings(
      accuracy: LocationAccuracy.bestForNavigation,
      pauseLocationUpdatesAutomatically: true,
    )).listen((_) {});
    await Future<void>.delayed(Duration.zero);
    expect(settings.single.pauseLocationUpdatesAutomatically, isTrue);
    final groups = owner.positions(PositionUse.groups, AppleSettings(
      pauseLocationUpdatesAutomatically: false, allowBackgroundLocationUpdates: true,
    )).listen((_) {});
    await Future<void>.delayed(Duration.zero);
    expect(settings.last.pauseLocationUpdatesAutomatically, isFalse);
    expect(settings.last.accuracy, LocationAccuracy.bestForNavigation);
    await groups.cancel();
    await guidance.cancel();
    await owner.close();
  });

  test('the Android request uses the shortest interval and preserves per-point height selection', () async {
    final settings = <AndroidSettings>[];
    final owner = PositionOwner(source: (s) {
      settings.add(s as AndroidSettings);
      return StreamController<Position>().stream;
    });
    final groups = owner.positions(PositionUse.groups, demand(PositionUse.groups)).listen((_) {});
    final screen = owner.positions(PositionUse.screen, const LocationSettings(distanceFilter: 25)).listen((_) {});
    await Future<void>.delayed(Duration.zero);
    expect(settings.single.intervalDuration, const Duration(seconds: 5));
    expect(settings.single.distanceFilter, 25);
    final recording = owner.positions(PositionUse.recording, AndroidSettings(
      intervalDuration: const Duration(seconds: 10), distanceFilter: 15, useMSLAltitude: true,
      foregroundNotificationConfig: demand(PositionUse.recording).foregroundNotificationConfig,
    )).listen((_) {});
    await Future<void>.delayed(Duration.zero);
    expect(settings.last.intervalDuration, const Duration(seconds: 5));
    expect(settings.last.useMSLAltitude, isTrue);
    await screen.cancel();
    expect(settings.last.intervalDuration, const Duration(seconds: 10));
    await recording.cancel();
    expect(settings.last.useMSLAltitude, isFalse);
    await groups.cancel();
    await owner.close();
  });

  test('iPhone keeps delivering recording fixes until the phone window returns', () async {
    final settings = <AppleSettings>[];
    final streams = <StreamController<Position>>[];
    final replacement = Completer<void>();
    final visible = ValueNotifier(true);
    final owner = PositionOwner(phoneVisible: visible, source: (s) {
      settings.add(s as AppleSettings);
      final stream = StreamController<Position>();
      streams.add(stream);
      if (streams.length == 2) replacement.complete();
      return stream.stream;
    });
    owner.attach();
    owner.setForeground(true);
    final fixes = <Position>[];
    final recording = owner.positions(PositionUse.recording, AppleSettings(
      accuracy: LocationAccuracy.high, distanceFilter: 15, allowBackgroundLocationUpdates: true,
    )).listen(fixes.add);
    final nav = owner.positions(PositionUse.guidance, AppleSettings(
      accuracy: LocationAccuracy.bestForNavigation, allowBackgroundLocationUpdates: true,
    )).listen((_) {});
    await Future<void>.delayed(Duration.zero);
    visible.value = false;
    owner.setForeground(false);
    await nav.cancel();
    expect(settings.single.accuracy, LocationAccuracy.bestForNavigation);
    streams.single.add(fix(.001, 3));
    await Future<void>.delayed(Duration.zero);
    expect(fixes.single.longitude, .001);
    owner.setForeground(true);
    await Future<void>.delayed(Duration.zero);
    expect(settings, hasLength(1), reason: 'the phone window is still hidden');
    visible.value = true;
    await replacement.future.timeout(const Duration(seconds: 2));
    expect(settings, hasLength(2));
    expect(streams.first.hasListener, isFalse);
    expect(settings.last.distanceFilter, 15);
    expect(settings.last.accuracy, LocationAccuracy.high);
    await recording.cancel();
    await owner.close();
    visible.dispose();
  });

  for (final (use, accuracy, filter) in [
    (PositionUse.groups, LocationAccuracy.high, 100),
    (PositionUse.recording, LocationAccuracy.bestForNavigation, 15),
    (PositionUse.recording, LocationAccuracy.reduced, 0),
  ]) {
    test('locked iPhone upgrades ${use.name} from ${accuracy.name}/$filter for CarPlay guidance', () async {
      final settings = <AppleSettings>[];
      final streams = <StreamController<Position>>[];
      final owner = PositionOwner(source: (s) {
        settings.add(s as AppleSettings);
        final stream = StreamController<Position>();
        streams.add(stream);
        return stream.stream;
      });
      final remaining = owner.positions(use, AppleSettings(
        accuracy: accuracy, distanceFilter: filter,
      )).listen((_) {});
      await Future<void>.delayed(Duration.zero);
      expect(settings.single.distanceFilter, filter);
      owner.setForeground(false);
      final fixes = <Position>[];
      final nav = owner.positions(PositionUse.guidance, AppleSettings(
        accuracy: LocationAccuracy.bestForNavigation,
      )).listen(fixes.add);
      await Future<void>.delayed(Duration.zero);
      expect(settings, hasLength(2));
      expect(settings.last.accuracy, LocationAccuracy.bestForNavigation);
      expect(settings.last.distanceFilter, 0);
      expect(streams.first.hasListener, isFalse);
      streams.last.add(fix(.001, 3));
      await Future<void>.delayed(Duration.zero);
      expect(fixes.single.longitude, .001);
      await nav.cancel();
      expect(settings, hasLength(2), reason: 'the weaker settings still wait for the phone');
      await remaining.cancel();
      await owner.close();
    });
  }

  test('upstream errors leave position demands live and a real end resubscribes', () async {
    final streams = <StreamController<Position>>[];
    final owner = PositionOwner(retryDelay: Duration.zero, source: (_) {
      final wire = StreamController<Position>();
      streams.add(wire);
      return wire.stream;
    });
    final errors = <Object>[];
    final fixes = <double>[];
    final subscription = owner.positions(PositionUse.guidance, demand(PositionUse.guidance)).listen(
      (p) => fixes.add(p.longitude), onError: errors.add,
    );
    await Future<void>.delayed(Duration.zero);
    streams.single.addError(StateError('temporarily unavailable'));
    streams.single.add(fix(0, 0));
    await Future<void>.delayed(Duration.zero);
    expect(errors, hasLength(1));
    expect(fixes, [0]);
    expect(streams, hasLength(1));
    await streams.single.close();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(streams, hasLength(2));
    streams.last.add(fix(.001, 3));
    await Future<void>.delayed(Duration.zero);
    expect(fixes, [0, .001]);
    await subscription.cancel();
    await owner.close();
  });

  test('Android location-off waits and a failed setup re-requests for guidance and Groups', () async {
    const channel = MethodChannel('co.cache/background_location_events');
    const codec = StandardMethodCodec();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final reattached = Completer<void>();
    var listens = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'listen' && ++listens == 2) reattached.complete();
      return null;
    });
    final owner = PositionOwner(
      retryDelay: const Duration(milliseconds: 10),
      source: const AndroidBackgroundPositions().positions,
    );
    final errors = <Object>[];
    final fixes = <double>[];
    final guidance = owner.positions(PositionUse.guidance, demand(PositionUse.guidance))
        .listen((p) => fixes.add(p.longitude), onError: errors.add);
    final groups = owner.positions(PositionUse.groups, demand(PositionUse.groups)).listen((_) {}, onError: errors.add);
    await Future<void>.delayed(Duration.zero);
    expect(listens, 1);

    await messenger.handlePlatformMessage(channel.name, codec.encodeErrorEnvelope(code: 'LOCATION_SERVICES_DISABLED'), (_) {});
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(listens, 1);
    expect(errors, hasLength(2));
    expect(errors, everyElement(isA<LocationServiceDisabledException>()));

    await messenger.handlePlatformMessage(channel.name, codec.encodeErrorEnvelope(code: 'PERMISSION_DENIED'), (_) {});
    await messenger.handlePlatformMessage(channel.name, null, (_) {});
    await reattached.future.timeout(const Duration(seconds: 2));
    expect(listens, 2);
    expect(errors, hasLength(4));
    expect(errors.whereType<PermissionDeniedException>(), hasLength(2));
    await messenger.handlePlatformMessage(channel.name, codec.encodeSuccessEnvelope({
      'latitude': 0.0, 'longitude': .005, 'timestamp': start.millisecondsSinceEpoch, 'accuracy': 5.0,
    }), (_) {});
    await Future<void>.delayed(Duration.zero);
    expect(fixes, [.005]);
    await guidance.cancel();
    await groups.cancel();
    await owner.close();
  });

  test('Android setup retries back off to one minute and reset on a fix', () async {
    final streams = <StreamController<Position>>[];
    final owner = PositionOwner(source: (_) {
      final stream = StreamController<Position>();
      streams.add(stream);
      return stream.stream;
    });
    final errors = <Object>[];
    final received = <Position>[];
    final timers = <_RetryTimer>[];
    await runZoned(() async {
      final guidance = owner.positions(PositionUse.guidance, demand(PositionUse.guidance))
          .listen(received.add, onError: errors.add);
      await Future<void>.delayed(Duration.zero);
      expect(streams, hasLength(1));

      for (final seconds in [1, 2, 4, 8, 16, 32, 60, 60]) {
        final attempts = streams.length;
        streams.last.addError(PermissionDeniedException('Location permission missing'));
        await streams.last.close();
        expect(errors, hasLength(attempts));
        expect(timers, hasLength(attempts));
        expect(timers.last.delay, Duration(seconds: seconds));
        expect(streams, hasLength(attempts));
        timers.last.fire();
        await Future<void>.delayed(Duration.zero);
        expect(streams, hasLength(attempts + 1));
      }

      streams.last.add(fix(.005, 0));
      await Future<void>.delayed(Duration.zero);
      expect(received.single.longitude, .005);
      await streams.last.close();
      expect(timers.last.delay, const Duration(seconds: 1));
      timers.last.fire();
      await Future<void>.delayed(Duration.zero);
      expect(streams, hasLength(10));

      await streams.last.close();
      expect(timers.last.isActive, isTrue);
      await guidance.cancel();
      expect(timers.last.isActive, isFalse);
      await owner.close();
    }, zoneSpecification: ZoneSpecification(createTimer: (_, parent, zone, delay, callback) {
      if (delay == Duration.zero) return parent.createTimer(zone, delay, callback);
      final timer = _RetryTimer(delay, () => zone.run(callback));
      timers.add(timer);
      return timer;
    }));
  });

  test('filter rejects cached fixes, stationary drift and isolated jumps, then breaks a dropout', () {
    final filter = TrackFixFilter(TrackSampling.balanced, start, appleHeights: true);
    List<RetainedFix> add(Position p, int seconds) =>
      filter.add(p, start.add(Duration(seconds: seconds)), Duration(seconds: seconds));
    expect(add(fix(0, -15), 0), isEmpty);
    expect(add(fix(0, 0), 0).single.point.elevation, 0);
    expect(add(fix(.00001, 3, speed: 0), 3), isEmpty);
    expect(add(fix(.00002, 6, speed: 0), 6), isEmpty);
    expect(add(fix(.0001, 9), 9).single.gap, isFalse);
    expect(add(fix(.1, 12), 12), isEmpty);
    expect(add(fix(.00015, 15, accuracy: 90), 15), isEmpty);
    expect(filter.weak, isTrue);
    expect(add(fix(.003, 45), 45), isEmpty);
    expect(add(fix(.0031, 48), 48).single.gap, isTrue);
    expect(filter.weak, isFalse);
  });

  for (final preset in [TrackSampling.balanced, TrackSampling.saver]) {
    test('${preset.name}: a stopped interval preserves the segment and average pace', () {
      final filter = TrackFixFilter(preset, start, appleHeights: true);
      List<RetainedFix> add(double lon, int seconds, {double speed = 1}) =>
        filter.add(fix(lon, seconds, speed: speed), start.add(Duration(seconds: seconds)), Duration(seconds: seconds));
      expect(add(0, 0).single.gap, isFalse);
      expect(add(.001, 12).single.gap, isFalse);
      filter.checkSilence(const Duration(minutes: 3), start.add(const Duration(minutes: 3)));
      expect(filter.weak, isFalse);
      expect(filter.movingLossAt(const Duration(minutes: 3)), isFalse);
      final next = add(.0012, 181);
      expect(next.single.gap, isFalse);
      expect(next.single.point.elapsed, const Duration(seconds: 181));
      expect(filter.weak, isFalse);
    });

    test('${preset.name}: intermittent steps during a rest are not GPS loss', () {
      final filter = TrackFixFilter(preset, start, appleHeights: true);
      filter.add(fix(0, 0, speed: 0), start, Duration.zero);
      var previous = start;
      for (var seconds = 10; seconds <= 120; seconds += 10) {
        final at = start.add(Duration(seconds: seconds));
        expect(filter.noteSteps(2, from: previous, at: at), isFalse);
        filter.checkSilence(Duration(seconds: seconds), at);
        expect(filter.weak, isFalse);
        previous = at;
      }
      final end = previous.add(const Duration(minutes: 3));
      expect(filter.noteSteps(40, from: previous, at: end), isFalse);
      filter.checkSilence(end.difference(start), end);
      expect(filter.weak, isFalse);
      expect(filter.movingLossAt(end.difference(start)), isFalse);
    });

    test('${preset.name}: walking cadence can identify a loss through GPS silence', () {
      final filter = TrackFixFilter(preset, start, appleHeights: true);
      filter.add(fix(0, 0, speed: 0), start, Duration.zero);
      final elapsed = filter.gapAfter;
      final at = start.add(elapsed);
      expect(filter.noteSteps(45, from: start, at: at), isTrue);
      filter.checkSilence(elapsed, at);
      expect(filter.weak, isTrue);
      expect(filter.movingLossAt(elapsed), isTrue);
    });
  }

  test('Saver rejoins a vehicle that travels one sampling interval after a long stop', () {
    final filter = TrackFixFilter(TrackSampling.saver, start, appleHeights: true);
    expect(filter.add(fix(0, 0, speed: 0), start, Duration.zero), hasLength(1));
    final at = start.add(const Duration(seconds: 75));
    expect(filter.add(fix(.0011, 75, speed: 16), at, const Duration(seconds: 75)).single.gap, isFalse);
  });

  test('recent measured motion can identify a loss with no step data', () {
    final filter = TrackFixFilter(TrackSampling.balanced, start, appleHeights: true);
    filter.add(fix(0, 0, speed: 0), start, Duration.zero);
    filter.add(fix(.001, 4, speed: 8, accuracy: 90), start.add(const Duration(seconds: 4)), const Duration(seconds: 4));
    filter.checkSilence(const Duration(seconds: 35), start.add(const Duration(seconds: 35)));
    expect(filter.movingLossAt(const Duration(seconds: 35)), isTrue);
  });

  test('elevation keeps negative and zero heights and splits a reference change', () async {
    TrackPoint point(double lon, double? h, String? source) => TrackPoint(
      latitude: 0, longitude: lon, elevation: h, heightSource: source, heightReference: 'msl',
    );
    final result = await trackElevationTotals([(reason: 'start', points: [
      point(0, -10, 'device'), point(.001, 0, 'device'),
      point(.002, 200, 'terrain'), point(.003, 205, 'terrain'), point(.004, null, null),
    ])]);
    expect(result.ascent, closeTo(10.43, .05));
    expect(result.descent, 0);
    expect(result.partial, isTrue);
  });
}
