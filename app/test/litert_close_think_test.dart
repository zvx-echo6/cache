import 'package:cache/litert/leading_close_think_stripper.dart';
import 'package:flutter_test/flutter_test.dart';

String _run(List<String> chunks, {bool flush = true}) {
  final s = LeadingCloseThinkStripper();
  final out = StringBuffer();
  for (final c in chunks) {
    out.write(s.add(c));
  }
  if (flush) out.write(s.flush());
  return out.toString();
}

void main() {
  test('a leading closer is dropped', () => expect(_run(['</think>Hello']), 'Hello'));
  test('one newline after it is dropped too', () => expect(_run(['</think>\nHello']), 'Hello'));
  test('whitespace before it is dropped', () => expect(_run(['  </think>Hello']), 'Hello'));
  test('a closer split over chunks is dropped', () => expect(_run(['</th', 'ink>Hel', 'lo']), 'Hello'));
  test('a split at the first character is dropped', () => expect(_run(['<', '/think>', 'Hi']), 'Hi'));
  test('a newline in the chunk after the closer is dropped', () => expect(_run(['</think>', '\nHi']), 'Hi'));
  test('text with no closer passes unchanged', () => expect(_run(['Hello']), 'Hello'));
  test('text with no closer passes unchanged when split', () => expect(_run(['He', 'llo']), 'Hello'));
  test('text that only starts like the closer passes unchanged', () => expect(_run(['<b>bold']), '<b>bold'));
  test('only the first closer is stripped', () => expect(_run(['</think>a</think>b']), 'a</think>b'));
  test('a stream that ends while buffering returns what was held', () {
    final s = LeadingCloseThinkStripper();
    expect(s.add('</th'), '');
    expect(s.flush(), '</th');
  });
}
