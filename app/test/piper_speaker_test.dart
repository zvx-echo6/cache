import 'dart:async';
import 'dart:typed_data';

import 'package:cache/nav/voice/piper_speaker.dart';
import 'package:cache_voice/prepare.dart';
import 'package:flutter_test/flutter_test.dart';

import 'voice_fakes.dart';

void main() {
  late FakePhoneVoice phone;
  late FakeEngine engine;
  late FakePlayer player;
  late PreparedVoice? ready;
  late int idles;
  late List<String> logs;
  late DateTime now;

  setUp(() {
    phone = FakePhoneVoice();
    engine = FakeEngine();
    player = FakePlayer();
    ready = testPrepared();
    idles = 0;
    logs = [];
    now = DateTime(2026, 12, 9, 12);
  });

  PiperSpeaker make({Duration openingWait = Duration.zero, Duration previewHold = const Duration(minutes: 2)}) => PiperSpeaker(
      fallback: phone, engine: engine, player: player, voice: () => ready, log: logs.add, clock: () => now, openingWait: openingWait, previewHold: previewHold)
    ..onIdle = () => idles++;

  Future<void> pump() => Future<void>.delayed(Duration.zero);

  test('the voice says a prompt: made by the engine, played, the focus let go, then idle', () async {
    final s = make();
    await s.beginGuidance();
    expect(engine.loaded, isTrue);
    await s.speak('Turn left onto Main Street.');
    await s.settled;
    expect(engine.spoken, ['Turn left onto Main Street.']);
    expect(player.events, ['play', 'release']);
    expect(phone.said, isEmpty);
    expect(idles, 1);
  });

  test('prompts are said one after the other, in the order given, and idle comes once, after the last', () async {
    final s = make();
    await s.beginGuidance();
    player.gate = Completer<bool>();
    await s.speak('one');
    await s.speak('two');
    await s.speak('three');
    await pump();
    expect(engine.spoken, ['one']); // the second is not made while the first plays
    expect(idles, 0);
    final first = player.gate!;
    player.gate = Completer<bool>();
    first.complete(true);
    await pump();
    await pump();
    expect(engine.spoken, ['one', 'two']);
    expect(idles, 0);
    final second = player.gate!;
    player.gate = null;
    second.complete(true);
    await s.settled;
    expect(engine.spoken, ['one', 'two', 'three']);
    expect(player.events.where((e) => e == 'play').length, 3);
    expect(player.events.last, 'release');
    expect(idles, 1);
  });

  test('stop drops what waits, stops what plays at once, and idle fires once for the drop', () async {
    final s = make();
    await s.beginGuidance();
    player.gate = Completer<bool>();
    await s.speak('one');
    await s.speak('two');
    await s.speak('three');
    await pump();
    expect(player.events, ['play']);
    await s.stop();
    await s.settled;
    expect(engine.spoken, ['one']);
    expect(player.events, containsAllInOrder(['play', 'stop']));
    expect(phone.stops, 1);
    expect(idles, 1);
    // It works again after a stop.
    player.gate = null;
    await s.speak('four');
    await s.settled;
    expect(engine.spoken, ['one', 'four']);
    expect(idles, 2);
  });

  test('stop with nothing to say does not announce idle', () async {
    final s = make();
    await s.stop();
    await s.settled;
    expect(idles, 0);
  });

  test('stop while a prompt is being made drops it: nothing is played', () async {
    final s = make();
    await s.beginGuidance();
    engine.synthGate = Completer<void>();
    await s.speak('one');
    await pump();
    await s.stop();
    engine.synthGate!.complete();
    await s.settled;
    expect(player.played, 0);
    expect(phone.said, isEmpty);
    expect(idles, 1);
  });

  test('Joe spells a short all-capital name that is not a word only when the big lexicon is on the phone; a word typed in capitals stays', () async {
    PiperSpeaker withCheck(bool Function(String)? Function() check) =>
        PiperSpeaker(fallback: phone, engine: engine, player: player, voice: () => ready, log: logs.add, clock: () => now, openingWait: Duration.zero, wordCheck: check)
          ..onIdle = () => idles++;
    // Before the Kokoro voice is downloaded there is no lexicon: the token goes to the engine as it is.
    var s = withCheck(() => null);
    await s.beginGuidance();
    await s.speak('Turn left to ISR on US 95.');
    await s.settled;
    expect(engine.spoken, ['Turn left to ISR on U.S. 95.']);
    // With the lexicon: ISR is letters, HOME is a word.
    engine.spoken.clear();
    s = withCheck(() => (w) => const {'turn', 'left', 'to', 'on', 'home'}.contains(w));
    await s.beginGuidance();
    await s.speak('Turn left to ISR on US 95.');
    await s.speak('Turn left to HOME.');
    await s.settled;
    expect(engine.spoken, ['Turn left to I.S.R. on U.S. 95.', 'Turn left to HOME.']);
  });

  test('a timed offer that expires during synthesis is dropped before playback', () async {
    final s = make();
    await s.beginGuidance();
    final synthesis = Completer<void>();
    engine.synthGate = synthesis;
    var current = true;
    final receipt = s.speakTracked('Take US 20', isCurrent: () => current);
    await pump();
    current = false;
    synthesis.complete();
    expect(await receipt, isFalse);
    await s.settled;
    expect(engine.spoken, ['Take U.S. 20'], reason: 'the road number is said in words (expandRoadRefs)');
    expect(player.played, 0);
    expect(phone.said, isEmpty);
  });

  test('playback receipts distinguish a completed turn from interrupted and queued turns', () async {
    final s = make();
    await s.beginGuidance();
    player.gate = Completer<bool>();
    final first = s.speakTracked('First turn');
    await pump();
    player.gate!.complete(true);
    expect(await first, isTrue);
    player.gate = Completer<bool>();
    final second = s.speakTracked('Second turn');
    final third = s.speakTracked('Third turn');
    await pump();
    await s.stop();
    expect(await second, isFalse);
    expect(await third, isFalse);
    await s.settled;
    expect(engine.spoken, ['First turn', 'Second turn']);
  });

  test('without a downloaded voice the phone says the prompts, in order, and idle comes after them', () async {
    ready = null;
    final s = make();
    await s.beginGuidance();
    expect(engine.events, isEmpty); // nothing to load
    await s.speak('one');
    await s.speak('two');
    await s.settled;
    expect(phone.said, ['one', 'two']);
    expect(engine.spoken, isEmpty);
    expect(idles, 1);
    expect(logs.where((l) => l.contains('not downloaded')).length, 2);
  });

  test('a prompt the phone is still saying holds the next one back, so the order is kept', () async {
    ready = null;
    phone.finishAtOnce = false;
    final s = make();
    await s.speak('one');
    await s.speak('two');
    await pump();
    await pump();
    expect(phone.said, ['one']);
    phone.onIdle!(); // the phone has said "one"
    await pump();
    await pump();
    expect(phone.said, ['one', 'two']);
    expect(idles, 0);
    phone.onIdle!();
    await s.settled;
    expect(idles, 1);
  });

  test('the first prompt does not wait for the voice to load: the phone says it, and the next ones use the voice', () async {
    engine.loadGate = Completer<void>();
    final s = make();
    final starting = s.beginGuidance();
    await pump();
    expect(engine.loaded, isFalse);
    await s.speak('first');
    await s.settled;
    expect(phone.said, ['first']);
    expect(logs.where((l) => l.contains('still loading')).length, 1);
    engine.loadGate!.complete();
    await starting;
    expect(engine.loaded, isTrue);
    await s.speak('second');
    await s.settled;
    expect(engine.spoken, ['second']);
    expect(phone.said, ['first']);
  });

  test('a voice that cannot be loaded leaves the phone speaking, with the reason logged', () async {
    engine.loadError = SpeechException('the model is damaged');
    final s = make();
    await s.beginGuidance();
    await s.speak('hello there');
    await s.settled;
    expect(phone.said, ['hello there']);
    expect(logs.join('\n'), contains('the model is damaged'));
    expect(logs.join('\n'), isNot(contains('hello there')));
  });

  test('if the voice fails on a prompt, the phone says that prompt, the reason is logged, and the speaker keeps working', () async {
    final s = make();
    await s.beginGuidance();
    engine.synthError = SpeechException('the engine made no audio');
    await s.speak('secret destination street');
    await s.settled;
    expect(phone.said, ['secret destination street']);
    expect(logs.join('\n'), contains('the engine made no audio'));
    expect(logs.join('\n'), isNot(contains('secret destination street')));
    engine.synthError = null;
    await s.speak('next');
    await s.settled;
    expect(engine.spoken.last, 'next');
    expect(phone.said, ['secret destination street']);
    expect(idles, 2);
  });

  test('if the player fails, the phone says the prompt', () async {
    final s = make();
    await s.beginGuidance();
    player.playError = SpeechException('playback failed (play_failed)');
    await s.speak('turn');
    await s.settled;
    expect(phone.said, ['turn']);
    expect(idles, 1);
  });

  test('an engine that went away is loaded again after a failure, at most once a minute', () async {
    final s = make();
    await s.beginGuidance();
    now = now.add(const Duration(minutes: 2));
    engine.loaded = false; // the worker was stopped (it took too long on a prompt)
    engine.events.clear();
    await s.speak('one');
    await s.settled;
    await pump();
    expect(engine.events, ['load']);
    engine.loaded = false;
    engine.events.clear();
    await s.speak('two');
    await s.settled;
    expect(engine.events, isEmpty); // not again within the minute
    now = now.add(const Duration(minutes: 2));
    await s.speak('three');
    await s.settled;
    await pump();
    expect(engine.events, ['load']);
    expect(phone.said, ['one', 'two', 'three']);
  });

  test('the voice is loaded when guidance starts and let go when it ends', () async {
    final s = make();
    expect(engine.loaded, isFalse);
    await s.beginGuidance();
    expect(engine.events, ['load']);
    expect(engine.voiceLoaded, same(ready));
    await s.endGuidance();
    expect(engine.events, ['load', 'unload']);
    expect(engine.loaded, isFalse);
  });

  test('a voice that becomes ready during guidance is loaded then', () async {
    ready = null;
    final s = make();
    await s.beginGuidance();
    expect(engine.events, isEmpty);
    ready = testPrepared();
    s.voiceChanged();
    await pump();
    expect(engine.events, ['load']);
    // Outside guidance it is not.
    await s.endGuidance();
    engine.events.clear();
    s.voiceChanged();
    await pump();
    expect(engine.events, isEmpty);
  });

  test('prompts with no words are not spoken', () async {
    final s = make();
    await s.beginGuidance();
    await s.speak('   ');
    await s.speak('');
    await s.settled;
    expect(engine.spoken, isEmpty);
    expect(phone.said, isEmpty);
    expect(idles, 0);
  });

  test('speech that comes back empty is not handed to the phone', () async {
    final empty = _EmptyEngine();
    final s2 = PiperSpeaker(fallback: phone, engine: empty, player: player, voice: () => ready, log: logs.add)..onIdle = () => idles++;
    await s2.beginGuidance();
    await s2.speak('...');
    await s2.settled;
    expect(phone.said, isEmpty);
    expect(player.played, 0);
    expect(idles, 1);
  });

  // The load starts when a route is shown, not when guidance starts.
  test('a route shown loads the voice at once; guidance then finds it loaded and the first prompt is the voice', () async {
    final s = make();
    await s.routeShown();
    expect(engine.events, ['load']);
    await s.beginGuidance();
    expect(engine.events, ['load']); // not loaded again
    await s.speak('first');
    await s.settled;
    expect(engine.spoken, ['first']);
    expect(phone.said, isEmpty);
  });

  test('the opening prompt waits for a voice that is still loading, up to the wait, and is the voice', () async {
    engine.loadGate = Completer<void>();
    final s = make(openingWait: const Duration(seconds: 5));
    final starting = s.beginGuidance();
    await pump();
    await s.speak('first');
    await pump();
    expect(phone.said, isEmpty); // waiting
    expect(engine.spoken, isEmpty);
    engine.loadGate!.complete();
    await starting;
    await s.settled;
    expect(engine.spoken, ['first']);
    expect(phone.said, isEmpty);
  });

  test('a voice that is not loaded within the wait leaves the opening prompt to the phone; the next ones use the voice', () async {
    engine.loadGate = Completer<void>();
    final s = make(openingWait: const Duration(milliseconds: 30));
    final starting = s.beginGuidance();
    await pump();
    await s.speak('first');
    await s.settled;
    expect(phone.said, ['first']);
    engine.loadGate!.complete();
    await starting;
    await s.speak('second');
    await s.settled;
    expect(engine.spoken, ['second']);
    // Only the opening prompt waits: with the voice loading again (after an unload) the next ones do not.
    expect(phone.said, ['first']);
  });

  test('a preview that closes without a start lets the voice go after the hold, not before', () async {
    final s = make(previewHold: const Duration(milliseconds: 80));
    await s.routeShown();
    await s.routeGone(afterGuidance: false);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(engine.loaded, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(engine.loaded, isFalse);
    expect(engine.events, ['load', 'unload']);
  });

  test('a route shown again within the hold keeps the voice, loaded once', () async {
    final s = make(previewHold: const Duration(milliseconds: 80));
    await s.routeShown();
    await s.routeGone(afterGuidance: false);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await s.routeShown();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(engine.events, ['load']);
    expect(engine.loaded, isTrue);
  });

  test('guidance starting within the hold keeps the voice; clearing the route after guidance lets it go at once', () async {
    final s = make(previewHold: const Duration(milliseconds: 80));
    await s.routeShown();
    await s.routeGone(afterGuidance: false);
    await s.beginGuidance();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(engine.loaded, isTrue);
    await s.routeShown();
    await s.endGuidance(); // the route is still shown: the voice stays
    expect(engine.loaded, isTrue);
    await s.routeGone(afterGuidance: true);
    expect(engine.loaded, isFalse);
    expect(engine.events, ['load', 'unload']);
  });

  test('the log never holds the words of a prompt', () async {
    final s = make();
    await s.beginGuidance();
    await s.speak('Turn left onto Quiet Cul de Sac');
    engine.synthError = StateError('Turn left onto Quiet Cul de Sac failed');
    await s.speak('Then go to Maple Court');
    await s.settled;
    ready = null;
    await s.speak('Arrive at Elm Street');
    await s.settled;
    final all = logs.join('\n').toLowerCase();
    for (final w in ['quiet', 'maple', 'elm', 'cul de sac']) {
      expect(all, isNot(contains(w)));
    }
  });
}

class _EmptyEngine extends FakeEngine {
  @override
  Future<PcmAudio> synthesize(String text) async => PcmAudio(Int16List(0), 22050);
}
