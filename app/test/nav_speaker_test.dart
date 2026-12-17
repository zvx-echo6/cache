import 'dart:async';
import 'dart:io';

import 'package:cache/nav/speaker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class RecordingTts {
  static const channel = MethodChannel('co.cache/guidance_speech');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final events = <String>[];
  final ids = <String>[];
  Future<void>? initGate;

  Future<Object?> handle(MethodCall call) async {
    if (call.method == 'speak') {
      final args = call.arguments as Map;
      ids.add(args['id'] as String);
      events.add('speak:${args['text']}');
      return true;
    }
    events.add(call.method);
    if (call.method == 'prepare') await initGate;
    return null;
  }

  Future<void> emit(String method, int utterance) => messenger.handlePlatformMessage(
    channel.name,
    const StandardMethodCodec().encodeMethodCall(MethodCall(method, ids[utterance])),
    (_) {},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late RecordingTts tts;
  late FlutterTtsSpeaker speaker;

  setUp(() {
    tts = RecordingTts();
    speaker = FlutterTtsSpeaker(channel: RecordingTts.channel);
    tts.messenger.setMockMethodCallHandler(RecordingTts.channel, tts.handle);
  });

  tearDown(() {
    tts.messenger.setMockMethodCallHandler(RecordingTts.channel, null);
    RecordingTts.channel.setMethodCallHandler(null);
  });

  test('system speech prepares once before queueing prompts and can stop them', () async {
    await speaker.speak('Turn left');
    await speaker.speak('Then turn right');
    await speaker.stop();
    expect(tts.events, ['prepare', 'speak:Turn left', 'speak:Then turn right', 'stop']);
  });

  test('the phone bridges configure the system navigation audio session', () {
    final ios = File('ios/Runner/AppDelegate.swift').readAsStringSync();
    expect(ios, contains('setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])'));
    const androidPath = 'android/app/src/main/kotlin/com/happylittlellc/cache/GuidanceSpeech.kt';
    final android = File(androidPath).readAsStringSync();
    expect(android, contains('USAGE_ASSISTANCE_NAVIGATION_GUIDANCE'));
    expect(android, contains('CONTENT_TYPE_SPEECH'));
    expect(android, contains('TextToSpeech.QUEUE_ADD'));
  });

  test('stopping during the system voice setup discards old speech', () async {
    final ready = Completer<void>();
    tts.initGate = ready.future;
    final old = speaker.speak('Old turn');
    await speaker.stop();
    ready.complete();
    await old;
    await speaker.speak('New turn');
    expect(tts.events, ['prepare', 'stop', 'speak:New turn']);
  });

  test('tracked TTS reports playback completion and a stop separately', () async {
    await speaker.speak('Opening');
    final first = speaker.speakTracked('Left turn');
    await Future<void>.delayed(Duration.zero);
    await tts.emit('complete', 0);
    await tts.emit('complete', 1);
    expect(await first, isTrue);
    final second = speaker.speakTracked('Right turn');
    await Future<void>.delayed(Duration.zero);
    await speaker.stop();
    expect(await second, isFalse);
  });

  test('a system cancellation completes only the cancelled utterance receipt', () async {
    var idle = 0;
    speaker.onIdle = () => idle++;
    final cancelled = speaker.speakTracked('Left turn');
    final completed = speaker.speakTracked('Right turn');
    await Future<void>.delayed(Duration.zero);
    await tts.emit('start', 0);
    await tts.emit('cancel', 0);
    expect(await cancelled.timeout(const Duration(milliseconds: 200)), isFalse);
    expect(idle, 0);
    await tts.emit('start', 1);
    await tts.emit('complete', 1);
    expect(await completed.timeout(const Duration(milliseconds: 200)), isTrue);
    expect(idle, 1);
  });

  for (final oldCount in [1, 3]) {
    test('a late cancel from a flush of $oldCount utterances leaves the next receipt intact', () async {
      var idle = 0;
      speaker.onIdle = () => idle++;
      final flushed = [for (var i = 0; i < oldCount; i++) speaker.speakTracked('Turn right')];
      await Future<void>.delayed(Duration.zero);
      await tts.emit('start', 0);
      await speaker.stop();
      expect(await Future.wait(flushed), everyElement(isFalse));

      final next = speaker.speakTracked('Turn right');
      await Future<void>.delayed(Duration.zero);
      expect(tts.ids.toSet(), hasLength(oldCount + 1));
      await tts.emit('start', oldCount);
      // An engine can still report a flushed utterance after the new one has started.
      for (var i = oldCount - 1; i >= 0; i--) {
        await tts.emit('cancel', i);
      }
      await tts.emit('complete', 0);
      expect(idle, 0);

      await tts.emit('complete', oldCount);
      expect(await next.timeout(const Duration(milliseconds: 200)), isTrue);
      expect(idle, 1);
    });
  }

  test('a tracked offer is checked again before it enters the system TTS queue', () async {
    await speaker.speak('Opening');
    var visible = true;
    final offer = speaker.speakTracked('Route offer', isCurrent: () => visible);
    await Future<void>.delayed(Duration.zero);
    visible = false;
    await tts.emit('complete', 0);
    expect(await offer, isFalse);
    expect(tts.events, isNot(contains('speak:Route offer')));
  });

  group('another app took the audio: clear the voice only when it has stopped moving', () {
    late DateTime now;
    List<String> said() => [for (final e in tts.events) if (e.startsWith('speak:') || e == 'stop') e];
    setUp(() {
      now = DateTime(2026, 11, 14, 12);
      speaker = FlutterTtsSpeaker(channel: RecordingTts.channel, clock: () => now);
    });

    test('a paused voice is stopped before the new prompt', () async {
      await speaker.speak('Turn left');
      await tts.emit('start', 0);
      await tts.emit('pause', 0);
      now = now.add(const Duration(seconds: 2));
      await speaker.speak('Then turn right');
      expect(said(), ['speak:Turn left', 'stop', 'speak:Then turn right']);
    });

    test('prompts waiting with nothing started or finished for 30 s are cleared; the voice speaks again', () async {
      await speaker.speak('Turn left');
      now = now.add(const Duration(seconds: 31));
      await speaker.speak('Then turn right');
      expect(said(), ['speak:Turn left', 'stop', 'speak:Then turn right']);
      await tts.emit('start', 1);
      await tts.emit('complete', 1);
      now = now.add(const Duration(minutes: 5));
      await speaker.speak('Arrived');
      expect(said(), ['speak:Turn left', 'stop', 'speak:Then turn right', 'speak:Arrived']);
    });

    test('the voice says when it has said the last prompt it was given', () async {
      var idle = 0;
      speaker.onIdle = () => idle++;
      await speaker.speak('Turn left');
      await speaker.speak('Then turn right');
      await tts.emit('start', 0);
      await tts.emit('complete', 0);
      expect(idle, 0, reason: 'one prompt is still to be said');
      await tts.emit('start', 1);
      await tts.emit('complete', 1);
      expect(idle, 1);
      await speaker.speak('Arrived');
      await tts.emit('error', 2);
      expect(idle, 2, reason: 'a prompt that failed is done with too');
    });

    test('a voice that is moving is never cut', () async {
      await speaker.speak('Turn left');
      await tts.emit('start', 0);
      now = now.add(const Duration(seconds: 10));
      await speaker.speak('Then turn right');
      await tts.emit('complete', 0);
      await tts.emit('start', 1);
      await tts.emit('complete', 1);
      now = now.add(const Duration(minutes: 10));
      await speaker.speak('Arrived');
      expect(said(), ['speak:Turn left', 'speak:Then turn right', 'speak:Arrived']);
    });
  });

  test('Android: the manifest lets the app see the text-to-speech engine (Android 11 and later hide it otherwise)', () {
    final m = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    final queries = RegExp(r'<queries>([\s\S]*?)</queries>').firstMatch(m)?.group(1) ?? '';
    expect(queries, contains('android.intent.action.TTS_SERVICE'));
  });
}
