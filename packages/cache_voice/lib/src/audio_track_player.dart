// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your option)
// any later version.
import 'package:flutter/services.dart';

import 'speech.dart';

/// Android's AudioTrack, through the plugin's method channel (android/src/main/kotlin/.../CacheVoicePlugin.kt). It plays with
/// the navigation guidance usage (USAGE_ASSISTANCE_NAVIGATION_GUIDANCE, CONTENT_TYPE_SPEECH) and takes transient audio focus with
/// ducking (AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK) for a prompt, the way the phone's own voice is set up in the app.
class AudioTrackPlayer implements PcmPlayer {
  AudioTrackPlayer({MethodChannel? channel}) : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'co.cache.cache_voice/player';

  final MethodChannel _channel;

  @override
  Future<bool> play(PcmAudio audio) async {
    if (audio.isEmpty) return true;
    try {
      final done = await _channel.invokeMethod<bool>('play', {
        'pcm': audio.samples.buffer.asUint8List(audio.samples.offsetInBytes, audio.samples.lengthInBytes),
        'rate': audio.sampleRate,
      });
      return done ?? false;
    } on PlatformException catch (e) {
      throw SpeechException('playback failed (${e.code})');
    } on MissingPluginException {
      throw SpeechException('the player is not part of this build');
    }
  }

  @override
  Future<void> stop() => _call('stop');

  @override
  Future<void> releaseFocus() => _call('release');

  Future<void> _call(String method) async {
    try {
      await _channel.invokeMethod<void>(method);
    } on PlatformException catch (e) {
      throw SpeechException('player $method failed (${e.code})');
    } on MissingPluginException {
      throw SpeechException('the player is not part of this build');
    }
  }
}
