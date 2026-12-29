import 'dart:io';

import 'package:cache/models/recommendations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the built-in list is the two LFM2.5 2.6B GGUFs (round 3), Recommended and Experimental', () {
    final docs = File('../docs/models-recommended.json').readAsStringSync();
    expect(File('assets/models/recommended.json').readAsStringSync(), docs);
    final r = parseRecommendations(docs, liteRt: true)!;
    expect(r.map((m) => m.file), ['LFM2.5-2.6B-cache-r3-Q4_K_M.gguf', 'LFM2.5-2.6B-uncensored-cache-r3-Q4_K_M.gguf']);
    expect(r.map((m) => m.section), [RecommendationSection.recommended, RecommendationSection.experimental]);
    expect(r.map((m) => m.uncensored), [false, true]);
    expect(r.map((m) => m.sha256), ['dc827fc60b79362043ced2fff24e228c443a57d58007f0b97d9451d44594470a', '45757d577868488a7694f8bd3f25421bb5bb4e7a28e4caa959dbf1b4e62e1989']);
    expect(r.map((m) => m.size), [1674454784, 1674454784]);
    expect(r.every((m) => m.kind == RecommendationKind.tunedForCache && m.settings.nCtx == 8192 && m.settings.temp == 0.1 && m.settings.topK == 50 && m.settings.repeatPenalty == 1.1), isTrue);
    expect(r.every((m) => '${m.url}'.startsWith('https://data.cached.info/models/cache-1.5/') && m.vocab == null), isTrue);
    expect(parseRecommendations(docs, liteRt: false)!, hasLength(2));
  });
}
