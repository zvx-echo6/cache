import 'dart:async';
import 'dart:convert';

import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;

import '../maps/maps_state.dart';
import '../nav/elevation/route_elevation.dart';
import '../maps/palette/map_palette.dart';
import '../maps/ui/map_assets.dart';
import '../nav/nav_geojson.dart';
import '../nav/nav_state.dart';
import '../nav/route_choices.dart';
import '../nav/saved_first.dart';
import '../nav/speaker.dart';
import 'car_answer.dart';
import '../platform/app_log.dart';
import '../theme.dart';
import 'car_drive.dart';
import 'car_nearest.dart';
import 'car_overlay.dart';
import 'car_places.dart';
import 'car_pins.dart';
import 'car_trip.dart';
import 'phone_drive.dart';

/// The car screen's link to the phone's guidance (Android Auto, the native side is app/android/.../car; and CarPlay in an
/// iPhone build made with it, the native side is app/ios/Runner/CarPlay).
///
/// One guidance runs, the phone's [NavState]. The car shows it ([carTrip], pushed as it changes) and asks it for things: places
/// to go to, directions, start, stop, mute, a test drive. Nothing is worked out twice: routes go to the same core through the
/// same [NavState] the phone screen uses, so a route started in the car shows on the phone and the other way round. Saved places
/// and the place search are read on a core handle of their own ([places]), so they never wait behind library work.
///
/// [connected] is true while a car screen is attached. It is the hook for the phone's own view while connected (later: the
/// phone shows the opposite view to the car's); today the phone just keeps working as it does.
class CarBridge {
  CarBridge({
    required this.nav,
    required this.maps,
    required this.drive,
    this.elevation,
    this.theme,
    this.themeChosen,
    this.overlay,
    this.settings,
    this.phoneDrive,
    this.carries,
    MethodChannel? channel,
    Future<String> Function()? glyphs,
    this.ready,
    this.onConnected,
    this.onCarSeen,
    this.pins,
    this.places,
    this.throttle = const Duration(milliseconds: 250),
    this.diagnostics,
  })  : _channel = channel ?? const MethodChannel('co.cache/car'),
        _glyphs = glyphs ?? MapAssets.glyphsUrl;

  final DiagnosticRecorderGetter? diagnostics;
  final NavState nav;
  final MapsState maps;
  final CarDriveSource drive;

  /// The app-level elevation of the route shown (one for the phone's Maps screen and the car); null: the car draws no climb card.
  final RouteElevation? elevation;

  /// The phone's chosen theme, and whether the person has picked one (AppState.themeChosen; null: picked). Picked, the car's
  /// map style and its pieces follow the theme day and night; not yet, the car's own day and night (car_overlay.dart, carTheme).
  final CacheThemeId Function()? theme;
  final bool Function()? themeChosen;

  /// The car's own day or night, as the car last said it with its style request (most cars start in their dark setting).
  bool _carDark = true;

  /// The theme the car shows now ([carTheme]).
  CacheThemeId get carShows =>
      carTheme(chosen: theme?.call() ?? CacheThemeId.dark, themeChosen: themeChosen?.call() ?? true, carDark: _carDark);

  /// The `overlay` part of the trip ([carOverlaySwitches]); null: `phoneDrive` false. [settings] tells the bridge when they may have changed, so the car
  /// has the new trip within one update.
  final Map<String, bool> Function()? overlay;
  final Listenable? settings;

  /// Changes when the phone's drive screen starts or stops showing to a person (the value itself goes out in [overlay], as
  /// `phoneDrive`). The trip goes to the car at once on every change, with no throttle of its own: the pause and the fade
  /// before the car acts on it are the car's.
  final Listenable? phoneDrive;

  /// Where the car carries the route mini map and the elevation, as the car side last reported it (`extras`); back to
  /// [CarExtras.never] (absent) when the car disconnects.
  final ValueNotifier<CarExtras>? carries;
  final MethodChannel _channel;
  final Future<String> Function() _glyphs;
  final Duration throttle;

  /// Resolves once the search core is open. The car can start Cache with the phone app closed: directions, start and stops wait
  /// for the core (at most [readyWait]) instead of answering empty; so do saved places and search when there is no [places].
  final Future<void> Function()? ready;

  /// The car's saved places and place search on a handle of their own (car_places.dart): they wait neither for the main core
  /// to open its libraries nor behind its library work. Null, or when it fails: through [nav]'s backend, after [ready].
  final CarPlaces? places;
  static const Duration readyWait = Duration(seconds: 30);

  /// Called when a car screen attaches: the app reads a current position (the car may have started Cache with the phone app
  /// closed, when nothing else has read one yet).
  final Future<void> Function()? onConnected;

  /// Called each time a car screen attaches: the app notes that a car was seen (the one-time voice search card waits for it).
  final void Function()? onCarSeen;

  /// The phone map's pins for the car's map (car_pins.dart); null: the car's map draws none.
  final CarPins? pins;

  Future<void> _ready({DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) async {
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carReadyWait);
    try {
      final r = ready;
      if (r == null) return;
      try {
        await r().timeout(readyWait);
      } catch (e) {
        _carFailure(span, e);
        // Not open in time: answer with what there is.
      }
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  /// True while the car screen is attached (see the class comment).
  final ValueNotifier<bool> connected = ValueNotifier(false);

  StreamSubscription<NavEvent>? _events;
  Timer? _pushTimer;
  String? _lastTrip;
  String? _lastRouteSig;
  String? _lastComparisonToken;
  String? _lastStyleKey;
  bool _answeringStyle = false;
  bool _started = false;
  int _diagnosticConnection = 0;
  _CarSendFailureGate? _sendFailureGate;

  CarSendScope _captureScope(DiagnosticRecorderGetter? getter) {
    final recorder = diagnosticRecorder(getter);
    return CarSendScope._(recorder, _failureGate(recorder));
  }

  _CarSendFailureGate? _failureGate(DiagnosticRecorder? recorder) {
    if (recorder == null) return null;
    var gate = _sendFailureGate;
    if (gate == null || gate.connection != _diagnosticConnection || !identical(gate.owner.target, recorder)) {
      gate = _CarSendFailureGate(recorder, _diagnosticConnection);
      _sendFailureGate = gate;
    }
    return gate;
  }

  /// Places the car was last shown, by id, so a tap in the car picks the very place the phone found.
  final Map<String, MapPlace> _shown = {};

  Future<void> start() async {
    final source = _captureScope(diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carBridgeStart);
    try {
      if (_started) return;
      _started = true;
      _channel.setMethodCallHandler(_onCall);
      nav.addListener(_schedule);
      nav.location.addListener(_onLocation);
      elevation?.addListener(_schedule);
      settings?.addListener(_onSettings);
      phoneDrive?.addListener(_onPhoneDrive);
      _lastTheme = carShows;
      maps.addListener(_onMaps);
      _events = nav.events.listen(_onEvent);
      pins?.bind(connected: connected, send: _send);
      try {
        // The native side may have a car session already (the car started the app): it answers with whether it does.
        final r = await _channel.invokeMethod<Object?>('hello');
        if (r is Map && r['connected'] == true) {
          _setConnected(true, sendScope: source);
          nav.setCarRouteChoiceVisible(r['routeChoiceVisible'] == true);
        }
      } on MissingPluginException catch (e) {
        _carFailure(span, e);
        // No car side on this platform or in this build (the tests): nothing to link.
      } on PlatformException catch (e) {
        _carFailure(span, e);
        // Same.
      }
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  void dispose() {
    final source = _captureScope(diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carBridgeClose);
    try {
      _pushTimer?.cancel();
      nav.removeListener(_schedule);
      nav.closeRouteChoiceOverview(RouteChoiceSurface.car);
      nav.setCarRouteChoiceVisible(false);
      if (_started) nav.location.removeListener(_onLocation);
      elevation?.removeListener(_schedule);
      settings?.removeListener(_onSettings);
      phoneDrive?.removeListener(_onPhoneDrive);
      maps.removeListener(_onMaps);
      _events?.cancel();
      pins?.dispose();
      unawaited(places?.close());
      if (_started) _channel.setMethodCallHandler(null);
      _started = false;
      connected.dispose();
      _sendFailureGate = null;
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  void _setConnected(bool on, {DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) {
    if (connected.value == on) return;
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carConnection);
    try {
      _diagnosticConnection++;
      connected.value = on;
      _lastTrip = null;
      _lastRouteSig = null;
      _lastComparisonToken = null;
      _pushedState = null;
      if (on) {
        _schedule();
        // The tile server may have lost its socket while the app was in the back: a new port reloads the car's map ([_onMaps]).
        unawaited(maps.engine.recheckServer());
        onCarSeen?.call();
        final c = onConnected;
        if (c != null) unawaited(c().catchError((Object e) { _carFailure(_carSpan(recorder, DiagnosticSuboperation.carConnection), e); }));
        // Saved places the car asked for before the core was open: tell it to ask again once it is.
        unawaited(_ready(sendScope: source).then((_) => _send('savedChanged', null, sendScope: source)));
      } else {
        _pushTimer?.cancel();
        _pushTimer = null;
        nav.closeRouteChoiceOverview(RouteChoiceSurface.car);
        nav.setCarRouteChoiceVisible(false);
        carries?.value = CarExtras.never;
        // The car's own handle goes with the car; its next call opens it again.
        unawaited(places?.close());
        // The car went away. A real drive goes on: the phone keeps guiding, and the car shows it again when it connects again
        // (the trip is pushed on connecting). A simulated test drive is the deliberate exception: it exists only for the car
        // (Google's review asks for it through the car), so it ends with the car session and the phone is back on its real
        // position.
        final testDrive = drive.simulating;
        drive.simulate = false;
        if (testDrive && nav.guiding) unawaited(nav.end(diagnostics: () => recorder));
        if (nav.phase == NavPhase.previewing && nav.route == null) nav.cancelDirections();
      }
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  // ---- pushing to the car ------------------------------------------------------------------------------------

  (NavPhase, int, RouteChoiceState, String?)? _pushedState;
  (NavPhase, int, RouteChoiceState, String?) get _pushState =>
      (nav.phase, nav.routePlanRevision, nav.routeChoiceState, nav.routeChoice?.token);

  void _schedule() {
    if (!connected.value) return;
    // Guidance starting or ending (or a preview opening or closing) is told at once, whoever ended it (End route on either
    // screen, the car's host, an arrival dismissed): nothing on the car that depends on "guiding" waits for the throttle.
    if (_pushState != _pushedState) {
      _pushTimer?.cancel();
      _pushTimer = null;
      unawaited(push());
      return;
    }
    _pushTimer ??= Timer(throttle, () {
      _pushTimer = null;
      unawaited(push());
    });
  }

  CacheThemeId? _lastTheme;

  /// What makes the car reload its map: the layers it draws (their ids and style signatures) and the pin style; the theme is tracked
  /// on its own ([_onSettings]). The phone's MapsState.styleKey also has each layer's opacity, whether the engine is ready and the
  /// connection count, and those must not reload the car's map: a reconnect would reload it every time the phone regains data, a
  /// not-ready engine has no style to send (the car asks again by itself), and an opacity change waits for the next load (the car
  /// style does draw layers at their opacity; the owner chose not to reload for it).
  String get _carStyleKey => [
        for (final u in maps.uses) u.def.id,
        'pins-${maps.pinStyle.name}',
        // A tile server started again on a new port: the car's map must load its sources from the new one.
        'port${maps.engine.port}',
        for (final l in maps.engine.layers) l.styleSignature,
      ].join(',');

  /// A phone setting changed: a new theme reloads the car's map style (one `styleChanged` for each change; the car asks for the
  /// style again, and a later change replaces a reload still pending there), and the trip goes out again with the new palette.
  void _onSettings() {
    final t = carShows;
    if (t != _lastTheme) {
      _lastTheme = t;
      if (connected.value) unawaited(_send('styleChanged', null));
    }
    _schedule();
  }

  /// The phone's drive screen started or stopped showing: the trip goes out now.
  void _onPhoneDrive() {
    if (!connected.value) return;
    _pushTimer?.cancel();
    _pushTimer = null;
    unawaited(push());
  }

  void _onMaps() {
    if (!connected.value || _answeringStyle) return;
    final key = _carStyleKey;
    if (key == _lastStyleKey) return;
    _lastStyleKey = key;
    unawaited(_send('styleChanged', null));
  }

  /// The phone's position changed. While nothing is guided that position is the car's marker ([snapshot]), and nothing else
  /// tells the car about it: [NavState] does not change when the phone moves. (While guiding, guidance itself changes with
  /// every fix, so the trip goes out from there.)
  void _onLocation() {
    if (!nav.guiding) _schedule();
  }

  void _onEvent(NavEvent e) {
    if (e is NavNotice) unawaited(_send('notice', {'text': e.text}));
  }

  /// The trip as it is now. A detached car has no actionable choice.
  Map<String, dynamic> snapshot() {
    _refreshElevation();
    return _snapshot(connected.value ? nav.routeChoice : null, nav.routePlanRevision);
  }

  void _refreshElevation() {
    elevation?.request(nav.phase == NavPhase.browsing ? null : nav.route, following: nav.guiding);
    final p = nav.progress, r = nav.route;
    if (p != null && r != null) elevation?.positionOnProfile(p.distanceAlongM, r.distanceM);
  }

  Map<String, dynamic> _snapshot(RouteChoiceOffer? choice, int revision) {
    final p = nav.progress;
    // A simulated test drive starts at the route's start, not where the phone is: until its first fix has come the phone's
    // own fix is not the vehicle (the car drew its arrow there, beside the route, for the first frames of the drive). The
    // trip that says guidance has started goes out before the drive itself is running, so the car's request for a test
    // drive ([CarDriveSource.simulate]) counts here as well as a drive that runs.
    final f = nav.lastFix ?? (nav.guiding && (drive.simulating || drive.simulate) ? null : nav.fix);
    // After arrival no progress comes: its matched point is where the vehicle arrived, not where it is, so the fix is drawn.
    final onRoute = nav.guiding && !nav.arrived && p != null && p.onRoute;
    final pos = onRoute ? p.matched : (f == null ? null : GeoPoint(f.lat, f.lon));
    final heading = onRoute ? p.routeBearingDeg.toDouble() : f?.heading;
    return carTrip(nav, position: pos, heading: heading, elevation: elevation?.profile, climbAhead: elevation?.climbAhead, theme: carShows,
        overlay: overlay?.call(), choiceSnapshot: (choice, revision));
  }

  Future<void> push({DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) async {
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    if (!connected.value) return;
    _pushedState = _pushState;
    _refreshElevation();
    final choice = nav.routeChoice;
    final revision = nav.routePlanRevision;
    final trip = _snapshot(choice, revision);
    final text = jsonEncode(trip);
    final shown = nav.phase == NavPhase.browsing ? const <MapRoute>[] : nav.routes;
    final index = nav.routeIndex;
    final active = shown.isEmpty ? null : shown[index.clamp(0, shown.length - 1)];
    final sig = '${nav.phase.name}|$index|${[for (final r in shown) r.routeId].join(',')}';
    final tripChanged = text != _lastTrip;
    final routeChanged = sig != _lastRouteSig;
    final comparisonChanged = choice?.token != _lastComparisonToken;
    _lastTrip = text;
    _lastRouteSig = sig;
    _lastComparisonToken = choice?.token;
    final candidates = comparisonChanged && choice != null ? nav.routeComparisonCandidates : const <MapRoute>[];
    // The channel delivers these calls in issue order. Build and dispatch the same snapshot
    // before awaiting any host reply, so an older route cannot overtake a newer trip.
    await Future.wait([
      if (tripChanged) _send('trip', trip, sendScope: source),
      if (routeChanged) _send('route', {'geojson': jsonEncode(routeGeoJson(shown, index)), 'bounds': active?.bounds}, sendScope: source),
      if (comparisonChanged) _send('routeComparison', {
        'revision': revision,
        'token': choice?.token,
        if (active != null && candidates.isNotEmpty) ...{
          'geojson': jsonEncode(routeGeoJson([active, ...candidates], 0)),
          'bounds': routeComparisonBounds(active, candidates),
        },
      }, sendScope: source, optional: true),
    ]);
  }

  Future<void> _send(String method, Object? args, {DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope, bool optional = false}) async {
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    final connection = _diagnosticConnection;

    try {
      await _channel.invokeMethod<void>(method, args);
    } on MissingPluginException catch (e) {
      if (optional) return;
      source._failed(e);
      if (_started && connection == _diagnosticConnection) _setConnected(false, sendScope: source);
    } on PlatformException catch (e) {
      source._failed(e);
      // The car side went away between the check and the call.
    }
    catch (e) { source._failed(e); rethrow; }
  }

  /// A spoken prompt is about to play. The Android car side takes navigation audio focus for it and answers nothing. The
  /// iPhone car side answers how iOS wants a prompt given at this moment (the audio session's prompt style): [kPromptNormal],
  /// [kPromptShort] or [kPromptNone]; see [CarAwareSpeaker]. Null with no car, or from a car side that does not say.
  Future<String?> prompt(String text, {DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) async {
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carPrompt);
    try {
      if (!connected.value) return null;
      try {
        final answer = await _channel.invokeMethod<Object?>('prompt', {'text': text});
        span?.event(DiagnosticPhase.received, flags: {DiagnosticFlag.available: answer == kPromptNormal || answer == kPromptShort || answer == kPromptNone});
        return answer is String ? answer : null;
      } on MissingPluginException catch (e) {
        _carFailure(span, e);
        _setConnected(false, sendScope: source);
      } on PlatformException catch (e) {
        _carFailure(span, e);
        // The car side went away between the check and the call.
      }
      return null;
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  Future<void> promptStop({DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) async {
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carPromptStop);
    try {
      if (connected.value) await _send('promptStop', null, sendScope: source._withFallback(span));
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  /// The phone's voice has said every prompt it was given: the car side lets the audio session (iPhone) or the navigation
  /// focus (Android) go at once.
  Future<void> promptDone({DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) async {
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carPromptDone);
    try {
      if (connected.value) await _send('promptDone', null, sendScope: source._withFallback(span));
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  // ---- the car asking --------------------------------------------------------------------------------------

  Future<Object?> _onCall(MethodCall call) async {
    final source = _captureScope(diagnostics);
    final recorder = source._recorder;
    final operation = switch (call.method) {
      'directions' => DiagnosticSuboperation.carRequestDirections,
      'addStop' => DiagnosticSuboperation.carRequestAddStop,
      'start' => DiagnosticSuboperation.carRequestStart,
      'stop' => DiagnosticSuboperation.carRequestStop,
      'navigateTo' => DiagnosticSuboperation.carRequestNavigate,
      'connected' || 'extras' || 'snapshot' || 'style' || 'saved' || 'search' || 'selectRoute' || 'cancel' || 'voice' || 'answer' || 'autoDrive' || 'requestRouteChoice' || 'acceptRouteChoice' || 'routeChoiceVisibility' => null,
      _ => DiagnosticSuboperation.carRequestUnknown,
    };
    final span = operation == null ? null : _carSpan(recorder, operation);
    try {
      final a = call.arguments is Map ? (call.arguments as Map).cast<String, Object?>() : const <String, Object?>{};
      logInfo('Car asks: ${call.method}');
      // Saved places and search wait for the core only when they go through it ([_saved], [_search]).
      if (const {'directions', 'navigateTo', 'start', 'addStop'}.contains(call.method)) await _ready(sendScope: source);
      switch (call.method) {
        case 'connected':
          final on = a['on'] == true;
          _setConnected(on, sendScope: source);
          nav.setCarRouteChoiceVisible(on && a['routeChoiceVisible'] == true);
          return null;
        case 'routeChoiceVisibility':
          nav.setCarRouteChoiceVisible(connected.value && a['visible'] == true);
          return null;
        case 'extras':
          // Received and unused: the phone's drive screen always shows the mini map and the elevation, whatever the car carries. The
          // call is still answered, for the car sides, pending a cleanup there.
          carries?.value = carExtrasFrom(a['carries']);
          return null;
        case 'snapshot':
          return snapshot();
        case 'style':
          // The car says its day or night (`dark`) with each style request: it decides the theme until one is picked.
          final dark = a['dark'];
          return await style(dark: dark is bool ? dark : null, sendScope: source);
        case 'saved':
          return [for (final p in await savedPlaces(sendScope: source)) _placeOut(p)];
        case 'search':
          return [for (final p in await search((a['query'] ?? '') as String, sendScope: source)) _placeOut(p)];
        case 'directions':
          final p = _shown[a['id']];
          if (p == null) return false;
          unawaited(nav.openDirections(p, diagnostics: () => recorder, drivingOnly: true));
          return true;
        case 'addStop':
          // Add stop on the car: a place the car was shown joins the route. Before Start it is added as the phone's own Add
          // stop adds it (after the stops there are); during the drive it becomes the next stop.
          final p = _shown[a['id']];
          if (p == null) return false;
          final added = nav.guiding ? await nav.addStopWhileGuiding(p, diagnostics: () => recorder) : await nav.addStop(p, diagnostics: () => recorder);
          if (added) await push(sendScope: source);
          return added;
        case 'selectRoute':
          nav.selectRoute((a['index'] as num?)?.toInt() ?? 0);
          return null;
        case 'requestRouteChoice':
          if (a['open'] == true && connected.value) {
            await nav.requestRouteChoice(surface: RouteChoiceSurface.car);
          } else {
            nav.closeRouteChoiceOverview(RouteChoiceSurface.car);
          }
          return null;
        case 'acceptRouteChoice':
          final token = a['token'], revision = a['revision'];
          if (!connected.value || !nav.supportsLiveNavigation) return {'status': 'unavailable'};
          if (token is! String || token.isEmpty || revision is! int) return {'status': 'stale'};
          final status = await nav.acceptRouteChoice(token, revision: revision);
          return {'status': status.name};
        case 'start':
          await nav.start(diagnostics: () => recorder);
          return nav.guiding;
        case 'cancel':
          if (nav.phase == NavPhase.previewing) nav.cancelDirections();
          return null;
        case 'stop':
          final wasGuiding = nav.guiding;
          await nav.end(diagnostics: () => recorder);
          // The car has the ended trip before this is answered.
          await push(sendScope: source);
          // Whether a route was running (Siri's "End route" says "No route is running." when none was); the car sides ignore it.
          return wasGuiding;
        case 'voice':
          if ((a['on'] == true) != nav.voiceOn) nav.toggleVoice();
          return nav.voiceOn;
        case 'answer':
          // An assistant's question about the trip (Android Auto, `geo.action:?act=eta` and the like): said by the phone's voice
          // straight away, even when guidance prompts are off, since the driver asked.
          // `say: false` (Siri on an iPhone says the words itself): the words only, nothing spoken by the phone.
          final text = carAnswer(nav, a['kind'] as String?);
          logInfo('Car answers (${a['kind']}): $text');
          if (a['say'] != false) await nav.speaker.speak(text);
          return text;
        case 'autoDrive':
          drive.simulate = a['on'] == true;
          return null;
        case 'navigateTo':
          return await navigateTo(
            lat: (a['lat'] as num?)?.toDouble(),
            lon: (a['lon'] as num?)?.toDouble(),
            query: a['query'] as String?,
            start: a['start'] != false,
            stop: a['stop'] == true,
            search: a['search'] == true,
            fromSiri: a['fromSiri'] == true,
            sendScope: source,
          );
      }
      throw MissingPluginException(call.method);
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  Map<String, Object?> _placeOut(MapPlace p) {
    _shown[p.id] = p;
    final d = nav.distanceFromHere(p);
    return {'id': p.id, 'name': p.name, 'address': p.address.isNotEmpty ? p.address : p.kind, 'lat': p.lat, 'lon': p.lon, 'distanceM': d};
  }

  /// The style the car map draws: the same layers as the phone's map in the map palette of the theme the car shows ([carShows];
  /// [dark] is the car's own day or night, when it says it), with the colors of the route and the position for the lines the car
  /// adds on top, the theme's name, and `followsCar`: whether the car's day or night decides the theme now (no theme picked),
  /// so the car asks for its style again when its day or night changes, and only then.
  Future<Map<String, Object?>?> style({bool? dark, DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) async {
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carStyle);
    try {
      if (dark != null && dark != _carDark) {
        _carDark = dark;
        final t = carShows;
        if (t != _lastTheme) {
          // The car's day or night changed the theme (none picked): the trip goes out with the new palette. The car is already
          // loading its style, so no `styleChanged`.
          _lastTheme = t;
          _schedule();
        }
      }
      if (!maps.engine.ready) return null;
      // The style must point at a tile server that answers (iOS can take its socket away while the app is in the back). A new port
      // found here is in the style being answered, so it does not also send styleChanged.
      _answeringStyle = true;
      try {
        await maps.engine.recheckServer();
      } finally {
        _answeringStyle = false;
      }
      final palette = mapPaletteFor(carShows);
      // The pins' pictures follow the map's look (Tactical has its own).
      pins?.setTactical(palette.id == CacheThemeId.tactical);
      pins?.setFlat(isFlatIconTheme(palette.id));
      final String glyphs;
      try {
        glyphs = await _glyphs();
      } catch (e) {
        _carFailure(span, e);
        return null;
      }
      _lastStyleKey = _carStyleKey;
      return {
        'style': await maps.styleJson(palette, glyphs),
        'theme': palette.id.name,
        'followsCar': !(themeChosen?.call() ?? true),
        'colors': {for (final r in const ['route', 'routeCasing', 'routeOffroad', 'routeAlternate', 'position', 'positionRing', 'pin']) r: palette.css(r)},
      };
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  /// The saved places, as places to go to.
  Future<List<MapPlace>> savedPlaces({DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) async {
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carSavedPlaces);
    try {
      try {
        final saved = await _saved(sendScope: source);
        logInfo('Car: ${saved.length} saved places');
        return [for (final s in saved) savedAsPlace(s)];
      } catch (e, st) {
        _carFailure(span, e);
        logError('Car: saved places could not be read', error: e, stack: st);
        return const [];
      }
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  /// The saved places from the car's own handle, else from the main core once it is open.
  Future<List<SavedPlaceRecord>> _saved({DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) async {
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carSavedPlaces);
    try {
      final own = places;
      if (own != null) {
        final attempt = _carSpan(recorder, DiagnosticSuboperation.carSavedPlaces);
        try {
          final result = await own.savedPlaces();
          _carEnd(attempt, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
          return result;
        } catch (e, st) {
          _carFailure(attempt, e);
          logError('Car: own places handle', error: e, stack: st);
        }
      }
      await _ready(sendScope: source);
      return await nav.backend.savedPlaces();
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  /// The map search by name, address and category word: on the car's own handle, else on the main core once it is open.
  Future<MapSearchResponse> _search(String q, {DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) async {
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carSearch);
    try {
      final own = places;
      if (own != null) {
        final attempt = _carSpan(recorder, DiagnosticSuboperation.carSearch);
        try {
          final result = await own.search(q, near: nav.here, limit: 10);
          _carEnd(attempt, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
          return result;
        } catch (e, st) {
          _carFailure(attempt, e);
          logError('Car: own places handle', error: e, stack: st);
        }
      }
      await _ready(sendScope: source);
      return await nav.backend.search(q, near: nav.here, limit: 10, meaning: false);
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  /// The saved places that match come first, by the phone's rule (saved_first.dart), then the map search by name, address and
  /// category word only: the car never asks for a query vector, so the search model is not loaded for it (owner's decision).
  /// Every car search path (the car's search box, a name in a navigation request) comes through here.
  Future<List<MapPlace>> search(String query, {DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) async {
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carSearch);
    try {
      final q = query.trim();
      if (q.isEmpty) return const [];
      final saved = await savedPlaces(sendScope: source);
      List<MapPlace> found = const [];
      try {
        final r = await _search(q, sendScope: source);
        // A kind of place (the engine says so) lists nearest first; a name keeps the engine's order (car_nearest.dart).
        found = carResults(r, nav.here ?? nav.mapCentre);
      } catch (e) { _carFailure(span, e); }
      return savedFirst(q, saved, found).take(12).toList();
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  /// A navigation request from another app or the assistant (Android Auto's `androidx.car.app.action.NAVIGATE` with a `geo:`
  /// address): coordinates go straight to directions; a name that is a saved place does too; any other name comes back as the
  /// places found, for the driver to pick. [start] begins guidance once the route is ready (`intent=navigation`), otherwise the
  /// route is only shown (`intent=directions`). The same request comes from Siri on an iPhone
  /// (`Navigate to <place> with Cache`, app/ios/Runner/CarPlay/CarVoice.swift), which says the place's [MapPlace.name] and
  /// shows its routes from the answer's `name`, `lat` and `lon`.
  ///
  /// [fromSiri] (the iPhone's Navigate intent): guidance starts without the phone's opening line, since Siri's own words cover it.
  ///
  /// [stop] (`intent=add_a_stop`) during a drive, or while a route is shown before Start, adds the place as a stop, as the
  /// car's own Add stop does (the next stop during a drive, after the stops there are before Start): the route keeps its
  /// destination, guidance is not started, and `added` says whether the stop was added (when not, the phone's notice says
  /// why, as for the car's Add stop). A name that is not saved comes back as the places found with `forStop`, for the car to
  /// list for Add stop. With no route there are no destinations to keep: it is a plain navigation request.
  Future<Map<String, Object?>> navigateTo({double? lat, double? lon, String? query, bool start = true, bool stop = false, bool search = false, bool fromSiri = false, DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) async {
    final source = sendScope ?? _captureScope(diagnostics ?? this.diagnostics);
    final recorder = source._recorder;
    final span = _carSpan(recorder, DiagnosticSuboperation.carNavigate);
    try {
      final asStop = stop && (nav.guiding || (nav.phase == NavPhase.previewing && nav.selected != null));
      final q = (query ?? '').trim();
      MapPlace? to;
      if (search && q.isNotEmpty) {
        // A voice search (Android `geo:?q=`): always the list of places found, even for a saved place's exact name.
        return {'places': [for (final p in await this.search(q, sendScope: source)) _placeOut(p)]};
      }
      if (lat != null && lon != null && !(lat == 0 && lon == 0)) {
        to = MapPlace.pin(lat, lon, name: q.isEmpty ? 'Dropped pin' : q);
      } else if (q.isNotEmpty) {
        final saved = [for (final s in await savedPlaces(sendScope: source)) if (savedMatch(s.name, q) == 0) s];
        if (saved.isNotEmpty) {
          to = saved.first;
        } else {
          return {'places': [for (final p in await this.search(q, sendScope: source)) _placeOut(p)], if (asStop) 'forStop': true};
        }
      }
      if (to == null) return {'places': const [], if (asStop) 'forStop': true};
      _placeOut(to);
      if (asStop) {
        final added = nav.guiding ? await nav.addStopWhileGuiding(to, diagnostics: () => recorder) : await nav.addStop(to, diagnostics: () => recorder);
        if (added) await push(sendScope: source);
        return {'started': nav.guiding, 'id': to.id, 'added': added};
      }
      if (nav.guiding) await nav.end(diagnostics: () => recorder);
      await nav.openDirections(to, diagnostics: () => recorder, drivingOnly: true);
      // Siri says "Starting the route to <name>" itself: the phone's opening line is left out for this start.
      if (start && nav.route != null) await nav.start(quietOpening: fromSiri, diagnostics: () => recorder);
      // Siri says the route's time and distance itself, in the words of the opening line that is left out for it.
      final summary = nav.guiding ? nav.routeSummary : null;
      return {'started': nav.guiding, 'id': to.id, 'name': to.name, 'lat': to.lat, 'lon': to.lon, 'summary': ?summary};
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }
}

/// The iPhone car side's answers to [CarBridge.prompt], iOS's three prompt styles: a spoken prompt is fine; only a short one
/// without words (a call is on, Siri is up but not listening, a voicemail plays); none at all (something is listening on the
/// microphone).
const String kPromptNormal = 'normal';
const String kPromptShort = 'short';
const String kPromptNone = 'none';

/// The phone's voice, which also takes the car's navigation audio focus for each prompt while a car screen is attached. The
/// prompts themselves are the phone's (the [GuidanceEngine] in NavState), said by the phone's text-to-speech.
///
/// On an iPhone with its car screen attached the car side says how iOS wants the prompt given. For a short one it has played
/// a tone itself; for that and for none the phone's voice says nothing. Any other answer, or none, and the prompt is spoken.
class CarAwareSpeaker implements GuardedSpeaker, TrackedSpeaker {
  CarAwareSpeaker(this.inner, {required this.car, this.diagnostics}) {
    final idle = inner;
    if (idle is IdleSpeaker) {
      idle.onIdle = () {
        final recorder = diagnosticRecorder(diagnostics);
        final source = CarSendScope._(recorder, null);
        try {
          unawaited(car()?.promptDone(sendScope: source));
        } catch (e) { _carFailure(_carSpan(recorder, DiagnosticSuboperation.carPromptDone), e); }
      };
    }
  }

  final DiagnosticRecorderGetter? diagnostics;
  final Speaker inner;
  final CarBridge? Function() car;
  int _speechEpoch = 0;
  Future<void>? _stopInFlight;

  @override
  Future<void> speak(String text) async {
    await _speak(text);
  }

  @override
  Future<void> speakWhile(String text, bool Function() isCurrent) async {
    await _speak(text, isCurrent: isCurrent);
  }

  @override
  Future<bool> speakTracked(String text, {bool Function()? isCurrent}) => _speak(text, isCurrent: isCurrent, tracked: true);

  Future<bool> _speak(String text, {bool Function()? isCurrent, bool tracked = false}) async {
    final epoch = _speechEpoch;
    bool live() => epoch == _speechEpoch && isCurrent?.call() != false;
    final recorder = diagnosticRecorder(diagnostics);
    final source = CarSendScope._(recorder, null);
    final span = _carSpan(recorder, DiagnosticSuboperation.carSpeak);
    try {
      // Nothing to say: the car side is not asked, so it neither makes the audio session active nor plays a tone for it.
      if (text.trim().isEmpty) return false;
      if (_stopInFlight case final pending?) await pending;
      if (!live()) return false;
      final bridge = car();
      String? how;
      try {
        how = await bridge?.prompt(text, sendScope: source);
      } catch (e) { span?.event(DiagnosticPhase.ignored, reason: _carReason(e)); }
      final silent = how == kPromptShort || how == kPromptNone;
      // What the car side answered, and where the phone app was (no words of the prompt: roads, places). Only with a car
      // attached.
      if (bridge != null && bridge.connected.value) {
        logInfo("Car prompts: the car side answered ${how ?? 'nothing'} with the app ${WidgetsBinding.instance.lifecycleState?.name ?? 'not started'}; "
            "the phone's voice ${silent ? 'stays silent' : 'speaks'}");
      }
      // The car has already handled a short or silent prompt by the time it replies.
      if (silent) return epoch == _speechEpoch;
      if (!live()) return false;
      final out = inner;
      if (tracked) {
        final spoken = await playTrackedSpeech(out, text, isCurrent: isCurrent == null ? null : live);
        return spoken && epoch == _speechEpoch;
      }
      await (out is GuardedSpeaker ? out.speakWhile(text, live) : out.speak(text));
      return true;
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  @override
  Future<void> stop() {
    _speechEpoch++;
    final pending = _stopInFlight;
    if (pending != null) return pending;
    late final Future<void> stopped;
    stopped = _stop().whenComplete(() {
      if (identical(_stopInFlight, stopped)) _stopInFlight = null;
    });
    return _stopInFlight = stopped;
  }

  Future<void> _stop() async {
    final recorder = diagnosticRecorder(diagnostics);
    final source = CarSendScope._(recorder, null);
    final span = _carSpan(recorder, DiagnosticSuboperation.carPromptStop);
    try {
      try {
        await inner.stop();
      } finally {
        try {
          await car()?.promptStop(sendScope: source);
        } catch (e) { span?.event(DiagnosticPhase.ignored, reason: _carReason(e)); }
      }
    } catch (e) { _carFailure(span, e); rethrow; }
    finally { _carEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }
}

DiagnosticSpan? _carSpan(DiagnosticRecorder? recorder, DiagnosticSuboperation operation) =>
    diagnosticBegin(() => recorder, DiagnosticOperation.carCapability, suboperation: operation);
void _carEnd(DiagnosticSpan? span, DiagnosticOutcome outcome, [DiagnosticReason reason = DiagnosticReason.none]) {
  if (span?.isOpen == true) span?.end(outcome, reason: reason);
}
DiagnosticReason _carReason(Object error) => error is CacheSearchException ? diagnosticCoreFailureReason(error.code)
    : error is MissingPluginException ? DiagnosticReason.unsupported : error is TimeoutException ? DiagnosticReason.timeout
    : error is FormatException ? DiagnosticReason.decode : DiagnosticReason.exception;
void _carFailure(DiagnosticSpan? span, Object error) => _carEnd(span,
    error is CacheSearchException && diagnosticCoreFailureIsCancellation(error.code) ? DiagnosticOutcome.cancelled
        : error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed, _carReason(error));

/// Opaque immutable source for owned car calls; an empty source preserves explicit off.
/// It carries no vehicle, route, speech, payload or remote identity.
class CarSendScope {
  CarSendScope._(DiagnosticRecorder? recorder, this._gate)
      : _owner = recorder == null ? null : WeakReference(recorder), _fallback = null;
  CarSendScope._fallback(CarSendScope source, DiagnosticSpan? span)
      : _owner = source._owner, _gate = source._gate,
        _fallback = span == null ? null : WeakReference(span);
  final WeakReference<DiagnosticRecorder>? _owner;
  final _CarSendFailureGate? _gate;
  final WeakReference<DiagnosticSpan>? _fallback;
  DiagnosticRecorder? get _recorder => _owner?.target;
  CarSendScope _withFallback(DiagnosticSpan? span) => _gate == null ? CarSendScope._fallback(this, span) : this;
  void _failed(Object error) {
    final gate = _gate;
    if (gate != null) { gate.failed(error); }
    else { _carFailure(_fallback?.target, error); }
  }
}

// One weak token per recorded connection. Pending sends keep only their original token;
// a late old completion cannot consume a replacement token's first-error gate.
class _CarSendFailureGate {
  _CarSendFailureGate(DiagnosticRecorder recorder, this.connection) : owner = WeakReference(recorder);
  final WeakReference<DiagnosticRecorder> owner;
  final int connection;
  bool reported = false;
  void failed(Object error) {
    if (reported) return;
    final span = _carSpan(owner.target, DiagnosticSuboperation.carSendFailure);
    if (span == null) return;
    reported = true;
    _carFailure(span, error);
  }
}
