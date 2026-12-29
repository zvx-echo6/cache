import 'package:cache/nav/voice/word_list.dart';
import 'package:cache_voice/prepare.dart' show expandRoadRefs;
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the bundled lexicon has the words a place may be typed as in capitals, and not an abbreviation like ISR', () async {
    final words = await bundledWords();
    expect(words, isNotNull);
    expect(words!.length, greaterThan(170000));
    for (final w in ['home', 'work', 'gym', 'mom', 'boise', 'id', 'or']) {
      expect(words, contains(w), reason: w);
    }
    expect(words, isNot(contains('isr')));
  });

  test('with the bundled words: HOME, WORK, GYM, MOM stay words, ISR is letters, "Boise, ID" is letters, US 95 and I-84 are unchanged', () async {
    final isWord = (await bundledWordCheck())!;
    String x(String t) => expandRoadRefs(t, isWord: isWord);
    expect(x('Turn left to HOME'), 'Turn left to HOME');
    expect(x('Turn left to WORK then GYM then MOM'), 'Turn left to WORK then GYM then MOM');
    expect(x('Turn left to ISR on US 95'), 'Turn left to I.S.R. on U.S. 95');
    expect(x('Take I-84 to Boise, ID'), 'Take Interstate 84 to Boise, I.D.');
    expect(x('Turn onto ID 55'), 'Turn onto Idaho 55');
    expect(x('Turn left to Boise ID'), 'Turn left to Boise ID', reason: 'no comma: the word "id" stays');
  });

  test('a lexicon that cannot be read gives no word check, and the token is left as typed', () async {
    resetBundledWords();
    final words = await bundledWords(() async => throw StateError('no asset'));
    expect(words, isNull);
    resetBundledWords();
    expect(expandRoadRefs('Turn left to ISR'), 'Turn left to ISR');
  });
}
