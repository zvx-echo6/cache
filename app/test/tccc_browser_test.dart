@TestOn('browser')
library;

import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:web/web.dart' as web;
import 'package:cache/firstaid/tccc_model.dart';
import 'package:cache/firstaid/tccc_store.dart';

void main() {
  test(
    'browser cards stay in browser storage; reopen/delete and malformed data preserve isolation',
    () async {
      final store = TcccStore();
      final record = TcccRecord.empty()
        ..fields['name'] = 'Browser-local fictional example';
      final key = 'cache.tccc.v1.${record.id}';
      addTearDown(() => web.window.localStorage.removeItem(key));
      await store.save(record);
      expect(web.window.localStorage.getItem(key), isNotNull);
      expect(
        (await TcccStore().read(record.id))!.value('name'),
        'Browser-local fictional example',
      );
      final original = web.window.localStorage.getItem(key)!;
      web.window.localStorage.setItem(
        key,
        jsonEncode(record.toJson()..['version'] = 999),
      );
      await expectLater(store.read(record.id), throwsFormatException);
      expect(web.window.localStorage.getItem(key), isNot(original));
      final readable = TcccRecord.empty()
        ..fields['name'] = 'Second browser-local example';
      final readableKey = 'cache.tccc.v1.${readable.id}';
      addTearDown(() => web.window.localStorage.removeItem(readableKey));
      await store.save(readable);
      final listing = await store.list();
      expect(listing.map((r) => r.id), contains(readable.id));
      expect(listing.issues.map((i) => i.id), contains(record.id));
      expect(jsonDecode(web.window.localStorage.getItem(key)!)['version'], 999);
      await store.delete(record.id);
      expect(await store.read(record.id), isNull);
    },
  );
}
