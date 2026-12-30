// The runaway guard: a reply that writes one span again and again is stopped and one copy kept; the length cap is in the request.

import 'package:cache/chat/chat_config.dart';
import 'package:cache/chat/model_backend.dart';
import 'package:cache/chat/runaway_guard.dart';
import 'package:cache/chat/tool_loop.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_fakes.dart';

const _sentence = 'Boil the water for one full minute before drinking it. ';

/// Streams [chunks] one by one (each message holds everything so far) until stopped, then ends.
class _Streaming implements ModelBackend {
  _Streaming(this.chunks);

  final List<String> chunks;
  final List<Map<String, dynamic>> requests = [];
  int sent = 0;
  int stops = 0;

  @override
  Stream<PartialMessage> generate(Map<String, dynamic> request) async* {
    requests.add(request);
    var text = '';
    final before = stops;
    for (final c in chunks) {
      if (stops > before) break;
      text += c;
      sent++;
      yield PartialMessage(content: text);
    }
    yield PartialMessage(content: text, isFinal: true, generatedTokens: sent);
  }

  @override
  void stop() => stops++;
}

void main() {
  test('one copy of a repeated span is kept, whatever its length', () {
    expect(cutRunaway('Here you go. ${_sentence * 5}'), 'Here you go. ${_sentence.trimRight()}');
    expect(cutRunaway('Start. ${_sentence * 3}Boil the'), 'Start. ${_sentence.trimRight()}');
    final long = '${[for (var i = 0; i < 12; i++) 'point $i of the list'].join(', ')}. ';
    expect(long.length, inInclusiveRange(kRunawayMinSpan, kRunawayMaxSpan));
    expect(cutRunaway(long * 3), long.trimRight());
  });

  test('ordinary text, two copies, and rules of dashes are not a loop', () {
    expect(cutRunaway('A short answer [1].'), isNull);
    expect(cutRunaway(_sentence * 2), isNull);
    expect(cutRunaway('| a | b |\n${'-' * 200}'), isNull);
    expect(cutRunaway([for (var i = 0; i < 200; i++) 'Step $i: check the filter.\n'].join()), isNull);
  });

  test('a looping stream is stopped and the turn ends with one copy', () async {
    final backend = _Streaming(['Three points: ', for (var i = 0; i < 500; i++) _sentence]);
    final loop = ToolLoop(backend: backend, tools: const []);
    final last = (await loop.ask('three points?').toList()).last;
    expect(backend.stops, 1);
    expect(backend.sent, lessThan(10));
    expect(last.phase, TurnPhase.done);
    expect(last.error, isNull);
    expect(last.text, 'Three points: ${_sentence.trimRight()}');
    expect(loop.messages.last['content'], 'Three points: ${_sentence.trimRight()}');
  });

  test('a long reply that does not repeat is left to the length cap, which every request carries', () async {
    final backend = _Streaming([for (var i = 0; i < kMaxTokens; i++) 'word$i ']);
    final loop = ToolLoop(backend: backend, tools: const []);
    final last = (await loop.ask('tell me everything').toList()).last;
    expect(kMaxTokens, 1200);
    expect(backend.requests.single['max_tokens'], kMaxTokens);
    expect(backend.stops, 0);
    expect(last.text, endsWith('word${kMaxTokens - 1}'));
  });

  test('a normal answer is untouched', () async {
    final backend = ScriptedBackend([(_) => say('Boil it for a minute.')]);
    final loop = ToolLoop(backend: backend, tools: const []);
    final last = (await loop.ask('water?').toList()).last;
    expect(last.text, 'Boil it for a minute.');
    expect(backend.stops, 0);
  });
}
