import 'dart:async';
import 'dart:io';

import 'package:cache_voice/prepare.dart' show KokoroLexicon;
import 'package:flutter/foundation.dart';

import '../../platform/app_log.dart';
import '../../settings/data_policy.dart';
import '../speaker.dart';
import 'kokoro_manager.dart';
import 'piper_speaker.dart';
import 'prompt_ahead.dart';
import 'voice_engine.dart';
import 'voice_fetcher.dart';
import 'voice_manager.dart';

/// Connects the installed directions voice to route previews and guidance playback.
///
/// The navigation voice is Kokoro 82M ([kokoro]) once it has been downloaded; Joe ([piper]) is the backup, used while Kokoro is not
/// downloaded and when Kokoro fails to load or to say a prompt; the phone's own voice is behind both. Only one of the two is
/// loaded at a time (Kokoro holds about 840 MB), and both follow the same load and release rules.
class NavVoice {
  NavVoice({required this.speaker, this.manager, this.piper, this.kokoro, this.kokoroManager, this.log}) {
    kokoro?.onFallback = _kokoroFellBack;
  }

  /// The navigation voice for the app: on Android (when [kokoro]) Kokoro with Joe as its backup, on iPhone Joe, [phoneVoice] on every other platform.
  /// [piper] is true where the voices run: Android and iPhone.
  factory NavVoice.forApp({
    required Speaker phoneVoice,
    required bool piper,
    bool kokoro = false,
    required Future<Directory> Function() supportDir,
    required DataPolicy policy,
  }) {
    if (!piper) return NavVoice(speaker: phoneVoice);
    final fetcher = NetVoiceFetcher();
    final manager = VoiceManager(
      supportDir: supportDir,
      fetcher: fetcher,
      downloadsBlocked: policy.blocksDownload,
      log: logInfo,
    );
    KokoroVoiceManager? kokoroFiles;
    final joe = PiperSpeaker(
      fallback: phoneVoice,
      engine: newSpeechEngine(),
      player: newPcmPlayer(),
      voice: () => manager.prepared,
      log: logInfo,
      // The big lexicon is only on the phone once the Kokoro voice is downloaded: before that, nothing is spelled.
      wordCheck: () => _lexiconWordCheck(kokoroFiles?.prepared?.kokoro?.lexiconPaths),
    );
    if (!kokoro) return NavVoice(speaker: joe, manager: manager, piper: joe);
    final kokoroManager = KokoroVoiceManager(
      supportDir: supportDir,
      fetcher: fetcher,
      downloadsBlocked: policy.blocksDownload,
      log: logInfo,
    );
    kokoroFiles = kokoroManager;
    final kokoroSpeaker = PiperSpeaker(
      fallback: joe,
      engine: newKokoroEngine(),
      player: newPcmPlayer(),
      voice: () => kokoroManager.prepared,
      log: logInfo,
      prepareAhead: true,
      openingWait: const Duration(seconds: 3),
    );
    return NavVoice(speaker: kokoroSpeaker, manager: manager, piper: joe, kokoro: kokoroSpeaker, kokoroManager: kokoroManager, log: logInfo);
  }

  static List<String>? _lexiconLoadedFrom;
  static KokoroLexicon? _lexicon;

  /// A word check over the Kokoro lexicon files (read once, kept), or null when they are not on the phone.
  static bool Function(String)? _lexiconWordCheck(List<String>? paths) {
    if (paths == null || paths.isEmpty || !paths.every((p) => File(p).existsSync())) return null;
    if (_lexicon == null || _lexiconLoadedFrom?.join('|') != paths.join('|')) {
      final lexicon = KokoroLexicon();
      for (final p in paths) {
        lexicon.addFile(File(p).readAsStringSync());
      }
      _lexicon = lexicon;
      _lexiconLoadedFrom = List.of(paths);
    }
    return _lexicon!.contains;
  }

  /// What the guidance speaks with.
  final Speaker speaker;

  /// Joe's files (the directions package's voice); null where there is no navigation voice.
  final VoiceManager? manager;

  /// The app log (counts only, never the words of a prompt); null in tests that do not look.
  final void Function(String line)? log;

  /// Joe, the backup voice.
  final PiperSpeaker? piper;

  /// The Kokoro voice, when the platform has one; [speaker] is then this.
  final PiperSpeaker? kokoro;
  final KokoroVoiceManager? kokoroManager;

  Listenable? _nav;
  bool Function()? _guiding;
  bool Function()? _routeShown;
  Object? Function()? _routeKey;
  RoutePrompts? Function()? _promptPlan;
  int? Function()? _nextManeuver;
  int Function()? _planRevision;
  int _lastRevision = 0;
  bool _wasGuiding = false;
  bool _wasRoute = false;
  bool _kokoroFailed = false;
  Object? _planKey;
  int? _lastNext;

  /// RegionsState owns the directions download. Playback listens for a prepared
  /// voice so an active route can start using it as soon as it arrives.
  ///
  /// [routeKey] is the route now shown or followed (a new object for a new route, such as a re-route; null when there is none),
  /// [promptPlan] every prompt it may say, and [nextManeuver] the index of the maneuver coming up while guiding: the Kokoro voice
  /// has the audio of the next four maneuvers ready (see [AheadQueue]).
  void start({
    required Listenable nav,
    required bool Function() guiding,
    bool Function()? routeShown,
    Object? Function()? routeKey,
    RoutePrompts? Function()? promptPlan,
    int? Function()? nextManeuver,
    int Function()? planRevision,
  }) {
    if (manager == null || _nav != null) return;
    _nav = nav;
    _guiding = guiding;
    _routeShown = routeShown;
    _routeKey = routeKey;
    _promptPlan = promptPlan;
    _nextManeuver = nextManeuver;
    _planRevision = planRevision;
    nav.addListener(_onNav);
    manager!.addListener(_onManager);
    kokoroManager?.addListener(_onKokoroManager);
    unawaited(manager!.refresh());
    unawaited(kokoroManager?.refresh());
    _onNav();
  }

  void dispose() {
    _nav?.removeListener(_onNav);
    manager?.removeListener(_onManager);
    kokoroManager?.removeListener(_onKokoroManager);
    manager?.dispose();
    kokoroManager?.dispose();
  }

  /// Joe is needed when Kokoro is not downloaded or has failed on this route.
  bool get _joeNeeded => kokoro == null || kokoroManager?.prepared == null || _kokoroFailed;

  /// The nav state changed: guidance started or ended, or a route appeared (the preview) or went away. The voice is loaded when a
  /// route is shown, kept through guidance and let go when the route is cleared (see [PiperSpeaker]).
  void _onNav() {
    _planAhead();
    final lead = kokoro ?? piper;
    final p = piper;
    final g = _guiding?.call() ?? false;
    final r = g || (_routeShown?.call() ?? false);
    if (lead == null || p == null || (g == _wasGuiding && r == _wasRoute)) return;
    final wasGuiding = _wasGuiding;
    final wasRoute = _wasRoute;
    _wasGuiding = g;
    _wasRoute = r;
    if (r && !wasRoute) unawaited(kokoroManager?.ensure());
    unawaited(() async {
      final joe = !identical(lead, p);
      if (r && !wasRoute) {
        await lead.routeShown();
        if (joe && _joeNeeded) await p.routeShown();
      }
      if (g != wasGuiding) {
        if (g) {
          await lead.beginGuidance();
          if (joe && _joeNeeded) await p.beginGuidance();
        } else {
          await lead.endGuidance();
          if (joe) await p.endGuidance();
        }
      }
      if (!r && wasRoute) {
        _kokoroFailed = false;
        await lead.routeGone(afterGuidance: wasGuiding);
        if (joe) await p.routeGone(afterGuidance: wasGuiding);
      }
      if (g != wasGuiding || (!r && wasRoute)) _logMemory(g ? 'guidance started' : 'guidance ended');
    }());
  }

  /// Hands the route's prompts to the voice when the route is new (the first, a re-route: what was prepared for the old one is
  /// dropped), and moves the window of prepared maneuvers as they pass.
  void _planAhead() {
    final k = kokoro;
    if (k == null) return;
    final key = _routeKey?.call();
    if (key == null) {
      if (_planKey != null) {
        _planKey = null;
        _lastNext = null;
        k.dropPlan();
      }
      return;
    }
    if (!identical(key, _planKey)) {
      _planKey = key;
      _lastNext = null;
      _lastRevision = _planRevision?.call() ?? 0;
      final plan = _promptPlan?.call();
      if (plan == null) {
        k.dropPlan();
      } else {
        k.planRoute(plan);
        _logMemory('route planned');
      }
    }
    // Voice notes (landmarks) arrive after Start: the lines they change are prepared too, from the maneuver the drive is at.
    final revision = _planRevision?.call() ?? 0;
    if (revision != _lastRevision) {
      _lastRevision = revision;
      final plan = _promptPlan?.call();
      if (plan != null) {
        k.replanRoute(plan);
        _logMemory('route planned again');
      }
    }
    final next = _nextManeuver?.call();
    if (next != null && next != _lastNext) {
      _lastNext = next;
      k.advanceTo(next);
      _logMemory('next maneuver');
    }
  }

  /// One line for the log: how many voice engines are loaded (the Kokoro one, Joe's) and what the prepared audio holds (counts and
  /// sizes only, never a prompt's words), so a check on the phone can see them against the memory it measures.
  void _logMemory(String when) {
    final l = log;
    if (l == null) return;
    final k = kokoro, p = piper;
    final b = k?.pieces;
    final engines = (k?.engine.isLoaded ?? false ? 1 : 0) + (p != null && !identical(p, k) && p.engine.isLoaded ? 1 : 0);
    l('Voice: memory at $when: $engines engine${engines == 1 ? '' : 's'} loaded (kokoro ${k?.engine.isLoaded ?? false ? 1 : 0}, '
        'joe ${p != null && !identical(p, k) && p.engine.isLoaded ? 1 : 0}), ${b?.readyCount ?? 0} pieces held, ${((b?.bytes ?? 0) / 1024).round()} KiB of audio');
  }

  /// Kokoro could not say a prompt: when that is a failure (not just a voice still loading), Joe is loaded for the rest of the
  /// route.
  void _kokoroFellBack(bool loading) {
    final p = piper;
    if (p == null || loading || _kokoroFailed) return;
    _kokoroFailed = true;
    unawaited(() async {
      if (_wasRoute) await p.routeShown();
      if (_wasGuiding) await p.beginGuidance();
    }());
  }

  void _onManager() {
    if (manager?.status == VoiceStatus.ready) {
      piper?.voiceChanged();
      // The directions voice is on the phone, so the phone is set up for directions: Kokoro comes down the same way.
      unawaited(kokoroManager?.ensure());
    }
  }

  void _onKokoroManager() {
    if (kokoroManager?.status == VoiceStatus.ready) kokoro?.voiceChanged();
  }
}
