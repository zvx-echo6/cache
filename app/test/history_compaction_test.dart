import 'package:cache/chat/tool_loop.dart';
import 'package:flutter_test/flutter_test.dart';

const _stub = '(earlier result text not repeated)';

Map<String, dynamic> _user(String q) => {'role': 'user', 'content': q};
Map<String, dynamic> _call(String id) => {
      'role': 'assistant',
      'content': null,
      'tool_calls': [
        {'id': id, 'type': 'function', 'function': {'name': 'search', 'arguments': '{}'}}
      ],
    };
Map<String, dynamic> _tool(String id, String content) => {'role': 'tool', 'tool_call_id': id, 'content': content};
Map<String, dynamic> _answer(String t) => {'role': 'assistant', 'content': t};

List<Map<String, dynamic>> _turn(int n, {String? result}) => [
      _user('q$n'),
      _call('c$n'),
      _tool('c$n', result ?? '[$n] Title $n — snippet $n\n[${n + 10}] Other $n — more text'),
      _answer('a$n'),
    ];

void main() {
  test('one turn is unchanged', () {
    final m = _turn(1);
    expect(compactForModel(m), m);
  });

  test('two turns are unchanged', () {
    final m = [..._turn(1), ..._turn(2)];
    expect(compactForModel(m), m);
  });

  test('three turns: only the oldest turn tool content is stubbed', () {
    final m = [..._turn(1), ..._turn(2), ..._turn(3)];
    final out = compactForModel(m);
    expect(out.length, m.length);
    expect(out[0], m[0]);
    expect(out[1], m[1]);
    expect(out[2]['content'], '[1] Title 1\n[11] Other 1\n$_stub');
    expect(out[3], m[3]);
    expect(out.sublist(4), m.sublist(4));
  });

  test('current turn without an answer yet counts as current', () {
    final m = [..._turn(1), ..._turn(2), _user('q3'), _call('c3'), _tool('c3', '[3] T — s')];
    final out = compactForModel(m);
    expect(out[2]['content'], contains(_stub));
    expect(out.sublist(4), m.sublist(4));
  });

  test('long titles are cut to 80 characters', () {
    final title = 'x' * 120;
    final m = [..._turn(1, result: '[5] $title — snippet'), ..._turn(2), ..._turn(3)];
    expect(compactForModel(m)[2]['content'], '[5] ${'x' * 80}\n$_stub');
  });

  test('non-search tool content becomes the single line', () {
    final m = [..._turn(1, result: '{"text":"long read text"}'), ..._turn(2), ..._turn(3)];
    expect(compactForModel(m)[2]['content'], _stub);
  });

  test('tool_call_id is preserved', () {
    final m = [..._turn(1), ..._turn(2), ..._turn(3)];
    expect(compactForModel(m)[2]['tool_call_id'], 'c1');
  });

  test('the input list and maps are not mutated', () {
    final m = [..._turn(1), ..._turn(2), ..._turn(3)];
    final before = [for (final x in m) Map<String, dynamic>.of(x)];
    final length = m.length;
    final out = compactForModel(m);
    expect(identical(out, m), isFalse);
    expect(m.length, length);
    expect(m, before);
    expect(m[2]['content'], contains('snippet 1'));
  });
}
