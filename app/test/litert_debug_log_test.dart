// The LiteRT debug log (CACHE_LITERT_DEBUG_LOG): off logs nothing; on logs the whole prompt in pieces, the chunks before the guard
// and the done fields. The const switch cannot be flipped in a test, so the helper takes it as a parameter.
import 'dart:convert';

import 'package:cache/litert/litert_debug_log.dart';
import 'package:cache/litert/litert_runtime.dart';
import 'package:cache/litert/litertlm_header.dart';
import 'package:flutter_test/flutter_test.dart';

import 'litert_runtime_test.dart' show FakeBridge, FakeTemplate, Run, chatRequest, doneEvent, pump;

String unescape(String s) {
  final b = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    if (s[i] != r'\') {
      b.write(s[i]);
      continue;
    }
    i++;
    b.write(switch (s[i]) { 'n' => '\n', 'r' => '\r', 't' => '\t', _ => s[i] });
  }
  return b.toString();
}

/// Joins the pieces of [label] for request [id] from [lines], in order.
String joined(List<String> lines, int id, String label) {
  final re = RegExp('^LITERT_DEBUG id=$id ${RegExp.escape(label)} (\\d+)/(\\d+): (.*)\$');
  final parts = <String>[];
  var total = 0;
  for (final l in lines) {
    final m = re.firstMatch(l);
    if (m == null) continue;
    expect(int.parse(m[1]!), parts.length + 1);
    total = int.parse(m[2]!);
    parts.add(m[3]!);
  }
  expect(parts.length, total);
  return unescape(parts.join());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeBridge bridge;
  setUp(() => bridge = FakeBridge()..install());
  tearDown(() => bridge.remove());

  (LiteRtRuntime, FakeTemplate) build(LiteRtDebugLog dbg, {FakeTemplate? t}) {
    final tmpl = t ?? FakeTemplate();
    final rt = LiteRtRuntime(
      loadTemplate: (v, template) => tmpl,
      readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false),
      findVocab: (p, g) => '$p.vocab',
      unloadWait: const Duration(milliseconds: 100),
      debugLog: dbg,
    );
    return (rt, tmpl);
  }

  test('escape keeps a line to one line and unescapes back', () {
    const s = 'a\\b\nc\r\td';
    expect(LiteRtDebugLog.escape(s), r'a\\b\nc\r\td');
    expect(unescape(LiteRtDebugLog.escape(s)), s);
  });

  test('the helper off logs nothing', () {
    final lines = <String>[];
    LiteRtDebugLog(enabled: false, log: lines.add)
      ..request(id: 1, prompt: 'p', split: 0, maxTokens: 1, temperature: 0.1, fedCloseThink: false)
      ..chunk(1, 0, 'x')
      ..guard(1, 0, 'x', '', true)
      ..end(1, engineText: 'x', raw: '', event: {'done': true}, chunks: 1);
    expect(lines, isEmpty);
    expect(kLiteRtDebugLog, isFalse);
  });

  test('the helper cuts a long multi-byte prompt into pieces of at most 450 bytes that rejoin exactly', () {
    final lines = <String>[];
    final prompt = List.generate(900, (i) => 'line $i \u00e9\u20ac\u{1F600} \\ \t\n').join();
    LiteRtDebugLog(enabled: true, log: lines.add).request(id: 7, prompt: prompt, split: 5, maxTokens: 2048, temperature: 0.3, fedCloseThink: true);
    expect(lines.every((l) => utf8.encode(l).length < 1000 && !l.contains('\n')), isTrue);
    for (final l in lines.skip(1)) {
      final piece = unescape(l.substring(l.indexOf(': ') + 2));
      expect(utf8.encode(piece).length, lessThanOrEqualTo(450));
      // No character is split: a lone half of a surrogate pair would be replaced on the way through UTF-8.
      expect(utf8.decode(utf8.encode(piece)), piece);
    }
    expect(lines.where((l) => l.contains(' prompt ')).length, greaterThan(1));
    expect(joined(lines, 7, 'prompt'), prompt);
    expect(lines.first, contains('promptChars=${prompt.length} split=5 maxTokens=2048 temperature=0.3 fedCloseThink=true'));
    expect(joined(lines, 7, 'prompt-last200'), prompt.substring(prompt.length - 200));
  });

  test('switch off in the runtime: a whole generation logs nothing', () async {
    final lines = <String>[];
    final (rt, _) = build(LiteRtDebugLog(enabled: false, log: lines.add));
    await rt.load('/m/gemma-4-E2B-it.litertlm', nCtx: 8192, cacheDir: '/c');
    final run = Run(rt.generate(chatRequest()));
    await pump();
    bridge.emit({'id': bridge.lastGenId, 'chunk': 'hello'});
    bridge.emit(doneEvent(bridge.lastGenId));
    await run.done;
    expect(lines, isEmpty);
    expect(run.msgs.last.content, 'hello');
  });

  test('switch on in the runtime: prompt pieces, pre-guard chunks, guard cut and done fields', () async {
    final lines = <String>[];
    final (rt, tmpl) = build(LiteRtDebugLog(enabled: true, log: lines.add), t: FakeTemplate(stopOnToolOpen: true, endsWith: '<think>'));
    await rt.load('/m/gemma-4-E2B-it.litertlm', nCtx: 8192, cacheDir: '/c');
    final run = Run(rt.generate(chatRequest('what\nnow?')));
    await pump();
    final id = bridge.lastGenId;
    final prompt = bridge.args('generate')['prompt'] as String;
    bridge.emit({'id': id, 'chunk': 'hi '});
    bridge.emit({'id': id, 'chunk': '<|tool_call>x'});
    bridge.emit({'id': id, 'chunk': 'after'});
    bridge.emit(doneEvent(id, reusedChars: 4, checkpoint: 'cp1'));
    await run.done;
    expect(joined(lines, id, 'prompt'), prompt);
    expect(prompt, contains('what\nnow?'));
    expect(lines.first, contains('fedCloseThink=true'));
    expect(lines.first, contains('maxTokens=2048'));
    expect(tmpl.fed.first, '</think>');
    expect(joined(lines, id, 'chunk#0'), 'hi ');
    expect(joined(lines, id, 'chunk#1'), '<|tool_call>x');
    expect(joined(lines, id, 'engine-text'), 'hi <|tool_call>xafter');
    expect(joined(lines, id, 'guarded-raw'), 'hi ');
    expect(lines.where((l) => l.contains('guard chunk#1') && l.contains('cancel=true')), hasLength(1));
    final done = lines.firstWhere((l) => l.contains(' done: '));
    expect(done, contains('"reusedChars":4'));
    expect(done, contains('"checkpoint":"cp1"'));
    expect(done, contains('"chunks":3'));
    expect(done, contains('"alone":null'));
    expect(lines.every((l) => l.startsWith('LITERT_DEBUG id=$id ')), isTrue);
  });

  test('an engine error is logged with its code', () async {
    final lines = <String>[];
    final (rt, _) = build(LiteRtDebugLog(enabled: true, log: lines.add));
    await rt.load('/m/gemma-4-E2B-it.litertlm', nCtx: 8192, cacheDir: '/c');
    final run = Run(rt.generate(chatRequest()));
    await pump();
    bridge.emit({'id': bridge.lastGenId, 'done': true, 'error': 'boom', 'code': 'x'});
    await run.done.catchError((_) {});
    final done = lines.firstWhere((l) => l.contains(' done: '));
    expect(done, contains('"error":"boom"'));
    expect(done, contains('"code":"x"'));
  });
}
