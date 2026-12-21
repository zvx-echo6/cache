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

  test('voice startup verifies the installed model without Regions', () async {
    final installer = make();
    expect(await installer.manager!.ensure(), isTrue);
    installer.dispose();
    final v = make();
    final ready = Completer<void>();
    v.manager!.addListener(() {
      if (v.manager!.status == VoiceStatus.ready && !ready.isCompleted) ready.complete();
    });
    try {
      expect(v.manager!.prepared, isNull);
      start(v);
      await ready.future.timeout(const Duration(seconds: 5));
      expect(v.manager!.prepared, isNotNull);
      expect(engine.loaded, isFalse);
    } finally {
      v.dispose();
    }
  });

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

/// A ChangeNotifier whose notifyListeners can be called from a test.
class TestNotifier extends ChangeNotifier {
  @override
  // ignore: unnecessary_overrides
  void notifyListeners() => super.notifyListeners();
}
