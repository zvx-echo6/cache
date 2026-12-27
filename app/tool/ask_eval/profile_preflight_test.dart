import 'dart:convert';
import 'dart:io';

import 'package:cache/search/core_numbering.dart';
import 'package:cache/search/core_tool_host.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

import 'profile.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('equal-library profile opens and fetch-first uses real native search', () async {
    final env = Platform.environment;
    final core = await openProfile(Directory(env['ASK_PROFILE']!), env['ASK_SHIM']!);
    addTearDown(core.close);
    final timer = Stopwatch()..start();
    var sources = await core.status();
    // Snapshot selection verifies index bytes asynchronously after shard open.
    while (sources.any((source) => source.opening || (source.kind == 'library' && !source.indexed))) {
      if (timer.elapsed > const Duration(minutes: 3)) throw StateError('Sources still opening');
      await Future<void>.delayed(const Duration(milliseconds: 250));
      sources = await core.status();
    }
    expect(sources, hasLength(7));
    await File('${env['ASK_PREFLIGHT_OUT']}.sources.json').writeAsString(jsonEncode([
      for (final source in sources) {
        'path': source.path, 'docs': source.docs, 'indexed': source.indexed,
        'keyword_source': source.keywordSource, 'opening': source.opening,
        'building': source.building, 'error': source.error?.message,
      },
    ]));
    for (final source in sources) {
      expect(source.error, isNull, reason: source.path);
    }
    final prepper = sources.singleWhere((source) => source.path.endsWith('/prepper-library/shard'));
    expect(prepper.docs, greaterThan(0));
    expect(prepper.indexed, isTrue);
    final embedder = CacheEmbedder(modelPath: env['ASK_EMBED_MODEL']!);
    addTearDown(embedder.dispose);
    final numbering = CoreNumbering(core.newConversation);
    addTearDown(numbering.dispose);
    final host = CoreToolHost(core: core, numbering: numbering,
      queryVector: (query) async => QueryVector(embedder.modelId, await embedder.embed(query)));
    const query = 'boil drinking water';
    final ordinary = await host.call('search', {'query': query}, DateTime.now());
    final expanded = await host.call('search', {'query': query, '_fetch_first': true}, DateTime.now());
    expect(ordinary.ids, isNotEmpty);
    expect(expanded.content, isNotEmpty);
    expect(expanded.content, isNot(contains('"ok":false')));
    final evidence = File(env['ASK_PREFLIGHT_OUT']!);
    await evidence.writeAsString(const JsonEncoder.withIndent('  ').convert({
      'sources': [for (final source in sources) {
        'path': source.path, 'kind': source.kind, 'docs': source.docs,
        'indexed': source.indexed, 'keyword_source': source.keywordSource,
      }],
      'ordinary_content': ordinary.content,
      'expanded_content': expanded.content,
      'ordinary_new_citations': [for (final id in ordinary.ids) id.n],
      'expanded_new_citations': [for (final id in expanded.ids) id.n],
    }));
  }, timeout: const Timeout(Duration(minutes: 5)));
}
