// The template layer (cl_tmpl_* in cache_llama.cpp): rendering a request and parsing generated text with only a vocabulary loaded
// (no weights), for the LiteRT-LM path. Gemma 4 and LFM2.5.
//
// Needs the native library (libcache_llama.so on LD_LIBRARY_PATH) and CACHE_TMPL_VOCAB_DIR: a folder with the two vocab-only GGUFs
// (gemma-4-E2B-it.litertlm.vocab and LFM2.5-2.6B.litertlm.vocab, made by copying the metadata of the r3 GGUFs with no tensors).
// CACHE_TMPL_FULL_DIR (optional) is a folder with the full r3 GGUFs; when set, each request is rendered from the full GGUF too and
// must give the same bytes. Skipped without the first variable.
//
// Golden prompts (fixtures/litert-template-goldens.json) were made by llama-server /apply-template, loaded with the full r3 GGUFs,
// from the requests in fixtures/litert-template-requests.json; the golden has the BOS text, the layer's prompt does not.
import 'dart:convert';
import 'dart:io';

import 'package:cache_llama/cache_llama.dart';
import 'package:flutter_test/flutter_test.dart';

final String? _vocabDir = Platform.environment['CACHE_TMPL_VOCAB_DIR'];
final String? _fullDir = Platform.environment['CACHE_TMPL_FULL_DIR'];

const _fixtures = '../packages/cache_llama/test/fixtures';

class _Family {
  const _Family(this.key, this.vocab, this.full, this.bos, this.modelTurn, this.call, this.callNoClose, this.lead);

  /// What the model writes first: the r3 LFM2.5 template ends its prompt with an open `<think>`, so the answer follows `</think>`.
  final String lead;
  final String key;
  final String vocab;
  final String full;
  final String bos;
  final String modelTurn; // where the last control token starts the model turn
  final String call; // a whole call to search(query=water)
  final String callNoClose; // the same call as an engine stopping at the closing token returns it
}

const _families = [
  _Family(
    'gemma4',
    'gemma-4-E2B-it.litertlm.vocab',
    'gemma-4-E2B-it-cache-r3-Q4_K_M.gguf',
    '<bos>',
    '<|turn>model',
    '<|tool_call>call:search{query:<|"|>water<|"|>}<tool_call|>',
    '<|tool_call>call:search{query:<|"|>water<|"|>}',
    '',
  ),
  _Family(
    'lfm25',
    'LFM2.5-2.6B.litertlm.vocab',
    'LFM2.5-2.6B-cache-r3-Q4_K_M.gguf',
    '<|startoftext|>',
    '<|im_start|>assistant',
    '<|tool_call_start|>[search(query="water")]<|tool_call_end|>',
    '<|tool_call_start|>[search(query="water")]',
    '</think>',
  ),
];

void main() {
  final skip = _vocabDir == null ? 'CACHE_TMPL_VOCAB_DIR is not set' : false;
  final requests = jsonDecode(File('$_fixtures/litert-template-requests.json').readAsStringSync()) as Map<String, dynamic>;
  final goldens = jsonDecode(File('$_fixtures/litert-template-goldens.json').readAsStringSync()) as Map<String, dynamic>;

  for (final f in _families) {
    group(f.key, () {
      late ChatTemplate t;
      ChatTemplate? full;
      setUpAll(() {
        if (_vocabDir == null) return;
        t = ChatTemplate.load('$_vocabDir/${f.vocab}');
        if (_fullDir != null) full = ChatTemplate.load('$_fullDir/${f.full}');
      });
      tearDownAll(() {
        if (_vocabDir == null) return;
        t.dispose();
        full?.dispose();
      });

      for (final name in requests.keys) {
        test('renders "$name" as the llama-server golden, byte for byte', () {
          final req = requests[name] as Map<String, dynamic>;
          final golden = (goldens[f.key] as Map<String, dynamic>)[name] as String;
          final r = t.render(req);
          // llama-server's /apply-template leaves the BOS text out for Gemma 4 and puts it first for LFM2.5.
          expect(r.prompt, golden.startsWith(f.bos) ? golden.substring(f.bos.length) : golden);
          expect(r.stopOnToolOpen, name == 'tools_none');
          expect(r.promptTokens, greaterThan(5));
          if (full != null) expect(full!.render(req).prompt, r.prompt);
        }, skip: skip);
      }

      test('split and controls are token boundaries; the model turn starts at the last one', () {
        final r = t.render(requests['tools_auto'] as Map<String, dynamic>);
        expect(r.controls, isNotEmpty);
        expect(r.controls.last, r.split);
        expect(r.controls, orderedEquals([...r.controls]..sort()));
        for (final c in r.controls) {
          expect(c, inInclusiveRange(0, r.prompt.length - 1));
          expect(r.prompt.startsWith('<', c), isTrue, reason: 'control at $c: ${r.prompt.substring(c, c + 12)}');
        }
        expect(r.prompt.substring(r.split), startsWith(f.modelTurn));
        // the first turn starts at the start of the text
        expect(r.controls.first, 0);
      }, skip: skip);

      test('counts tokens of generated text', () {
        expect(t.count('Hello there'), greaterThan(0));
      }, skip: skip);

      test('a whole tool call is parsed into a ToolCall', () {
        t.render(requests['tools_auto'] as Map<String, dynamic>);
        final fin = t.finish(f.lead + f.call);
        expect(fin.parseError, isNull);
        expect(fin.toolCalls, hasLength(1));
        expect(fin.toolCalls.single.name, 'search');
        expect(fin.toolCalls.single.argumentsMap['query'], 'water');
      }, skip: skip);

      test('a call that stopped at its closing token (close missing) is closed and parsed, fed in pieces', () {
        t.render(requests['tools_auto'] as Map<String, dynamic>);
        final mid = f.callNoClose.length ~/ 2;
        t.feed(f.lead + f.callNoClose.substring(0, mid));
        t.feed(f.callNoClose.substring(mid));
        final fin = t.finish();
        expect(fin.parseError, isNull);
        expect(fin.toolCalls, hasLength(1));
        expect(fin.toolCalls.single.name, 'search');
        expect(fin.toolCalls.single.argumentsMap['query'], 'water');
      }, skip: skip);

      test('the same call given whole to finish without its close is closed too', () {
        t.render(requests['tools_auto'] as Map<String, dynamic>);
        final fin = t.finish(f.lead + f.callNoClose);
        expect(fin.toolCalls, hasLength(1));
        expect(fin.toolCalls.single.argumentsMap['query'], 'water');
      }, skip: skip);

      test('a call that already has its closing is not closed twice', () {
        t.render(requests['tools_auto'] as Map<String, dynamic>);
        t.feed(f.lead + f.call);
        final fin = t.finish();
        expect(fin.parseError, isNull);
        expect(fin.toolCalls, hasLength(1));
      }, skip: skip);

      test('plain text is the content', () {
        t.render(requests['tools_auto'] as Map<String, dynamic>);
        final p = t.feed('${f.lead}Boil it for a minute.');
        expect(p.content, contains('Boil'));
        final fin = t.finish();
        expect(fin.content, 'Boil it for a minute.');
        expect(fin.toolCalls, isEmpty);
      }, skip: skip);
    });
  }
}
