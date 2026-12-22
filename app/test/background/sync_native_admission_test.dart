import 'dart:async';
import 'dart:io';

import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final library = Platform.environment['CACHE_CORE_LIB'];
  test('native background open waits for admission before connecting', () async {
    final temp = await Directory.systemTemp.createTemp('sync-admission-');
    addTearDown(() => temp.delete(recursive: true));
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final connected = Completer<void>();
    final listener = server.listen((socket) {
      if (!connected.isCompleted) connected.complete();
      socket.destroy();
    });
    addTearDown(listener.cancel);

    final core = await SyncCore.open({
      'dir': '${temp.path}/sync',
      'reticulum': 'entries',
      'rns_interfaces': {'tcp_connect': '127.0.0.1:${server.port}'},
      'network': false,
      'defer_network_start': true,
    }, libraryPath: library);
    addTearDown(core.close);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(connected.isCompleted, isFalse);
    expect((await core.call('status'))['network'], isFalse);
    expect((await core.call('groups'))['groups'], isA<List>());

    await core.call('set_policy', {'network': true});
    await connected.future.timeout(const Duration(seconds: 5));
    expect((await core.call('status'))['network'], isTrue);
  }, skip: library == null || !Platform.isLinux);
}
