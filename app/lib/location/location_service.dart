import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:cache_search/diagnostics.dart';

import '../app_fs.dart';
import '../platform.dart' as plat;
import '../platform/app_log.dart';
import 'position_source.dart';

/// Why there is no position right now, for the one line shown under the coordinates.
enum LocationProblem { off, permissionDenied, permissionBlocked, serviceOff, noFix }

/// The phone's GPS position: asks for permission only when it is first needed, keeps the latest fix while
/// the app is on screen, and can be turned off in one switch.
class LocationService extends ChangeNotifier with WidgetsBindingObserver {
  LocationService({PositionSource? source, this.settingsDirOverride, this.onFix, this.diagnostics, AppLifecycleState? Function()? phoneScreen})
    : _source = source ?? GeolocatorSource(),
      _phoneScreen = phoneScreen ?? (() => WidgetsBinding.instance.lifecycleState);

  /// The phone screen's lifecycle state as the platform last said it (null: it has said nothing; tests give theirs).
  final AppLifecycleState? Function() _phoneScreen;

  final PositionSource _source;
  final DiagnosticRecorderGetter? diagnostics;

  /// Test hook: a test cannot set plat.isWeb (a compile-time define), so it sets this to run the browser path.
  @visibleForTesting
  static bool? debugWeb;

  /// Called with every new fix, and with null when location is disabled or access/service is lost. The app
  /// hands it to the search core (cs_set_location, cs_clear_location).
  final void Function(Fix? fix)? onFix;

  /// Test hook.
  final Directory? settingsDirOverride;

  /// The user's switch. On by default; the system permission is still asked only on first use.
  bool enabled = true;
  Fix? fix;
  LocationProblem? problem;
  bool busy = false;
  LocationPermissionState permission = LocationPermissionState.notAsked;

  AppFs? _fs;
  StreamSubscription<Fix>? _sub;
  bool _foreground = true;

  bool get phoneInFront => !_disposed && _foreground && _phoneScreen() == AppLifecycleState.resumed;

  /// Requests a fresh foreground fix for group sharing without asking for permission.
  Future<Fix?> refreshForGroupSharing() async {
    final generation = _resumeGeneration;
    if (!phoneInFront || !enabled || _held || permission != LocationPermissionState.granted) return null;
    try {
      final reading = await _source.current();
      if (!phoneInFront || !_resumeIsCurrent(generation) || _held || !_plausible(reading)) return null;
      _publish(reading);
      final latest = fix;
      return latest != null && takenInFront(latest) ? latest : null;
    } catch (_) {
      return null;
    }
  }

  /// A car screen (Android Auto) is attached ([carScreen]).
  bool _carScreen = false;

  /// Something shows the position: the phone's screen is in front, or a car screen is attached.
  bool get _shown => _foreground || _carScreen;
  bool _held = false;
  bool _disposed = false;
  bool _resuming = false;
  bool _serviceAvailable = true;
  int _resumeGeneration = 0;

  // Stream health, for telling a phone standing still (the stream sends nothing under its distance filter) from a lost signal.
  // The fix counts as held while the stream has been subscribed without error since before the fix arrived.
  bool _streamOk = false;
  DateTime? _streamSince;
  DateTime? _fixAt;
  static const Duration _defaultMaxAge = Duration(minutes: 2);

  /// True while the position stream is subscribed and healthy: no error, not cancelled (pause, hold), and the permission,
  /// the location switch and the setting still on.
  bool get streamHealthy =>
      _sub != null && _streamOk && !_disposed && enabled && _shown && !_held &&
      _serviceAvailable && permission == LocationPermissionState.granted;

  static bool _plausible(Fix? f) =>
      f != null && f.lat.isFinite && f.lon.isFinite && f.lat.abs() <= 90 && f.lon.abs() <= 180 &&
      f.accuracyM.isFinite && f.accuracyM >= 0;

  /// Whether [fix] may be used as the phone's position now: younger than [maxAge], or the stream has been healthy since it
  /// arrived (a phone standing still sends nothing new).
  bool fixIsCurrent({Duration maxAge = _defaultMaxAge}) {
    final f = fix;
    if (!_plausible(f)) return false;
    final age = DateTime.now().difference(f!.time);
    if (!age.isNegative && age <= maxAge) return true;
    final since = _streamSince, at = _fixAt;
    return streamHealthy && since != null && at != null && !at.isBefore(since) && !age.isNegative;
  }

  /// Why there is no usable position now (for the log).
  String get unknownReason {
    if (!enabled) return 'location off';
    if (permission != LocationPermissionState.granted) return 'permission off';
    if (!_serviceAvailable) return 'service off';
    if (fix == null) return 'no fix';
    return 'stale and stream down';
  }

  void _invalidateResume() {
    _resumeGeneration++;
    _resuming = false;
  }

  bool _resumeIsCurrent(int generation) =>
      !_disposed && enabled && _foreground && generation == _resumeGeneration;

  void _clearFix(LocationProblem reason, {DiagnosticRecorderGetter? diagnostics}) {
    _unlisten(diagnostics: diagnostics);
    fix = null;
    problem = reason;
    onFix?.call(null);
    notifyListeners();
  }

  static const String _name = 'location.json';

  Future<void> init() async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _locationSpan(recorder, DiagnosticSuboperation.locationInitialize);
    try {
      final fs = createAppFs(supportOverride: settingsDirOverride);
      await fs.mkdir(AppRoot.support, '');
      _fs = fs;
      try {
        final text = await fs.readString(AppRoot.support, _name);
        if (text != null) {
          enabled = (jsonDecode(text) as Map)['enabled'] != false;
        }
      } catch (_) {
        _locationEnd(span, DiagnosticOutcome.failed, DiagnosticReason.exception);
      }
      if (_disposed) {
        _locationEnd(span, DiagnosticOutcome.staleResult, DiagnosticReason.lifecycle);
        return;
      }
      WidgetsBinding.instance.addObserver(this);
      // Never asks: it only picks the position up again if the permission was already given.
      if (enabled) {
        final currentPermission = await _safe(_source.permission, LocationPermissionState.notAsked, recorder: recorder);
        if (_disposed) {
          _locationEnd(span, DiagnosticOutcome.staleResult, DiagnosticReason.lifecycle);
          return;
        }
        permission = currentPermission;
        if (permission == LocationPermissionState.granted) _listen(diagnostics: () => recorder);
      }
      notifyListeners();
      _locationEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (_) {
      _locationEnd(span, DiagnosticOutcome.failed, DiagnosticReason.exception);
      rethrow;
    }
  }

  Future<T> _safe<T>(Future<T> Function() f, T orElse, {DiagnosticRecorder? recorder}) async {
    final span = _locationSpan(recorder, DiagnosticSuboperation.locationPermissionCheck, permission: true);
    try {
      final value = await f();
      _locationEnd(span, DiagnosticOutcome.succeeded);
      return value;
    } catch (_) {
      _locationEnd(span, DiagnosticOutcome.failed, DiagnosticReason.exception);
      return orElse;
    }
  }

  /// The one place a fix goes to the rest of the app: [fix], and the search core through [onFix].
  void _publish(Fix f) {
    if (_disposed || !enabled) return;
    final held = fix;
    if (held != null && f.time.isBefore(held.time)) return; // out of order: an older reading never replaces a newer one
    fix = f;
    // In front only while the phone's screen is: a start counts as in front for the stream ([_foreground]), but a start with no phone
    // screen (Android Auto starting Cache with the phone app closed) never gets one, so its fixes are background ones.
    _inFront[f] = _foreground && _phoneScreen() == AppLifecycleState.resumed;
    _fixAt = DateTime.now();
    problem = null;
    onFix?.call(f);
    notifyListeners();
  }

  /// Whether each fix was read with the phone's screen in front, noted when it arrives (not when it is used): a fix read for the car
  /// screen with the phone's screen not in front stays a background one, however late it is sent (GroupsLocationFeed).
  final Expando<bool> _inFront = Expando<bool>('fix read in front');

  /// [f] was read while the phone's screen was in front (false for a fix this service did not publish).
  bool takenInFront(Fix f) => _inFront[f] == true;

  /// A fix from another source (navigation's own position stream) goes through the same door as the ones read here, so the map
  /// dot and the camera follow it.
  void publish(Fix f) => _publish(f);

  /// Forgets the fix held, when it was [publish]ed from a source that was not the phone's own position and that source is gone
  /// (the last point of a simulated test drive). Until a real one is read the position is not known, which is true; the stale
  /// point is not. It must be forgotten and not just replaced: a real reading may carry an older time than the simulated fix,
  /// and an older fix never replaces a newer one ([_publish]).
  void forgetPublished() {
    if (_disposed || fix == null) return;
    fix = null;
    _fixAt = null;
    onFix?.call(null);
    notifyListeners();
  }

  /// Makes sure there is a recent position, for a user who needs it now. If the permission was never asked,
  /// [explain] is shown first (a polite reason and a choice); the system prompt only follows a yes.
  /// Returns true when a position was read.
  Future<bool> request({required Future<bool> Function() explain, DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _locationSpan(recorder, DiagnosticSuboperation.locationRequest);
    DiagnosticSpan? stage;
    bool finish(DiagnosticOutcome outcome, DiagnosticReason reason) {
      _locationEnd(span, outcome, reason);
      return false;
    }
    if (_disposed) return finish(DiagnosticOutcome.skipped, DiagnosticReason.lifecycle);
    if (!enabled) {
      problem = LocationProblem.off;
      notifyListeners();
      return finish(DiagnosticOutcome.skipped, DiagnosticReason.unavailable);
    }
    if (busy) return finish(DiagnosticOutcome.held, DiagnosticReason.policyHeld);
    _invalidateResume();
    busy = true;
    notifyListeners();
    try {
      stage = _locationSpan(recorder, DiagnosticSuboperation.locationPermissionCheck, permission: true);
      final currentPermission = await _source.permission();
      _locationEnd(stage, DiagnosticOutcome.succeeded);
      stage = null;
      if (_disposed || !enabled) return finish(DiagnosticOutcome.staleResult, DiagnosticReason.lifecycle);
      permission = currentPermission;
      if (permission == LocationPermissionState.notAsked || permission == LocationPermissionState.denied) {
        final explained = await explain();
        if (!explained || _disposed || !enabled) {
          return finish(explained ? DiagnosticOutcome.staleResult : DiagnosticOutcome.skipped,
              explained ? DiagnosticReason.lifecycle : DiagnosticReason.denied);
        }
        stage = _locationSpan(recorder, DiagnosticSuboperation.locationPermissionPrompt, permission: true);
        final prompted = await _source.requestPermission();
        _locationEnd(stage, DiagnosticOutcome.succeeded);
        stage = null;
        if (_disposed || !enabled) return finish(DiagnosticOutcome.staleResult, DiagnosticReason.lifecycle);
        permission = prompted;
      }
      if (permission == LocationPermissionState.deniedForever) {
        problem = LocationProblem.permissionBlocked;
        return finish(DiagnosticOutcome.failed, DiagnosticReason.denied);
      }
      if (permission != LocationPermissionState.granted) {
        problem = LocationProblem.permissionDenied;
        return finish(DiagnosticOutcome.failed, DiagnosticReason.denied);
      }
      stage = _locationSpan(recorder, DiagnosticSuboperation.locationServiceCheck);
      final serviceOn = await _source.serviceEnabled();
      _locationEnd(stage, DiagnosticOutcome.succeeded);
      stage = null;
      if (_disposed || !enabled) return finish(DiagnosticOutcome.staleResult, DiagnosticReason.lifecycle);
      _serviceAvailable = serviceOn;
      if (!serviceOn) {
        problem = LocationProblem.serviceOff;
        return finish(DiagnosticOutcome.failed, DiagnosticReason.unavailable);
      }
      stage = _locationSpan(recorder, DiagnosticSuboperation.locationCurrentFix);
      final current = await _source.current();
      _locationEnd(stage, DiagnosticOutcome.succeeded);
      stage = null;
      if (_disposed || !enabled) return finish(DiagnosticOutcome.staleResult, DiagnosticReason.lifecycle);
      _publish(current);
      _listen(diagnostics: () => recorder);
      _locationEnd(span, DiagnosticOutcome.succeeded);
      return true;
    } catch (e) {
      final reason = e is TimeoutException ? DiagnosticReason.timeout : DiagnosticReason.exception;
      final outcome = e is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed;
      _locationEnd(stage, outcome, reason);
      _locationEnd(span, outcome, reason);
      if (!_disposed && enabled) problem = LocationProblem.noFix;
      return false;
    } finally {
      busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  void _listen({DiagnosticRecorderGetter? diagnostics}) {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _locationSpan(recorder, DiagnosticSuboperation.locationStreamSubscribe);
    if (_disposed || !enabled || !_serviceAvailable || permission != LocationPermissionState.granted ||
        _resuming || _sub != null || !_shown || _held) {
      _locationEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable);
      return;
    }
    final now = DateTime.now();
    final held = fix, at = _fixAt;
    // A fix read just before the stream started (request, resume) is held from its own arrival on.
    _streamSince = held != null && at != null && now.difference(held.time) <= _defaultMaxAge ? at : now;
    _streamOk = true;
    try {
      _sub = _source.stream().listen((f) {
        if (!_disposed && enabled && _shown && !_held) {
          if (!_streamOk) {
            _streamOk = true;
            _streamSince = DateTime.now();
            // An unsolicited health transition is a new observation, not completion
            // of an old request. Never emit a record for each ordinary fix.
            _locationHealth(this.diagnostics, recovered: true);
          }
          _publish(f);
        }
      }, onError: (Object _) {
        final wasOk = _streamOk;
        _streamOk = false;
        if (_disposed || !enabled || !_shown || _held) return;
        if (wasOk) _locationHealth(this.diagnostics, recovered: false);
        problem = LocationProblem.noFix;
        notifyListeners();
      });
      span?.event(DiagnosticPhase.admitted);
      _locationEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (_) {
      _locationEnd(span, DiagnosticOutcome.failed, DiagnosticReason.exception);
      rethrow;
    }
  }

  /// Navigation reads the position through its own service (a foreground service with a notification) while guidance runs, and
  /// the plugin shares one position stream between every listener in the app: a stream already running here would be the one
  /// guidance got, without the foreground service, and the position would stop with the screen locked. So this stream lets go
  /// while [hold] is true (and the last fix stays), and starts again when it is false.
  void holdStream(bool hold, {DiagnosticRecorderGetter? diagnostics}) {
    if (_disposed) return;
    _held = hold;
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    if (hold) {
      // Not awaited: the plugin drops its shared stream the moment the last listener cancels, which happens inside this call, and
      // a cancel that waits on the platform would hold guidance up (and a widget test with it).
      final s = _sub;
      _sub = null;
      _streamOk = false;
      final span = _locationSpan(recorder, DiagnosticSuboperation.locationStreamStop);
      try {
        unawaited(s?.cancel());
        _locationEnd(span, s == null ? DiagnosticOutcome.skipped : DiagnosticOutcome.completedUnknown,
            s == null ? DiagnosticReason.unavailable : DiagnosticReason.unknown);
      } catch (_) {
        _locationEnd(span, DiagnosticOutcome.failed, DiagnosticReason.exception);
        rethrow;
      }
    } else if (enabled && permission == LocationPermissionState.granted) {
      _listen(diagnostics: () => recorder);
    }
  }

  /// A car screen (Android Auto) is attached, or the last one has gone. While one is attached the position keeps coming whether
  /// or not the phone's screen is in front: the car's map shows it, and the app can be running with no phone screen at all (its
  /// engine is kept for the life of the process, so "the phone's screen is in front" is no longer true of every car session that
  /// has no phone app open; before, such a session was always a fresh start, which counts as in front). The car session's own
  /// foreground service keeps the fixes coming with the phone locked (android/.../car/CarLocationService.kt). Nothing is
  /// asked for here: the stream starts only with the permission already given.
  void carScreen(bool attached) {
    if (_disposed || _carScreen == attached) return;
    _carScreen = attached;
    if (attached) {
      _listen();
    } else if (!_foreground) {
      _unlisten();
    }
  }

  /// Nothing shows the position: the phone's screen has not been in front in this run (Android Auto started Cache with the
  /// phone app closed) and the car has left. A start counts as in front until the app's lifecycle says otherwise, and with
  /// no phone screen it never does, so the app says it here (main.dart). As when the phone's screen leaves the front: the
  /// stream stops and the last fix stays. The phone's screen coming to the front, or a car screen, starts it again.
  void noScreen() {
    if (_disposed) return;
    _invalidateResume();
    _foreground = false;
    if (!_carScreen) _unlisten();
  }

  void _unlisten({DiagnosticRecorderGetter? diagnostics}) {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _locationSpan(recorder, DiagnosticSuboperation.locationStreamStop);
    final hadSubscription = _sub != null;
    try {
      _sub?.cancel();
      _sub = null;
      _streamOk = false;
      _locationEnd(span, hadSubscription ? DiagnosticOutcome.completedUnknown : DiagnosticOutcome.skipped,
          hadSubscription ? DiagnosticReason.unknown : DiagnosticReason.unavailable);
    } catch (_) {
      _locationEnd(span, DiagnosticOutcome.failed, DiagnosticReason.exception);
      rethrow;
    }
  }

  /// The setting: off stops reading the position and forgets the last fix.
  Future<void> setEnabled(bool on) async {
    if (_disposed) return;
    _invalidateResume();
    enabled = on;
    problem = null;
    if (!on) {
      _unlisten();
      fix = null;
      onFix?.call(null);
    } else if (permission == LocationPermissionState.granted) {
      _listen();
    }
    notifyListeners();
    try {
      final fs = _fs;
      if (fs != null) await fs.writeStringAtomic(AppRoot.support, _name, jsonEncode({'enabled': enabled}));
    } catch (_) {}
  }


  /// Silent, bounded preparation for chat. Recent fixes are reused; no permission
  /// prompt or extra stream is started, including while guidance owns location.
  ///
  /// In a browser the one-shot read is given [webTimeout] when that is longer than [timeout]: a desktop browser answers a
  /// high-accuracy getCurrentPosition from Wi-Fi/network lookup in a few seconds, and with the phone's 2 s bound the late answer
  /// was discarded on every turn, so a fix older than [maxAge] was never refreshed. Phones keep [timeout] exactly.
  Future<Fix?> prepareForChat({
    required bool Function() isCancelled,
    Duration timeout = const Duration(seconds: 2),
    Duration maxAge = const Duration(minutes: 2),
    Duration webTimeout = const Duration(seconds: 6),
  }) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _locationSpan(recorder, DiagnosticSuboperation.locationChatPrepare);
    DiagnosticSpan? stage;
    var result = DiagnosticOutcome.completedUnknown;
    var reason = DiagnosticReason.unknown;
    var cached = false;
    final web = debugWeb ?? plat.isWeb;
    if (web && webTimeout > timeout) timeout = webTimeout;
    if (_disposed || !enabled || !_foreground) {
      _locationEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.lifecycle);
      return null;
    }
    if (isCancelled()) {
      _locationEnd(span, DiagnosticOutcome.cancelled, DiagnosticReason.cancelled);
      return null;
    }
    bool recent(Fix? f) {
      if (!_plausible(f)) return false;
      final age = DateTime.now().difference(f!.time);
      return !age.isNegative && age <= maxAge;
    }
    // A failed or timed-out refresh never throws the fix away: it is used while it is current, and kept (for the map) when not.
    Fix? held() => fixIsCurrent(maxAge: maxAge) ? fix : null;
    if (busy) {
      final value = held();
      _locationCachedEnd(span, DiagnosticOutcome.held, DiagnosticReason.policyHeld, value != null);
      return value;
    }
    final generation = _resumeGeneration;
    var expired = false;
    final started = DateTime.now();
    var asked = false;
    bool valid() {
      if (expired) return false;
      if (isCancelled()) {
        result = DiagnosticOutcome.cancelled; reason = DiagnosticReason.cancelled;
        return false;
      }
      if (!_resumeIsCurrent(generation)) {
        result = DiagnosticOutcome.staleResult; reason = DiagnosticReason.staleGeneration;
        return false;
      }
      return true;
    }
    Future<Fix?> read() async {
      final wasUnasked = permission == LocationPermissionState.notAsked && fix == null && problem == null;
      stage = _locationSpan(recorder, DiagnosticSuboperation.locationPermissionCheck, permission: true);
      final access = await _source.permission();
      _locationEnd(stage, DiagnosticOutcome.succeeded);
      stage = null;
      if (!valid()) return null;
      permission = access;
      if (access != LocationPermissionState.granted) {
        result = access == LocationPermissionState.notAsked ? DiagnosticOutcome.skipped : DiagnosticOutcome.failed;
        reason = access == LocationPermissionState.notAsked ? DiagnosticReason.unavailable : DiagnosticReason.denied;
        if (!(wasUnasked && access == LocationPermissionState.notAsked)) {
          _clearFix(access == LocationPermissionState.deniedForever
              ? LocationProblem.permissionBlocked : LocationProblem.permissionDenied, diagnostics: () => recorder);
        }
        return null;
      }
      stage = _locationSpan(recorder, DiagnosticSuboperation.locationServiceCheck);
      final serviceOn = await _source.serviceEnabled();
      _locationEnd(stage, DiagnosticOutcome.succeeded);
      stage = null;
      if (!valid()) return null;
      _serviceAvailable = serviceOn;
      if (!serviceOn) {
        result = DiagnosticOutcome.failed; reason = DiagnosticReason.unavailable;
        _clearFix(LocationProblem.serviceOff, diagnostics: () => recorder);
        return null;
      }
      if (fixIsCurrent(maxAge: maxAge)) { cached = true; return fix; }
      if (_held) {
        result = DiagnosticOutcome.held; reason = DiagnosticReason.policyHeld;
        return null;
      }
      asked = true;
      stage = _locationSpan(recorder, DiagnosticSuboperation.locationCurrentFix);
      final current = await _source.current();
      _locationEnd(stage, DiagnosticOutcome.succeeded);
      stage = null;
      if (!valid()) return null;
      if (_held) {
        result = DiagnosticOutcome.held; reason = DiagnosticReason.policyHeld;
        return null;
      }
      // A newer stream fix may have arrived during the one-shot request.
      if (fixIsCurrent(maxAge: maxAge) && !fix!.time.isBefore(current.time)) { cached = true; return fix; }
      if (!recent(current)) {
        result = DiagnosticOutcome.skipped; reason = DiagnosticReason.unavailable;
        return null;
      }
      _publish(current);
      return current;
    }
    var outcome = 'ok';
    try {
      final read0 = await read().timeout(timeout, onTimeout: () {
        expired = true;
        outcome = 'timed out';
        _locationEnd(stage, DiagnosticOutcome.timedOut, DiagnosticReason.timeout);
        _locationEnd(span, DiagnosticOutcome.timedOut, DiagnosticReason.timeout);
        return null;
      });
      if (read0 == null && outcome == 'ok') outcome = 'no fix';
      if (result == DiagnosticOutcome.completedUnknown) {
        result = read0 == null ? DiagnosticOutcome.skipped : DiagnosticOutcome.succeeded;
        reason = read0 == null ? DiagnosticReason.unavailable : DiagnosticReason.none;
      }
      // Observe the attempt before its existing held-fix fallback.
      _locationCachedEnd(span, result, reason, cached);
      return read0 ?? held();
    } catch (e) {
      outcome = 'failed';
      final failure = e is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed;
      final why = e is TimeoutException ? DiagnosticReason.timeout : DiagnosticReason.exception;
      _locationEnd(stage, failure, why);
      _locationEnd(span, failure, why);
      return held(); // Location failure must never prevent an ordinary chat.
    } finally {
      if (web) {
        final ms = DateTime.now().difference(started).inMilliseconds;
        logInfo('Ask location (browser): ${asked ? 'fresh fix asked' : 'no fresh fix needed or possible'}, $ms ms, $outcome');
      }
    }
  }

  bool get streamHeld => _held;

  Future<void> openAppSettings() => _source.openAppSettings();
  Future<void> openLocationSettings() => _source.openLocationSettings();

  /// A return from system settings may change permission or the location switch.
  /// Recheck silently; guidance retains ownership of its own position stream.
  Future<void> _recoverOnResume(int generation) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _locationSpan(recorder, DiagnosticSuboperation.locationResume);
    DiagnosticSpan? stage;
    _resuming = true;
    _serviceAvailable = false;
    var mayListen = false;
    try {
      final wasUnasked = permission == LocationPermissionState.notAsked && fix == null && problem == null;
      stage = _locationSpan(recorder, DiagnosticSuboperation.locationPermissionCheck, permission: true);
      final currentPermission = await _source.permission();
      _locationEnd(stage, DiagnosticOutcome.succeeded);
      stage = null;
      if (!_resumeIsCurrent(generation)) {
        _locationEnd(span, DiagnosticOutcome.staleResult, DiagnosticReason.staleGeneration);
        return;
      }
      permission = currentPermission;
      if (permission != LocationPermissionState.granted) {
        if (wasUnasked && permission == LocationPermissionState.notAsked) {
          notifyListeners();
          _locationEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable);
          return;
        }
        _clearFix(permission == LocationPermissionState.deniedForever
            ? LocationProblem.permissionBlocked
            : LocationProblem.permissionDenied, diagnostics: () => recorder);
        _locationEnd(span, DiagnosticOutcome.failed, DiagnosticReason.denied);
        return;
      }
      stage = _locationSpan(recorder, DiagnosticSuboperation.locationServiceCheck);
      final serviceOn = await _source.serviceEnabled();
      _locationEnd(stage, DiagnosticOutcome.succeeded);
      stage = null;
      if (!_resumeIsCurrent(generation)) {
        _locationEnd(span, DiagnosticOutcome.staleResult, DiagnosticReason.staleGeneration);
        return;
      }
      if (!serviceOn) {
        _clearFix(LocationProblem.serviceOff, diagnostics: () => recorder);
        _locationEnd(span, DiagnosticOutcome.failed, DiagnosticReason.unavailable);
        return;
      }
      _serviceAvailable = true;
      mayListen = true;
      problem = null;
      if (_held) {
        notifyListeners();
        _locationEnd(span, DiagnosticOutcome.held, DiagnosticReason.policyHeld);
        return;
      }
      stage = _locationSpan(recorder, DiagnosticSuboperation.locationCurrentFix);
      final current = await _source.current();
      _locationEnd(stage, DiagnosticOutcome.succeeded);
      stage = null;
      if (!_resumeIsCurrent(generation)) {
        _locationEnd(span, DiagnosticOutcome.staleResult, DiagnosticReason.staleGeneration);
        return;
      }
      if (_held) {
        _locationEnd(span, DiagnosticOutcome.held, DiagnosticReason.policyHeld);
        return;
      }
      _publish(current);
      _locationEnd(span, DiagnosticOutcome.succeeded);
    } catch (e) {
      final outcome = e is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed;
      final why = e is TimeoutException ? DiagnosticReason.timeout : DiagnosticReason.exception;
      _locationEnd(stage, outcome, why);
      if (!_resumeIsCurrent(generation)) {
        _locationEnd(span, DiagnosticOutcome.staleResult, DiagnosticReason.staleGeneration);
        return;
      }
      _locationEnd(span, outcome, why);
      // A failed fix can still recover through the stream after valid permission
      // and service checks. Failed checks must not retain a stale core position.
      _clearFix(LocationProblem.noFix, diagnostics: () => recorder);
    } finally {
      if (_resumeIsCurrent(generation)) {
        _resuming = false;
        if (mayListen) _listen(diagnostics: () => recorder);
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    _invalidateResume();
    _foreground = state == AppLifecycleState.resumed;
    // A car screen keeps the stream it has while the phone's screen is not in front.
    if (!_foreground && _carScreen) {
      _listen();
      return;
    }
    _unlisten();
    // A permission dialog can resume the app while request() is still awaiting its
    // answer. That request performs its own permission/service/fix sequence.
    if (_foreground && enabled && !busy) {
      unawaited(_recoverOnResume(_resumeGeneration));
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _invalidateResume();
    WidgetsBinding.instance.removeObserver(this);
    _unlisten();
    super.dispose();
  }
}

// Closed diagnostic fields only: neither a Fix nor platform error text enters the recorder.
DiagnosticSpan? _locationSpan(DiagnosticRecorder? recorder, DiagnosticSuboperation suboperation,
    {bool permission = false}) => diagnosticBegin(() => recorder,
        permission ? DiagnosticOperation.permission : DiagnosticOperation.location,
        suboperation: suboperation);

void _locationEnd(DiagnosticSpan? span, DiagnosticOutcome outcome,
    [DiagnosticReason reason = DiagnosticReason.none]) {
  if (span != null && span.isOpen) span.end(outcome, reason: reason);
}

void _locationHealth(DiagnosticRecorderGetter? diagnostics, {required bool recovered}) {
  final recorder = diagnosticRecorder(diagnostics);
  final span = _locationSpan(recorder, DiagnosticSuboperation.locationStreamHealth);
  _locationEnd(span, recovered ? DiagnosticOutcome.succeeded : DiagnosticOutcome.failed,
      recovered ? DiagnosticReason.none : DiagnosticReason.exception);
}

void _locationCachedEnd(DiagnosticSpan? span, DiagnosticOutcome outcome,
    DiagnosticReason reason, bool cached) {
  if (span != null && span.isOpen) {
    span.end(outcome, reason: reason, flags: {DiagnosticFlag.cached: cached});
  }
}
