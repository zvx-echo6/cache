import 'dart:io';
import 'dart:typed_data';

import 'package:cache/nav/voice/kokoro_manager.dart';
import 'package:cache/nav/voice/nav_voice.dart';
import 'package:cache/nav/voice/piper_speaker.dart';
import 'package:cache/nav/voice/prompt_ahead.dart';
import 'package:cache/nav/voice/voice_manager.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache_voice/prepare.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'voice_fakes.dart';

class _Nav extends ChangeNotifier {
  @override
  // ignore: unnecessary_overrides
  void notifyListeners() => super.notifyListeners();
}

/// A Kokoro manager that is ready, or not, at the test's say.
class _Kokoro extends KokoroVoiceManager {
  _Kokoro()
      : super(
          supportDir: () async => Directory.systemTemp,
          fetcher: FakeFetcher(TestVoice()),
          downloadsBlocked: () async => false,
        );

  PreparedVoice? voiceReady;
  int ensures = 0;

  @override
  PreparedVoice? get prepared => voiceReady;

  @override
  Future<bool> ensure({bool force = false}) async {
    ensures++;
    return voiceReady != null;
  }

  @override
  Future<void> refresh() async {}

  void becomeReady() {
    voiceReady = testPrepared();
    status = VoiceStatus.ready;
    notifyListeners();
  }
}

RoutePrompts plan(String tag) => RoutePrompts(
      opening: ['Starting navigation to $tag. 10 minutes, 3 miles. Head north on Main Street.'],
      groups: [for (var i = 1; i <= 6; i++) PromptGroup(i, ['In half a mile, turn onto $tag$i Street.', 'Turn onto $tag$i Street.'])],
    );

void main() {
  late Directory support;
  late TestVoice voice;
  late FakeEngine joeEngine;
  late FakeEngine kokoroEngine;
  late FakePhoneVoice phone;
  late _Nav nav;
  late _Kokoro kokoroManager;
  late bool guiding, shown;
  late Object? routeKey;
  late int? next;
  late RoutePrompts? current;
  late NavVoice v;

  setUp(() {
    support = Directory.systemTemp.createTempSync('kokoro_nav_voice_');
    voice = TestVoice();
    joeEngine = FakeEngine();
    kokoroEngine = FakeEngine();
    phone = FakePhoneVoice();
    nav = _Nav();
    kokoroManager = _Kokoro();
    guiding = false;
    shown = false;
    routeKey = null;
    next = null;
    current = null;
  });
  tearDown(() {
    v.dispose();
    support.deleteSync(recursive: true);
  });

  Future<void> make({bool joeDownloaded = true}) async {
    final joeManager = VoiceManager(
      supportDir: () async => support,
      fetcher: FakeFetcher(voice),
      downloadsBlocked: () async => false,
      entry: voice.entry,
      espeak: EspeakDataInstaller(assets: FakeEspeakAssets()),
      freeSpace: (_) => 1 << 40,
    );
    if (joeDownloaded) await joeManager.ensure();
    final joe = PiperSpeaker(fallback: phone, engine: joeEngine, player: FakePlayer(), voice: () => joeManager.prepared, previewHold: const Duration(milliseconds: 300));
    final kokoro = PiperSpeaker(
      fallback: joe,
      engine: kokoroEngine,
      player: FakePlayer(),
      voice: () => kokoroManager.prepared,
      prepareAhead: true,
      previewHold: const Duration(milliseconds: 300),
      openingWait: Duration.zero,
    );
    v = NavVoice(speaker: kokoro, manager: joeManager, piper: joe, kokoro: kokoro, kokoroManager: kokoroManager);
    v.start(
      nav: nav,
      guiding: () => guiding,
      routeShown: () => shown,
      routeKey: () => routeKey,
      promptPlan: () => current,
      nextManeuver: () => guiding ? next : null,
    );
  }

  Future<void> settle() async {
    for (var i = 0; i < 30; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('the app uses Kokoro with Joe and the system voice as fallbacks on mobile', () {
    v = NavVoice.forApp(
      phoneVoice: phone,
      mobile: true,
      supportDir: () async => support,
      policy: DataPolicy(settings: AppSettings(settingsDirOverride: support)),
    );

    expect(v.kokoroManager, isNotNull);
    expect(v.speaker, same(v.kokoro));
    expect(v.kokoro!.fallback, same(v.piper));
    expect(v.piper!.fallback, same(phone));
  });

  test('Kokoro downloaded: the preview loads Kokoro, not Joe, and builds the route\'s first prompts while the route is shown', () async {
    kokoroManager.becomeReady();
    await make();
    final route = Object();
    routeKey = route;
    current = plan('A');
    shown = true;
    nav.notifyListeners();
    await settle();
    expect(kokoroEngine.loaded, isTrue);
    expect(joeEngine.loaded, isFalse, reason: 'only one voice is in memory');
    expect(kokoroEngine.spoken, contains('Starting navigation to A.'), reason: 'the opening is built before Start');
    expect(kokoroManager.ensures, greaterThan(0));
  });

  test('Kokoro not downloaded yet: Joe is the voice (loaded with the route) and Kokoro is not loaded', () async {
    await make();
    routeKey = Object();
    current = plan('A');
    shown = true;
    nav.notifyListeners();
    await settle();
    guiding = true;
    nav.notifyListeners();
    await settle();
    expect(joeEngine.loaded, isTrue);
    expect(kokoroEngine.loaded, isFalse);
    await v.speaker.speak('Turn right.');
    await v.piper!.settled;
    expect(joeEngine.spoken, ['Turn right.']);
    expect(kokoroEngine.spoken, isEmpty);
    expect(phone.said, isEmpty);
  });

  test('a new route (a re-route) drops the old plan and hands over the new one; the window moves as maneuvers pass', () async {
    kokoroManager.becomeReady();
    await make();
    routeKey = Object();
    current = plan('A');
    shown = true;
    nav.notifyListeners();
    await settle();
    guiding = true;
    next = 1;
    nav.notifyListeners();
    await settle();
    final b = v.kokoro!.pieces!;
    expect(b.isReady('Turn onto A4 Street.'), isTrue);
    expect(b.isReady('Turn onto A5 Street.'), isFalse);
    next = 3;
    nav.notifyListeners();
    await settle();
    expect(b.isReady('Turn onto A6 Street.'), isTrue);
    expect(b.isReady('Turn onto A1 Street.'), isFalse);
    // Re-route: a new route object.
    routeKey = Object();
    current = const RoutePrompts(groups: [PromptGroup(1, ['Turn onto New Street.'])]);
    next = 1;
    nav.notifyListeners();
    await settle();
    expect(b.isReady('Turn onto A6 Street.'), isFalse);
    expect(b.isReady('Turn onto New Street.'), isTrue);
  });

  test('the route going away drops the plan, and the end of guidance lets Kokoro go', () async {
    kokoroManager.becomeReady();
    await make();
    routeKey = Object();
    current = plan('A');
    shown = true;
    guiding = true;
    next = 1;
    nav.notifyListeners();
    await settle();
    expect(v.kokoro!.pieces!.readyCount, greaterThan(0));
    routeKey = null;
    guiding = false;
    shown = false;
    nav.notifyListeners();
    await settle();
    expect(kokoroEngine.loaded, isFalse);
    expect(v.kokoro!.pieces!.readyCount, 0);
  });

  test('Kokoro fails to load: the prompt is said by Joe, and Joe is loaded for the rest of the drive', () async {
    kokoroManager.becomeReady();
    kokoroEngine.loadError = StateError('no');
    await make();
    routeKey = Object();
    current = plan('A');
    shown = true;
    guiding = true;
    nav.notifyListeners();
    await settle();
    expect(joeEngine.loaded, isFalse);
    await v.speaker.speak('Turn right.');
    await v.kokoro!.settled;
    await settle();
    expect([...joeEngine.spoken, ...phone.said], ['Turn right.'], reason: 'Joe (or, if it was not loaded yet, the phone) said it');
    expect(joeEngine.loaded, isTrue, reason: 'and Joe is loaded now');
    await v.speaker.speak('Turn left.');
    await v.kokoro!.settled;
    expect(joeEngine.spoken.last, 'Turn left.');
  });

  test('a platform without Kokoro keeps the single voice: no plan is built and Joe\'s rules are the old ones', () async {
    final joeManager = VoiceManager(
      supportDir: () async => support,
      fetcher: FakeFetcher(voice),
      downloadsBlocked: () async => false,
      entry: voice.entry,
      espeak: EspeakDataInstaller(assets: FakeEspeakAssets()),
      freeSpace: (_) => 1 << 40,
    );
    await joeManager.ensure();
    final joe = PiperSpeaker(fallback: phone, engine: joeEngine, player: FakePlayer(), voice: () => joeManager.prepared);
    v = NavVoice(speaker: joe, manager: joeManager, piper: joe);
    v.start(nav: nav, guiding: () => guiding, routeShown: () => shown, routeKey: () => Object(), promptPlan: () => plan('A'));
    shown = true;
    nav.notifyListeners();
    await settle();
    expect(joeEngine.loaded, isTrue);
    expect(joeEngine.spoken, isEmpty, reason: 'Joe makes a prompt when it is said');
  });
}

// Keeps the analyzer from flagging the typed-data import used by the fakes' audio.
// ignore: unused_element
Int16List _unused() => Int16List(0);
