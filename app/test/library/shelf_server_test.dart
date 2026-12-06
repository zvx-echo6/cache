import 'dart:convert';

import 'package:cache/library/shelf_server.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('delete capability is explicit and absent on an older host', () async {
    for (final supported in [false, true]) {
      final client = MockClient((request) async => http.Response(jsonEncode({
        'ok': true,
        'result': {'device': 'host', 'stamp': '1', 'view': <String, dynamic>{}, if (supported) 'delete_own_books': true},
      }), 200));
      final server = HttpShelfServer(client: client);
      expect((await server.view()).canDeleteOwnBooks, supported);
      client.close();
    }
  });

  test('delete sends a book identity in JSON, never a filesystem path', () async {
    late http.Request sent;
    final client = MockClient((request) async {
      sent = request;
      return http.Response(jsonEncode({'ok': true, 'result': {'removed': true, 'copies': 2}}), 200);
    });
    addTearDown(client.close);
    final server = HttpShelfServer(client: client);
    expect(await server.deleteOwnBook('copy-with-quotes"'), 2);
    expect(sent.method, 'POST');
    expect(sent.url.path, '/api/build/bookshelves/delete');
    expect(jsonDecode(sent.body), {'book': 'copy-with-quotes"'});
  });
}
