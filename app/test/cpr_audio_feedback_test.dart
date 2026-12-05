import 'dart:async';
import 'dart:typed_data';

import 'package:cache/firstaid/cpr_audio_feedback.dart';
import 'package:cache/firstaid/cpr_feedback.dart';
import 'package:cache/firstaid/cpr_feedback_factory.dart';
import 'package:cache/firstaid/cpr_metronome.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_test/flutter_test.dart';

import 'support/cpr_fakes.dart';

class _Output implements CprAudioOutput {
  _Output({this.open, this.beginFailure = false, this.tickFailure = false});
  final Completer<void>? open;
  final bool beginFailure;
  final bool tickFailure;
  int begins = 0, ticks = 0, ends = 0;
  Uint8List? wav;
  bool available = false, ended = false;

  @override
  bool get ready => available && !ended;

  @override
  Future<void> begin(Uint8List wav) async {
    begins++;
    this.wav = wav;
    if (open != null) await open!.future;
    if (beginFailure) throw StateError('audio refused');
    available = true;
  }

  @override
  void tick() {
    if (!ready) throw StateError('not ready');
    if (tickFailure) throw StateError('audio stopped');
    ticks++;
  }

  @override
  Future<void> end() async {
    ends++;
    ended = true;
    available = false;
  }
}

class _Delay {
  final durations = <Duration>[];
  final pending = <Completer<void>>[];
  Future<void> call(Duration duration) {
    durations.add(duration);
    final done = Completer<void>();
    pending.add(done);
    return done.future;
  }
}

/// A fake audio adapter with the production voice gate and the real WAV's
/// source duration. Ending the source releases the gate, just as Web Audio's
/// ended event does; there is no rate limit or queued playback here.
class _TimedOutput extends _Output {
  _TimedOutput(this.clock);
  final FakeClock clock;
  final voice = CprAudioVoiceGate();
  final _sources = <Timer>[];
  late Duration duration;
  final tickTimes = <DateTime>[];
  int active = 0, mostActive = 0, coalesced = 0;

  @override
  Future<void> begin(Uint8List wav) {
    final data = ByteData.sublistView(wav);
    final rate = data.getUint32(24, Endian.little);
    final samples = data.getUint32(40, Endian.little) ~/ 2;
    duration = Duration(microseconds: (samples * 1000000 / rate).round());
    return super.begin(wav);
  }

  @override
  void tick() {
    if (!voice.play((ended) {
      super.tick();
      tickTimes.add(clock.now);
      active++;
      if (active > mostActive) mostActive = active;
      late final Timer source;
      source = clock.timer(duration, () {
        _sources.remove(source);
        active--;
        ended();
      });
      _sources.add(source);
    })) {
      coalesced++;
    }
  }

  @override
  Future<void> end() {
    for (final source in _sources) { source.cancel(); }
    _sources.clear();
    active = 0;
    voice.clear();
    return super.end();
  }
}

void main() {
  test('the factory keeps native channel feedback and selects audio in browsers', () {
    expect(createCprFeedback(), kIsWeb ? isA<AudioCprFeedback>() : isA<ChannelCprFeedback>());
  });

  test('opens synchronously from Start and uses the same generated phone tick', () async {
    final output = _Output();
    final feedback = AudioCprFeedback(output: () => output);
    final beginning = feedback.begin();
    expect(output.begins, 1, reason: 'the browser request stays in the user gesture');
    expect(output.wav, orderedEquals(cprTickWav()));
    await beginning;
    await feedback.tick();
    await feedback.buzz();
    expect(output.ticks, 1);
    await feedback.end();
    await feedback.end();
    expect(output.ends, 1, reason: 'the one audio session is closed once');
  });

  test('breaths use two ticks at the existing gap and obey the sound switch', () async {
    final output = _Output();
    final delay = _Delay();
    final feedback = AudioCprFeedback(output: () => output, delay: delay.call);
    await feedback.begin();
    await feedback.breathsCue(sound: false, vibration: true);
    expect(output.ticks, 0);
    expect(delay.pending, isEmpty);
    final cue = feedback.breathsCue(sound: true, vibration: false);
    expect(output.ticks, 1);
    expect(delay.durations, [kCprCueGap]);
    delay.pending.single.complete();
    await cue;
    expect(output.ticks, 2);
    await feedback.end();
  });

  test('a suspended second breath tone expires at its original deadline', () async {
    final output = _Output();
    final delay = _Delay();
    var elapsed = Duration.zero;
    final feedback = AudioCprFeedback(
      output: () => output,
      delay: delay.call,
      elapsed: () => elapsed,
    );
    await feedback.begin();
    final cue = feedback.breathsCue(sound: true, vibration: false);
    expect(output.ticks, 1);
    elapsed = const Duration(seconds: 5);
    delay.pending.single.complete();
    await cue;
    expect(output.ticks, 1, reason: 'resuming a tab does not replay its old breath tone');
    await feedback.tick();
    expect(output.ticks, 2, reason: 'an expired cue does not mute current compressions');
    await feedback.end();
  });

  test('a small breath timer delay retains the healthy second tone', () async {
    final output = _Output();
    final delay = _Delay();
    var elapsed = Duration.zero;
    final feedback = AudioCprFeedback(
      output: () => output,
      delay: delay.call,
      elapsed: () => elapsed,
    );
    await feedback.begin();
    final cue = feedback.breathsCue(sound: true, vibration: false);
    elapsed = kCprCueGap + const Duration(milliseconds: 30);
    delay.pending.single.complete();
    await cue;
    expect(output.ticks, 2);
    await feedback.end();
  });

  test('beats while opening or unavailable are dropped without a backlog', () async {
    final open = Completer<void>();
    final output = _Output(open: open);
    final delay = _Delay();
    final feedback = AudioCprFeedback(output: () => output, delay: delay.call);
    final beginning = feedback.begin();
    for (var i = 0; i < 20; i++) {
      await feedback.tick();
    }
    await feedback.breathsCue(sound: true, vibration: false);
    expect(output.ticks, 0);
    expect(delay.pending, isEmpty, reason: 'no delayed cue is queued while unavailable');
    open.complete();
    await beginning;
    expect(output.ticks, 0, reason: 'opening does not replay missed beats');
    await feedback.tick();
    expect(output.ticks, 1);
    output.available = false;
    await feedback.tick();
    output.available = true;
    expect(output.ticks, 1, reason: 'resuming also does not replay missed beats');
    await feedback.tick();
    expect(output.ticks, 2);
    await feedback.end();
  });

  test('Stop closes an output whose begin has not finished', () async {
    final open = Completer<void>();
    final output = _Output(open: open);
    final feedback = AudioCprFeedback(output: () => output);
    final beginning = feedback.begin();
    await feedback.end();
    expect(output.ends, 1, reason: 'Stop does not wait for audio permission/resume');
    open.complete();
    await beginning;
    await feedback.tick();
    expect(output.ticks, 0, reason: 'late initialization cannot revive a stopped session');
    expect(output.ends, 1);
  });

  test('restart does not let an old pending begin replace or stop the new output', () async {
    final open = Completer<void>();
    final old = _Output(open: open);
    final next = _Output();
    final outputs = [old, next].iterator;
    final feedback = AudioCprFeedback(output: () {
      outputs.moveNext();
      return outputs.current;
    });
    final oldBeginning = feedback.begin();
    final newBeginning = feedback.begin();
    expect(old.ends, 1);
    expect(next.begins, 1, reason: 'new playback is requested before yielding');
    await newBeginning;
    open.complete();
    await oldBeginning;
    await feedback.tick();
    expect(old.ticks, 0);
    expect(next.ticks, 1);
    expect(next.ends, 0);
    await feedback.end();
  });

  test('a late begin failure cannot clear the replacement session', () async {
    final open = Completer<void>();
    final old = _Output(open: open, beginFailure: true);
    final next = _Output();
    final outputs = [old, next].iterator;
    final feedback = AudioCprFeedback(output: () {
      outputs.moveNext();
      return outputs.current;
    });
    final oldFailure = expectLater(feedback.begin(), throwsStateError);
    await feedback.begin();
    open.complete();
    await oldFailure;
    await feedback.tick();
    expect(old.ends, 1);
    expect(next.ends, 0);
    expect(next.ticks, 1);
    await feedback.end();
  });

  test('Stop and restart suppress the old cue second tone', () async {
    final old = _Output();
    final next = _Output();
    final outputs = [old, next].iterator;
    final delay = _Delay();
    final feedback = AudioCprFeedback(output: () {
      outputs.moveNext();
      return outputs.current;
    }, delay: delay.call);
    await feedback.begin();
    final cue = feedback.breathsCue(sound: true, vibration: false);
    expect(old.ticks, 1);
    await feedback.end();
    await feedback.begin();
    await feedback.tick();
    delay.pending.single.complete();
    await cue;
    expect(old.ticks, 1, reason: 'stopped output gets no second tone');
    expect(next.ticks, 1, reason: 'an old cue cannot become a tone in the new session');
    await feedback.end();
  });

  test('disabled sound leaves the visual metronome running without audio ticks', () async {
    final clock = FakeClock();
    final output = _Output();
    final metronome = CprMetronome(
      rescheduleFromDelivery: true,
      feedback: AudioCprFeedback(output: () => output),
      mode: CprMode.withBreaths,
      now: () => clock.now,
      timer: clock.timer,
      sound: false,
      vibration: false,
    );
    await metronome.start();
    clock.advance(Duration(microseconds: (29 * kCprBeatMicros).round() + 1000));
    expect(metronome.totalBeats, 30);
    expect(metronome.phase, CprPhase.breaths);
    expect(output.ticks, 0);
    await metronome.stop();
    expect(output.ends, 1);
    metronome.dispose();
  });

  test('Continue cancels the pending second breath tone within the same session', () async {
    final clock = FakeClock();
    final output = _Output();
    final delay = _Delay();
    final metronome = CprMetronome(
      rescheduleFromDelivery: true,
      feedback: AudioCprFeedback(output: () => output, delay: delay.call),
      mode: CprMode.withBreaths,
      now: () => clock.now,
      timer: clock.timer,
      vibration: false,
    );
    await metronome.start();
    clock.advance(Duration(microseconds: (29 * kCprBeatMicros).round() + 1000));
    expect(metronome.phase, CprPhase.breaths);
    expect(delay.pending, hasLength(1));
    final beforeContinue = output.ticks;
    metronome.continueNow();
    expect(metronome.phase, CprPhase.pushing);
    expect(output.ticks, beforeContinue + 1, reason: 'Continue gives its immediate compression');
    delay.pending.single.complete();
    await Future<void>.delayed(Duration.zero);
    expect(output.ticks, beforeContinue + 1, reason: 'the obsolete second breath tone is dropped');
    clock.advance(Duration(microseconds: kCprBeatMicros.round()));
    expect(output.ticks, beforeContinue + 2, reason: 'the regular compression rhythm continues');
    await metronome.stop();
    metronome.dispose();
  });

  for (final delayedAt in [
    const Duration(seconds: 10),
    Duration(microseconds: (2 * kCprBeatMicros).round() - 1000),
    Duration(microseconds: (20 * kCprBeatMicros).round() - 1000),
  ]) {
    test('browser delay $delayedAt retires overdue beats after voices end', () async {
      final clock = FakeClock();
      final output = _TimedOutput(clock);
      // Unlike draining all queued events at one frozen instant, this models
      // catch-up callbacks arriving after the prior 35 ms source has ended.
      Timer queued(Duration delay, void Function() callback) => clock.timer(
        delay == Duration.zero ? const Duration(milliseconds: 40) : delay,
        callback,
      );
      final metronome = CprMetronome(
        feedback: AudioCprFeedback(output: () => output),
        rescheduleFromDelivery: true,
        now: () => clock.now,
        timer: queued,
        vibration: false,
      );
      await metronome.start();
      expect(output.ticks, 1);
      final start = clock.now;
      clock.now = start.add(delayedAt);
      final recoveredAt = clock.now;
      clock.advance(const Duration(milliseconds: 100));
      expect(output.ticks, 2,
        reason: 'the old replay loop emitted three sounds inside this recovery window');
      expect(metronome.totalBeats, 2,
        reason: 'missed timer slots are not counted as delivered compressions');
      expect(output.active, 0, reason: 'the recovery voice has actually ended');
      expect(output.mostActive, 1);
      final nextDue = recoveredAt.add(Duration(microseconds: kCprBeatMicros.round()));
      clock.advance(nextDue.difference(clock.now) - const Duration(microseconds: 1));
      expect(output.ticks, 2, reason: 'the next nominal old grid slot cannot add a near-boundary beat');
      clock.advance(const Duration(microseconds: 1));
      expect(output.ticks, 3);
      expect(output.tickTimes.last.difference(output.tickTimes[1]),
        Duration(microseconds: kCprBeatMicros.round()));
      await metronome.stop();
      clock.advance(const Duration(seconds: 2));
      expect(output.ticks, 3, reason: 'no queued recovery remains after Stop');
      metronome.dispose();
    });
  }

  test('the 30th compression supplies the coincident first cue and the second tone still plays', () async {
    final clock = FakeClock();
    final output = _TimedOutput(clock);
    Future<void> delay(Duration duration) {
      final done = Completer<void>();
      clock.timer(duration, done.complete);
      return done.future;
    }
    final metronome = CprMetronome(
      rescheduleFromDelivery: true,
      feedback: AudioCprFeedback(output: () => output, delay: delay),
      mode: CprMode.withBreaths,
      now: () => clock.now,
      timer: clock.timer,
      vibration: false,
    );
    await metronome.start();
    clock.advance(Duration(microseconds: (29 * kCprBeatMicros).round() + 1000));
    expect(metronome.phase, CprPhase.breaths);
    expect(output.ticks, 30);
    expect(output.coalesced, 1, reason: 'the first cue shares the 30th compression sound');
    clock.advance(kCprCueGap);
    await Future<void>.delayed(Duration.zero);
    expect(output.ticks, 31, reason: 'the second cue has its own source after the gap');
    expect(output.mostActive, 1);
    clock.advance(const Duration(seconds: kCprBreathsSeconds));
    expect(metronome.phase, CprPhase.pushing);
    expect(metronome.totalBeats, 31);
    expect(output.ticks, 32, reason: 'natural resume supplies the next regular compression');
    await metronome.stop();
    metronome.dispose();
  });

  test('a retired voice ending cannot release a newer active voice', () {
    final gate = CprAudioVoiceGate();
    late void Function() oldEnded, newEnded;
    expect(gate.play((ended) => oldEnded = ended), isTrue);
    gate.clear();
    expect(gate.play((ended) => newEnded = ended), isTrue);
    oldEnded();
    expect(gate.play((_) => fail('new voice still owns playback')), isFalse);
    newEnded();
    expect(gate.play((ended) => ended()), isTrue);
  });

  for (final refuseBegin in [true, false]) {
    test('visual beats continue when audio ${refuseBegin ? 'cannot open' : 'cannot play'}', () async {
      final clock = FakeClock();
      final output = _Output(beginFailure: refuseBegin, tickFailure: !refuseBegin);
      final metronome = CprMetronome(
      rescheduleFromDelivery: true,
        feedback: AudioCprFeedback(output: () => output),
        now: () => clock.now,
        timer: clock.timer,
        vibration: false,
      );
      await metronome.start();
      clock.advance(const Duration(seconds: 3));
      expect(metronome.phase, CprPhase.pushing);
      expect(metronome.totalBeats, greaterThan(5));
      await metronome.stop();
      expect(output.ends, 1);
      metronome.dispose();
    });
  }

  test('disposing during audio initialization closes the output and stops beats', () async {
    final clock = FakeClock();
    final open = Completer<void>();
    final output = _Output(open: open);
    final metronome = CprMetronome(
      rescheduleFromDelivery: true,
      feedback: AudioCprFeedback(output: () => output),
      now: () => clock.now,
      timer: clock.timer,
      vibration: false,
    );
    await metronome.start();
    final beats = metronome.totalBeats;
    metronome.dispose();
    expect(output.ends, 1);
    open.complete();
    await Future<void>.delayed(Duration.zero);
    clock.advance(const Duration(seconds: 3));
    expect(metronome.totalBeats, beats);
    expect(output.ticks, 0);
    expect(output.ends, 1);
  });
}
