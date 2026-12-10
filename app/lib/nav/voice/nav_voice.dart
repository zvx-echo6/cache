import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../platform/app_log.dart';
import '../../settings/data_policy.dart';
import '../speaker.dart';
import 'piper_speaker.dart';
import 'voice_engine.dart';
import 'voice_fetcher.dart';
import 'voice_manager.dart';

/// Joins the navigation voice to the rest of the app: the speaker the guidance talks to, the voice's download, and the loading of
/// the engine while guidance runs.
///
/// On Android and iPhone [speaker] is a [PiperSpeaker] (the phone's own voice says what it cannot); elsewhere it is the phone's voice itself and
/// nothing here does anything.
///
/// Joe is downloaded with the routing data: whenever the phone has road routing for any region (and at start, if it already has it)
/// and the data policy allows a download. It follows the policy like the other downloads, and stops when the policy starts to block.
class NavVoice {
  NavVoice({
    required this.speaker,
    this.manager,
    this.piper,
    this.blocked,
    this.connectionChanges,
    this.settings,
    this.checkEvery = const Duration(seconds: 5),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// The navigation voice for the app: Piper on Android and iPhone, [phoneVoice] on every other platform.
  /// [piper] is true where the Piper voice runs: Android and iPhone.
  factory NavVoice.forApp({
    required Speaker phoneVoice,
    required bool piper,
    required Future<Directory> Function() supportDir,
    required DataPolicy policy,
  }) {
    if (!piper) return NavVoice(speaker: phoneVoice);
    final manager = VoiceManager(
      supportDir: supportDir,
      fetcher: NetVoiceFetcher(),
      downloadsBlocked: policy.blocksDownload,
      log: logInfo,
    );
    final speaker = PiperSpeaker(
      fallback: phoneVoice,
      engine: newSpeechEngine(),
      player: newPcmPlayer(),
      voice: () => manager.prepared,
      log: logInfo,
    );
    return NavVoice(
      speaker: speaker,
      manager: manager,
      piper: speaker,
      blocked: policy.blocksDownload,
      connectionChanges: policy.probe.changes,
      settings: policy.settings,
    );
  }

  /// What the guidance speaks with.
  final Speaker speaker;
  final VoiceManager? manager;
  final PiperSpeaker? piper;

  /// Whether the phone has road routing for any region (a region's routing is ready).
  bool Function()? _routingReady;
  final Future<bool> Function()? blocked;
  Listenable? _regions;
  final Stream<Object?>? connectionChanges;
  final Listenable? settings;

  /// How seldom the regions are looked at while the voice is not ready (they change on every download tick).
  final Duration checkEvery;
  final DateTime Function() _clock;

  Listenable? _nav;
  bool Function()? _guiding;
  bool Function()? _routeShown;
  bool _wasGuiding = false;
  bool _wasRoute = false;
  StreamSubscription<Object?>? _connection;
  DateTime? _lastCheck;
  bool _started = false;

  /// Starts watching: the guidance ([nav] says when it changes, [guiding] whether it runs, [routeShown] whether a route is drawn,
  /// the preview before Start), the regions ([routingReady]: any region has its road routing) and the connection. Reads
  /// what is on the disk first, so a voice that is there is used from the first prompt.
  Future<void> start({
    required Listenable nav,
    required bool Function() guiding,
    bool Function()? routeShown,
    required Listenable regions,
    required bool Function() routingReady,
  }) async {
    final m = manager;
    if (m == null || _started) return;
    _started = true;
    _nav = nav;
    _guiding = guiding;
    _routeShown = routeShown;
    _regions = regions;
    _routingReady = routingReady;
    await m.refresh();
    nav.addListener(_onNav);
    m.addListener(_onManager);
    _regions?.addListener(_onRegions);
    settings?.addListener(_onPolicyChanged);
    _connection = connectionChanges?.listen((_) => _onPolicyChanged());
    // The app starts with its routing already there: the voice follows it.
    _onRegions(now: true);
    _onNav();
  }

  void dispose() {
    _nav?.removeListener(_onNav);
    manager?.removeListener(_onManager);
    _regions?.removeListener(_onRegions);
    settings?.removeListener(_onPolicyChanged);
    _connection?.cancel();
    manager?.dispose();
  }

  /// The nav state changed: guidance started or ended, or a route appeared (the preview) or went away. The voice is loaded when a
  /// route is shown, kept through guidance and let go when the route is cleared (see [PiperSpeaker]).
  void _onNav() {
    final p = piper;
    final g = _guiding?.call() ?? false;
    final r = g || (_routeShown?.call() ?? false);
    if (p == null || (g == _wasGuiding && r == _wasRoute)) return;
    final wasGuiding = _wasGuiding;
    final wasRoute = _wasRoute;
    _wasGuiding = g;
    _wasRoute = r;
    unawaited(() async {
      if (r && !wasRoute) await p.routeShown();
      if (g != wasGuiding) await (g ? p.beginGuidance() : p.endGuidance());
      if (!r && wasRoute) await p.routeGone(afterGuidance: wasGuiding);
    }());
  }

  void _onManager() {
    if (manager?.status == VoiceStatus.ready) piper?.voiceChanged();
  }

  /// A region changed. When the voice is missing and the phone has routing, it is brought along (the regions notify on every
  /// download tick, so they are only looked at every [checkEvery]).
  void _onRegions({bool now = false}) {
    final m = manager;
    if (m == null || m.status == VoiceStatus.ready) return;
    final at = _clock();
    final last = _lastCheck;
    if (!now && last != null && at.difference(last) < checkEvery) return;
    _lastCheck = at;
    if (_routingReady?.call() ?? false) unawaited(m.ensure());
  }

  /// The connection or a setting changed: a download that may not go on stops; one that was waiting goes ahead.
  void _onPolicyChanged() {
    final m = manager;
    if (m == null || m.status == VoiceStatus.ready) return;
    unawaited(() async {
      try {
        if (await (blocked?.call() ?? Future.value(false))) {
          m.pauseForPolicy();
        } else if (_routingReady?.call() ?? false) {
          await m.ensure(force: true);
        }
      } catch (_) {}
    }());
  }
}
