import 'dart:async';
import 'dart:io';

import 'package:cache/nav/named_prompt.dart';
import 'package:cache/nav/speaker.dart';
import 'package:cache/nav/voice/nav_voice.dart';
import 'package:cache/nav/voice/piper_speaker.dart';
import 'package:cache/nav/voice/voice_manager.dart';
import 'package:cache/nav/voice_guidance/voice_note.dart';
import 'package:cache/nav/voice_names.dart';
import 'package:cache_search/cache_search.dart';
import 'package:cache_voice/prepare.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'voice_fakes.dart';
import 'nav_fakes.dart';
import 'support/voice_nav_rig.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  namedGuidanceTests();
  final made = <NavVoice>[];
  late Directory support;
  late TestVoice voice;
  late FakeFetcher fetcher;
  late FakeEngine engine;
  late FakePlayer player;
  late FakePhoneVoice phone;
  late TestNotifier nav;
  late bool guiding;
  late bool shown;
  setUp(() {
    support = Directory.systemTemp.createTempSync('nav_voice_');
    voice = TestVoice();
    fetcher = FakeFetcher(voice);
    engine = FakeEngine();
    player = FakePlayer();
    phone = FakePhoneVoice();
    nav = TestNotifier();
    guiding = false;
    shown = false;
    made.clear();
  });
  tearDown(() {
    support.deleteSync(recursive: true);
  });

  NavVoice make() {
    final manager = VoiceManager(
      supportDir: () async => support,
      fetcher: fetcher,
      downloadsBlocked: () async => false,
      entry: voice.entry,
      espeak: EspeakDataInstaller(assets: FakeEspeakAssets()),
      freeSpace: (_) => 1 << 40,
    );
    final speaker = PiperSpeaker(fallback: phone, engine: engine, player: player, voice: () => manager.prepared, previewHold: const Duration(milliseconds: 400));
    final v = NavVoice(
      speaker: speaker,
      manager: manager,
      piper: speaker,
    );
    made.add(v);
    return v;
  }

  void start(NavVoice v) => v.start(nav: nav, guiding: () => guiding, routeShown: () => shown);
  Future<void> settle() async {
    // Polls until nothing is running (a download and its preparing take a moment on a busy machine).
    await Future<void>.delayed(const Duration(milliseconds: 20));
    for (var i = 0; i < 400; i++) {
      final st = [for (final v in made) v.manager?.status];
      if (!st.contains(VoiceStatus.downloading) && !st.contains(VoiceStatus.preparing)) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('guidance loads the engine when it starts and lets it go when it ends', () async {
    final v = make();
    await v.manager!.ensure();
    start(v);
    await settle();
    guiding = true;
    nav.notifyListeners();
    await settle();
    expect(engine.loaded, isTrue);
    await v.speaker.speak('Turn right.');
    await v.piper!.settled;
    expect(engine.spoken, ['Turn right.']);
    expect(phone.said, isEmpty);
    guiding = false;
    nav.notifyListeners();
    await settle();
    expect(engine.loaded, isFalse);
    v.dispose();
  });

  test('a route shown (the preview) loads the voice; guidance keeps it; clearing the route after guidance lets it go', () async {
    final v = make();
    await v.manager!.ensure();
    start(v);
    await settle();
    expect(engine.loaded, isFalse);
    shown = true;
    nav.notifyListeners();
    await settle();
    expect(engine.loaded, isTrue);
    guiding = true;
    nav.notifyListeners();
    await settle();
    expect(engine.events, ['load']);
    await v.speaker.speak('Turn right.');
    await v.piper!.settled;
    expect(engine.spoken, ['Turn right.']);
    expect(phone.said, isEmpty);
    guiding = false;
    shown = false;
    nav.notifyListeners();
    await settle();
    expect(engine.loaded, isFalse);
    expect(engine.events, ['load', 'synth', 'unload']);
    v.dispose();
  });

  test('a preview closed without a start lets the voice go after the hold; one shown again before that keeps it', () async {
    final v = make();
    await v.manager!.ensure();
    start(v);
    await settle();
    shown = true;
    nav.notifyListeners();
    await settle();
    shown = false;
    nav.notifyListeners();
    await settle();
    expect(engine.loaded, isTrue);
    shown = true;
    nav.notifyListeners();
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(engine.loaded, isTrue);
    shown = false;
    nav.notifyListeners();
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(engine.loaded, isFalse);
    expect(engine.events, ['load', 'unload']);
    v.dispose();
  });

  test('a voice that finishes downloading during guidance is loaded as soon as it is ready', () async {
    final v = make();
    start(v);
    guiding = true;
    nav.notifyListeners();
    await settle();
    expect(engine.events, isEmpty);
    await v.speaker.speak('first');
    await v.piper!.settled;
    expect(phone.said, ['first']);
    await v.manager!.ensure();
    await settle();
    expect(engine.loaded, isTrue);
    await v.speaker.speak('second');
    await v.piper!.settled;
    expect(engine.spoken, ['second']);
    v.dispose();
  });

  test('on a platform without the voice the speaker is the phone voice itself and nothing is watched', () async {
    final v = NavVoice(speaker: phone);
    v.start(nav: nav, guiding: () => true);
    expect(v.speaker, same(phone));
    expect(v.manager, isNull);
    v.dispose();
  });
}

void namedGuidanceTests() {
  Map<String, dynamic> routeJson({String name = 'Boise'}) {
    final json = namedRoadsRouteJson();
    (json['to'] as Map)['name'] = name;
    return json;
  }

  double before(Map<String, dynamic> route, double meters) => 13 / 40 - meters / (route['distance_m'] as num);

  VoiceNamesReply reply(List<VoiceName> names, int generation, String ipa) => (
    generation: generation,
    hits: [for (final (i, name) in names.indexed) (id: i, start: 0, end: name.text.length, ipa: ipa)],
  );

  test('preview prefetches both locations and a late reply never delays an opening', () async {
    final generation = ValueNotifier<int?>(3);
    addTearDown(generation.dispose);
    final pending = Completer<VoiceNamesReply>();
    final voice = _SpokenNames();
    final calls = <List<VoiceName>>[];
    final rig = await VoiceNavRig.create(speaker: voice, generation: generation, resolver: (names) {
      calls.add(names);
      return pending.future;
    });
    final route = routeJson(name: 'Lakeside Boulevard');
    expect(rig.nav.previewSnapshot(MapRoute.fromJson(route)), isTrue);
    expect(calls.single.take(2).map((n) => n.text), ['Lakeside Boulevard', 'Lakeside Boulevard']);
    expect(calls.single.take(2).map((n) => n.point).toSet(), hasLength(2));
    await rig.nav.start();
    await rig.progress(0);
    expect(voice.named, isEmpty);
    expect(voice.said.single, startsWith('Starting navigation to Lakeside Boulevard.'));
    pending.complete(reply(calls.single, 3, 'lˈeɪk'));
    await pumpEventQueue(times: 2);
    await rig.progress(before(route, 700));
    expect(voice.named.single.phones.single.ipa, 'lˈeɪk');
    expect(voice.said, hasLength(2));
  });

  test('a stale re-route reply is discarded even when the new route uses the same id and names', () async {
    final generation = ValueNotifier<int?>(7);
    addTearDown(generation.dispose);
    final old = Completer<VoiceNamesReply>();
    final calls = <List<VoiceName>>[];
    final voice = _SpokenNames();
    final rig = await VoiceNavRig.create(speaker: voice, generation: generation, resolver: (names) {
      calls.add(names);
      return calls.length == 1 ? old.future : Future.value(reply(names, 7, 'nˈuː'));
    });
    final first = MapRoute.fromJson(routeJson());
    final second = MapRoute.fromJson(routeJson());
    rig.backend.onRoute = (_, _, _) async => second;
    expect(rig.nav.previewSnapshot(first), isTrue);
    await rig.nav.start(quietOpening: true);
    await rig.progress(0, offRoute: true);
    expect(rig.nav.route, same(second));
    expect(calls, hasLength(2));
    old.complete(reply(calls.first, 7, 'oʊld'));
    await pumpEventQueue(times: 2);
    await rig.progress(before(second.raw, 700));
    expect(voice.said.first, 'Rerouting.');
    expect(voice.named.single.phones.single.ipa, 'nˈuː');
  });

  test('selecting another route, adding a stop and names generation changes refresh the cache', () async {
    final generation = ValueNotifier<int?>(1);
    addTearDown(generation.dispose);
    final voice = _SpokenNames();
    final calls = <(int?, List<VoiceName>)>[];
    final rig = await VoiceNavRig.create(speaker: voice, generation: generation, resolver: (names) async {
      calls.add((generation.value, names));
      return reply(names, generation.value!, generation.value == 1 ? 'bˈɔɪzi' : 'bˈɔɪsi');
    });
    final primary = routeJson()..['alternatives'] = [routeJson(name: 'Sandpoint')..['route_id'] = 'alt'];
    final stopped = MapRoute.fromJson(routeJson()..['route_id'] = 'with-stop');
    rig.backend.onRoute = (_, _, _) async => MapRoute.fromJson(primary);
    final destination = MapRoute.fromJson(primary).destination;
    final place = MapPlace(id: 'p', type: 'place', name: 'Boise', kind: '', address: '',
      lat: destination.lat, lon: destination.lon, matched: 'name');
    rig.location.publish(fixAt(42.5, -113.8));
    await rig.nav.openDirections(place);
    rig.nav.selectRoute(1);
    await rig.nav.start(quietOpening: true);
    await rig.progress(0);
    rig.backend.onRoute = (_, _, _) async => stopped;
    expect(await rig.nav.addStopWhileGuiding(place), isTrue);
    generation.value = 2;
    expect(calls.map((call) => (call.$1, call.$2.first.text)), [(1, 'Boise'), (1, 'Sandpoint'), (1, 'Boise'), (2, 'Boise')]);
    expect(rig.nav.route, same(stopped));

    await pumpEventQueue(times: 2);
    await rig.progress(before(stopped.raw, 700));
    expect(voice.named.single.phones.single.ipa, 'bˈɔɪsi');
    generation.value = null;
    await rig.progress(before(stopped.raw, 260));
    expect(voice.named, hasLength(1));
    expect(voice.said, hasLength(2));
    expect(voice.said.last, contains('Lakeside Boulevard'));
    await rig.nav.end();
    generation.value = 3;
    expect(calls, hasLength(4));
  });

  test('late notes resolve for their own place, and mute and End stop speech', () async {
    final generation = ValueNotifier<int?>(1);
    addTearDown(generation.dispose);
    final voice = _SpokenNames();
    final backend = _LateNotes();
    final calls = <List<VoiceName>>[];
    final rig = await VoiceNavRig.create(backend: backend, speaker: voice, generation: generation, resolver: (names) async {
      calls.add(names);
      return reply(names, 1, 'bˈɔɪzi');
    });
    final route = routeJson();
    final turn = (route['distance_m'] as num).toDouble() * 13 / 40;
    expect(rig.nav.previewSnapshot(MapRoute.fromJson(route)), isTrue);
    await rig.nav.start(quietOpening: true);
    await rig.progress(before(route, 700));
    expect(voice.named, hasLength(1));
    backend.pending.complete([
      VoiceNote(id: 'lm:1', kind: VoiceNote.turnLandmark, maneuverIndex: 1, fromM: turn - 1000, toM: turn,
        phrase: 'the Boise shop', spokenName: (start: 4, end: 9),
        place: const VoicePlace(id: 'p:boise', brand: 'Boise', lat: 43.61, lon: -116.20)),
    ]);
    await pumpEventQueue(times: 2);
    expect(calls, hasLength(2));
    expect(calls.last.single.point, const GeoPoint(43.61, -116.20));
    await rig.progress(before(route, 260));
    final prompt = voice.named.last;
    expect(prompt.phones.map((p) => prompt.text.substring(p.start16, p.end16)), ['Lakeside Boulevard', 'Boise']);
    rig.nav.toggleVoice();
    await rig.progress(before(route, 40));
    expect(voice.named, hasLength(2));
    expect(voice.stops, 1);
    await rig.nav.end();
    expect(voice.stops, 2);
  });
}

class _SpokenNames extends FakeSpeaker implements NamedSpeaker {
  final named = <SpeechPrompt>[];

  @override
  Future<void> speakNamed(SpeechPrompt prompt) async {
    named.add(prompt);
    await speak(prompt.text);
  }
}

class _LateNotes extends FakeBackend {
  final pending = Completer<List<VoiceNote>>();

  @override
  Future<List<VoiceNote>> voiceNotes(MapRoute route, {required int departEpochS, String travel = 'drive',
    List<String> hiddenPlaceIds = const []}) => pending.future;
}

/// A ChangeNotifier whose notifyListeners can be called from a test.
class TestNotifier extends ChangeNotifier {
  @override
  // ignore: unnecessary_overrides
  void notifyListeners() => super.notifyListeners();
}
