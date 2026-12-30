import 'dart:io';

import 'package:cache/models/recommendations.dart';
import 'package:flutter_test/flutter_test.dart';

const _lite = 'lfm2.5-2.6b-cache-r3-tied-c8k-pf128-zfix.litertlm';
const _gguf = 'LFM2.5-2.6B-cache-r3-Q4_K_M.gguf';
const _uncensored = 'LFM2.5-2.6B-uncensored-cache-r3-Q4_K_M.gguf';

void main() {
  final docs = File('../docs/models-recommended.json').readAsStringSync();

  List<String> offered(List<ModelRecommendation> r, RecommendationSection s) =>
      [for (final m in offeredRecommendations(r)) if (m.section == s) m.file];

  test('the built-in list: the LiteRT LFM2.5 2.6B and the two GGUFs (round 3), all tuned for Cache with their settings', () {
    expect(File('assets/models/recommended.json').readAsStringSync(), docs);
    final r = parseRecommendations(docs, liteRt: true)!;
    expect(r.map((m) => m.file), [_lite, _gguf, _uncensored]);
    expect(r.map((m) => m.section), [RecommendationSection.recommended, RecommendationSection.recommended, RecommendationSection.experimental]);
    expect(r.map((m) => m.uncensored), [false, false, true]);
    expect(r.map((m) => m.sha256), [
      'ae4b0e48204877e1da080665d5a40bfbe0891e7f7808799578fb062c89a91f86',
      'dc827fc60b79362043ced2fff24e228c443a57d58007f0b97d9451d44594470a',
      '45757d577868488a7694f8bd3f25421bb5bb4e7a28e4caa959dbf1b4e62e1989',
    ]);
    expect(r.map((m) => m.size), [1641201664, 1674454784, 1674454784]);
    expect(r.every((m) => m.kind == RecommendationKind.tunedForCache && m.settings.nCtx == 8192 && m.settings.temp == 0.1 && m.settings.topK == 50 && m.settings.repeatPenalty == 1.1), isTrue);
    expect(r.every((m) => '${m.url}'.startsWith('https://data.cached.info/models/cache-1.5/')), isTrue);
    final vocab = r.first.vocab!;
    expect('${vocab.url}', 'https://data.cached.info/models/cache-1.5/$_lite.vocab');
    expect(vocab.size, 8222528);
    expect(vocab.sha256, '42a4e9e73e226a8a58e9ee799a8da700f8307c71ac2473e6f97b13beaffae730');
  });

  test('with LiteRT the .litertlm is offered and its GGUF twin is not, though the list still names it', () {
    final r = parseRecommendations(docs, liteRt: true)!;
    expect(offered(r, RecommendationSection.recommended), [_lite]);
    expect(offered(r, RecommendationSection.experimental), [_uncensored]);
    expect(r.map((m) => m.file), contains(_gguf));
  });

  test('without LiteRT (a Linux desktop, the web, a build with it off) the GGUFs are offered and no .litertlm', () {
    final r = parseRecommendations(docs, liteRt: false)!;
    expect(offered(r, RecommendationSection.recommended), [_gguf]);
    expect(offered(r, RecommendationSection.experimental), [_uncensored]);
    expect(r.any((m) => m.file.endsWith('.litertlm')), isFalse);
    // The default on this test host, which is neither Android nor iOS.
    if (!Platform.isAndroid && !Platform.isIOS) {
      expect(parseRecommendations(docs)!.any((m) => m.file.endsWith('.litertlm')), isFalse);
    }
  });
}
