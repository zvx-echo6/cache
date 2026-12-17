part of 'nav_state.dart';

const _choiceCandidateLimit = 3;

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
  RouteChoiceOffer? offer;
  List<MapRoute> comparison = const [];
  RouteChoiceOffer? applying;
  Timer? expiry;
  Object? data;
  bool visible = false;
  bool carVisible = false;
  bool get visibleOnAnySurface => visible || carVisible;
  bool powerLimited = false;
  final Set<RouteChoiceSurface?> overview = {};

  bool clear() {
    requestSeq++;
    final changed = state != RouteChoiceState.idle;
    state = RouteChoiceState.idle;
    request = null;
    checking?.complete(const []);
    checking = null;
    overview.clear();
    offer = null;
    comparison = const [];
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
  Map<String, Object> get incidents => trigger?.incidents ?? const {};
}

extension _NavRouteChoices on NavState {
  bool _invalidateChoice() {
    voice.cancelPendingExtra();
    return _choice.clear();
  }

  void _choiceSurfaceChanged() {
    if (_disposed || !_choice.visibleOnAnySurface) return;
    _checkChoiceOnFix(lastFix);
    if (routeChoice != null && progress != null) _sayCallout(progress!);
    _maybeCheckChoices();
  }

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
      supportsLiveNavigation &&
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
        _routeStops.take(reached).every(_confirmedPassedStops.contains);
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

  Future<List<RouteChoiceOffer>> _requestChoice(RouteChoiceSurface? surface) {
    final pending = _choice.checking;
    if (pending != null) {
      _choice.overview.add(surface);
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
    _choice.overview.add(surface);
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
      visible: _choice.visibleOnAnySurface,
      simulated: _simulated || (simulatedDrive?.call() ?? false),
      powerLimited: _choice.powerLimited || (routeChoicePowerLimited?.call() ?? false),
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
    var candidates = const <RouteChoiceOffer>[];
    bool? success;
    if (!_requestCurrent(request)) {
      _choices.workerBusy = false;
    } else {
      final fix = request.position.fix;
      final started = _clock();
      try {
        // The probe counts as a route request and owns a separate, short-lived router.
        final reply = await _trackRouteCall(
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
            alternatives: _choiceCandidateLimit - 1,
            avoidHighways: request.avoidHighways,
            avoidTolls: request.avoidTolls,
            driveChoice: true,
            baseRouteId: request.route.routeId,
          ),
          usesMainRouter: false,
        ).whenComplete(() => _choices.workerBusy = false).timeout(routeChoiceJobLimit);
        if (_requestCurrent(request) && _clock().difference(started) <= routeChoiceJobLimit) {
          final latest = _choice.position!;
          final hasOverview = _choice.overview.isNotEmpty;
          final origin = hasOverview ? RouteChoiceOrigin.overview : request.origin;
          if (hasOverview || (origin == RouteChoiceOrigin.automatic && _choice.visibleOnAnySurface)) {
            final evaluated = _choices.evaluate(
              active: request.route,
              reply: reply,
              originPosition: request.position,
              latest: latest,
              origin: origin,
              requestKey: '${_choice.owner}:${request.epoch}:${request.revision}:${request.seq}',
              trigger: origin == RouteChoiceOrigin.automatic ? request.trigger : null,
              comparisonLimit: _choiceCandidateLimit,
            );
            candidates = evaluated.where((o) => _choices.current(o, latest, newerFix: lastFix)).toList();
            // A newer fix can invalidate every candidate before its own progress reply arrives.
            if (evaluated.isEmpty || candidates.isNotEmpty) {
              success = reply.ok || reply.errors.any((e) => e.code == 'no_choice');
            }
          }
        } else if (_requestCurrent(request)) {
          success = false;
        }
      } catch (error) {
        // The native slot may still be held by a different probe. Only routing failures affect backoff.
        if (error is! CacheSearchException || error.code != 'busy') success = false;
      }
    }

    if (!identical(_choice.request, request)) return;
    final current = _requestCurrent(request);
    if (success != null && (success ? current : _requestCurrent(request, requireFreshFix: false))) {
      _choices.finishCheck(origin: request.origin, success: success, incidents: request.incidents);
    }
    if (!current || candidates.isEmpty) {
      _invalidateChoice();
    } else {
      final offer = _choice.offer = candidates.first;
      _choice.comparison = List.unmodifiable(candidates.map((o) => o.snapshot));
      final offered = List<RouteChoiceOffer>.unmodifiable([offer]);
      _choices.offered(offered);
      _choice.state = RouteChoiceState.ready;
      _choice.checking!.complete(offered);
      _choice.checking = null;
      _choice.overview.clear();
      _scheduleChoiceExpiry();
      if (offer.origin == RouteChoiceOrigin.automatic) {
        _sayCallout(_choice.position!.progress);
      }
    }
    _notifyChoice();
  }

  void _scheduleChoiceExpiry() {
    _choice.expiry?.cancel();
    final offer = _choice.applying ?? _choice.offer;
    if (offer == null) return;
    _choice.expiry = Timer(offer.expiresAt.difference(_clock()), () {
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
    final offer = _choice.applying ?? _choice.offer;
    if (offer != null && !_choices.current(offer, p, newerFix: fix) && _invalidateChoice()) {
      _notifyChoice();
    }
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
      return _choice.applying?.token == token ? RouteChoiceAcceptance.busy : RouteChoiceAcceptance.stale;
    }
    final request = _choice.request;
    final offer = _choice.offer;
    if (request == null || offer == null || offer.token != token) return RouteChoiceAcceptance.stale;
    final initial = _choice.position;
    if (initial == null ||
        !_requestCurrent(request) ||
        !_choices.current(offer, initial, newerFix: lastFix)) {
      _checkChoiceOnFix(lastFix);
      return RouteChoiceAcceptance.stale;
    }

    _choice.state = RouteChoiceState.applying;
    _choice.applying = offer;
    _choice.offer = null;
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
        _installChoice(request, offer, candidate, fix, validated);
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

  void _installChoice(_ChoiceRequest request, RouteChoiceOffer offer, MapRoute candidate, Fix fix, MapProgress validated) {
    final oldEngine = _engine!;
    final oldProgress = progress!;
    final speed = _speedMps;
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
    unawaited(_stopSpeech().catchError((Object _) {}));
    voice.replaceRoute();
    final engine = _engine = _makeEngine(candidate);
    if (offer.sharesUpcomingTurn(oldProgress, validated)) {
      engine.carryCompletedStage(oldEngine, from: oldProgress.next!.index, to: validated.next!.index);
    }
    final now = _clock();
    final turnDue = engine.turnPromptDue(validated, speed);
    final turnQueued = _sayTurns(engine, validated, now, speed);
    if (voiceOn && !turnDue && !turnQueued) {
      final confirm = 'Now via ${offer.road}.';
      final untilTurn = engine.secondsToNextPrompt(validated, speed);
      if (untilTurn == null || untilTurn >= voice.spokenLength(confirm).inMilliseconds / 1000 + VoiceScheduler.protectBefore.inSeconds) {
        voice.turnPromptSaid(confirm, now);
        _say(confirm);
      }
    }
    onChoiceElevation?.call(candidate);
    _notifyChoice();
  }

  void _sayCallout(MapProgress progress) {
    final offer = routeChoice;
    final now = _clock();
    final proposal = _choiceVoice(offer);
    final extra = _engine?.calloutLine(progress, now: now, speedMps: _speedMps, routeChoice: proposal);
    if (extra == null) return;
    if (offer != null && proposal != null && voice.awaitingExtra(proposal)) {
      final length = voice.spokenLength(extra);
      _say(extra, isCurrent: () => !_disposed && _choice.visibleOnAnySurface && routeChoice?.token == offer.token &&
          !_clock().add(length).isAfter(offer.expiresAt),
          onResult: (delivered) => voice.extraPlaybackFinished(proposal, _clock(), delivered: delivered));
    } else {
      _say(extra);
    }
  }

  VoiceExtra? _choiceVoice(RouteChoiceOffer? offer) {
    if (offer == null || offer.origin != RouteChoiceOrigin.automatic || !_choice.visibleOnAnySurface ||
        voice.level.index < VoiceLevel.landmarks.index) {
      return null;
    }
    final minutes = fmt.spokenDuration(offer.displayDeltaMinutes.abs() * 60);
    final eventId = offer.eventId;
    final String text;
    if (eventId != null && !voice.hazardWasAnnounced(eventId)) {
      final tradeoff = switch (offer.deltaS) {
        > 0 => '$minutes longer.',
        < 0 => '$minutes faster.',
        _ => 'Same travel time.',
      };
      text = '${offer.road} avoids ${offer.incident}. $tradeoff';
    } else {
      text = switch (offer.deltaS) {
        > 0 => '${offer.road} is $minutes longer.',
        < 0 => '${offer.road} could save $minutes.',
        _ => '${offer.road} takes the same time.',
      };
    }
    return VoiceExtra(
      id: 'route-choice:${offer.token}', rank: rankRoadNote, sub: -1, text: text,
      startM: 0, latestM: offer.forkM, expiresAt: offer.expiresAt,
    );
  }
}
