import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import '../platform.dart' as plat;
import '../platform/app_log.dart';
import 'voice/prompt_ahead.dart' show RoutePrompts;

/// Speaks the guidance prompts with the installed system voices. Tests give a recorder.
abstract class Speaker {
  /// Says [text], after whatever is being said.
  Future<void> speak(String text);

  /// Stops speaking and drops what was waiting.
  Future<void> stop();
}

/// Checks whether a time-sensitive prompt can still play after acquiring audio focus.
abstract class GuardedSpeaker implements Speaker {
  Future<void> speakWhile(String text, bool Function() isCurrent);
}

/// Reports delivery by the selected prompt style. A stopped, dropped or failed utterance resolves false.
abstract class TrackedSpeaker implements Speaker {
  Future<bool> speakTracked(String text, {bool Function()? isCurrent});
}

Future<bool> playTrackedSpeech(Speaker speaker, String text, {bool Function()? isCurrent}) async {
  if (isCurrent?.call() == false) return false;
  if (speaker is TrackedSpeaker) return speaker.speakTracked(text, isCurrent: isCurrent);
  if (speaker is GuardedSpeaker && isCurrent != null) {
    var allowed = true;
    await speaker.speakWhile(text, () => allowed = allowed && isCurrent());
    return allowed;
  }
  await speaker.speak(text);
  return true;
}

/// A [Speaker] that says when it has said every prompt it was given ([onIdle]): the car side then lets the audio session or
/// the navigation focus go at once, so the other apps' sound comes back as the prompt ends.
abstract class IdleSpeaker implements Speaker {
  set onIdle(void Function()? f);
}

/// Prompts queue behind each other and use the system's navigation audio settings. The phone bridge carries the native
/// utterance ID back to Dart. Other platforms use flutter_tts.
///
/// A voice that has stopped moving is cleared before the next prompt: another app taking the audio (an assistant, a call)
/// can leave the system's synthesizer paused, or holding a prompt it never finishes. When the voice was paused, or prompts
/// are waiting and nothing has started or finished for [stuckAfter], stop it before sending the next prompt.
class FlutterTtsSpeaker implements GuardedSpeaker, TrackedSpeaker, IdleSpeaker {
  FlutterTtsSpeaker({MethodChannel? channel, DateTime Function()? clock, this.stuckAfter = const Duration(seconds: 30)})
      : _channel = channel ?? (plat.isAndroid || plat.isIOS ? const MethodChannel('co.cache/guidance_speech') : null),
        _clock = clock ?? DateTime.now {
    if (_channel == null) _legacyTts = FlutterTts();
  }

  final MethodChannel? _channel;
  FlutterTts? _legacyTts;
  final DateTime Function() _clock;
  static int _nextUtteranceId = 0;

  /// No guidance prompt takes this long to say: prompts waiting with no start or end for this long are held by a voice that
  /// has stopped moving.
  final Duration stuckAfter;
  Future<void>? _ready;
  int _speechEpoch = 0;

  @override
  void Function()? onIdle;

  /// Prompts handed to the voice and not yet finished, cancelled or failed.
  final _receipts = <String, Completer<bool>>{};
  int get _waiting => _receipts.length;
  bool _paused = false;
  DateTime? _moved;

  Future<void> _init() => _ready ??= () async {
        final channel = _channel;
        if (channel != null) {
          channel.setMethodCallHandler(_speechEvent);
          try {
            await channel.invokeMethod<void>('prepare');
          } catch (_) {
            // A failed platform setup is also reported when submitting the prompt.
          }
          return;
        }
        final tts = _legacyTts!;
        Future<void> tryIt(Future<dynamic> Function() f) async {
          try {
            await f();
          } catch (_) {
            // A platform that lacks one of these settings still speaks.
          }
        }

        tts.setStartHandler(_started);
        tts.setContinueHandler(_started);
        tts.setCompletionHandler(() => _completeLegacy(true));
        tts.setErrorHandler((_) => _completeLegacy(false));
        tts.setCancelHandler(() => _completeLegacy(false));
        tts.setPauseHandler(() => _paused = true);
        await tryIt(() => tts.setLanguage('en-US'));
        await tryIt(() => tts.setSpeechRate(0.5));
        await tryIt(() => tts.setQueueMode(1));
        await tryIt(() => tts.setAudioAttributesForNavigation());
        await tryIt(() => tts.awaitSpeakCompletion(false));
      }();

  Future<void> _speechEvent(MethodCall call) async {
    final id = call.arguments;
    if (id is! String || !_receipts.containsKey(id)) return;
    switch (call.method) {
      case 'start':
      case 'continue':
        _started();
      case 'pause':
        _paused = true;
      case 'complete':
        _complete(id, true);
      case 'cancel':
      case 'error':
        _complete(id, false);
    }
  }

  void _started() {
    _paused = false;
    _moved = _clock();
  }

  bool get _stuck {
    if (_paused) return true;
    final moved = _moved;
    return _waiting > 0 && moved != null && _clock().difference(moved) >= stuckAfter;
  }

  void _completeLegacy(bool spoken) {
    if (_receipts.isNotEmpty) _complete(_receipts.keys.first, spoken);
  }

  void _complete(String id, bool spoken) {
    final receipt = _receipts.remove(id);
    if (receipt == null) return;
    receipt.complete(spoken);
    _paused = false;
    _moved = _clock();
    if (_receipts.isEmpty) onIdle?.call();
  }

  @override
  Future<void> speak(String text) async {
    await _submit(text);
  }

  @override
  Future<void> speakWhile(String text, bool Function() isCurrent) async {
    await _submit(text, isCurrent: isCurrent);
  }

  @override
  Future<bool> speakTracked(String text, {bool Function()? isCurrent}) async {
    final receipt = await _submit(text, isCurrent: isCurrent);
    return receipt == null ? false : receipt.future.timeout(stuckAfter, onTimeout: () => false);
  }

  Future<Completer<bool>?> _submit(String text, {bool Function()? isCurrent}) async {
    if (text.trim().isEmpty) return null;
    var epoch = _speechEpoch;
    await _init();
    if (epoch != _speechEpoch || isCurrent?.call() == false) return null;
    if (_stuck) {
      logInfo('Guidance: the voice had stopped moving (${_paused ? 'paused' : '$_waiting prompts waiting, none started or finished for ${stuckAfter.inSeconds}s'}); it is cleared before this prompt');
      final stopped = stop();
      epoch = _speechEpoch;
      await stopped;
      if (epoch != _speechEpoch || isCurrent?.call() == false) return null;
    }
    if (isCurrent != null) {
      // A timed utterance can go stale while the system is still playing an earlier prompt.
      while (_receipts.isNotEmpty) {
        try {
          await _receipts.values.last.future.timeout(stuckAfter);
        } on TimeoutException {
          return null;
        }
        if (epoch != _speechEpoch || !isCurrent()) return null;
      }
    }
    final id = (++_nextUtteranceId).toString();
    final receipt = Completer<bool>();
    _receipts[id] = receipt;
    // A voice that was idle starts its count of time now.
    if (_waiting == 1 || _moved == null) _moved = _clock();
    try {
      final channel = _channel;
      final accepted = channel == null
          ? await _legacyTts!.speak(text) != 0
          : await channel.invokeMethod<bool>('speak', {'id': id, 'text': text}) == true;
      if (!accepted) _receipts.remove(id)?.complete(false);
    } catch (_) {
      _receipts.remove(id)?.complete(false);
    }
    return receipt;
  }

  @override
  Future<void> stop() async {
    _speechEpoch++;
    for (final receipt in _receipts.values) {
      receipt.complete(false);
    }
    _receipts.clear();
    _paused = false;
    _moved = _clock();
    try {
      final channel = _channel;
      if (channel == null) {
        await _legacyTts!.stop();
      } else {
        await channel.invokeMethod<void>('stop');
      }
    } catch (_) {}
  }
}

/// A [Speaker] that can have the audio of prompts ready before they are said (the Kokoro navigation voice). The route's prompts
/// are given once ([planRoute]; a new route, such as a re-route, drops what was prepared for the old one) and the speaker is told
/// which maneuver is coming up ([advanceTo]); it prepares the prompts of the next few. Nothing here is visible to the person.
abstract interface class PreparingSpeaker {
  void planRoute(RoutePrompts route);
  void advanceTo(int maneuverKey);

  /// The route is gone: what was prepared is dropped.
  void dropPlan();
}
