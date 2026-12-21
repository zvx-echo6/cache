import 'package:flutter/services.dart';

class StepReading {
  const StepReading({required this.epoch, required this.count, required this.at, this.bootMs, this.error});
  StepReading.fromJson(Map json)
      : epoch = json['epoch'] as int,
        count = (json['count'] as int?) ?? 0,
        at = DateTime.fromMillisecondsSinceEpoch((json['time_ms'] as int?) ?? 0, isUtc: true),
        bootMs = json['boot_ms'] as int?,
        error = json['error'] as String?;

  final int epoch, count;
  final DateTime at;
  final int? bootMs;
  final String? error;
}

enum StepAccess { allowed, ask, denied, unavailable }

abstract interface class StepSource {
  Stream<StepReading> get readings;
  Future<StepAccess> status();
  Future<StepAccess> authorize();
  Future<void> start(int epoch);
  Future<StepReading?> stop(DateTime until);
}

class PhoneSteps implements StepSource {
  const PhoneSteps();
  static const _methods = MethodChannel('co.cache/track_motion');
  static const _events = EventChannel('co.cache/track_motion_events');

  @override
  Stream<StepReading> get readings => _events.receiveBroadcastStream().map((event) => StepReading.fromJson(event as Map));

  Future<StepAccess> _access(String op) async {
    try {
      final name = await _methods.invokeMethod<String>(op);
      return name == null ? StepAccess.unavailable : StepAccess.values.byName(name);
    } on PlatformException {
      return StepAccess.unavailable;
    } on MissingPluginException {
      return StepAccess.unavailable;
    }
  }

  @override
  Future<StepAccess> status() => _access('status');
  @override
  Future<StepAccess> authorize() => _access('authorize');

  @override
  Future<void> start(int epoch) => _methods.invokeMethod<void>('start', {'epoch': epoch});

  @override
  Future<StepReading?> stop(DateTime until) async {
    final value = await _methods.invokeMapMethod<String, dynamic>('stop', {'until_ms': until.millisecondsSinceEpoch});
    return value == null ? null : StepReading.fromJson(value);
  }
}

class PaceCalibration {
  const PaceCalibration(this.metres, this.steps);
  final double metres;
  final int steps;

  static PaceCalibration? checked(double? metres, int? steps) {
    if (metres == null || !metres.isFinite || metres <= 0 || metres > 10000 ||
        steps == null || steps <= 0 || steps > 100000) {
      return null;
    }
    return PaceCalibration(metres, steps);
  }

  double get stepsPer100 => 100 * steps / metres;
  double get pacesPer100 => stepsPer100 / 2;
  double estimate(int newSteps) => newSteps * metres / steps;
}

/// One active sensor interval. It never subtracts across a hardware reset
/// or admits an event from a previous subscription.
class StepInterval {
  StepInterval(this.epoch, this.started, {required this.approximate});

  final int epoch;
  final DateTime started;
  bool approximate;
  StepReading? _last;
  int? _baseline;
  int _prior = 0;
  int resets = 0;
  int steps = 0;
  final List<CountAt> _recent = [];

  DateTime? get latest => _last?.at;
  bool get hasBaseline => _baseline != null;

  bool add(StepReading reading) {
    final previous = _last;
    if (reading.error != null || reading.epoch != epoch || reading.count < 0 ||
        (reading.bootMs == null && reading.at.isBefore(started))) {
      return false;
    }
    if (previous != null) {
      final oldBoot = previous.bootMs, boot = reading.bootMs;
      if (oldBoot != null && boot != null ? boot <= oldBoot : !reading.at.isAfter(previous.at)) return false;
      if (reading.count < previous.count) {
        resets++;
        approximate = true;
        _prior = steps;
        _baseline = reading.count;
      }
    }
    _baseline ??= reading.count;
    steps = _prior + reading.count - _baseline!;
    _last = reading;
    _recent.add((steps: steps, at: reading.at));
    if (_recent.length > 64) _recent.removeAt(0);
    return true;
  }

  void clip(DateTime end) {
    if (_last?.at.isAfter(end) != true) return;
    steps = _recent.where((r) => !r.at.isAfter(end)).lastOrNull?.steps ?? 0;
    approximate = true;
  }

  /// Core Motion's query answers the entire interval. It replaces the live
  /// count even if a delayed event or pause boundary made the live value higher.
  void reconcile(StepReading reading, DateTime ended) {
    if (reading.epoch != epoch || reading.at.isBefore(started) ||
        reading.at.isAfter(ended) || reading.count < 0 || reading.error != null) {
      return;
    }
    steps = reading.count;
    _last = reading;
    approximate = false;
  }
}

typedef CountAt = ({int steps, DateTime at});

/// Keeps only recent in-session counts so a dropout can be anchored to a
/// timestamp on or before the last good fix, with an explicit fallback interval.
class PaceGap {
  final List<CountAt> _recent = [];
  DateTime? since;
  CountAt? anchor, latest;
  int? manualSteps;
  bool _knownFix = false;

  bool get open => since != null;

  void add(CountAt count) {
    latest = count;
    _recent.add(count);
    if (_recent.length > 64) _recent.removeAt(0);
    if (open) anchor ??= count;
  }

  void update({required bool weak, required DateTime? lastGood, required DateTime now}) {
    if (!weak) {
      since = null;
      anchor = null;
      manualSteps = null;
    } else if (!open) {
      since = lastGood ?? now;
      _knownFix = lastGood != null;
      anchor = _recent.where((row) => !row.at.isAfter(since!)).lastOrNull ?? latest;
    }
  }

  int? get steps {
    if (!open) return null;
    final first = anchor, last = latest;
    if (manualSteps != null) return manualSteps;
    return first == null || last == null ? null : (last.steps - first.steps).clamp(0, last.steps);
  }

  bool get sinceLastFix => since != null && _knownFix && (manualSteps != null || anchor != null &&
      since!.difference(anchor!.at).abs() <= const Duration(seconds: 12));

  void shiftToManual(DateTime at) {
    if (!open || latest == null) return;
    since = at;
    anchor = latest;
    _knownFix = false;
  }

  void reset() {
    update(weak: false, lastGood: null, now: DateTime.fromMillisecondsSinceEpoch(0));
    _recent.clear();
    latest = null;
  }
}
