import 'dart:convert';

import 'package:cache/chat/tool_loop.dart';
import 'package:flutter_test/flutter_test.dart';

const _stub = '(earlier result text not repeated)';

Map<String, dynamic> _user(String q) => {'role': 'user', 'content': q};
Map<String, dynamic> _call(String id, [String name = 'search']) => {
      'role': 'assistant',
      'content': null,
      'tool_calls': [
        {'id': id, 'type': 'function', 'function': {'name': name, 'arguments': '{}'}}
      ],
    };
Map<String, dynamic> _tool(String id, String content) => {'role': 'tool', 'tool_call_id': id, 'content': content};
Map<String, dynamic> _answer(String t) => {'role': 'assistant', 'content': t};

List<Map<String, dynamic>> _turn(int n, {String? result}) => [
      _user('q$n'),
      _call('c$n'),
      _tool('c$n', result ?? '[$n] Title $n — snippet $n\n\n[${n + 10}] Other $n — more text'),
      _answer('a$n'),
    ];

/// [count] turns of a little over 1,000 characters each (about 125 once stubbed).
List<Map<String, dynamic>> _turns(int count) =>
    [for (var n = 1; n <= count; n++) ..._turn(n, result: '[$n] Title $n — ${'x' * 1000}')];

/// With this threshold the turns of [_turns] cross it first at the 6th turn and again at the 10th.
const _at = 5000;

/// The numbers (from 1) of the turns whose tool result is stubbed.
List<int> _stubbed(List<Map<String, dynamic>> out) {
  final tools = [for (final m in out) if (m['role'] == 'tool') m];
  return [for (var i = 0; i < tools.length; i++) if ('${tools[i]['content']}'.endsWith(_stub)) i + 1];
}

/// A turn with a realistic shape: a question of about 80 characters, a search result of 10 lines of about 150
/// characters each, a read result of about 2,500 characters and an answer of about 500.
List<Map<String, dynamic>> _realTurn(int n) => [
      _user('How do I purify water from a pond when the power has been out for a week? ($n)'.padRight(80, '?')),
      _call('s$n'),
      _tool('s$n', [for (var i = 1; i <= 10; i++) '[$i] Water treatment guide $i — '.padRight(150, 'w')].join('\n')),
      _call('r$n', 'read'),
      _tool('r$n', 'r' * 2500),
      _answer('a' * 500),
    ];

int _size(List<Map<String, dynamic>> messages) => messages.fold(0, (total, m) {
      final content = m['content'];
      final calls = m['tool_calls'];
      return total + (content is String ? content.length : 0) + (calls == null ? 0 : jsonEncode(calls).length);
    });

void main() {
  test('many turns under the threshold are unchanged', () {
    final m = [for (var n = 1; n <= 12; n++) ..._turn(n)];
    final out = compactForModel(m);
    expect(out, m);
    expect(_stubbed(out), isEmpty);
  });

  test('crossing at a turn stubs the turns before the previous one', () {
    expect(_stubbed(compactForModel(_turns(5), compactAtChars: _at)), isEmpty);
    final m = _turns(6);
    final out = compactForModel(m, compactAtChars: _at);
    expect(_stubbed(out), [1, 2, 3, 4]);
    expect(out.sublist(16), m.sublist(16));
  });

  test('turns that do not cross again keep the prefix the same', () {
    final m1 = _turns(6);
    final first = compactForModel(m1, compactAtChars: _at);
    for (final count in [7, 8, 9]) {
      final m2 = _turns(count);
      final out = compactForModel(m2, compactAtChars: _at);
      expect(out.take(m1.length).toList(), first);
      expect(out.sublist(m1.length), m2.sublist(m1.length));
    }
  });

  test('a second crossing moves the boundary forward and keeps what was before it', () {
    final before = compactForModel(_turns(9), compactAtChars: _at);
    final m = _turns(10);
    final out = compactForModel(m, compactAtChars: _at);
    expect(_stubbed(before), [1, 2, 3, 4]);
    expect(_stubbed(out), [1, 2, 3, 4, 5, 6, 7, 8]);
    expect(out.sublist(0, 16), before.sublist(0, 16));
    expect(out.sublist(32), m.sublist(32));
  });

  test('two calls on the same list give equal results', () {
    final m = _turns(10);
    expect(compactForModel(m, compactAtChars: _at), compactForModel(m, compactAtChars: _at));
  });

  test('the default threshold leaves a realistic 3-turn history complete', () {
    final m = [for (var n = 1; n <= 3; n++) ..._realTurn(n)];
    expect(_size(_realTurn(1)), inInclusiveRange(4000, 5500));
    expect(compactForModel(m), m);
  });

  test('estimate: realistic turns that fit the context', () {
    // 31,000 characters of context less 5,200 of system prompt and tool text; 7,000 kept for the current turn. What a
    // turn sends is the history compacted with its own question in place.
    final m = <Map<String, dynamic>>[];
    var fit = 0;
    while (fit < 500) {
      final turn = _realTurn(fit + 1);
      final sent = compactForModel([...m, turn.first]);
      if (_size(sent.sublist(0, sent.length - 1)) + 7000 > 25800) break;
      m.addAll(turn);
      fit++;
    }
    // ignore: avoid_print
    print('turns that fit: $fit');
  });

  test('a current turn without an answer yet counts as a turn', () {
    final m = [..._turn(1), ..._turn(2), _user('q3'), _call('c3'), _tool('c3', '[3] T — s')];
    final out = compactForModel(m, compactAtChars: 0);
    expect(out[2]['content'], contains(_stub));
    expect(out.sublist(4), m.sublist(4));
  });

  test('one and two turns are unchanged at any threshold', () {
    expect(compactForModel(_turn(1), compactAtChars: 0), _turn(1));
    final m = [..._turn(1), ..._turn(2)];
    expect(compactForModel(m, compactAtChars: 0), m);
  });

  test('a stubbed search result keeps the numbers and titles', () {
    final m = [..._turn(1), ..._turn(2), ..._turn(3)];
    final out = compactForModel(m, compactAtChars: 0);
    expect(out.length, m.length);
    expect(out[0], m[0]);
    expect(out[1], m[1]);
    expect(out[2]['content'], '[1] Title 1\n[11] Other 1\n$_stub');
    expect(out[3], m[3]);
    expect(out.sublist(4), m.sublist(4));
  });

  test('long titles are cut to 80 characters', () {
    final title = 'x' * 120;
    final m = [..._turn(1, result: '[5] $title — snippet'), ..._turn(2), ..._turn(3)];
    expect(compactForModel(m, compactAtChars: 0)[2]['content'], '[5] ${'x' * 80}\n$_stub');
  });

  test('non-search tool content becomes the single line', () {
    final m = [..._turn(1, result: '{"text":"long read text"}'), ..._turn(2), ..._turn(3)];
    expect(compactForModel(m, compactAtChars: 0)[2]['content'], _stub);
  });

  test('tool_call_id is preserved', () {
    final m = [..._turn(1), ..._turn(2), ..._turn(3)];
    expect(compactForModel(m, compactAtChars: 0)[2]['tool_call_id'], 'c1');
  });

  test('the input list and maps are not mutated', () {
    final m = [..._turn(1), ..._turn(2), ..._turn(3)];
    final before = [for (final x in m) Map<String, dynamic>.of(x)];
    final length = m.length;
    final out = compactForModel(m, compactAtChars: 0);
    expect(identical(out, m), isFalse);
    expect(m.length, length);
    expect(m, before);
    expect(m[2]['content'], contains('snippet 1'));
  });
}
