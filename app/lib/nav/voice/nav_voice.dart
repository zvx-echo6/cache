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

/// Connects the installed directions voice to route previews and guidance playback.
class NavVoice {
  NavVoice({required this.speaker, this.manager, this.piper});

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
    );
  }

  /// What the guidance speaks with.
  final Speaker speaker;
  final VoiceManager? manager;
  final PiperSpeaker? piper;

  Listenable? _nav;
  bool Function()? _guiding;
  bool Function()? _routeShown;
  bool _wasGuiding = false;
  bool _wasRoute = false;

  /// RegionsState owns the directions download. Playback listens for a prepared
  /// voice so an active route can start using it as soon as it arrives.
  void start({
    required Listenable nav,
    required bool Function() guiding,
    bool Function()? routeShown,
  }) {
    if (manager == null || _nav != null) return;
    _nav = nav;
    _guiding = guiding;
    _routeShown = routeShown;
    nav.addListener(_onNav);
    manager!.addListener(_onManager);
    unawaited(manager!.refresh());
    _onNav();
  }

  void dispose() {
    _nav?.removeListener(_onNav);
    manager?.removeListener(_onManager);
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
}
