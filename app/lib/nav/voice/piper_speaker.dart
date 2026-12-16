import 'dart:async';
import 'dart:collection';

import 'package:cache_voice/prepare.dart';

import '../speaker.dart';

/// The navigation voice: Piper's Joe, made on the phone ([SpeechEngine]) and played with the navigation guidance usage
/// ([PcmPlayer]). Same contract as [FlutterTtsSpeaker]: prompts queue and are said in order, [stop] empties the queue and stops what
/// is playing, and [onIdle] fires when the last prompt given has been said (or dropped by [stop]).
///
/// The phone's own voice ([fallback]) says a prompt when the voice is not ready, is still loading (the first prompt of a drive
/// does not wait for it), or fails on that prompt; the reason is logged (never the words) and the speaker carries on. A failed
/// prompt makes the speaker try to load the voice again, at most once a minute.
///
/// The engine is loaded when a route is shown ([routeShown], the preview before Start) or guidance starts ([beginGuidance]), kept
/// through guidance, and let go when guidance ends with the route cleared ([endGuidance], [routeGone]), or [previewHold] after a
/// preview closed without a start. It holds hundreds of MB while loaded.
///
/// The first prompt of a guidance waits up to [openingWait] for a voice that is still loading; after that the phone's voice says it.
class PiperSpeaker implements GuardedSpeaker, TrackedSpeaker, IdleSpeaker {
  PiperSpeaker({
    required this.fallback,
    required this.engine,
    required this.player,
    required this.voice,
    this.log,
    DateTime Function()? clock,
    this.reloadEvery = const Duration(minutes: 1),
    this.previewHold = const Duration(minutes: 2),
    this.openingWait = const Duration(milliseconds: 1500),
  }) : _clock = clock ?? DateTime.now {
    final f = fallback;
    if (f is IdleSpeaker) f.onIdle = _fallbackIdle;
  }

  /// The phone's own voice.
  final Speaker fallback;
  final SpeechEngine engine;
  final PcmPlayer player;

  /// The prepared voice, or null while there is none (not downloaded yet, or it cannot be used).
  final PreparedVoice? Function() voice;

  /// For the app log: reasons and counts, never the words of a prompt.
  final void Function(String line)? log;
  final DateTime Function() _clock;
  final Duration reloadEvery;

  /// How long the voice stays loaded after a preview closed without guidance starting.
  final Duration previewHold;

  /// How long the first prompt of a guidance waits for a voice that is still loading.
  final Duration openingWait;

  @override
  void Function()? onIdle;

  final _queue = Queue<(String, bool Function()?, Completer<bool>?)>();
  Future<void>? _working;

  /// Bumped by [stop]: what was under way for an older number is dropped.
  int _epoch = 0;
  bool _guiding = false;

  /// A route is shown (the preview, or guidance along it).
  bool _routeShown = false;
  bool _openingPending = false;
  Timer? _unloadTimer;
  Future<void>? _loading;
  DateTime? _lastLoad;
  Completer<void>? _fallbackWait;

  /// Completes when the prompts given so far have been said or dropped.
  Future<void> get settled => _working ?? Future.value();

  @override
  Future<void> speak(String text) => _enqueue(text);

  @override
  Future<void> speakWhile(String text, bool Function() isCurrent) => _enqueue(text, isCurrent: isCurrent);

  @override
  Future<bool> speakTracked(String text, {bool Function()? isCurrent}) {
    final receipt = Completer<bool>();
    unawaited(_enqueue(text, isCurrent: isCurrent, receipt: receipt));
    return receipt.future;
  }

  Future<void> _enqueue(String text, {bool Function()? isCurrent, Completer<bool>? receipt}) async {
    if (text.trim().isEmpty) {
      receipt?.complete(false);
      return;
    }
    _queue.add((text, isCurrent, receipt));
    _working ??= _work();
  }

  @override
  Future<void> stop() async {
    _epoch++;
    while (_queue.isNotEmpty) {
      _queue.removeFirst().$3?.complete(false);
    }
    final wait = _fallbackWait;
    if (wait != null && !wait.isCompleted) wait.complete();
    try {
      await player.stop();
    } catch (e) {
      log?.call('Voice: the player did not stop (${_why(e)})');
    }
    try {
      await fallback.stop();
    } catch (_) {}
  }

  /// A route is shown (the preview before Start): the voice is loaded now, so it is ready when guidance starts, and it stays loaded
  /// while the route is shown.
  Future<void> routeShown() async {
    _routeShown = true;
    _unloadTimer?.cancel();
    _unloadTimer = null;
    await _load();
  }

  /// The route is gone. After guidance the voice is let go at once; after a preview that closed without a start, [previewHold]
  /// later (a route shown again before then keeps it).
  Future<void> routeGone({required bool afterGuidance}) async {
    _routeShown = false;
    if (_guiding) return;
    if (afterGuidance) return _unloadNow();
    _unloadTimer?.cancel();
    _unloadTimer = Timer(previewHold, () => unawaited(_unloadNow()));
  }

  /// Guidance starts: the voice is loaded (when it is not yet). The first prompt waits a moment for it; later ones that come before
  /// it is loaded use the phone's voice.
  Future<void> beginGuidance() async {
    _guiding = true;
    _openingPending = true;
    _unloadTimer?.cancel();
    _unloadTimer = null;
    await _load();
  }

  /// Guidance ends: the voice is let go, unless a route is still shown.
  Future<void> endGuidance() async {
    _guiding = false;
    _openingPending = false;
    if (_routeShown) return;
    await _unloadNow();
  }

  Future<void> _unloadNow() async {
    _unloadTimer?.cancel();
    _unloadTimer = null;
    final loading = _loading;
    if (loading != null) await loading;
    if (_guiding || _routeShown) return;
    try {
      await engine.unload();
      log?.call('Voice: unloaded');
    } catch (e) {
      log?.call('Voice: unloading failed (${_why(e)})');
    }
  }

  /// The voice became ready (or changed) while guiding: it is loaded now.
  void voiceChanged() {
    if (_guiding || _routeShown) unawaited(_load());
  }

  Future<void> _load() {
    final v = voice();
    if (v == null || engine.isLoaded) return Future.value();
    return _loading ??= () async {
      _lastLoad = _clock();
      try {
        await engine.load(v);
      } catch (e) {
        log?.call("Voice: the voice could not be loaded, the phone's voice speaks (${_why(e)})");
      } finally {
        _loading = null;
      }
    }();
  }

  /// Says what is queued, then, with the queue empty, lets the audio focus go and says the speaker is idle. A prompt that comes while
  /// the focus is being let go is said first (the worker is "working" until the last check of the queue, which is synchronous).
  Future<void> _work() async {
    var said = false;
    while (true) {
      while (_queue.isNotEmpty) {
        final epoch = _epoch;
        final (text, isCurrent, receipt) = _queue.removeFirst();
        said = true;
        final completed = await _say(text, epoch, isCurrent);
        receipt?.complete(completed && epoch == _epoch);
      }
      if (!said) break;
      try {
        await player.releaseFocus();
      } catch (_) {}
      if (_queue.isEmpty) break;
    }
    _working = null;
    if (said) onIdle?.call();
  }

  Future<bool> _say(String text, int epoch, bool Function()? isCurrent) async {
    bool live() => epoch == _epoch && isCurrent?.call() != false;
    if (!live()) return false;
    if (_openingPending) {
      // The opening prompt of a guidance: a voice that is still loading is waited for a moment, so the first words are Joe's.
      _openingPending = false;
      final loading = _loading;
      if (loading != null && voice() != null) {
        await loading.timeout(openingWait, onTimeout: () {});
        if (!live()) return false;
      }
    }
    final String reason;
    if (voice() == null) {
      reason = 'the voice is not downloaded';
    } else if (!engine.isLoaded) {
      reason = _loading != null ? 'the voice is still loading' : 'the voice is not loaded';
      if (_guiding) _maybeReload();
    } else {
      try {
        final audio = await engine.synthesize(text);
        if (!live() || audio.isEmpty) return false;
        return await player.play(audio);
      } catch (e) {
        if (!live()) return false;
        reason = 'the voice failed on a prompt (${_why(e)})';
        if (_guiding) _maybeReload();
      }
    }
    log?.call("Voice: the phone's voice says this prompt: $reason");
    return _viaFallback(text, live, guarded: isCurrent != null);
  }

  /// A reload after a failure, at most once per [reloadEvery].
  void _maybeReload() {
    final last = _lastLoad;
    if (_loading != null || (last != null && _clock().difference(last) < reloadEvery)) return;
    unawaited(_load());
  }

  /// The phone's voice says [text] and the queue goes on when it has finished (or after as long as a prompt that long can take).
  Future<bool> _viaFallback(String text, bool Function() live, {required bool guarded}) async {
    final f = fallback;
    final wait = _fallbackWait = Completer<void>();
    try {
      if (f is TrackedSpeaker) return await f.speakTracked(text, isCurrent: guarded ? live : null);
      final spoken = await playTrackedSpeech(f, text, isCurrent: live);
      if (f is IdleSpeaker && spoken && live() && !wait.isCompleted) {
        final ms = (3000 + 120 * text.length).clamp(3000, 30000);
        await wait.future.timeout(Duration(milliseconds: ms), onTimeout: () {});
      }
      return spoken;
    } catch (e) {
      log?.call("Voice: the phone's voice failed (${_why(e)})");
      return false;
    } finally {
      if (identical(_fallbackWait, wait)) _fallbackWait = null;
    }
  }

  void _fallbackIdle() {
    final wait = _fallbackWait;
    if (wait != null && !wait.isCompleted) wait.complete();
  }

  /// A reason for the log: the kind of failure and, for the engine's and player's own, their message (which never holds a prompt).
  String _why(Object e) => e is SpeechException ? e.message : e.runtimeType.toString();
}
