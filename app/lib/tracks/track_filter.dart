import 'dart:math' as math;

import 'package:geolocator/geolocator.dart';

import '../location/android_background_positions.dart';
import '../notebook/places.dart' show distanceM;
import 'track_model.dart';

typedef RetainedFix = ({TrackPoint point, bool gap});

extension TrackSamplingSettings on TrackSampling {
  Duration get interval => switch (this) {
    TrackSampling.balanced => const Duration(seconds: 3),
    TrackSampling.detail => const Duration(seconds: 1),
    TrackSampling.saver => const Duration(seconds: 10),
  };

  int get distanceFilter => switch (this) {
    TrackSampling.balanced => 5,
    TrackSampling.detail => 0,
    TrackSampling.saver => 15,
  };
}

/// Keep quality evidence from every delivered fix. Compare net movement with
/// the last retained point so a series of short steps can cross the noise floor.
class TrackFixFilter {
  TrackFixFilter(this.sampling, this.started, {required this.appleHeights, this.elapsedAtStart = Duration.zero});

  TrackSampling sampling;
  final DateTime started;
  final bool appleHeights;
  final Duration elapsedAtStart;

  Position? _retained, _candidate;
  DateTime? _latest, _lastGood;
  DateTime? _reportedMotion;
  Duration? _lastGoodAt, _lastDeliveryAt;
  final _stepBatches = <({DateTime from, DateTime to, int steps})>[];
  bool _weak = false, _moving = false, _silentLoss = false;
  DateTime? get lastReliableFix => _lastGood;
  bool get acquiring => _retained == null;
  Duration get gapAfter => Duration(seconds: math.max(30, 3 * sampling.interval.inSeconds));

  bool get weak => _weak || _silentLoss;

  bool movingLossAt(Duration elapsed) => _silentLoss || (_moving && _weak &&
      elapsed - (_lastGoodAt ?? elapsedAtStart) > gapAfter);

  bool noteSteps(int steps, {required DateTime from, required DateTime at}) {
    if (!at.isAfter(_lastGood ?? started) || !at.isAfter(from)) return false;
    _stepBatches.add((from: from, to: at, steps: steps));
    _stepBatches.removeWhere((batch) => !batch.to.isAfter(at.subtract(gapAfter)));
    return !_silentLoss && at.difference(_latest ?? started) >= gapAfter && _walkingAway(at);
  }

  bool _walkingAway(DateTime now) {
    final latest = _stepBatches.lastOrNull?.to;
    if (latest == null || now.difference(latest) > const Duration(seconds: 12)) return false;
    final windowStart = now.subtract(gapAfter);
    final lastGood = _lastGood ?? started;
    final cutoff = windowStart.isAfter(lastGood) ? windowStart : lastGood;
    var recentSteps = 0.0;
    for (final batch in _stepBatches) {
      if (!batch.to.isAfter(cutoff)) continue;
      // Cumulative readings can span a long rest. Credit only the fraction
      // of each batch inside the window since the last reliable fix.
      final from = batch.from.isAfter(cutoff) ? batch.from : cutoff;
      recentSteps += batch.steps * batch.to.difference(from).inMicroseconds /
          batch.to.difference(batch.from).inMicroseconds;
    }
    // Require about one step per second over the window and enough steps
    // to clear the distance filter by a margin at a typical stride.
    return recentSteps >= math.max(gapAfter.inSeconds, (1.5 * sampling.distanceFilter / .65).ceil());
  }

  void checkSilence(Duration elapsed, DateTime now) {
    if (_silentLoss || elapsed - (_lastDeliveryAt ?? elapsedAtStart) < gapAfter) return;
    final motion = _reportedMotion;
    final measuredMotion = motion != null && now.difference(motion) <= gapAfter * 2;
    _silentLoss = measuredMotion || _walkingAway(now);
  }

  List<RetainedFix> add(Position fix, DateTime arrived, Duration elapsed) {
    final fixed = fix.timestamp;
    if ((_latest != null && !fixed.isAfter(_latest!)) ||
        fixed.isBefore(started.subtract(const Duration(seconds: 2))) ||
        fixed.isAfter(arrived.add(const Duration(seconds: 5))) ||
        (_latest == null && arrived.difference(fixed) > const Duration(seconds: 12))) {
      return const [];
    }
    _latest = fixed;
    _lastDeliveryAt = elapsed;
    if (fix.isMocked || !fix.latitude.isFinite || fix.latitude.abs() > 90 ||
        !fix.longitude.isFinite || fix.longitude.abs() > 180 ||
        !fix.accuracy.isFinite || fix.accuracy <= 0 || fix.accuracy > 30) {
      _weak = true;
      _candidate = null;
      if (!fix.isMocked && fix.speed.isFinite && fix.speed <= 75 &&
          fix.speedAccuracy.isFinite && fix.speedAccuracy > 0 && fix.speed > 2 * fix.speedAccuracy + 1) {
        _reportedMotion = fixed;
        _moving = true;
      }
      return const [];
    }
    final warning = weak;
    final hadGap = elapsed - (_lastGoodAt ?? elapsedAtStart) > gapAfter;
    final previous = _retained;
    if (previous == null) {
      if (_weak && _candidate == null) {
        _candidate = fix;
        return const [];
      }
      _good(fix, elapsed);
      _retained = fix;
      _candidate = null;
      _weak = false;
      return [(point: _point(fix, elapsed), gap: false)];
    }
    final metres = _between(previous, fix);
    final noise = math.max(4, math.min(15, math.sqrt(
      previous.accuracy * previous.accuracy + fix.accuracy * fix.accuracy,
    ) * 0.55));
    final seconds = fixed.difference(previous.timestamp).inMilliseconds / 1000;
    final jump = metres > seconds * 75 + previous.accuracy + fix.accuracy;
    // The first filtered fix after a rest can arrive beyond the noise
    // radius. Rejoin nearby fixes; a larger displacement after silence
    // can hide intervening travel and needs confirmation.
    final vehicleSpeed = !_silentLoss && fix.speed.isFinite && fix.speed > 4 && fix.speed <= 75 ? fix.speed : 0.0;
    final rejoinRadius = math.max(30.0, 2 * sampling.distanceFilter + noise) +
        vehicleSpeed * math.min(seconds, sampling.interval.inSeconds);
    final gap = hadGap && metres > rejoinRadius;
    if (jump || gap) {
      final first = _candidate;
      _candidate = fix;
      _weak = true;
      if (first == null || _between(first, fix) > math.max(30, fixed.difference(first.timestamp).inMilliseconds * 0.05)) {
        return const [];
      }
      _candidate = null;
      _retained = fix;
      _moving = fix.speed.isFinite && fix.speed > 1;
      _weak = false;
      _good(fix, elapsed);
      return [(point: _point(fix, elapsed), gap: true)];
    }
    if (warning && _candidate == null) {
      _candidate = fix;
      _weak = true;
      return const [];
    }
    _candidate = null;
    _weak = false;
    _good(fix, elapsed);
    _moving = (fix.speed.isFinite && fix.speed > 1) || metres > noise;
    if (metres < math.max(noise, sampling.distanceFilter.toDouble()) ||
        fixed.difference(previous.timestamp) < sampling.interval - const Duration(milliseconds: 250)) {
      return const [];
    }
    _retained = fix;
    return [(point: _point(fix, elapsed), gap: false)];
  }

  void _good(Position fix, Duration elapsed) {
    _lastGood = fix.timestamp;
    _lastGoodAt = elapsed;
    _silentLoss = false;
    _stepBatches.clear();
    _reportedMotion = null;
  }

  static double _between(Position a, Position b) =>
      distanceM(a.latitude, a.longitude, b.latitude, b.longitude);

  TrackPoint _point(Position fix, Duration elapsed) {
    final alt = fix.altitude.isFinite && fix.altitude >= -20000 && fix.altitude <= 100000 ? fix.altitude : null;
    final vertical = fix.altitudeAccuracy.isFinite && fix.altitudeAccuracy > 0 ? fix.altitudeAccuracy : null;
    final credible = alt != null && vertical != null && vertical <= 10;
    return TrackPoint(
      latitude: fix.latitude,
      longitude: fix.longitude,
      time: fix.timestamp.toUtc(),
      elapsed: elapsed,
      accuracy: fix.accuracy,
      deviceAltitude: alt,
      verticalAccuracy: vertical,
      elevation: credible ? alt : null,
      heightSource: credible ? 'device' : null,
      heightReference: credible
          ? (appleHeights ? 'msl' : AndroidBackgroundPositions.heightReference(fix) ?? 'unknown')
          : null,
    );
  }
}
