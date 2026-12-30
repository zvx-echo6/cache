import 'dart:async';
import 'dart:collection';

import 'package:cache_voice/prepare.dart';

import '../speaker.dart';
import '../units.dart';
import 'piece_builder.dart';
import 'prompt_ahead.dart';
import 'prompt_pieces.dart';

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
class PiperSpeaker implements GuardedSpeaker, TrackedSpeaker, IdleSpeaker, PreparingSpeaker {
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
    bool prepareAhead = false,
    int ahead = 4,
    this.wordCheck,
  })  : _clock = clock ?? DateTime.now,
        _ahead = AheadQueue(ahead: ahead) {
    final f = fallback;
    if (f is IdleSpeaker) f.onIdle = _fallbackIdle;
    if (prepareAhead) {
      pieces = PieceBuilder(build: (piece) => engine.synthesize(expandRoadRefs(piece)), canBuild: () => engine.isLoaded, log: log);
    }
  }

  /// Gives the check that says whether a lowercase token is a word of the big pronunciation lexicon (the copy bundled with the
  /// app), or null when there is none. With it, a short all-capital name that is not a word is spelled out ([expandRoadRefs]);
  /// without it nothing of that kind is spelled and the token goes to the voice as it is. Kokoro checks the words itself against
  /// the same file, so this is for Joe.
  final Future<bool Function(String lowercaseWord)?> Function()? wordCheck;

  /// Builds and keeps the audio of prompt pieces ahead of time (null for a voice that makes each prompt when it is said, as Joe
  /// does). Prompts are split into pieces ([splitPrompt]); a prompt whose pieces are ready plays at once, and one that is not
  /// plays its first piece as soon as it is built while the rest are built behind it.
  PieceBuilder? pieces;
  final AheadQueue _ahead;

  /// Called when a prompt goes to the fallback voice because this voice cannot say it (not downloaded, not loaded, failed).
  void Function(bool loading)? onFallback;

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

  @override
  void planRoute(RoutePrompts route) {
    _ahead.plan(route);
    _refreshAhead();
  }

  /// The route's prompts worked out again (voice notes arrived): what is prepared follows them, from the same maneuver on.
  void replanRoute(RoutePrompts route) {
    _ahead.replan(route);
    _refreshAhead();
  }

  @override
  void advanceTo(int maneuverKey) {
    _ahead.advance(maneuverKey);
    _refreshAhead();
  }

  @override
  void dropPlan() {
    _ahead.clear();
    pieces?.clear();
  }

  /// The pieces of the prompts wanted now, in the order they are needed, to be built behind whatever is being said.
  void _refreshAhead() {
    final b = pieces;
    if (b == null) return;
    final seen = <String>{};
    b.want([
      for (final prompt in _ahead.wanted)
        for (final piece in splitPrompt(prompt))
          if (seen.add(piece)) piece,
    ]);
  }

  Future<void> _unloadNow() async {
    _unloadTimer?.cancel();
    _unloadTimer = null;
    final loading = _loading;
    if (loading != null) await loading;
    if (_guiding || _routeShown) return;
    pieces?.abort();
    final wasLoaded = engine.isLoaded;
    try {
      await engine.unload();
      if (wasLoaded) log?.call('Voice: unloaded');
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
        // The first prompts of the route are built now, while the route is shown, so Start has nothing to wait for.
        _refreshAhead();
        pieces?.kick();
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
    } else if (pieces != null) {
      final r = await _sayPieces(text, live);
      if (r.fallbackText == null) return r.played;
      reason = r.why!;
      if (_guiding) _maybeReload();
      log?.call("Voice: the phone's voice says this prompt: $reason");
      onFallback?.call(false);
      return _viaFallback(r.fallbackText!, live, guarded: isCurrent != null);
    } else {
      try {
        final check = wordCheck;
        final isWord = check == null ? null : await check();
        if (!live()) return false;
        final audio = await engine.synthesize(expandRoadRefs(text, isWord: isWord));
        if (!live() || audio.isEmpty) return false;
        return await player.play(audio);
      } catch (e) {
        if (!live()) return false;
        reason = 'the voice failed on a prompt (${_why(e)})';
        if (_guiding) _maybeReload();
      }
    }
    log?.call("Voice: the phone's voice says this prompt: $reason");
    onFallback?.call(_loading != null);
    return _viaFallback(text, live, guarded: isCurrent != null);
  }

  /// Says [text] from its pieces: every piece is asked for in order (a ready one at once, the others built before any piece that is
  /// only wanted ahead), the pieces that are ready play together, and the first plays as soon as it is there while the rest are
  /// built behind it. When a piece cannot be built, what is left of the prompt goes to the fallback voice ([fallbackText]).
  Future<({bool played, String? fallbackText, String? why})> _sayPieces(String text, bool Function() live) async {
    final parts = splitPrompt(text);
    if (parts.isEmpty) return (played: false, fallbackText: null, why: null);
    final b = pieces!;
    final sw = Stopwatch()..start();
    final got = List<PcmAudio?>.filled(parts.length, null);
    final futures = <Future<PcmAudio>>[];
    var readyAtOnce = 0;
    final missed = <String>[];
    for (var i = 0; i < parts.length; i++) {
      if (b.isReady(parts[i])) {
        readyAtOnce++;
      } else {
        // Why this piece was not ready: counts and distance wording only, never the words (they hold street names).
        final rank = b.wantedRank(parts[i]);
        final words = parts[i].trim().split(RegExp(r'\s+')).length;
        final queued = b.isWanted(parts[i]) && rank != null;
        String outside() {
          String distance(String piece) => Fmt.spokenDistanceIn(piece) ?? 'none';
          final nearest = b.nearestWanted(parts[i], n: 1);
          return 'not in the prepared set of ${b.wantedCount} (its distance: ${distance(parts[i])}; '
              'the nearest prepared one\'s: ${nearest.isEmpty ? 'none' : distance(nearest.first)})';
        }

        missed.add('piece ${i + 1} of ${parts.length} ($words word${words == 1 ? '' : 's'}) was not ready: '
            '${queued ? '${_ordinal(rank)} in the queue, not built yet' : outside()}');
      }
      final f = b.need(parts[i]);
      futures.add(f);
      f.then<void>((a) => got[i] = a, onError: (Object _) {});
    }
    var i = 0, gaps = 0;
    int? firstMs;
    while (i < parts.length) {
      final before = sw.elapsedMilliseconds;
      try {
        await futures[i];
      } catch (e) {
        if (!live()) return (played: false, fallbackText: null, why: null);
        return (played: false, fallbackText: parts.sublist(i).join(' '), why: 'the voice failed on a prompt (${_why(e)})');
      }
      if (!live()) return (played: false, fallbackText: null, why: null);
      if (i > 0 && sw.elapsedMilliseconds - before > 50) gaps++;
      final chunk = <PcmAudio>[await futures[i]];
      var j = i + 1;
      while (j < parts.length && (got[j] ?? b.audio(parts[j])) != null) {
        chunk.add((got[j] ?? b.audio(parts[j]))!);
        j++;
      }
      firstMs ??= sw.elapsedMilliseconds;
      final ok = await player.play(mergeAudio(chunk));
      if (!ok || !live()) return (played: false, fallbackText: null, why: null);
      i = j;
    }
    for (final m in missed) {
      log?.call('Voice: $m');
    }
    log?.call('Voice: a prompt of ${parts.length} piece${parts.length == 1 ? '' : 's'} ($readyAtOnce ready when asked): first sound after '
        '${firstMs}ms, $gaps wait${gaps == 1 ? '' : 's'} between pieces');
    return (played: true, fallbackText: null, why: null);
  }

  static String _ordinal(int n) => switch (n) {
        1 => '1st',
        2 => '2nd',
        3 => '3rd',
        _ => '${n}th',
      };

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
