import 'dart:async';
import 'dart:io';

import 'package:cache/nav/voice/nav_voice.dart';
import 'package:cache/nav/voice/piper_speaker.dart';
import 'package:cache/nav/voice/voice_manager.dart';
import 'package:cache_voice/prepare.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'voice_fakes.dart';

void main() {
  final made = <NavVoice>[];
  late Directory support;
  late TestVoice voice;
  late FakeFetcher fetcher;
  late FakeEngine engine;
  late FakePlayer player;
  late FakePhoneVoice phone;
  late TestNotifier nav;
  late TestNotifier regions;
  late TestNotifier settings;
  late StreamController<int> connection;
  late bool guiding;
  late bool shown;
  late bool routing;
  late bool blocked;
  late DateTime now;

  setUp(() {
    support = Directory.systemTemp.createTempSync('nav_voice_');
    voice = TestVoice();
    fetcher = FakeFetcher(voice);
    engine = FakeEngine();
    player = FakePlayer();
    phone = FakePhoneVoice();
    nav = TestNotifier();
    regions = TestNotifier();
    settings = TestNotifier();
    connection = StreamController<int>.broadcast();
    guiding = false;
    shown = false;
    routing = false;
    blocked = false;
    now = DateTime(2026, 12, 9, 12);
    made.clear();
  });
  tearDown(() {
    connection.close();
    support.deleteSync(recursive: true);
  });

  NavVoice make() {
    final manager = VoiceManager(
      supportDir: () async => support,
      fetcher: fetcher,
      downloadsBlocked: () async => blocked,
      entry: voice.entry,
      espeak: EspeakDataInstaller(assets: FakeEspeakAssets()),
      freeSpace: (_) => 1 << 40,
      clock: () => now,
    );
    final speaker = PiperSpeaker(fallback: phone, engine: engine, player: player, voice: () => manager.prepared, previewHold: const Duration(milliseconds: 400));
    final v = NavVoice(
      speaker: speaker,
      manager: manager,
      piper: speaker,
      blocked: () async => blocked,
      connectionChanges: connection.stream,
      settings: settings,
      checkEvery: Duration.zero,
      clock: () => now,
    );
    made.add(v);
    return v;
  }

  Future<void> start(NavVoice v) => v.start(nav: nav, guiding: () => guiding, routeShown: () => shown, regions: regions, routingReady: () => routing);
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

  test('a phone that already has routing gets the voice when the app starts', () async {
    routing = true;
    final v = make();
    await start(v);
    await settle();
    expect(v.manager!.status, VoiceStatus.ready);
    expect(fetcher.calls, contains('big'));
    v.dispose();
  });

  test('without routing nothing is downloaded; when a region gets its routing the voice follows', () async {
    final v = make();
    await start(v);
    regions.notifyListeners();
    await settle();
    expect(fetcher.calls, isEmpty);
    expect(v.manager!.status, VoiceStatus.absent);
    routing = true;
    regions.notifyListeners();
    await settle();
    expect(v.manager!.status, VoiceStatus.ready);
    v.dispose();
  });

  test('the data policy blocking holds the voice back; it comes when the connection changes to one that is allowed', () async {
    routing = true;
    blocked = true;
    final v = make();
    await start(v);
    await settle();
    expect(v.manager!.status, VoiceStatus.waitingForWifi);
    expect(fetcher.calls, isEmpty);
    blocked = false;
    connection.add(1);
    await settle();
    expect(v.manager!.status, VoiceStatus.ready);
    v.dispose();
  });

  test('an installed voice is not downloaded again', () async {
    routing = true;
    final first = make();
    await start(first);
    await settle();
    first.dispose();
    fetcher.calls.clear();
    final again = make();
    await start(again);
    await settle();
    expect(again.manager!.status, VoiceStatus.ready);
    expect(fetcher.calls, isEmpty);
    again.dispose();
  });

  test('guidance loads the engine when it starts and lets it go when it ends', () async {
    routing = true;
    final v = make();
    await start(v);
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
    routing = true;
    final v = make();
    await start(v);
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
    routing = true;
    final v = make();
    await start(v);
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
    await start(v);
    guiding = true;
    nav.notifyListeners();
    await settle();
    expect(engine.events, isEmpty);
    await v.speaker.speak('first');
    await v.piper!.settled;
    expect(phone.said, ['first']);
    routing = true;
    regions.notifyListeners();
    await settle();
    expect(engine.loaded, isTrue);
    await v.speaker.speak('second');
    await v.piper!.settled;
    expect(engine.spoken, ['second']);
    v.dispose();
  });

  test('on a platform without the voice the speaker is the phone voice itself and nothing is watched', () async {
    final v = NavVoice(speaker: phone);
    await v.start(nav: nav, guiding: () => true, regions: regions, routingReady: () => true);
    expect(v.speaker, same(phone));
    expect(v.manager, isNull);
    v.dispose();
  });
}

/// A ChangeNotifier whose notifyListeners can be called from a test.
class TestNotifier extends ChangeNotifier {
  @override
  // ignore: unnecessary_overrides
  void notifyListeners() => super.notifyListeners();
}
