part of 'nav_state.dart';

class _NavChoiceSession {
  static int _nextOwner = 0;
  final int owner = ++_nextOwner;
  int driveEpoch = 0;
  int planRevision = 0;
  int requestSeq = 0;

  RouteChoiceState state = RouteChoiceState.idle;
  RouteChoicePosition? position;
  _ChoiceRequest? request;
  Completer<List<RouteChoiceOffer>>? checking;
  List<RouteChoiceOffer> offers = const [];
  RouteChoiceOffer? applying;
  Timer? expiry;
  Object? data;
  bool visible = false;
  bool powerLimited = false;
  bool overviewJoined = false;

  bool clear() {
    requestSeq++;
    final changed = state != RouteChoiceState.idle;
    state = RouteChoiceState.idle;
    request = null;
    checking?.complete(const []);
    checking = null;
    overviewJoined = false;
    offers = const [];
    applying = null;
    expiry?.cancel();
    expiry = null;
    return changed;
  }
}

class _ChoiceRequest {
  const _ChoiceRequest({
    required this.epoch,
    required this.revision,
    required this.seq,
    required this.route,
    required this.position,
    required this.destination,
    required this.stops,
    required this.ahead,
    required this.via,
    required this.avoidHighways,
    required this.avoidTolls,
    required this.data,
    required this.events,
    required this.origin,
    required this.trigger,
  });

  final int epoch;
  final int revision;
  final int seq;
  final MapRoute route;
  final RouteChoicePosition position;
  final MapPlace destination;
  final List<MapPlace> stops;
  final List<int> ahead;
  final List<Map<String, dynamic>> via;
  final bool avoidHighways;
  final bool avoidTolls;
  final Object? data;
  final int events;
  final RouteChoiceOrigin origin;
  final RouteChoiceTrigger? trigger;
}

extension _NavRouteChoices on NavState {
  bool _invalidateChoice() => _choice.clear();

  Object? get _currentChoiceData => (routeChoiceData?.call(), placesBuild?.call());

  void _onRouteChoiceData() {
    final data = _currentChoiceData;
    if (_choice.data == data) return;
    _choice.data = data;
    _choices.coverageChanged();
    if (_invalidateChoice()) _notifyChoice();
  }

  bool _choiceEligible(MapRoute r, RouteChoicePosition p) =>
      !_disposed &&
      guiding &&
      !_ending &&
      !arrived &&
      !rerouting &&
      !routing &&
      backend.available &&
      mode == 'drive' &&
      roadDrive(r) &&
      selected != null &&
      p.progress.routeId == r.routeId &&
      p.reliableAt(_clock()) &&
      (routeChoiceData == null || routeChoiceData?.call() != null) &&
      _choiceStopsAgree(p.progress, r);

  bool _choiceStopsAgree(MapProgress p, MapRoute r) {
    final reached = p.stopsReached;
    if (reached < 0 || reached > _routeStops.length || _routeStops.length != r.via.length) {
      return false;
    }
    final ahead = _aheadIndexes();
    return listEquals(ahead, _routeStops.skip(reached).toList()) &&
        _routeStops.take(reached).every(_proximityPassedStops.contains);
  }

  bool _requestCurrent(_ChoiceRequest request, {bool requireFreshFix = true}) {
    final latest = _choice.position;
    return latest != null &&
        (!requireFreshFix || _choiceEligible(request.route, latest)) &&
        identical(_choice.request, request) &&
        request.epoch == _choice.driveEpoch &&
        request.revision == _choice.planRevision &&
        request.seq == _choice.requestSeq &&
        identical(route, request.route) &&
        identical(selected, request.destination) &&
        listEquals(stops, request.stops) &&
        listEquals(_aheadIndexes(), request.ahead) &&
        request.avoidHighways == _sendAvoidHighways &&
        request.avoidTolls == _sendAvoidTolls &&
        request.data == _currentChoiceData &&
        request.events == _choices.eventRevision &&
        latest.progress.stopsReached == request.position.progress.stopsReached;
  }

  Future<List<RouteChoiceOffer>> _requestChoice() {
    final pending = _choice.checking;
    if (pending != null) {
      _choice.overviewJoined = true;
      return pending.future;
    }
    if (_choice.state == RouteChoiceState.applying) {
      return Future.value(const []);
    }
    _checkChoiceOnFix(lastFix);
    final offers = routeOffers;
    if (offers.isNotEmpty) return Future.value(offers);
    final r = route;
    final p = _choice.position;
    if (r == null || p == null || !_choiceEligible(r, p) || !_choices.beginManual()) {
      return Future.value(const []);
    }
    return _startChoice(r, p, RouteChoiceOrigin.overview);
  }

  void _maybeCheckChoices() {
    if (!automaticRouteChoices || _choice.state != RouteChoiceState.idle) {
      return;
    }
    final r = route;
    final p = _choice.position;
    if (r == null || p == null || !identical(lastFix, p.fix) || !_choiceEligible(r, p)) {
      return;
    }
    final trigger = _choices.beginAutomatic(
      r,
      p,
      visible: _choice.visible,
      simulated: _simulated || (simulatedDrive?.call() ?? false),
      powerLimited: _choice.powerLimited,
    );
    if (trigger != null) {
      unawaited(_startChoice(r, p, RouteChoiceOrigin.automatic, trigger: trigger));
    }
  }

  Future<List<RouteChoiceOffer>> _startChoice(
    MapRoute route,
    RouteChoicePosition position,
    RouteChoiceOrigin origin, {
    RouteChoiceTrigger? trigger,
  }) {
    final request = _ChoiceRequest(
      epoch: _choice.driveEpoch,
      revision: _choice.planRevision,
      seq: ++_choice.requestSeq,
      route: route,
      position: position,
      destination: selected!,
      stops: List.unmodifiable(stops),
      ahead: _aheadIndexes(),
      via: _via(skipPassed: true),
      avoidHighways: _sendAvoidHighways,
      avoidTolls: _sendAvoidTolls,
      data: _currentChoiceData,
      events: _choices.eventRevision,
      origin: origin,
      trigger: trigger,
    );
    _choice.data = request.data;
    _choice.request = request;
    _choice.state = RouteChoiceState.checking;
    final done = _choice.checking = Completer<List<RouteChoiceOffer>>();
    _notifyChoice();
    unawaited(_probeChoice(request));
    return done.future;
  }

  Future<void> _probeChoice(_ChoiceRequest request) async {
    var offers = const <RouteChoiceOffer>[];
    var success = false;
    if (!_requestCurrent(request)) {
      _choices.workerBusy = false;
    } else {
      final fix = request.position.fix;
      final started = _clock();
      try {
        final reply = await Future<MapRoute>.sync(
          () => backend.route(
            from: {
              'lat': fix.lat,
              'lon': fix.lon,
              'name': 'Your location',
              if (fix.heading != null) 'heading_deg': fix.heading,
            },
            to: request.destination.toEnd(),
            via: request.via,
            mode: 'drive',
            alternatives: 2,
            avoidHighways: request.avoidHighways,
            avoidTolls: request.avoidTolls,
            driveChoice: true,
            baseRouteId: request.route.routeId,
          ),
        ).whenComplete(() => _choices.workerBusy = false).timeout(routeChoiceJobLimit);
        if (_requestCurrent(request) && _clock().difference(started) <= routeChoiceJobLimit) {
          success = reply.ok || reply.errors.any((e) => e.code == 'no_choice');
          final latest = _choice.position!;
          final origin = _choice.overviewJoined ? RouteChoiceOrigin.overview : request.origin;
          if (origin == RouteChoiceOrigin.overview || _choice.visible) {
            offers = _choices
                .evaluate(
                  active: request.route,
                  reply: reply,
                  originPosition: request.position,
                  latest: latest,
                  origin: origin,
                  requestKey: '${_choice.owner}:${request.epoch}:${request.revision}:${request.seq}',
                  trigger: origin == RouteChoiceOrigin.automatic ? request.trigger : null,
                )
                .where((o) => _choices.current(o, latest, newerFix: lastFix))
                .toList();
          }
        }
      } catch (_) {
        // A probe is optional. Keep guidance along the current route.
      }
    }

    if (!identical(_choice.request, request)) return;
    final current = _requestCurrent(request);
    if (_requestCurrent(request, requireFreshFix: false)) {
      _choices.finishCheck(origin: request.origin, success: success);
    }
    if (!current || offers.isEmpty) {
      _invalidateChoice();
    } else {
      _choices.offered(offers);
      _choice.offers = List.unmodifiable(offers);
      _choice.state = RouteChoiceState.ready;
      _choice.checking!.complete(_choice.offers);
      _choice.checking = null;
      _scheduleChoiceExpiry();
    }
    _notifyChoice();
  }

  void _scheduleChoiceExpiry() {
    _choice.expiry?.cancel();
    final list = _choice.applying == null ? _choice.offers : [_choice.applying!];
    if (list.isEmpty) return;
    final first = list.map((o) => o.expiresAt).reduce((a, b) => a.isBefore(b) ? a : b);
    _choice.expiry = Timer(first.difference(_clock()), () {
      _choice.expiry = null;
      _checkChoiceOnFix(lastFix);
      // The injected clock can move independently of the timer.
      if (_choice.expiry == null) _scheduleChoiceExpiry();
    });
  }

  void _checkChoiceOnFix(Fix? fix) {
    final request = _choice.request;
    if (request == null || _choice.state == RouteChoiceState.checking) return;
    final p = _choice.position;
    if (!_requestCurrent(request) || p == null) {
      if (_invalidateChoice()) _notifyChoice();
      return;
    }
    final applying = _choice.applying;
    if (applying != null) {
      if (!_choices.current(applying, p, newerFix: fix) && _invalidateChoice()) {
        _notifyChoice();
      }
      return;
    }
    final live = _choice.offers.where((o) => _choices.current(o, p, newerFix: fix)).toList();
    if (live.length == _choice.offers.length) return;
    if (live.isEmpty) {
      _invalidateChoice();
    } else {
      _choice.offers = List.unmodifiable(live);
      _scheduleChoiceExpiry();
    }
    _notifyChoice();
  }

  void _onChoiceProgress(Fix fix, MapProgress progress) {
    final p = RouteChoicePosition(fix, progress, leftS ?? progress.remainingS, _speedMps);
    _choice.position = p;
    if (!p.reliableAt(_clock())) {
      _choices.resetTravel();
      _invalidateChoice();
      return;
    }
    if (automaticRouteChoices && !rerouting) _choices.observe(p);
    _checkChoiceOnFix(lastFix);
  }

  Future<RouteChoiceAcceptance> _acceptChoice(String token) async {
    if (_choice.state == RouteChoiceState.applying) {
      return RouteChoiceAcceptance.busy;
    }
    final request = _choice.request;
    final offer = _choice.offers.where((o) => o.token == token).firstOrNull;
    if (request == null || offer == null) return RouteChoiceAcceptance.stale;
    final initial = _choice.position;
    if (initial == null ||
        !_requestCurrent(request) ||
        !_choices.current(offer, initial, newerFix: lastFix)) {
      _checkChoiceOnFix(lastFix);
      return RouteChoiceAcceptance.stale;
    }

    _choice.state = RouteChoiceState.applying;
    _choice.applying = offer;
    _choice.offers = const [];
    _scheduleChoiceExpiry();
    _notifyChoice();
    final candidate = offer.snapshot;
    final deadline = _clock().add(routeChoiceJobLimit);
    bool current() => identical(_choice.applying, offer) && _requestCurrent(request);
    try {
      while (current()) {
        final sentPosition = _choice.position!;
        final fix = lastFix ?? sentPosition.fix;
        final remaining = deadline.difference(_clock());
        if (remaining <= Duration.zero || !_choices.current(offer, sentPosition, newerFix: fix)) {
          break;
        }
        if (!identical(sentPosition.fix, fix)) {
          final progress = _fixProgress;
          if (progress == null) break;
          await progress.timeout(remaining);
          continue;
        }
        _choices.workerBusy = true;
        final validated = await Future<MapProgress>.sync(
          () => backend.progress(
            candidate,
            lat: fix.lat,
            lon: fix.lon,
            accuracyM: fix.accuracyM,
            now: _clock(),
            sendRoute: true,
            reset: true,
          ),
        ).whenComplete(() => _choices.workerBusy = false).timeout(remaining);
        if (!current() ||
            _clock().isAfter(deadline) ||
            !_choices.current(offer, sentPosition, newerFix: fix, validated: validated) ||
            !_choices.current(offer, _choice.position!, newerFix: lastFix)) {
          break;
        }
        // If another fix came into the existing stream during validation, it
        // needs its own check before any route or progress can be installed.
        if (!identical(lastFix, fix) || !identical(_choice.position!.fix, fix)) continue;
        _installChoice(request, candidate, fix, validated);
        return RouteChoiceAcceptance.applied;
      }
      return RouteChoiceAcceptance.stale;
    } catch (_) {
      return current() ? RouteChoiceAcceptance.unavailable : RouteChoiceAcceptance.stale;
    } finally {
      if (identical(_choice.request, request)) {
        _invalidateChoice();
        _notifyChoice();
      }
    }
  }

  void _installChoice(_ChoiceRequest request, MapRoute candidate, Fix fix, MapProgress validated) {
    _choice.planRevision++;
    _rerouteGen++;
    _choices.adopted();
    _invalidateChoice();
    routes = [candidate];
    routeIndex = 0;
    _routeFrom = GeoPoint(request.position.fix.lat, request.position.fix.lon);
    _routeStops = request.ahead;
    _routeStarted = true;
    _quietOpening = false;
    _sendRoute = false;
    _blend.reset();
    _blendLeft = _blend.update(
      at: _clock(),
      distanceAlongM: validated.distanceAlongM,
      planLeftS: validated.remainingS,
    );
    _blendFor = progress = validated;
    _speedMps = _speedAlongM = _speedAt = null;
    _trackSpeed(validated);
    _choice.position = RouteChoicePosition(fix, validated, leftS!, _speedMps);
    if (identical(_pendingFix, fix)) _pendingFix = null;
    voice.setNotes(const []);
    _engine = _makeEngine(candidate);
    for (final line in _engine!.update(validated, now: _clock())) {
      _say(line);
    }
    onChoiceElevation?.call(candidate);
    _notifyChoice();
  }
}
