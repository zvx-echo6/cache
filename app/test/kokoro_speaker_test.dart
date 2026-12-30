import 'dart:async';
import 'dart:typed_data';

import 'package:cache/nav/speaker.dart' show Speaker;
import 'package:cache/nav/voice/piece_builder.dart';
import 'package:cache/nav/voice/piper_speaker.dart';
import 'package:cache/nav/voice/prompt_ahead.dart';
import 'package:cache_voice/prepare.dart';
import 'package:flutter_test/flutter_test.dart';

import 'voice_fakes.dart';

/// An engine whose every prompt is held until the test lets it go, to show what is built, in which order, and when.
class HeldEngine implements SpeechEngine {
  bool loaded = false;
  final List<String> asked = [];
  final List<Completer<void>> gates = [];
  bool hold = false;
  Object? failOn;

  @override
  bool get isLoaded => loaded;

  @override
  Future<void> load(PreparedVoice voice) async => loaded = true;

  @override
  Future<PcmAudio> synthesize(String text) async {
    asked.add(text);
    if (hold) {
      final g = Completer<void>();
      gates.add(g);
      await g.future;
    }
    if (failOn != null && text.contains('${failOn!}')) throw SpeechException('no');
    return PcmAudio(Int16List.fromList([1, 2, 3, 4]), 24000);
  }

  @override
  Future<void> unload() async => loaded = false;
}

/// Records the length of what it plays.
class CountingPlayer implements PcmPlayer {
  final List<int> plays = [];
  final List<String> events = [];

  @override
  Future<bool> play(PcmAudio audio) async {
    plays.add(audio.samples.length);
    events.add('play');
    return true;
  }

  @override
  Future<void> stop() async => events.add('stop');

  @override
  Future<void> releaseFocus() async => events.add('release');
}

const plan = RoutePrompts(
  opening: ['Starting navigation to Home. 10 minutes, 3 miles. Head north on Main Street.'],
  groups: [
    PromptGroup(1, ['In half a mile, turn left onto Main Street.', 'In a quarter mile, turn left onto Main Street.', 'Turn left onto Main Street.']),
    PromptGroup(2, ['In half a mile, turn right onto Elm Street.', 'Turn right onto Elm Street.']),
    PromptGroup(3, ['In half a mile, keep left at the fork.', 'Keep left at the fork.']),
    PromptGroup(4, ['In half a mile, take the exit on the right.', 'Take the exit on the right.']),
    PromptGroup(5, ['In half a mile, merge onto the highway.', 'Merge onto the highway.']),
    PromptGroup(6, ['In half a mile, you reach your destination.', 'You have arrived at Home.']),
  ],
);

void main() {
  late FakePhoneVoice phone;
  late HeldEngine engine;
  late CountingPlayer player;
  late PreparedVoice? ready;
  late List<String> logs;

  setUp(() {
    phone = FakePhoneVoice();
    engine = HeldEngine();
    player = CountingPlayer();
    ready = testPrepared();
    logs = [];
  });

  PiperSpeaker make({Speaker? fallback}) =>
      PiperSpeaker(fallback: fallback ?? phone, engine: engine, player: player, voice: () => ready, log: logs.add, prepareAhead: true, openingWait: Duration.zero);

  Future<void> built(PiperSpeaker s) async {
    for (var i = 0; i < 400; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
      if (s.pieces!.pending.isEmpty) return;
    }
    fail('the pieces were not built: ${s.pieces!.pending}');
  }

  Future<void> pump() => Future<void>.delayed(const Duration(milliseconds: 20));

  group('road numbers', () {
    test('both voices get "US 30", "I-84" and "SH-55" in the words they are said in; the word "us" is left alone', () async {
      final s = make();
      await s.beginGuidance();
      await s.speak('Turn left onto US 30, then take I-84 to SH-55, and wave to us.');
      await s.settled;
      expect(engine.asked.join(' '), contains('U.S. 30'));
      expect(engine.asked.join(' '), contains('Interstate 84'));
      expect(engine.asked.join(' '), contains('State Highway 55'));
      expect(engine.asked.join(' '), contains('wave to us.'));
      expect(logs.join(' '), isNot(contains('U.S.')), reason: 'no words in the log');

      final joeEngine = FakeEngine();
      final joe = PiperSpeaker(fallback: phone, engine: joeEngine, player: FakePlayer(), voice: testPrepared);
      await joe.beginGuidance();
      await joe.speak('Turn left onto US 30.');
      await joe.settled;
      expect(joeEngine.spoken, ['Turn left onto U.S. 30.']);
    });
  });

  group('prepared ahead', () {
    test('the route\'s prompts are built while the route is shown, and a prepared prompt plays at once with nothing built for it', () async {
      final s = make();
      s.planRoute(plan);
      expect(engine.asked, isEmpty, reason: 'nothing is built before the voice is loaded');
      await s.routeShown(); // the preview: the voice loads
      await built(s);
      final builtBefore = engine.asked.length;
      expect(builtBefore, greaterThan(10));
      await s.beginGuidance();
      // The opening: three pieces, all ready, played as one.
      await s.speak('Starting navigation to Home. 10 minutes, 3 miles. Head north on Main Street.');
      await s.settled;
      expect(engine.asked.length, builtBefore, reason: 'a prepared prompt is not built again');
      expect(player.plays, [4 * 3]);
      // A far prompt: its two pieces, played as one.
      await s.speak('In half a mile, turn left onto Main Street.');
      await s.settled;
      expect(engine.asked.length, builtBefore);
      expect(player.plays, [12, 8]);
      expect(phone.said, isEmpty);
    });

    test('pieces shared by prompts are built once: every distance variant of an instruction reuses its piece', () async {
      final s = make();
      s.planRoute(plan);
      await s.routeShown();
      await built(s);
      expect(engine.asked.where((p) => p == 'turn left onto Main Street.'), hasLength(1));
      expect(engine.asked, containsAll(['In half a mile,', 'In a quarter mile,']));
    });

    test('only the next four maneuvers are prepared; advancing prepares the next one and lets the passed ones go', () async {
      final s = make();
      s.planRoute(plan);
      await s.routeShown();
      await built(s);
      final b = s.pieces!;
      expect(b.isReady('Merge onto the highway.'), isFalse, reason: 'maneuver 5 is the fifth');
      expect(b.isReady('Take the exit on the right.'), isTrue, reason: 'maneuver 4 is the fourth');
      expect(b.isReady('Turn left onto Main Street.'), isTrue);
      s.advanceTo(2);
      await built(s);
      expect(b.isReady('Merge onto the highway.'), isTrue);
      expect(b.isReady('Turn left onto Main Street.'), isFalse, reason: 'maneuver 1 has passed');
      expect(b.isReady('In half a mile,'), isTrue, reason: 'still needed by the others');
      expect(b.isReady('Starting navigation to Home.'), isFalse, reason: 'the opening goes once guidance has moved on');
    });

    test('a re-route drops what was prepared for the old route and prepares the new route\'s next four', () async {
      final s = make();
      s.planRoute(plan);
      await s.routeShown();
      await built(s);
      final b = s.pieces!;
      expect(b.isReady('Turn right onto Elm Street.'), isTrue);
      s.planRoute(const RoutePrompts(groups: [
        PromptGroup(1, ['In half a mile, turn around when possible.', 'Turn around when possible.']),
      ]));
      expect(b.isReady('Turn right onto Elm Street.'), isFalse);
      expect(b.isReady('In half a mile,'), isTrue, reason: 'a piece the new route also needs is kept');
      await built(s);
      expect(b.isReady('Turn around when possible.'), isTrue);
      expect(b.isReady('turn around when possible.'), isTrue);
      s.dropPlan();
      expect(b.readyCount, 0);
    });

    test('building goes on while a prompt plays, and what is being said never waits for what is only wanted', () async {
      final s = make();
      engine.hold = true;
      s.planRoute(plan);
      await s.routeShown();
      await pump();
      // One piece is under way: the first wanted one.
      expect(engine.asked, ['Starting navigation to Home.']);
      // A prompt that is not planned asks for its pieces: they are built before the rest of what was wanted.
      unawaited(s.speak('Take the next exit, then keep right.'));
      await pump();
      engine.gates.first.complete(); // the piece under way finishes
      await pump();
      expect(engine.asked.last, 'Take the next exit,', reason: 'next in the queue is the first piece of the prompt being said');
    });
  });

  group('a prompt that is not ready', () {
    test('is said in pieces: the first plays as soon as it is built, while the next is built behind it', () async {
      final s = make();
      engine.loaded = true;
      engine.hold = true;
      await s.beginGuidance();
      unawaited(s.speak('Turn right onto Elm Street, then keep left at the fork.'));
      await pump();
      expect(engine.asked, ['Turn right onto Elm Street,'], reason: 'one piece at a time');
      expect(player.plays, isEmpty);
      engine.gates[0].complete();
      await pump();
      expect(player.plays, [4], reason: 'the first piece plays at once');
      expect(engine.asked.last, 'then keep left at the fork.', reason: 'and the second is built behind it');
      engine.gates[1].complete();
      await s.settled;
      expect(player.plays, [4, 4]);
      expect(logs.join('\n'), contains('2 pieces (0 ready when asked)'));
      expect(logs.join('\n'), isNot(contains('Elm')), reason: 'the log never has the words');
    });

    test('a piece outside the prepared set is logged by its distance and the nearest prepared one, never by name', () async {
      final s = make();
      s.planRoute(plan);
      await s.routeShown();
      await built(s);
      await s.beginGuidance();
      await s.speak('In 500 feet, turn right onto Cedar Road.');
      await s.settled;
      final log = logs.join('\n');
      expect(log, contains('not in the prepared set of ${s.pieces!.wantedCount} (its distance: 500 feet; '));
      expect(log, contains("the nearest prepared one's: "));
      for (final name in ['Cedar', 'Elm', 'Main', 'Home']) {
        expect(log, isNot(contains(name)), reason: 'the log never has the words');
      }
    });

    test('a prompt of one piece is just built and played', () async {
      final s = make();
      await s.beginGuidance();
      await s.speak('Turn around.');
      await s.settled;
      expect(engine.asked, ['Turn around.']);
      expect(player.plays, [4]);
    });

    test('the pieces play together when they are all ready by the time the first has been built', () async {
      final s = make();
      await s.beginGuidance();
      await s.speak('In half a mile, turn left onto Main Street.');
      await s.settled;
      expect(player.plays.fold<int>(0, (a, b) => a + b), 8, reason: 'both pieces played, the first as soon as it was built');
      final before = player.plays.length;
      await s.speak('In half a mile, turn left onto Main Street.');
      await s.settled;
      expect(player.plays.skip(before), [8], reason: 'both ready now: one play');
    });

    test('stop empties the queue and a prompt in the middle of its pieces is dropped', () async {
      final s = make();
      await s.beginGuidance();
      engine.hold = true;
      final receipts = <Future<bool>>[
        s.speakTracked('Turn right onto Elm Street, then keep left at the fork.'),
        s.speakTracked('Merge onto the highway.'),
      ];
      await pump();
      await s.stop();
      engine.gates.first.complete();
      for (final g in engine.gates.skip(1)) {
        g.complete();
      }
      expect(await Future.wait(receipts), [false, false]);
      await s.settled;
      expect(player.plays, isEmpty);
      expect(phone.said, isEmpty);
    });
  });

  group('when Kokoro cannot say it', () {
    test('a prompt goes to the backup voice (Joe) while Kokoro is not downloaded, and is never built by Kokoro', () async {
      final joeEngine = FakeEngine();
      final joePlayer = FakePlayer();
      final joe = PiperSpeaker(fallback: phone, engine: joeEngine, player: joePlayer, voice: testPrepared);
      await joe.beginGuidance();
      ready = null; // Kokoro is not on the phone
      final s = make(fallback: joe);
      bool? loading;
      s.onFallback = (l) => loading = l;
      await s.beginGuidance();
      await s.speak('Turn left onto Main Street.');
      await s.settled;
      expect(engine.asked, isEmpty);
      expect(joeEngine.spoken, ['Turn left onto Main Street.']);
      expect(phone.said, isEmpty);
      expect(loading, isFalse);
      expect(logs.join('\n'), contains("the phone's voice says this prompt: the voice is not downloaded"));
    });

    test('a piece that fails sends the whole prompt to Joe when nothing has played yet, and only what is left when something has', () async {
      final joeEngine = FakeEngine();
      final joe = PiperSpeaker(fallback: phone, engine: joeEngine, player: FakePlayer(), voice: testPrepared);
      await joe.beginGuidance();
      final s = make(fallback: joe);
      await s.beginGuidance();
      engine.failOn = 'Elm';
      await s.speak('Turn right onto Elm Street, then keep left at the fork.');
      await s.settled;
      expect(joeEngine.spoken, ['Turn right onto Elm Street, then keep left at the fork.']);
      expect(player.plays, isEmpty);
      engine.failOn = 'right at';
      await s.speak('Turn right onto Main Street, then keep right at the fork.');
      await s.settled;
      expect(player.plays, [4], reason: 'the first piece was said by Kokoro');
      expect(joeEngine.spoken.last, 'then keep right at the fork.');
    });

    test('a Kokoro that fails to load leaves the prompt to Joe, and the fallback is told it is a failure, not a voice still loading', () async {
      final joeEngine = FakeEngine();
      final joe = PiperSpeaker(fallback: phone, engine: joeEngine, player: FakePlayer(), voice: testPrepared);
      await joe.beginGuidance();
      final failing = _FailingLoad();
      final s = PiperSpeaker(fallback: joe, engine: failing, player: player, voice: () => ready, log: logs.add, prepareAhead: true, openingWait: Duration.zero);
      bool? loading;
      s.onFallback = (l) => loading = l;
      await s.beginGuidance();
      await s.speak('Turn left.');
      await s.settled;
      expect(joeEngine.spoken, ['Turn left.']);
      expect(loading, isFalse);
      expect(s.pieces!.readyCount, 0);
    });

    test('letting the voice go drops every prepared piece', () async {
      final s = make();
      s.planRoute(plan);
      await s.routeShown();
      await built(s);
      expect(s.pieces!.readyCount, greaterThan(0));
      await s.routeGone(afterGuidance: true);
      expect(engine.loaded, isFalse);
      expect(s.pieces!.readyCount, 0);
    });
  });

  group('PieceBuilder', () {
    test('nearestWanted gives the prepared pieces closest in wording, best first', () {
      final b = PieceBuilder(build: (p) async => PcmAudio(Int16List(10), 24000), canBuild: () => false);
      b.want(['In 800 feet,', 'In half a mile,', 'In a quarter mile,', 'In 500 feet,', 'Turn left.']);
      expect(b.nearestWanted('In 600 feet,'), unorderedEquals(['In 800 feet,', 'In 500 feet,']));
      expect(b.nearestWanted('In 500 feet,', n: 1), ['In 500 feet,']);
      expect(b.nearestWanted('x'), hasLength(2));
      expect(PieceBuilder(build: (p) async => PcmAudio(Int16List(10), 24000), canBuild: () => false).nearestWanted('x'), isEmpty);
    });

    test('the audio held is bounded: nothing more is built ahead at the byte limit, and abort lets everything go', () async {
      final built = <String>[];
      final logs = <String>[];
      final b = PieceBuilder(
        build: (p) async {
          built.add(p);
          return PcmAudio(Int16List(1000), 24000); // 2000 bytes
        },
        canBuild: () => true,
        maxBytes: 5000,
        log: logs.add,
      );
      b.want(['a', 'b', 'c', 'd', 'e']);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(built, ['a', 'b', 'c'], reason: 'the third piece reaches the limit');
      expect(b.bytes, 6000);
      expect(logs.last, contains('3 ready, 6 KiB held'));
      await b.need('z'); // a prompt being said is always built
      expect(built, contains('z'));
      b.abort();
      expect(b.bytes, 0);
      expect(b.readyCount, 0);
    });

    test('one piece at a time, needed pieces before wanted ones, in the order asked', () async {
      final order = <String>[];
      final gates = <Completer<void>>[];
      final b = PieceBuilder(
        build: (p) async {
          order.add(p);
          final g = Completer<void>();
          gates.add(g);
          await g.future;
          return PcmAudio(Int16List.fromList([1]), 24000);
        },
        canBuild: () => true,
      );
      b.want(['a', 'b', 'c']);
      expect(order, ['a']);
      final needZ = b.need('z');
      final needY = b.need('y');
      gates[0].complete();
      await Future<void>.delayed(Duration.zero);
      expect(order, ['a', 'z']);
      gates[1].complete();
      await needZ;
      await Future<void>.delayed(Duration.zero);
      expect(order, ['a', 'z', 'y']);
      gates[2].complete();
      await needY;
      await Future<void>.delayed(Duration.zero);
      expect(order, ['a', 'z', 'y', 'b']);
      expect(b.builtForNow, 2);
    });

    test('a failed piece completes its waiters with the error and is not tried again ahead', () async {
      var tries = 0;
      final b = PieceBuilder(build: (p) async {
        tries++;
        throw SpeechException('no');
      }, canBuild: () => true);
      b.want(['a']);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(tries, 1);
      await expectLater(b.need('a'), throwsA(isA<SpeechException>()));
      expect(tries, 2, reason: 'a prompt being said asks again');
      b.abort();
      expect(b.readyCount, 0);
    });
  });
}

class _FailingLoad extends HeldEngine {
  @override
  Future<void> load(PreparedVoice voice) async => throw SpeechException('no');
}
