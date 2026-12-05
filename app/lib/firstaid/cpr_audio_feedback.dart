import 'dart:async';
import 'dart:typed_data';

import 'package:cache_search/diagnostics.dart';

import 'cpr_feedback.dart';
import 'cpr_metronome.dart';

/// A single audio session. [begin] must request playback synchronously, before
/// returning its Future, so the browser can associate it with the Start press.
/// An unavailable output drops ticks; it must never queue them for later.
abstract interface class CprAudioOutput {
  Future<void> begin(Uint8List wav);
  bool get ready;
  void tick();
  Future<void> end();
}

/// Keeps overlapping requests from stacking copies of the same short tick.
/// The output releases the voice when the source actually ends; this imposes
/// no new metronome interval. A coincident first breath tone may use the tick
/// already playing, while its separately scheduled second tone stays intact.
class CprAudioVoiceGate {
  Object? _active;

  bool play(void Function(void Function() ended) start) {
    if (_active != null) return false;
    final voice = Object();
    _active = voice;
    void ended() {
      if (identical(_active, voice)) _active = null;
    }
    try {
      start(ended);
      return true;
    } catch (_) {
      ended();
      rethrow;
    }
  }

  /// The audio output must stop its real sources as well as clearing ownership.
  void clear() { _active = null; }
}

/// Browser audio ownership, independent of Web APIs so stop/restart races can
/// be tested with an output that deliberately opens late or refuses playback.
/// The metronome still owns all compression timing and the visual beat.
class AudioCprFeedback implements CprFeedback {
  AudioCprFeedback({
    required this.output,
    Future<void> Function(Duration)? delay,
    Duration Function()? elapsed,
    this.diagnostics,
  }) : _delay = delay ?? Future<void>.delayed,
       _elapsed = elapsed ?? _monotonicClock();

  final CprAudioOutput Function() output;
  final Future<void> Function(Duration) _delay;
  final Duration Function() _elapsed;
  final DiagnosticRecorderGetter? diagnostics;
  _AudioSession? _session;
  int _cueGeneration = 0;

  @override
  Future<void> begin() async {
    _cueGeneration++;
    final previous = _session;
    _session = null;
    if (previous != null) {
      // Closing the old output starts immediately, but must not defer the new
      // browser audio request beyond this user gesture.
      unawaited(_close(previous).catchError((Object _) {}));
    }
    final span = diagnosticBegin(diagnostics, DiagnosticOperation.cprFeedback,
        suboperation: DiagnosticSuboperation.cprFeedbackBegin);
    _AudioSession? session;
    try {
      session = _AudioSession(output());
      _session = session;
      // No await precedes this call. A pending begin never holds up Stop, and
      // completion does not create or reactivate another output.
      await session.output.begin(cprTickWav());
      span?.end(identical(_session, session)
          ? DiagnosticOutcome.completedUnknown : DiagnosticOutcome.staleResult,
        reason: identical(_session, session)
            ? DiagnosticReason.unknown : DiagnosticReason.lifecycle);
    } catch (_) {
      if (session != null) {
        if (identical(_session, session)) _session = null;
        try { await _close(session); } catch (_) {}
      }
      span?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
      rethrow; // CprMetronome keeps the visual beat and records one failure.
    }
  }

  Future<void> _close(_AudioSession session) =>
      session.closing ??= Future<void>.sync(session.output.end);

  @override
  Future<void> end() async {
    _cueGeneration++;
    final session = _session;
    _session = null; // Fence ticks and delayed cues before awaiting cleanup.
    if (session != null) await _close(session);
  }

  bool _tick(_AudioSession? session) {
    if (session == null || !identical(session, _session) ||
        session.closing != null || !session.output.ready) {
      return false;
    }
    session.output.tick();
    return true;
  }

  @override
  Future<void> tick() async {
    // Continue resumes compressions within the same session. Its next tick
    // also retires any second breath tone still waiting in that session.
    _cueGeneration++;
    _tick(_session);
  }

  @override
  Future<void> buzz() async {} // Browser vibration is not offered by this output.

  @override
  Future<void> breathsCue({required bool sound, required bool vibration}) async {
    final cue = ++_cueGeneration;
    final session = _session;
    if (!sound || !_tick(session)) return;
    final due = _elapsed() + kCprCueGap;
    await _delay(kCprCueGap);
    // A browser can suspend a timer long after the breath cue was relevant.
    // Keep its original deadline: a delayed continuation must not replay the
    // second tone seconds later or acquire a new timing budget on resume.
    if (cue == _cueGeneration && _elapsed() <= due + kCprCueGap) {
      _tick(session);
    }
  }
}

Duration Function() _monotonicClock() {
  final clock = Stopwatch()..start();
  return () => clock.elapsed;
}

class _AudioSession {
  _AudioSession(this.output);
  final CprAudioOutput output;
  Future<void>? closing;
}
