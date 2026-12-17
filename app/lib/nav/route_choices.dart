import 'dart:math' as math;

import 'package:cache_search/cache_search.dart';

import '../location/position_source.dart';
import '../roads/road_event.dart';
import '../roads/road_geo.dart';
import '../roads/road_route_match.dart';
import 'street_names.dart';

enum RouteChoiceState { idle, checking, ready, applying }

enum RouteChoiceOrigin { automatic, overview }

enum RouteChoiceSurface { phone, car }

enum RouteChoiceReason { fullClosure, closure, crash, faster, other }

enum RouteChoiceAcceptance { applied, stale, unavailable, busy }

typedef RouteChoiceTrigger = ({Map<String, Object> incidents, bool periodic});

class RouteChoicePolicy {
  const RouteChoicePolicy({
    this.maxOffered = 1,
    this.closureExtraLimit,
    this.otherDetourExtraLimit = const Duration(minutes: 5),
  }) : assert(maxOffered > 0);

  final int maxOffered;
  final Duration? closureExtraLimit;
  final Duration otherDetourExtraLimit;
}

/// Progress and its input fix travel together. [leftS] is the displayed ETA's
/// time remaining at that same fix.
class RouteChoicePosition {
  const RouteChoicePosition(this.fix, this.progress, this.leftS, this.speedMps);

  final Fix fix;
  final MapProgress progress;
  final int leftS;
  final double? speedMps;

  bool reliableAt(DateTime now) {
    return _reliableFix(fix, now) &&
        progress.onRoute &&
        !progress.offRoute &&
        !progress.arrived &&
        progress.distanceAlongM.isFinite &&
        progress.distanceAlongM >= 0 &&
        progress.offsetM <= 30;
  }
}

class RouteChoiceOffer {
  RouteChoiceOffer._(
    this._branch,
    this._position, {
    required this.token,
    required this.origin,
    required this.baseRouteId,
    required this.road,
    required this.reason,
    required this.eventId,
    required this.affectedRoad,
    required this.deltaS,
    required this.displayDeltaS,
    required this.remainingS,
    required this.remainingM,
    required this.expiresAt,
  });

  final String token;
  final RouteChoiceOrigin origin;
  final String baseRouteId;
  final String road;
  final RouteChoiceReason reason;
  final String? eventId;
  final String? affectedRoad;
  final int deltaS;
  final int displayDeltaS;
  final int remainingS;
  final double remainingM;
  final DateTime expiresAt;
  final _Branch _branch;
  final RouteChoicePosition _position;

  double get forkM => _branch.activeForkM;
  int get displayDeltaMinutes => displayDeltaS < 0 ? -(displayDeltaS.abs() ~/ 60) : (displayDeltaS / 60).ceil();
  bool get avoidsClosure => reason == RouteChoiceReason.fullClosure || reason == RouteChoiceReason.closure;
  String get actionLabel => 'Take $road';
  String get incident => avoidsClosure ? 'the reported closure' : 'the reported crash';
  String get deltaLabel => switch (displayDeltaS) {
    < -59 => '${displayDeltaMinutes.abs()} min faster',
    < 0 => 'Less than 1 min faster',
    > 0 => '$displayDeltaMinutes min longer',
    _ => 'Same travel time',
  };
  String get subtitle => eventId == null ? deltaLabel : 'Avoids $incident · $deltaLabel';

  /// The retained JSON is frozen. A reader may manipulate its own route model
  /// without changing the geometry or maneuver list used at acceptance.
  MapRoute get snapshot => MapRoute.fromJson(_branch.candidate.route.raw);

  late final List<GeoPoint> comparisonPoints = List.unmodifiable(_branch.candidate.route.points);

  /// Maneuvers may be renumbered by the switch. Use both lines to identify an
  /// upcoming turn on the shared approach, since road progress has no turn bearing.
  bool sharesUpcomingTurn(MapProgress before, MapProgress after) {
    final a = before.next, b = after.next;
    if (a == null || b == null || a.type != b.type) return false;
    final road = a.shownRoadName?.trim().toLowerCase();
    if (road == null || road.isEmpty || road != b.shownRoadName?.trim().toLowerCase()) return false;
    final aM = before.distanceAlongM + a.distanceM;
    final bM = after.distanceAlongM + b.distanceM;
    if (aM + 8 >= _branch.activeForkM || bM + 8 >= _branch.candidateForkM ||
        _distance(GeoPoint(a.lat, a.lon), GeoPoint(b.lat, b.lon)) > 15) {
      return false;
    }
    return _lonDelta(_branch.active.bearingAt(aM) - _branch.candidate.bearingAt(bM)).abs() <= 30;
  }
}

const routeChoiceJobLimit = Duration(seconds: 5);
const _fixClockSkew = Duration(seconds: 2);
const _autoInterval = Duration(minutes: 1);
const _periodicTime = Duration(minutes: 5);
const _periodicDistanceM = 3000;
const _incidentRangeM = 10000;
const _stepM = 25.0;
const _separationM = 40.0;
const _separationRunM = 150.0;
const _commonM = 15.0;
const _maxOffsetM = 30.0;
const _leadOfferM = 300.0;
const _leadOfferS = 35.0;
const _leadAcceptM = 150.0;
const _leadAcceptS = 20.0;

bool _reliableFix(Fix fix, DateTime now) {
  final age = now.difference(fix.time);
  return age >= -_fixClockSkew &&
      age <= routeChoiceJobLimit &&
      fix.lat.isFinite &&
      fix.lon.isFinite &&
      fix.accuracyM.isFinite &&
      fix.accuracyM >= 0 &&
      fix.accuracyM <= 30;
}

/// Scheduling, geometry and offer decisions. This class never starts a worker
/// or timer. The owner releases the worker only when its original call settles.
class RouteChoices {
  RouteChoices({required this.clock, this.policy = const RouteChoicePolicy()});

  final DateTime Function() clock;
  final RouteChoicePolicy policy;

  final _lines = Expando<_RouteLine>();
  final _hazards = Expando<_HazardCache>();
  List<RoadEvent> _events = const [];
  Map<String, Object> _eventKeys = const {};
  int _eventRevision = 0;
  int get eventRevision => _eventRevision;

  bool workerBusy = false;
  DateTime? _manualAt;
  DateTime? _automaticAt;
  DateTime? _backoffUntil;
  int _failures = 0;
  RouteChoicePosition? _steady;
  Duration _steadyTime = Duration.zero;
  double _steadyM = 0;
  DateTime? _timeOfferAt;
  final _offeredForks = <GeoPoint>[];
  final _checkedEvents = <String, Object>{};

  void resetDrive() {
    _manualAt = _automaticAt = null;
    _timeOfferAt = null;
    _checkedEvents.clear();
    _offeredForks.clear();
    coverageChanged();
    resetTravel();
  }

  void coverageChanged() {
    _failures = 0;
    _backoffUntil = null;
    _checkedEvents.clear();
  }

  void nextLeg() {
    _offeredForks.clear();
    _checkedEvents.clear();
    resetTravel();
  }

  void resetTravel() {
    _steady = null;
    _steadyTime = Duration.zero;
    _steadyM = 0;
  }

  void observe(RouteChoicePosition position) {
    if (!position.reliableAt(clock()) || position.fix.heading == null || (position.speedMps ?? 1) < 0.7) {
      resetTravel();
      return;
    }
    final previous = _steady;
    if (previous != null) {
      final dt = position.fix.time.difference(previous.fix.time);
      final dm = position.progress.distanceAlongM - previous.progress.distanceAlongM;
      if (dt > Duration.zero &&
          dt <= routeChoiceJobLimit &&
          dm >= 0 &&
          dm <= 80 * dt.inMilliseconds / 1000 &&
          position.progress.routeId == previous.progress.routeId) {
        _steadyTime += dt;
        _steadyM += dm;
      } else if (dt != Duration.zero || dm != 0) {
        resetTravel();
      }
    }
    _steady = position;
  }

  bool beginManual() {
    final now = clock();
    final last = _manualAt;
    if (workerBusy || (last != null && now.difference(last) < const Duration(seconds: 15))) {
      return false;
    }
    workerBusy = true;
    _manualAt = now;
    return true;
  }

  RouteChoiceTrigger? beginAutomatic(
    MapRoute active,
    RouteChoicePosition position, {
    required bool visible,
    required bool simulated,
    required bool powerLimited,
  }) {
    final now = clock();
    final last = _automaticAt;
    if (workerBusy ||
        !visible ||
        simulated ||
        !position.reliableAt(now) ||
        position.fix.heading == null ||
        (position.speedMps ?? 1) < 0.7 ||
        (last != null && now.difference(last) < _autoInterval) ||
        (_backoffUntil?.isAfter(now) ?? false)) {
      return null;
    }
    final line = _line(active);
    final p = position.progress;
    if (!line.valid) return null;
    final next = p.next;
    if (next != null &&
        (_action(next.type) || next.type == 'via' || next.type.startsWith('destination')) &&
        !_enoughLead(
          line,
          p.distanceAlongM,
          p.distanceAlongM + next.distanceM,
          position.speedMps,
          _leadAcceptM,
          _leadAcceptS,
        )) {
      return null;
    }
    final incidents = <String, Object>{};
    for (final h in _relevant(line, p)) {
      final key = _material(h.event);
      if (_checkedEvents[h.event.id] != key) incidents[h.event.id] = key;
    }
    final periodic =
        !powerLimited &&
        p.remainingS >= 300 &&
        _steadyTime >= _periodicTime &&
        _steadyM >= _periodicDistanceM &&
        (_timeOfferAt == null || now.difference(_timeOfferAt!) >= const Duration(minutes: 10));
    if (incidents.isEmpty && !periodic) return null;
    _automaticAt = now;
    workerBusy = true;
    if (periodic) resetTravel();
    return (incidents: Map.unmodifiable(incidents), periodic: periodic);
  }

  void finishCheck({required RouteChoiceOrigin origin, required bool success, Map<String, Object> incidents = const {}}) {
    if (success) {
      _checkedEvents.addAll(incidents);
      _failures = 0;
      _backoffUntil = null;
    } else if (origin == RouteChoiceOrigin.automatic) {
      _failures++;
      _backoffUntil = clock().add(Duration(minutes: _failures == 1 ? 10 : 20));
    }
  }

  void offered(Iterable<RouteChoiceOffer> offers) {
    for (final offer in offers) {
      if (offer.origin != RouteChoiceOrigin.automatic || offer.reason != RouteChoiceReason.faster) {
        continue;
      }
      _offeredForks.add(offer._branch.active.pointAt(offer.forkM));
      _timeOfferAt = clock();
    }
  }

  void adopted() {
    _timeOfferAt = clock();
    resetTravel();
  }

  bool replaceEvents(List<RoadEvent> events) {
    final now = clock();
    final next = {
      for (final e in events)
        e.id: (
          _material(e),
          e.stale,
          e.endUnix != null && e.endUnix! * 1000 < now.millisecondsSinceEpoch,
          e.fetchedAt != null && now.difference(e.fetchedAt!) <= kHazardMaxAge,
        ),
    };
    // Keep the newest fetch times for the hazard cache's next expiry check.
    _events = List.unmodifiable(events);
    if (next.length == _eventKeys.length && next.entries.every((e) => _eventKeys[e.key] == e.value)) {
      return false;
    }
    _eventKeys = next;
    _eventRevision++;
    return true;
  }

  static Object _material(RoadEvent event) => (
    event.kind,
    event.fullClosure,
    event.road,
    event.heading,
    event.startUnix,
    event.endUnix,
    event.geometry.map((p) => '${p.lat},${p.lon}').join(';'),
  );

  _RouteLine _line(MapRoute route) => _lines[route] ??= _RouteLine(route);

  List<RouteHazard> _matches(_RouteLine line) {
    final now = clock();
    final cached = _hazards[line];
    if (cached != null &&
        cached.revision == _eventRevision &&
        !now.isBefore(cached.at) &&
        (cached.until?.isAfter(now) ?? true)) {
      return cached.matches;
    }
    DateTime? until;
    void reconsiderAt(DateTime date) {
      if (date.isAfter(now) && (until == null || date.isBefore(until!))) {
        until = date;
      }
    }

    final eligible = <RoadEvent>[];
    for (final e in _events) {
      final f = e.fetchedAt;
      if (e.kind == RoadEventKind.work || e.stale || f == null) continue;
      final start = e.startUnix;
      if (start != null && start * 1000 > now.millisecondsSinceEpoch) {
        reconsiderAt(DateTime.fromMillisecondsSinceEpoch(start * 1000));
        continue;
      }
      final end = e.endUnix;
      if (end != null) {
        reconsiderAt(DateTime.fromMillisecondsSinceEpoch(end * 1000 + 1));
      }
      reconsiderAt(f.add(kHazardMaxAge).add(const Duration(microseconds: 1)));
      eligible.add(e);
    }
    final matches = <RouteHazard>[];
    if (eligible.isNotEmpty) {
      final closures = eligible.where((e) => e.kind == RoadEventKind.closure || e.fullClosure).toList();
      final other = eligible.where((e) => e.kind != RoadEventKind.closure && !e.fullClosure).toList();
      matches.addAll(hazardsOnRoute(line.route.points, closures, now, requireClosureOverlap: true));
      if (other.isNotEmpty) {
        // Retain separate matches for other hazards when a road is driven twice, with a stop in between.
        var from = 0;
        for (final to in [...line.viaIndexes, line.route.points.length - 1]) {
          final offset = line.meters[from];
          for (final h in hazardsOnRoute(line.route.points.sublist(from, to + 1), other, now)) {
            matches.add(RouteHazard(event: h.event, atM: h.atM + offset, endM: h.endM + offset));
          }
          from = to;
        }
      }
      matches.sort((a, b) => a.atM.compareTo(b.atM));
    }
    _hazards[line] = _HazardCache(_eventRevision, now, until, matches);
    return matches;
  }

  Iterable<RouteHazard> _relevant(_RouteLine line, MapProgress p) => _matches(line).where(
    (h) =>
        h.atM > p.distanceAlongM &&
        h.atM - p.distanceAlongM <= _incidentRangeM &&
        h.atM < line.legEnd(p.stopsReached),
  );

  /// Evaluate the returned primary too. Only the remaining first leg may
  /// differ from the trip being driven. [trigger] is null for manual requests.
  List<RouteChoiceOffer> evaluate({
    required MapRoute active,
    required MapRoute reply,
    required RouteChoicePosition originPosition,
    required RouteChoicePosition latest,
    required RouteChoiceOrigin origin,
    required String requestKey,
    RouteChoiceTrigger? trigger,
    int? comparisonLimit,
  }) {
    final now = clock();
    if (!reply.ok ||
        !latest.reliableAt(now) ||
        latest.progress.routeId != active.routeId ||
        latest.progress.stopsReached != originPosition.progress.stopsReached) {
      return const [];
    }
    final base = _line(active);
    if (!base.valid) return const [];
    final offers = <RouteChoiceOffer>[];
    final seen = <String>{active.geometry};
    for (final (index, route) in [reply, ...reply.alternatives].indexed) {
      if (!seen.add(route.geometry) || !sameRouteEnds(active, route, latest.progress.stopsReached)) {
        continue;
      }
      final candidate = _line(route);
      if (!candidate.valid) continue;
      final branch = _findBranch(base, candidate, originPosition);
      if (branch == null) continue;
      final at = branch.positionAt(latest.fix, latest.progress.distanceAlongM);
      if (at == null) continue;
      final lead = branch.lead(at, latest.speedMps);
      if (lead.$1 < _leadOfferM || lead.$2 < _leadOfferS) continue;

      final p = latest.progress;
      final remainingS = candidate.remainingS(at.$2).round();
      final delta = remainingS - p.remainingS;
      final saving = math.min(p.remainingS, latest.leftS) - remainingS;
      final savesEnough = _savesEnough(saving, p.remainingS);
      final hazard = _bypassed(branch, p, at.$2, trigger?.incidents.keys);
      if (hazard == null && _hazardsPreventChoice(branch, p, at.$2)) continue;
      final reason = hazard == null ? null : _reason(hazard.event);
      if (!_timeAllowed(hazard?.event, delta: delta, saving: saving)) continue;
      if (origin == RouteChoiceOrigin.automatic) {
        if (reason == null) {
          if (trigger?.periodic != true ||
              p.remainingS < 300 ||
              !savesEnough ||
              (_timeOfferAt != null && now.difference(_timeOfferAt!) < const Duration(minutes: 10)) ||
              _offeredForks.any((point) => _distance(point, base.pointAt(branch.activeForkM)) < 150)) {
            continue;
          }
        }
      }

      // Expire on the clock too, even if the location stream stops.
      final ttl = origin == RouteChoiceOrigin.automatic ? 15 : 30;
      final speed = latest.speedMps ?? 0;
      final distanceTtl = speed > 0 ? (lead.$1 - _leadAcceptM) / speed : double.infinity;
      final leadTtl = math.min(lead.$2 - _leadAcceptS, distanceTtl);
      final expires = now.add(Duration(milliseconds: (math.min(ttl.toDouble(), leadTtl) * 1000).floor()));
      final id = 'choice-active:$requestKey:$index:${route.geometry.hashCode}';
      final retained = MapRoute.fromJson(
        (_freeze({...route.raw, 'route_id': id, 'alternatives': const []}) as Map<String, dynamic>),
      );
      offers.add(
        RouteChoiceOffer._(
          branch.retain(retained),
          latest,
          token: '$requestKey:$index',
          origin: origin,
          baseRouteId: active.routeId,
          road: branch.road,
          reason: reason ?? (delta < 0 ? RouteChoiceReason.faster : RouteChoiceReason.other),
          eventId: hazard?.event.id,
          affectedRoad: hazard?.event.road,
          deltaS: delta,
          displayDeltaS: origin == RouteChoiceOrigin.automatic && reason == null ? -saving : delta,
          remainingS: remainingS,
          remainingM: candidate.total - at.$2,
          expiresAt: expires,
        ),
      );
    }
    offers.sort((a, b) {
      final byReason = a.reason.index.compareTo(b.reason.index);
      return byReason == 0 ? a.remainingS.compareTo(b.remainingS) : byReason;
    });
    final ranked = <RouteChoiceOffer>[];
    for (final offer in offers) {
      if (ranked.any(
        (o) =>
            o.road.toLowerCase() == offer.road.toLowerCase() &&
            (o.forkM - offer.forkM).abs() < _separationRunM,
      )) {
        continue;
      }
      ranked.add(offer);
      if (ranked.length == (comparisonLimit ?? policy.maxOffered)) break;
    }
    return List.unmodifiable(ranked);
  }

  bool current(RouteChoiceOffer offer, RouteChoicePosition latest, {Fix? newerFix, MapProgress? validated}) {
    final now = clock();
    final branch = offer._branch;
    final p = latest.progress;
    if (!offer.expiresAt.isAfter(now) ||
        !latest.reliableAt(now) ||
        p.routeId != offer.baseRouteId ||
        p.stopsReached != offer._position.progress.stopsReached) {
      return false;
    }
    var fix = latest.fix;
    var expected = p.distanceAlongM;
    if (newerFix != null && !identical(fix, newerFix)) {
      if (newerFix.time.isBefore(fix.time) || !_reliableFix(newerFix, now)) {
        return false;
      }
      expected += _distance(GeoPoint(fix.lat, fix.lon), GeoPoint(newerFix.lat, newerFix.lon));
      fix = newerFix;
    }
    final at = branch.positionAt(fix, expected);
    if (at == null || at.$1 + 30 < offer._position.progress.distanceAlongM) {
      return false;
    }
    final lead = branch.lead(at, latest.speedMps);
    if (lead.$1 < _leadAcceptM || lead.$2 < _leadAcceptS) return false;
    if (validated != null &&
        (validated.routeId != branch.candidate.route.routeId ||
            !validated.onRoute ||
            validated.offRoute ||
            validated.arrived ||
            validated.stopsReached != 0 ||
            !validated.offsetM.isFinite ||
            validated.offsetM > _maxOffsetM ||
            !validated.distanceAlongM.isFinite ||
            (validated.distanceAlongM - at.$2).abs() > _maxOffsetM)) {
      return false;
    }
    final advancedS = (branch.active.remainingS(p.distanceAlongM) - branch.active.remainingS(at.$1)).round();
    final activeS = p.remainingS - advancedS;
    final candidateS = branch.candidate.remainingS(at.$2).round();
    final saving = math.min(activeS, latest.leftS - advancedS) - candidateS;
    final automatic = offer.origin == RouteChoiceOrigin.automatic;
    final eventId = offer.eventId;
    if (eventId != null) {
      final bypass = _bypassed(branch, p, at.$2, {eventId}, activeAlongM: at.$1);
      if (bypass == null) return false;
      return _timeAllowed(bypass.event, delta: candidateS - activeS, saving: saving);
    }
    if (!_timeAllowed(null, delta: candidateS - activeS, saving: saving) ||
        (automatic && !_savesEnough(saving, activeS))) {
      return false;
    }
    return !_hazardsPreventChoice(branch, p, at.$2, activeAlongM: at.$1);
  }

  bool _timeAllowed(RoadEvent? event, {required int delta, required int saving}) {
    if (event?.fullClosure == true) {
      final cap = policy.closureExtraLimit;
      return cap == null || delta <= cap.inSeconds;
    }
    return saving >= 0 && delta <= policy.otherDetourExtraLimit.inSeconds;
  }

  static bool _savesEnough(int saving, int planned) => saving >= 180 && saving * 10 >= planned;

  RouteHazard? _bypassed(
    _Branch branch,
    MapProgress p,
    double candidateM,
    Iterable<String>? eligible, {
    double? activeAlongM,
  }) {
    final active = _matches(branch.active).where((h) => h.atM > (activeAlongM ?? p.distanceAlongM)).toList();
    final other = _matches(branch.candidate).where((h) => h.endM >= candidateM).toList();
    final otherIds = other.map((h) => h.event.id).toSet();
    final activeIds = active.map((h) => h.event.id).toSet();
    RouteHazard? best;
    for (final h in active) {
      if ((eligible != null && !eligible.contains(h.event.id)) ||
          h.atM <= branch.activeForkM ||
          h.atM - (activeAlongM ?? p.distanceAlongM) > _incidentRangeM ||
          h.atM >= branch.active.legEnd(p.stopsReached) ||
          otherIds.contains(h.event.id)) {
        continue;
      }
      final rank = _reason(h.event).index;
      if (other.any(
        (o) =>
            _reason(o.event).index <= rank &&
            (!activeIds.contains(o.event.id) || o.atM < branch.candidate.legEnd(0)),
      )) {
        continue;
      }
      if (best == null || rank < _reason(best.event).index) best = h;
    }
    return best;
  }

  bool _hazardsPreventChoice(_Branch branch, MapProgress p, double candidateM, {double? activeAlongM}) {
    final at = activeAlongM ?? p.distanceAlongM;
    final active = _matches(branch.active).where((h) => h.atM > at).toList();
    final other = _matches(branch.candidate).where((h) => h.endM >= candidateM);
    // Leave existing warnings in charge of this leg unless the offer can
    // positively identify what it bypasses. A shared later-leg warning is OK.
    return active.any((h) => h.atM < branch.active.legEnd(p.stopsReached) && h.atM - at <= _incidentRangeM) ||
        other.any((o) => !active.any((a) => a.event.id == o.event.id));
  }

  static RouteChoiceReason _reason(RoadEvent event) => event.fullClosure
      ? RouteChoiceReason.fullClosure
      : event.kind == RoadEventKind.crash
      ? RouteChoiceReason.crash
      : RouteChoiceReason.closure;
}

/// Verify the resolved endpoints and their actual road joins. Via maneuver
/// indices give the snap positions, which the via JSON does not include.
bool sameRouteEnds(MapRoute active, MapRoute candidate, int passed) {
  if (!roadDrive(active) ||
      !roadDrive(candidate) ||
      passed < 0 ||
      passed > active.via.length ||
      candidate.via.length != active.via.length - passed) {
    return false;
  }
  bool sameEnd(Map<String, dynamic> a, Map<String, dynamic> b) =>
      ['id', 'name', 'lat', 'lon', 'snap_distance_m'].every((k) => a[k] == b[k]);
  if (!sameEnd(active.to, candidate.to) ||
      active.points.isEmpty ||
      candidate.points.isEmpty ||
      _distance(active.points.last, candidate.points.last) > 1) {
    return false;
  }
  for (var i = 0; i < candidate.via.length; i++) {
    if (!sameEnd(active.via[i + passed], candidate.via[i])) return false;
  }
  if (candidate.via.isEmpty) return true;

  final ai = active.maneuvers.where((m) => m.type == 'via').map((m) => m.beginIndex).toList();
  final bi = candidate.maneuvers.where((m) => m.type == 'via').map((m) => m.beginIndex).toList();
  if (ai.length != active.via.length || bi.length != candidate.via.length) {
    return false;
  }
  final a = ai[passed], b = bi.first;
  if (a < 0 ||
      b < 0 ||
      active.points.length - a != candidate.points.length - b ||
      a >= active.points.length ||
      b >= candidate.points.length) {
    return false;
  }
  for (var i = 1; i < bi.length; i++) {
    if (ai[passed + i] - a != bi[i] - b) return false;
  }
  for (var i = 0; i < active.points.length - a; i++) {
    final ap = active.points[a + i], bp = candidate.points[b + i];
    if (ap.lat != bp.lat || ap.lon != bp.lon) return false;
  }
  return true;
}

bool roadDrive(MapRoute route) =>
    route.ok &&
    route.mode == 'drive' &&
    route.routing == 'road' &&
    route.segments.isNotEmpty &&
    route.segments.every((s) => s.isRoad && s.travel == 'drive');

Object? _freeze(Object? json) => switch (json) {
  Map<String, dynamic>() => Map<String, dynamic>.unmodifiable(json.map((k, v) => MapEntry(k, _freeze(v)))),
  List() => List<Object?>.unmodifiable(json.map(_freeze)),
  _ => json,
};

class _HazardCache {
  const _HazardCache(this.revision, this.at, this.until, this.matches);
  final int revision;
  final DateTime at;
  final DateTime? until;
  final List<RouteHazard> matches;
}

class _RouteLine {
  _RouteLine(this.route) {
    final points = route.points;
    for (var i = 1; i < points.length; i++) {
      meters.add(meters.last + _distance(points[i - 1], points[i]));
    }
    final maneuvers = route.maneuvers;
    var previous = -1;
    for (final m in maneuvers) {
      if (m.beginIndex < 0 ||
          m.beginIndex < previous ||
          m.endIndex < m.beginIndex ||
          m.endIndex >= points.length ||
          m.durationS < 0) {
        valid = false;
        return;
      }
      previous = m.beginIndex;
      if (m.type == 'via') viaIndexes.add(m.beginIndex);
    }
    valid = points.length >= 2 && total > 0 && maneuvers.isNotEmpty && viaIndexes.length == route.via.length;
    if (!valid) return;
    _tailS = List.filled(maneuvers.length + 1, 0);
    for (var i = maneuvers.length - 1; i >= 0; i--) {
      _tailS[i] = _tailS[i + 1] + maneuvers[i].durationS;
    }
  }

  final MapRoute route;
  final meters = <double>[0];
  final viaIndexes = <int>[];
  late final bool valid;
  late final List<double> _tailS;

  double get total => meters.last;
  double legEnd(int reached) => reached < viaIndexes.length ? meters[viaIndexes[reached]] : total;
  double legStart(int reached) =>
      reached > 0 && reached <= viaIndexes.length ? meters[viaIndexes[reached - 1]] : 0;
  double at(Maneuver m) => meters[m.beginIndex];

  int _segment(double m) {
    var lo = 0, hi = meters.length - 1;
    while (lo + 1 < hi) {
      final mid = (lo + hi) ~/ 2;
      if (meters[mid] > m) {
        hi = mid;
      } else {
        lo = mid;
      }
    }
    return lo;
  }

  GeoPoint pointAt(double m) {
    final i = _segment(m);
    final a = route.points[i], b = route.points[i + 1];
    final span = meters[i + 1] - meters[i];
    final t = span > 0 ? ((m - meters[i]) / span).clamp(0.0, 1.0) : 0.0;
    return GeoPoint(a.lat + (b.lat - a.lat) * t, a.lon + (_lonDelta(b.lon - a.lon)) * t);
  }

  int _maneuverIndex(double m) {
    final mans = route.maneuvers;
    var lo = 0, hi = mans.length;
    final last = mans.last;
    if (hi > 1 && meters[last.endIndex] <= at(last) + 1e-6) hi--;
    while (lo + 1 < hi) {
      final mid = (lo + hi) ~/ 2;
      if (at(mans[mid]) > m + 1e-6) {
        hi = mid;
      } else {
        lo = mid;
      }
    }
    return lo;
  }

  Maneuver maneuverAt(double m) => route.maneuvers[_maneuverIndex(m)];

  // As in ActiveRoute::progress: the partial current maneuver plus its tail.
  double remainingS(double m) {
    final i = _maneuverIndex(m);
    final cur = route.maneuvers[i];
    final end = meters[cur.endIndex];
    final span = end - at(cur);
    final fracLeft = span > 0 ? ((end - m) / span).clamp(0.0, 1.0) : 0.0;
    return cur.durationS * fracLeft + _tailS[i + 1];
  }

  double bearingAt(double m) {
    final a = pointAt(math.max(0, m - 8)), b = pointAt(math.min(total, m + 8));
    final dx = _lonDelta(b.lon - a.lon) * math.cos(a.lat * math.pi / 180);
    return math.atan2(dx, b.lat - a.lat) * 180 / math.pi;
  }

  ({double at, double offset})? project(GeoPoint p, double from, double to) {
    final lo = math.max(0.0, from), hi = math.min(total, to);
    if (lo > hi) return null;
    final scale = math.cos(p.lat * math.pi / 180);
    const mPerDegree = 6371008.8 * math.pi / 180;
    double best = double.infinity, bestAt = lo;
    for (var i = _segment(lo); i + 1 < meters.length && meters[i] <= hi; i++) {
      final a = route.points[i], b = route.points[i + 1];
      final x = _lonDelta(a.lon - p.lon) * scale * mPerDegree, y = (a.lat - p.lat) * mPerDegree;
      final dx = _lonDelta(b.lon - a.lon) * scale * mPerDegree, dy = (b.lat - a.lat) * mPerDegree;
      final span = meters[i + 1] - meters[i], len2 = dx * dx + dy * dy;
      if (span <= 0 || len2 <= 0) continue;
      final t = (-(x * dx + y * dy) / len2).clamp(
        math.max(0.0, (lo - meters[i]) / span),
        math.min(1.0, (hi - meters[i]) / span),
      );
      final east = x + t * dx, north = y + t * dy;
      final offsetSq = east * east + north * north;
      if (offsetSq < best) {
        best = offsetSq;
        bestAt = meters[i] + t * span;
      }
    }
    return (at: bestAt, offset: math.sqrt(best));
  }

  bool ambiguous(double at, int leg) {
    final p = pointAt(at);
    return (project(p, legStart(leg), at - 150)?.offset ?? double.infinity) <= _commonM ||
        (project(p, at + 150, legEnd(leg))?.offset ?? double.infinity) <= _commonM;
  }
}

double _lonDelta(double delta) => (delta + 180) % 360 - 180;

double _distance(GeoPoint a, GeoPoint b) => distanceM(LL(a.lat, a.lon), LL(b.lat, b.lon));

bool _sameDirection(double a, double b) => _lonDelta(a - b).abs() <= 65;

bool _action(String type) =>
    type.isNotEmpty &&
    !type.startsWith('start') &&
    !type.startsWith('destination') &&
    !const {'continue', 'none', 'becomes', 'via'}.contains(type);

Set<String> _streetKeys(Maneuver m) => {
  for (final street in [...m.streets, ...m.beginStreets])
    if (street.text.trim().isNotEmpty) street.text.trim().toLowerCase(),
};

bool _sharesRoad(Maneuver a, Maneuver b) => _streetKeys(a).intersection(_streetKeys(b)).isNotEmpty;

bool _enoughLead(_RouteLine line, double from, double to, double? speed, double minM, double minS) =>
    to - from >= minM && _leadSeconds(line, from, to, speed) >= minS;

double _leadSeconds(_RouteLine line, double from, double to, double? speed) {
  final planned = line.remainingS(from) - line.remainingS(to);
  if (speed == null || speed <= 0) return planned;
  return math.min(planned, (to - from) / speed);
}

class _Branch {
  const _Branch(this.active, this.candidate, this.activeForkM, this.candidateForkM, this.road, this.start);
  final _RouteLine active;
  final _RouteLine candidate;
  final double activeForkM;
  final double candidateForkM;
  final String road;
  final (double, double) start;
  _Branch retain(MapRoute route) =>
      _Branch(active, _RouteLine(route), activeForkM, candidateForkM, road, start);

  (double, double)? positionAt(Fix fix, double expectedActiveM) {
    final point = GeoPoint(fix.lat, fix.lon);
    final a = active.project(point, math.max(start.$1 - 30, expectedActiveM - 35), expectedActiveM + 35);
    if (a == null || a.offset > _maxOffsetM || a.at >= activeForkM) return null;
    final expectedCandidate = start.$2 + a.at - start.$1;
    final b = candidate.project(point, expectedCandidate - 50, expectedCandidate + 50);
    if (b == null ||
        b.offset > _maxOffsetM ||
        b.at >= candidateForkM ||
        _distance(active.pointAt(a.at), candidate.pointAt(b.at)) > _commonM ||
        !_sameDirection(active.bearingAt(a.at), candidate.bearingAt(b.at)) ||
        (fix.heading != null && !_sameDirection(fix.heading!, active.bearingAt(a.at)))) {
      return null;
    }
    return (a.at, b.at);
  }

  (double, double) lead((double, double) at, double? speed) => (
    math.min(activeForkM - at.$1, candidateForkM - at.$2),
    math.min(
      _leadSeconds(active, at.$1, activeForkM, speed),
      _leadSeconds(candidate, at.$2, candidateForkM, speed),
    ),
  );
}

_Branch? _findBranch(_RouteLine active, _RouteLine candidate, RouteChoicePosition position) {
  final from = position.progress.distanceAlongM;
  final leg = position.progress.stopsReached;
  final aEnd = active.legEnd(leg), bEnd = candidate.legEnd(0);
  if (from < active.legStart(leg) || from >= aEnd || bEnd < _leadOfferM || active.ambiguous(from, leg)) {
    return null;
  }
  final b = candidate.project(active.pointAt(from), 0, 50);
  if (b == null ||
      b.offset > _commonM ||
      !_sameDirection(active.bearingAt(from), candidate.bearingAt(b.at)) ||
      candidate.ambiguous(b.at, 0)) {
    return null;
  }
  final aStreet = _streetKeys(active.maneuverAt(from));
  final bStreet = _streetKeys(candidate.maneuverAt(b.at));
  if (aStreet.isNotEmpty && bStreet.isNotEmpty && aStreet.intersection(bStreet).isEmpty) return null;

  // Walk forward in route order. A crossing or parallel section that comes
  // back within the buffer breaks the separation run.
  final start = (from, b.at);
  var shared = start;
  (double, double)? firstDeparture;
  double? separatedAt;
  for (var m = from + _stepM; m <= aEnd; m += _stepM) {
    final expected = shared.$2 + (m - shared.$1);
    if (expected > bEnd + _stepM) break;
    final hit = candidate.project(active.pointAt(m), shared.$2, math.min(bEnd, expected + 2 * _stepM));
    final offset = hit?.offset ?? double.infinity;
    if (offset <= _separationM) {
      separatedAt = null;
      if (offset <= _commonM && _sameDirection(active.bearingAt(m), candidate.bearingAt(hit!.at))) {
        shared = (m, hit.at);
      }
      continue;
    }
    separatedAt ??= m;
    firstDeparture ??= shared;
    if (m - separatedAt < _separationRunM) continue;

    // Confirm the alternate also takes a distinct road for this distance. A
    // short connector or ramp cannot qualify by projecting onto a long mainline.
    if (!_candidateSeparates(active, candidate, shared, aEnd, bEnd)) {
      return null;
    }
    if (active.ambiguous(shared.$1, leg) || candidate.ambiguous(shared.$2, 0)) {
      return null;
    }
    var forks = firstDeparture;
    for (final (line, other, startM, forkM, otherFrom) in [
      (active, candidate, from, shared.$1, b.at),
      (candidate, active, b.at, shared.$2, from),
    ]) {
      for (final man in line.route.maneuvers) {
        final at = line.at(man);
        if (at <= startM || !_action(man.type)) continue;
        if (at >= forkM) break;
        final hit = other.project(line.pointAt(at), otherFrom, otherFrom + at - startM + 50);
        if (hit == null || hit.offset > _commonM) continue;
        final sameTurn = other.route.maneuvers.any(
          (m) => m.type == man.type && (other.at(m) - hit.at).abs() <= _stepM && _sharesRoad(man, m),
        );
        if (!sameTurn) {
          forks = identical(line, active)
              ? (math.min(forks.$1, at), math.min(forks.$2, hit.at))
              : (math.min(forks.$1, hit.at), math.min(forks.$2, at));
          break;
        }
      }
    }
    // Name the first distinguishing road, using the region after the branch
    // where the two lines are far enough apart to identify their streets.
    final aMan = active.maneuverAt(separatedAt);
    for (var cm = shared.$2 + _stepM; cm <= math.min(bEnd, expected); cm += _stepM) {
      final cMan = candidate.maneuverAt(cm);
      final road = shownRoad(cMan.streets)?.trim();
      if (road == null || road.isEmpty || _sharesRoad(aMan, cMan)) continue;
      return _Branch(active, candidate, forks.$1, forks.$2, road, start);
    }
    return null;
  }
  return null;
}

bool _candidateSeparates(
  _RouteLine active,
  _RouteLine candidate,
  (double, double) shared,
  double aEnd,
  double bEnd,
) {
  double? separatedAt;
  // The active run has been found. Only its part around the departure is
  // relevant here, so unrelated later crossings can't qualify this branch.
  final limit = math.min(bEnd, shared.$2 + 2 * _separationRunM + 2 * _stepM);
  for (var m = shared.$2 + _stepM; m <= limit; m += _stepM) {
    final hi = math.min(aEnd, shared.$1 + m - shared.$2 + 2 * _stepM);
    final offset = active.project(candidate.pointAt(m), shared.$1, hi)?.offset ?? double.infinity;
    if (offset <= _separationM) {
      separatedAt = null;
    } else {
      separatedAt ??= m;
      if (m - separatedAt >= _separationRunM) return true;
    }
  }
  return false;
}
