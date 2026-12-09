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
/// The engine is loaded when guidance starts ([beginGuidance]) and let go when it ends ([endGuidance]): it holds about 100 MB while
/// loaded.
class PiperSpeaker implements Speaker, IdleSpeaker {
  PiperSpeaker({
    required this.fallback,
    required this.engine,
    required this.player,
    required this.voice,
    this.log,
    DateTime Function()? clock,
    this.reloadEvery = const Duration(minutes: 1),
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

  @override
  void Function()? onIdle;

  final Queue<String> _queue = Queue<String>();
  Future<void>? _working;

  /// Bumped by [stop]: what was under way for an older number is dropped.
  int _epoch = 0;
  bool _guiding = false;
  Future<void>? _loading;
  DateTime? _lastLoad;
  Completer<void>? _fallbackWait;

  /// Completes when the prompts given so far have been said or dropped.
  Future<void> get settled => _working ?? Future.value();

  @override
  Future<void> speak(String text) async {
    if (text.trim().isEmpty) return;
    _queue.add(text);
    _working ??= _work();
  }

  @override
  Future<void> stop() async {
    _epoch++;
    _queue.clear();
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

  /// Guidance starts: the voice is loaded (when there is one). Prompts that come before it is loaded use the phone's voice.
  Future<void> beginGuidance() async {
    _guiding = true;
    await _load();
  }

  /// Guidance ends: the voice is let go.
  Future<void> endGuidance() async {
    _guiding = false;
    final loading = _loading;
    if (loading != null) await loading;
    if (_guiding) return;
    try {
      await engine.unload();
      log?.call('Voice: unloaded');
    } catch (e) {
      log?.call('Voice: unloading failed (${_why(e)})');
    }
  }

  /// The voice became ready (or changed) while guiding: it is loaded now.
  void voiceChanged() {
    if (_guiding) unawaited(_load());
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
        final text = _queue.removeFirst();
        said = true;
        await _say(text, epoch);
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

  Future<void> _say(String text, int epoch) async {
    if (epoch != _epoch) return;
    final String reason;
    if (voice() == null) {
      reason = 'the voice is not downloaded';
    } else if (!engine.isLoaded) {
      reason = _loading != null ? 'the voice is still loading' : 'the voice is not loaded';
      if (_guiding) _maybeReload();
    } else {
      try {
        final audio = await engine.synthesize(text);
        if (epoch != _epoch) return;
        if (audio.isEmpty) return; // nothing to say (no words in it)
        await player.play(audio);
        return;
      } catch (e) {
        if (epoch != _epoch) return;
        reason = 'the voice failed on a prompt (${_why(e)})';
        if (_guiding) _maybeReload();
      }
    }
    log?.call("Voice: the phone's voice says this prompt: $reason");
    await _viaFallback(text, epoch);
  }

  /// A reload after a failure, at most once per [reloadEvery].
  void _maybeReload() {
    final last = _lastLoad;
    if (_loading != null || (last != null && _clock().difference(last) < reloadEvery)) return;
    unawaited(_load());
  }

  /// The phone's voice says [text] and the queue goes on when it has finished (or after as long as a prompt that long can take).
  Future<void> _viaFallback(String text, int epoch) async {
    final f = fallback;
    final wait = _fallbackWait = Completer<void>();
    try {
      await f.speak(text);
      if (f is IdleSpeaker && epoch == _epoch && !wait.isCompleted) {
        final ms = (3000 + 120 * text.length).clamp(3000, 30000);
        await wait.future.timeout(Duration(milliseconds: ms), onTimeout: () {});
      }
    } catch (e) {
      log?.call("Voice: the phone's voice failed (${_why(e)})");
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
