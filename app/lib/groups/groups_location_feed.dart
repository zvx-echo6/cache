import 'dart:async';

import 'package:flutter/foundation.dart';

import '../location/position_source.dart';
import '../notebook/places.dart' show distanceM;

/// Gives the sharing engine the phone's position while location sharing is on for any group.
///
/// The rule (the groups plan): send a fix once the phone has moved at least [kMoveM] metres AND at least [kMinGap] has passed since
/// the last send; and when it has not moved, request a fresh fix every [kHeartbeat]. Nothing is
/// sent while no group is being shared with. It uses the app's foreground location service without asking for permission.
/// While Cache is closed the fixes come from GroupsBackgroundLocation when the phone has
/// given "all the time"; without it nothing new is sent and the others see "last known".
class GroupsLocationFeed {
  GroupsLocationFeed({
    required this.fixes,
    required this.currentFix,
    required this.sharingOn,
    this.sharingPolicy,
    required this.send,
    this.refreshFix,
    DateTime Function()? clock,
    Timer Function(Duration every, void Function() run)? every,
  }) : _clock = clock ?? DateTime.now,
       _every = every ?? ((d, run) => Timer.periodic(d, (_) => run()));

  static const double kMoveM = 100;
  static const Duration kMinGap = Duration(seconds: 30);
  static const Duration kHeartbeat = Duration(minutes: 15);

  /// How often it looks at the clock for the heartbeat while sharing is on.
  static const Duration kCheckEvery = Duration(minutes: 1);

  /// Tells when a new fix has come (the location service).
  final Listenable fixes;

  /// The latest usable fix, or null (no permission, no signal, location off).
  final Fix? Function() currentFix;

  /// Whether any group is being shared with now.
  final bool Function() sharingOn;

  /// Changes when an active group's location policy changes.
  final Object? Function()? sharingPolicy;

  /// Hands the fix to the engine.
  final Future<void> Function(Fix fix) send;

  /// A bounded one-shot request that preserves the location provider's reading time.
  final Future<Fix?> Function()? refreshFix;

  final DateTime Function() _clock;
  final Timer Function(Duration every, void Function() run) _every;

  Timer? _timer;
  Fix? _sent;
  DateTime? _sentAt;
  Object? _policy;
  bool _attached = false, _sending = false;
  int _generation = 0;

  /// Starts listening. Call [onSharingChanged] when the groups' sharing changes (it starts and stops the heartbeat).
  void attach() {
    if (_attached) return;
    _attached = true;
    fixes.addListener(_onFix);
    onSharingChanged();
  }

  void detach() {
    if (!_attached) return;
    _attached = false;
    _generation++;
    fixes.removeListener(_onFix);
    _timer?.cancel();
    _timer = null;
  }

  /// The groups' sharing changed: the heartbeat runs while something is shared, and a new start sends the fix at once.
  void onSharingChanged() {
    if (!_attached) return;
    if (sharingOn()) {
      final policy = sharingPolicy?.call();
      final changed = policy != _policy;
      _policy = policy;
      if (_timer == null) {
        _timer = _every(kCheckEvery, _beat);
        _sent = null; // sharing was just turned on: the first fix goes at once
        _sentAt = null;
        unawaited(_consider(heartbeat: false, refreshNow: changed));
      } else if (changed) {
        unawaited(_consider(heartbeat: false, refreshNow: true));
      }
    } else {
      _generation++;
      _timer?.cancel();
      _timer = null;
      _sent = null;
      _sentAt = null;
      _policy = null;
    }
  }

  void _onFix() => unawaited(_consider(heartbeat: false));

  void _beat() => unawaited(_consider(heartbeat: true));

  /// Called by Android's wakeup alarm while the location service is running.
  Future<void> onBackgroundHeartbeat() => _consider(heartbeat: true, refreshNow: true);

  /// Whether a fix is due, given the last one sent. Pure, for the tests.
  static bool due({required Fix? last, required DateTime? lastAt, required Fix fix, required DateTime now, bool heartbeat = false}) {
    if (last == null || lastAt == null) return true;
    final gap = now.difference(lastAt);
    if (gap >= kHeartbeat) return true;
    if (heartbeat) return false;
    if (gap < kMinGap) return false;
    return distanceM(last.lat, last.lon, fix.lat, fix.lon) >= kMoveM;
  }

  Future<void> _consider({required bool heartbeat, bool refreshNow = false}) async {
    if (!_attached || _sending || !sharingOn()) return;
    final now = _clock();
    final lastAt = _sentAt;
    var fix = currentFix();
    final refresh = refreshNow || (lastAt == null ? heartbeat && fix == null : now.difference(lastAt) >= kHeartbeat);
    if (!refresh && (fix == null || !due(last: _sent, lastAt: lastAt, fix: fix, now: now, heartbeat: heartbeat))) return;
    _sending = true;
    final generation = _generation;
    try {
      if (refresh && refreshFix != null) {
        final reading = await refreshFix!();
        if (generation != _generation || !sharingOn()) return;
        fix = reading ?? currentFix();
      }
      if (fix == null) return;
      await send(fix);
      if (generation != _generation) return;
      _sent = fix;
      _sentAt = _clock();
    } catch (_) {
      // A failed request or send can be tried again on the next update.
    } finally {
      _sending = false;
    }
  }
}

/// Whether [fix] goes to the engine as a background one (only groups that chose "Keep sharing when Cache is closed" get those): it came
/// from the background location service ([backgroundFix], the very same reading, however late it is sent), or it was not read with the
/// phone's screen in front ([takenInFront], noted by LocationService when the reading arrived: a car-screen reading with the phone
/// closed stays a background one). Classified when the reading was taken, never by whether Cache is in front when it is sent.
bool groupFixIsBackground(Fix fix, {required Fix? backgroundFix, required bool takenInFront}) => identical(fix, backgroundFix) || !takenInFront;

/// Whether fixes may go to the engine for the groups at all: the Groups switch is on and the engine has said Groups is on
/// ([engineOff] false). Before the engine has said (null, as at startup), nothing goes, so an Off made while the engine could not be
/// told is never undercut by a fix sent before the two are brought in line.
bool groupsMaySend({required bool seeded, required bool moduleOn, required bool? engineOff}) => seeded && moduleOn && engineOff == false;

/// The sharing engine opens ([open]) only once the saved layout was read ([layoutRead]): Groups set Off is passed to it at open
/// (`groups_off`), so a start never sends to a group, or releases queued Activity, before that switch is known. A layout that cannot be
/// read does not keep sharing from opening. The engine starts with outgoing group sharing held until a successful read.
Future<void> openSharingAfterLayout(Future<void> layoutRead, Future<void> Function() open) async {
  try {
    await layoutRead;
  } catch (_) {
    // LayoutState stays unready if it cannot open its support folder.
  }
  await open();
}
