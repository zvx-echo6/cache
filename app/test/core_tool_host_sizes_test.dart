import 'dart:convert';

import 'package:cache_search/cache_search.dart';
import 'package:cache/search/core_numbering.dart';
import 'package:cache/search/core_tool_host.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../packages/cache_search/test/engine_test.dart' show FakeNative;

/// Answers every cs_tool call with the arguments it was given, so the test sees what reached the core.
class EchoNative extends FakeNative {
  @override
  String? tool(int handle, int conv, String name, String args, String now) => jsonEncode({'content': args, 'ids': []});
}

CsNative echoNative() => EchoNative();

void main() {
  Future<Map<String, dynamic>> sent(CoreToolHost host, String name, Map<String, dynamic> args) async =>
      (jsonDecode((await host.call(name, args, DateTime(2026))).content) as Map).cast<String, dynamic>();

  test('the snippet and read sizes go to the core with search and read, and unset adds nothing', () async {
    final core = await SearchCore.open(const [], native: echoNative);
    final numbering = CoreNumbering(core.newConversation);
    try {
      final host = CoreToolHost(core: core, numbering: numbering, snippetChars: 240, maxChars: 800);
      expect(await sent(host, 'search', {'query': 'water'}), {'query': 'water', 'snippet_chars': 240});
      expect(await sent(host, 'read', {'n': 2}), {'n': 2, 'max_chars': 800});
      expect(await sent(host, 'nearby', {'category': 'pharmacy'}), {'category': 'pharmacy'});

      final unset = CoreToolHost(core: core, numbering: numbering);
      expect(await sent(unset, 'search', {'query': 'water'}), {'query': 'water'});
      expect(await sent(unset, 'read', {'n': 2}), {'n': 2});
    } finally {
      await numbering.dispose();
      await core.close();
    }
  });
}
