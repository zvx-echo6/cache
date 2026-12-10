import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cache_search/diagnostics.dart';
import 'package:web/web.dart' as web;

import 'cpr_audio_feedback.dart';
import 'cpr_metronome.dart';

CprFeedback createCprFeedback({DiagnosticRecorderGetter? diagnostics}) =>
    AudioCprFeedback(output: _WebCprAudio.new, diagnostics: diagnostics);

/// One context per explicit Start. The buffer uses exactly the generated PCM
/// samples used by the phone WAV; no audio is downloaded or sent to the host.
class _WebCprAudio implements CprAudioOutput {
  web.AudioContext? _context;
  web.AudioBuffer? _buffer;
  final _playing = <web.AudioBufferSourceNode>{};
  final _voice = CprAudioVoiceGate();
  bool _ended = false;

  @override
  Future<void> begin(Uint8List wav) async {
    if (_ended) return;
    final context = web.AudioContext();
    _context = context;
    final data = ByteData.sublistView(wav);
    final rate = data.getUint32(24, Endian.little);
    final count = data.getUint32(40, Endian.little) ~/ 2;
    final samples = Float32List(count);
    for (var i = 0; i < count; i++) {
      samples[i] = data.getInt16(44 + i * 2, Endian.little) / 32768;
    }
    final buffer = context.createBuffer(1, count, rate);
    buffer.copyToChannel(samples.toJS, 0);
    _buffer = buffer;
    // This executes within Start's click handler, before the first await.
    // A suspended/refused context never causes missed ticks to be replayed.
    await context.resume().toDart;
  }

  @override
  bool get ready => !_ended && _buffer != null && _context?.state == 'running';

  @override
  void tick() {
    final context = _context;
    final buffer = _buffer;
    if (!ready || context == null || buffer == null) return;
    _voice.play((ended) {
      final source = context.createBufferSource();
      _playing.add(source);
      try {
        source.buffer = buffer;
        source.onended = ((web.Event _) {
          _forget(source);
          ended();
        }).toJS;
        source.connect(context.destination);
        source.start();
      } catch (_) {
        _forget(source);
        rethrow;
      }
    });
  }

  void _forget(web.AudioBufferSourceNode source) {
    _playing.remove(source);
    try { source.onended = null; } catch (_) {}
    try { source.disconnect(); } catch (_) {}
    try { source.buffer = null; } catch (_) {}
  }

  @override
  Future<void> end() async {
    if (_ended) return;
    _ended = true;
    final context = _context;
    _context = null;
    _buffer = null;
    for (final source in _playing.toList()) {
      try { source.stop(); } catch (_) {}
      _forget(source);
    }
    _voice.clear();
    if (context != null && context.state != 'closed') await context.close().toDart;
  }
}
