// Voice search from the car, the phone's side: the one-time card on Home and the row in Settings, with the permission channel
// faked (no iOS here). The words of the card and the row are the owner's; every place is made up.

import 'dart:async';

import 'package:cache/car/car_bridge.dart';
import 'package:cache/car/car_voice_access.dart';
import 'package:cache/car/car_voice_card.dart';
import 'package:cache/layout/layout_state.dart';
import 'package:cache/nav/speaker.dart';
import 'package:cache/screens/home_screen.dart';
import 'package:cache/screens/settings/maps_page.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache_search/diagnostics.dart' show DiagnosticRecorderGetter;
import 'package:cache_voice/prepare.dart' show PhoneOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';
import 'support/settings_rig.dart';

const _channel = MethodChannel('co.cache/car');

/// iOS's answers, by hand: what the status calls say now, and what asking does.
class _FakeIos {
  String microphone = 'undetermined';
  String speech = 'undetermined';

  /// What asking brings (when a permission is still undetermined).
  String answer = 'granted';
  final List<String> calls = [];

  Future<Object?> handle(MethodCall call) async {
    calls.add(call.method);
    switch (call.method) {
      case 'voiceStatus':
        return {'microphone': microphone, 'speech': speech};
      case 'voiceRequest':
        if (microphone == 'undetermined') microphone = answer;
        if (speech == 'undetermined') speech = answer;
        return {'microphone': microphone, 'speech': speech};
    }
    return null;
  }
}

Widget _home(SettingsRig r, LayoutState layout, CarVoiceAccess? v) => HomeScreen(
  layout: layout,
  weather: r.weather,
  onAsk: (_) {},
  onOpenSettings: () {},
  onOpenShortcut: (_) {},
  carVoice: v,
);

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _FakeIos ios;

  setUp(() {
    ios = _FakeIos();
    messenger.setMockMethodCallHandler(_channel, ios.handle);
  });
  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  test('car gets the original text, only a normal reply forwards names, and stop fences a late reply', () async {
    final car = _PromptCar();
    addTearDown(car.connected.dispose);
    final joe = _NamedPhone();
    final speaker = CarAwareSpeaker(joe, car: () => car);
    final prompt = SpeechPrompt('Pass Boise.', [const PhoneOverride(5, 10, 'bˈɔɪzi')]);
    for (final answer in [kPromptShort, kPromptNone, kPromptNormal]) {
      car.answer = Future.value(answer);
      await speaker.speakNamed(prompt);
    }
    expect(car.texts, ['Pass Boise.', 'Pass Boise.', 'Pass Boise.']);
    expect(joe.prompts.single, same(prompt));

    final late = Completer<String?>();
    car.answer = late.future;
    final speaking = speaker.speakNamed(prompt);
    await speaker.stop();
    late.complete(kPromptNormal);
    await speaking;
    expect(joe.prompts, hasLength(1));
    expect(joe.stops, 1);
    expect(car.stops, 1);
  });

  Future<CarVoiceAccess> access(SettingsRig r, {bool isIos = true, bool built = true, Future<void> Function()? openSettings}) async {
    final v = CarVoiceAccess(settings: r.settings, ios: isIos, supported: () async => built, openSettings: openSettings);
    r.carVoice = v;
    await v.start();
    addTearDown(v.dispose);
    return v;
  }

  group('the card on Home', () {
    testWidgets('shown after a car was seen and the permissions are missing', (tester) async {
      final r = await SettingsRig.create(tester);
      final layout = LayoutState(settingsDirOverride: r.dir);
      await tester.runAsync(layout.init);
      final v = await access(r);
      v.carConnected();
      await r.show(tester, _home(r, layout, v));
      await _settle(tester);
      expect(find.byType(CarVoiceCard), findsOneWidget);
      expect(find.text('Search by voice from the car?'), findsOneWidget);
    });

    testWidgets('not shown before a car was seen', (tester) async {
      final r = await SettingsRig.create(tester);
      final layout = LayoutState(settingsDirOverride: r.dir);
      await tester.runAsync(layout.init);
      final v = await access(r);
      await r.show(tester, _home(r, layout, v));
      await _settle(tester);
      expect(find.byType(CarVoiceCard), findsNothing);
    });

    testWidgets('not shown once the permissions are both granted', (tester) async {
      final r = await SettingsRig.create(tester);
      final layout = LayoutState(settingsDirOverride: r.dir);
      await tester.runAsync(layout.init);
      ios
        ..microphone = 'granted'
        ..speech = 'granted';
      final v = await access(r);
      v.carConnected();
      await r.show(tester, _home(r, layout, v));
      await _settle(tester);
      expect(find.byType(CarVoiceCard), findsNothing);
    });

    testWidgets('not shown once dismissed: Not now hides it for good', (tester) async {
      final r = await SettingsRig.create(tester);
      final layout = LayoutState(settingsDirOverride: r.dir);
      await tester.runAsync(layout.init);
      final v = await access(r);
      v.carConnected();
      await r.show(tester, _home(r, layout, v));
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('car-voice-not-now')));
      await _settle(tester);
      expect(find.byType(CarVoiceCard), findsNothing);
      expect(r.settings.carVoiceCardDone, isTrue);
      expect(ios.calls.contains('voiceRequest'), isFalse, reason: 'Not now asks iOS for nothing');
      // Drawn again, or the car connecting again: still not shown.
      v.carConnected();
      await r.show(tester, _home(r, layout, v));
      await _settle(tester);
      expect(find.byType(CarVoiceCard), findsNothing);
    });

    testWidgets('not shown on Android', (tester) async {
      final r = await SettingsRig.create(tester);
      final layout = LayoutState(settingsDirOverride: r.dir);
      await tester.runAsync(layout.init);
      final v = await access(r, isIos: false);
      v.carConnected();
      await r.show(tester, _home(r, layout, v));
      await _settle(tester);
      expect(find.byType(CarVoiceCard), findsNothing);
      expect(ios.calls, isEmpty, reason: 'iOS is not asked on Android');
    });

    testWidgets('Allow asks iOS, and the card is gone', (tester) async {
      final r = await SettingsRig.create(tester);
      final layout = LayoutState(settingsDirOverride: r.dir);
      await tester.runAsync(layout.init);
      final v = await access(r);
      v.carConnected();
      await r.show(tester, _home(r, layout, v));
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('car-voice-allow')));
      await _settle(tester);
      expect(ios.calls.where((c) => c == 'voiceRequest'), hasLength(1));
      expect(v.granted, isTrue);
      expect(find.byType(CarVoiceCard), findsNothing);
      expect(r.settings.carVoiceCardDone, isTrue);
    });
  });

  Future<void> showMaps(WidgetTester tester, SettingsRig r) async {
    // tall enough that the Car group, at the end of the page, is built
    tester.view.physicalSize = const Size(800, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await r.show(tester, MapsPage(deps: r.deps));
  }

  group('the row in Maps settings > Car', () {
    Finder row() => find.byKey(const ValueKey('settings-car-voice'));

    testWidgets('present on iOS', (tester) async {
      final r = await SettingsRig.create(tester);
      await access(r);
      await showMaps(tester, r);
      await _settle(tester);
      expect(row(), findsOneWidget);
      expect(find.text('Search by voice from the car'), findsOneWidget);
    });

    testWidgets('absent on Android', (tester) async {
      final r = await SettingsRig.create(tester);
      await access(r, isIos: false);
      await showMaps(tester, r);
      await _settle(tester);
      expect(row(), findsNothing);
    });

    testWidgets('absent in a build with no car screen', (tester) async {
      final r = await SettingsRig.create(tester);
      await access(r, built: false);
      await showMaps(tester, r);
      await _settle(tester);
      expect(row(), findsNothing);
    });

    testWidgets('the tap asks iOS, and the row then says On', (tester) async {
      final r = await SettingsRig.create(tester);
      await access(r);
      await showMaps(tester, r);
      await _settle(tester);
      expect(find.descendant(of: row(), matching: find.text('Off')), findsOneWidget);
      await tester.tap(row());
      await _settle(tester);
      expect(ios.calls.where((c) => c == 'voiceRequest'), hasLength(1));
      expect(find.descendant(of: row(), matching: find.text('On')), findsOneWidget);
    });

    testWidgets('granted already: the row says On at once', (tester) async {
      final r = await SettingsRig.create(tester);
      ios
        ..microphone = 'granted'
        ..speech = 'granted';
      await access(r);
      await showMaps(tester, r);
      await _settle(tester);
      expect(find.descendant(of: row(), matching: find.text('On')), findsOneWidget);
    });

    testWidgets('refused before: the row says so and the tap opens iOS Settings, not the prompt', (tester) async {
      final r = await SettingsRig.create(tester);
      ios
        ..microphone = 'denied'
        ..speech = 'granted';
      var opened = 0;
      await access(r, openSettings: () async => opened++);
      await showMaps(tester, r);
      await _settle(tester);
      expect(find.descendant(of: row(), matching: find.text("Blocked in the device's settings")), findsOneWidget);
      await tester.tap(row());
      await _settle(tester);
      expect(opened, 1);
      expect(ios.calls.contains('voiceRequest'), isFalse);
    });
  });

  test('a build with no car side answers nothing: no error, still not granted', () async {
    messenger.setMockMethodCallHandler(_channel, null);
    final v = CarVoiceAccess(settings: AppSettings(), ios: true, supported: () async => true);
    await v.start();
    await v.request();
    expect(v.granted, isFalse);
    v.dispose();
  });
}

class _NamedPhone extends FakeSpeaker implements NamedSpeaker {
  final prompts = <SpeechPrompt>[];

  @override
  Future<void> speakNamed(SpeechPrompt prompt) async => prompts.add(prompt);
}

class _PromptCar implements CarBridge {
  @override
  final connected = ValueNotifier(false);
  final texts = <String>[];
  Future<String?> answer = Future.value();
  int stops = 0;

  @override
  Future<String?> prompt(String text, {DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) {
    texts.add(text);
    return answer;
  }

  @override
  Future<void> promptStop({DiagnosticRecorderGetter? diagnostics, CarSendScope? sendScope}) async => stops++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
