import 'dart:async';
import 'dart:io';

import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/speaker.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/nav/voice/kokoro_manager.dart';
import 'package:cache/nav/voice/nav_voice.dart';
import 'package:cache/nav/voice/piper_speaker.dart';
import 'package:cache/nav/voice/prompt_pieces.dart';
import 'package:cache/nav/voice/voice_manager.dart';
import 'package:cache/nav/voice_guidance/voice_note.dart';
import 'package:cache_search/cache_search.dart';
import 'package:cache_voice/prepare.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';
import 'voice_fakes.dart';

class _StationaryPhonePosition implements PositionSource {
  @override
  Future<LocationPermissionState> permission() async => LocationPermissionState.granted;
  @override
  Future<LocationPermissionState> requestPermission() async => LocationPermissionState.granted;
  @override
  Future<bool> serviceEnabled() async => true;
  @override
  Future<Fix> current() async => fixAt(42.5, -113.8);
  @override
  Stream<Fix> stream() => StreamController<Fix>().stream;
  @override
  Future<void> openAppSettings() async {}
  @override
  Future<void> openLocationSettings() async {}
}

/// Builds only as many pieces as [budget] says, then holds every further build: what is ready at Start is what was built in the
/// time the preview gave.
class _BudgetEngine extends FakeEngine {
  int budget = 0;

  @override
  Future<PcmAudio> synthesize(String text) async {
    while (spoken.length >= budget) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return super.synthesize(text);
  }
}

/// The speaker between guidance and the voice in the app (CarAwareSpeaker) asks the car before it speaks, so the voice is asked a
/// moment after guidance has said the line.
class _LateSpeaker implements Speaker {
  _LateSpeaker(this.inner);

  final Speaker inner;

  /// What guidance said, in order (the lines as they are spoken).
  final said = <String>[];

  @override
  Future<void> speak(String text) async {
    said.add(text);
    await Future<void>.delayed(Duration.zero);
    await inner.speak(text);
  }

  @override
  Future<void> stop() => inner.stop();
}

class _Kokoro extends KokoroVoiceManager {
  _Kokoro()
      : super(supportDir: () async => Directory.systemTemp, fetcher: FakeFetcher(TestVoice()), downloadsBlocked: () async => false);

  @override
  PreparedVoice? get prepared => testPrepared();

  @override
  Future<bool> ensure({bool force = false}) async => true;

  @override
  Future<void> refresh() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the real nav path: preview, then Start, then the first two prompts are cache hits, the opening is built first', () async {
    final dir = Directory.systemTemp.createTempSync('kokoro_path');
    final support = Directory.systemTemp.createTempSync('kokoro_path_support');
    final location = LocationService(source: _StationaryPhonePosition(), settingsDirOverride: dir);
    await location.init();
    final backend = FakeBackend();
    final gps = FakeNavPosition();
    final engine = _BudgetEngine();
    final logs = <String>[];
    final voice = TestVoice();
    final joeManager = VoiceManager(
      supportDir: () async => support,
      fetcher: FakeFetcher(voice),
      downloadsBlocked: () async => false,
      entry: voice.entry,
      espeak: EspeakDataInstaller(assets: FakeEspeakAssets()),
      freeSpace: (_) => 1 << 40,
    );
    final phone = FakePhoneVoice();
    final joe = PiperSpeaker(fallback: phone, engine: FakeEngine(), player: FakePlayer(), voice: () => joeManager.prepared);
    final kokoroManager = _Kokoro();
    final kokoro = PiperSpeaker(
      fallback: joe,
      engine: engine,
      player: FakePlayer(),
      voice: () => kokoroManager.prepared,
      log: logs.add,
      prepareAhead: true,
      openingWait: Duration.zero,
    );
    final navVoice = NavVoice(speaker: kokoro, manager: joeManager, piper: joe, kokoro: kokoro, kokoroManager: kokoroManager, log: logs.add);
    final nav = NavState(
      backend: backend,
      location: location,
      speaker: _LateSpeaker(navVoice.speaker),
      positionSource: gps,
      fmt: const Fmt(UnitSystem.imperial),
      onFollow: (_) {},
      clock: () => DateTime(2026, 10, 26, 12),
      searchDebounce: const Duration(milliseconds: 5),
      meaningDebounce: const Duration(milliseconds: 25),
    );
    navVoice.start(
      nav: nav,
      guiding: () => nav.guiding,
      routeShown: () => nav.routes.isNotEmpty,
      routeKey: () => nav.route,
      promptPlan: nav.promptPlan,
      nextManeuver: () => nav.guiding ? nav.progress?.next?.index : null,
      planRevision: () => nav.voiceNotesRevision,
    );
    addTearDown(() {
      nav.dispose();
      navVoice.dispose();
      location.dispose();
      dir.deleteSync(recursive: true);
      support.deleteSync(recursive: true);
    });
    Future<void> settle([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));

    final json = fakeRouteJson();
    var fraction = 0.0;
    backend.onProgress = (r, lat, lon) async => MapProgress.fromJson(fakeProgressJson(json, fraction));
    backend.onRoute = (to, mode, from) async => MapRoute.fromJson(json);
    location.publish(fixAt(42.5, -113.8));

    // The preview: the route is shown, the voice loads, and the plan is handed over.
    await nav.openDirections(MapPlace(id: 'place:4', type: 'place', name: 'Cassia Regional Hospital', kind: 'Hospital', address: '', lat: 42.5, lon: -113.5, matched: 'name'));
    await settle();
    final plan = nav.promptPlan()!;
    final openingPieces = splitPrompt(plan.opening.single);
    final firstPrompt = plan.groups.first.prompts.first;
    final secondPieces = splitPrompt(firstPrompt);
    // The preview gave time for the opening and the first maneuver's first prompt, and not for more.
    engine.budget = openingPieces.length + secondPieces.length;
    kokoro.planRoute(plan); // the same plan again changes nothing: what is built stays
    await settle(100);
    expect(engine.spoken.take(openingPieces.length).toList(), openingPieces, reason: 'the opening is built first');
    expect(engine.spoken.skip(openingPieces.length).toList(), secondPieces.where((p) => !openingPieces.contains(p)).toList(),
        reason: 'the first maneuver\'s prompt is next in line');
    final builtBeforeStart = engine.spoken.length;

    // Start: guidance names the first maneuver as the next one at once; the opening is said on the first fix.
    await nav.start();
    await settle();
    expect(engine.spoken.length, builtBeforeStart, reason: 'Start built nothing: the opening was not dropped and rebuilt');
    fraction = 0.01;
    gps.controller.add(fixAt(42.5, -113.797, heading: 90));
    await settle(100);
    expect(logs.where((l) => l.contains('a prompt of ${openingPieces.length} piece')).single, contains('(${openingPieces.length} ready when asked)'));
    expect(engine.spoken.length, builtBeforeStart, reason: 'the opening was a cache hit');

    // The second prompt of the drive: the far prompt of the first turn, 790 m before it.
    final total = (json['distance_m'] as num).toDouble();
    fraction = 13 / 40 - 790 / total;
    gps.controller.add(fixAt(42.5, -113.5, heading: 90));
    await settle(100);
    final second = logs.where((l) => l.contains('a prompt of ${secondPieces.length} piece') && l.contains('ready when asked')).toList();
    expect(second, isNotEmpty);
    expect(second.last, contains('(${secondPieces.length} ready when asked)'), reason: 'the second prompt was a cache hit');
    expect(engine.spoken.length, builtBeforeStart, reason: 'nothing was built for it');
    expect(logs.any((l) => l.contains('Voice: memory at')), isTrue);
    expect(logs.where((l) => l.contains('memory')).join(' '), isNot(contains('Cassia')));
  });

  test('the voiced lines (lane clause, "then" tail, a landmark that arrives after Start) are prepared: every prompt of the first turn is a full hit', () async {
    final dir = Directory.systemTemp.createTempSync('kokoro_voiced');
    final support = Directory.systemTemp.createTempSync('kokoro_voiced_support');
    final location = LocationService(source: _StationaryPhonePosition(), settingsDirOverride: dir);
    await location.init();
    final backend = FakeBackend();
    final gps = FakeNavPosition();
    final engine = _BudgetEngine()..budget = 1 << 30;
    final logs = <String>[];
    final voice = TestVoice();
    final joeManager = VoiceManager(
      supportDir: () async => support,
      fetcher: FakeFetcher(voice),
      downloadsBlocked: () async => false,
      entry: voice.entry,
      espeak: EspeakDataInstaller(assets: FakeEspeakAssets()),
      freeSpace: (_) => 1 << 40,
    );
    final joe = PiperSpeaker(fallback: FakePhoneVoice(), engine: FakeEngine(), player: FakePlayer(), voice: () => joeManager.prepared);
    final kokoroManager = _Kokoro();
    final kokoro = PiperSpeaker(
      fallback: joe,
      engine: engine,
      player: FakePlayer(),
      voice: () => kokoroManager.prepared,
      log: logs.add,
      prepareAhead: true,
      openingWait: Duration.zero,
    );
    final navVoice = NavVoice(speaker: kokoro, manager: joeManager, piper: joe, kokoro: kokoro, kokoroManager: kokoroManager, log: logs.add);
    final late = _LateSpeaker(navVoice.speaker);
    final nav = NavState(
      backend: backend,
      location: location,
      speaker: late,
      positionSource: gps,
      fmt: const Fmt(UnitSystem.imperial),
      onFollow: (_) {},
      clock: () => DateTime(2026, 10, 26, 12),
      searchDebounce: const Duration(milliseconds: 5),
      meaningDebounce: const Duration(milliseconds: 25),
    );
    navVoice.start(
      nav: nav,
      guiding: () => nav.guiding,
      routeShown: () => nav.routes.isNotEmpty,
      routeKey: () => nav.route,
      promptPlan: nav.promptPlan,
      nextManeuver: () => nav.guiding ? nav.progress?.next?.index : null,
      planRevision: () => nav.voiceNotesRevision,
    );
    addTearDown(() {
      nav.dispose();
      navVoice.dispose();
      location.dispose();
      dir.deleteSync(recursive: true);
      support.deleteSync(recursive: true);
    });
    Future<void> settle([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));

    // The first turn has lanes (two left lanes of four) and is followed by a second turn, so its at-turn prompt ends in a "then".
    final json = fakeRouteJson();
    final total = (json['distance_m'] as num).toDouble();
    final turn1 = 13 / 40 * total;
    final lanes = [
      {'directions': 1 << LaneDirection.left.index, 'active': 1 << LaneDirection.left.index},
      {'directions': 1 << LaneDirection.left.index, 'valid': 1 << LaneDirection.left.index},
      {'directions': 1 << LaneDirection.through.index},
      {'directions': 1 << LaneDirection.through.index},
    ];
    ((json['maneuvers'] as List)[1] as Map<String, dynamic>)['lanes'] = lanes;
    var fraction = 0.0;
    backend.onProgress = (r, lat, lon) async {
      final p = fakeProgressJson(json, fraction);
      final next = p['next'];
      if (next is Map<String, dynamic> && next['index'] == 1) next['lanes'] = lanes;
      return MapProgress.fromJson(p);
    };
    backend.onRoute = (to, mode, from) async => MapRoute.fromJson(json);
    // The landmark comes from the core after Start.
    backend.voiceNotesToReturn = [
      VoiceNote.tryParse({
        'id': 'lm:1',
        'kind': 'turn_landmark',
        'maneuver_index': 1,
        'priority': 1,
        'from_m': turn1 - 1000,
        'to_m': turn1,
        'phrase': 'the Shell',
        'relation': 'after',
        'side': null,
        'daylight': true,
        'place': {'id': 'p1', 'name': 'Shell', 'kind_id': 'fuel', 'brand': 'Shell', 'lat': 42.5, 'lon': -113.7},
      })!,
    ];
    location.publish(fixAt(42.5, -113.8));
    await nav.openDirections(MapPlace(id: 'place:4', type: 'place', name: 'Cassia Regional Hospital', kind: 'Hospital', address: '', lat: 42.5, lon: -113.5, matched: 'name'));
    await settle(200);
    await nav.start();
    await settle(300);
    expect(backend.voiceCalls, isNotEmpty, reason: 'the notes were asked for after Start');
    expect(nav.voiceNotesRevision, 1, reason: 'the landmark arrived and the plan was worked out again');
    final builtByDrive = engine.spoken.length;

    // The plan has the voiced lines, and they are the ones guidance says: the lane clause on the near prompt, the tail and the landmark at the turn.
    final group = nav.promptPlan()!.groups.first;
    expect(group.prompts.any((p) => p.contains('lanes')), isTrue, reason: 'a near line with the lane clause is prepared');
    expect(group.prompts.any((p) => p.contains('After the Shell') && p.contains(', then, ')), isTrue, reason: 'the at-turn line with landmark and tail is prepared');

    // Drive up to the turn: the far prompt, then the near prompt, then the at-turn prompt.
    Future<void> at(double metersBefore) async {
      fraction = (turn1 - metersBefore) / total;
      gps.controller.add(fixAt(42.5, -113.8 + 0.3 * fraction, heading: 90));
      await settle(100);
    }

    fraction = 0.01;
    gps.controller.add(fixAt(42.5, -113.797, heading: 90));
    await settle(100);
    await at(790);
    await at(325);
    await at(250);
    await at(60);
    final said = late.said.skip(1).toList(); // the opening is not one of the turn's prompts
    expect(said.where((s) => s.contains('lanes')), isNotEmpty, reason: 'the near prompt says the lanes');
    expect(said.last, 'After the Shell, turn left onto Road 1, then, in 5.5 miles, turn right.', reason: 'the at-turn line is the one main says');
    final hits = RegExp(r'a prompt of (\d+) pieces? \((\d+) ready when asked\)');
    final spokenPrompts = [for (final l in logs) if (hits.firstMatch(l) case final m?) (int.parse(m[1]!), int.parse(m[2]!))];
    expect(spokenPrompts.length, greaterThanOrEqualTo(said.length));
    for (final (pieces, ready) in spokenPrompts) {
      expect(ready, pieces, reason: 'every prompt of the first turn is a full cache hit');
    }
    expect(logs.where((l) => l.contains('was not ready')), isEmpty);
    expect(engine.spoken.length, builtByDrive, reason: 'nothing was built on demand while driving to the turn');
  });
}
