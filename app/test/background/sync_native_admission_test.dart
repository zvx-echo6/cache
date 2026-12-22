import 'dart:async';
import 'dart:io';

import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final library = Platform.environment['CACHE_CORE_LIB'];
  final nativeTests = library != null && Platform.isLinux;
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
      'startup_timeout_ms': 2500,
      'lifetime_secs': 30,
    }, libraryPath: library);
    addTearDown(core.close);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(connected.isCompleted, isFalse);
    expect((await core.call('status'))['network'], isFalse);
    expect((await core.call('groups'))['groups'], isA<List>());

    await core.call('set_policy', {'network': true});
    await connected.future.timeout(const Duration(seconds: 5));
    expect((await core.call('status'))['network'], isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    expect((await core.call('status'))['network'], isTrue);
  }, skip: !nativeTests);

  for (final handoff in [false, true]) {
    test('native stalled carrier releases the lease on ${handoff ? 'handoff' : 'the open deadline'}', () async {
      final temp = await Directory.systemTemp.createTemp('sync-admission-');
      addTearDown(() => temp.delete(recursive: true));
      final dir = Directory('${temp.path}/sync')..createSync();
      final hold = File('${dir.path}/test-hold-carrier')..createSync();
      final entered = File('${dir.path}/test-carrier-admitting');
      final config = <String, Object?>{'dir': dir.path};
      final core = await SyncCore.open({
        ...config,
        'reticulum': 'entries',
        'defer_network_start': true,
        'startup_timeout_ms': handoff ? 10000 : 1200,
        'lifetime_secs': 30,
      }, libraryPath: library);
      final admission = core.call('set_policy', {'network': true})
          .then<Object>((value) => value, onError: (Object error) => error);
      try {
        if (handoff) {
          final watch = Stopwatch()..start();
          while (!entered.existsSync() && watch.elapsed < const Duration(seconds: 2)) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          expect(entered.existsSync(), isTrue);
          await core.call('cancel_startup');
        }
        final error = await admission.timeout(const Duration(seconds: 3));
        expect(error, isA<CacheSearchException>().having((e) => e.code, 'code',
            handoff ? 'cancelled' : 'startup_timeout'));
        if (handoff) await core.close().timeout(const Duration(seconds: 2));
        final wait = Stopwatch()..start();
        SyncCore? foreground;
        while (foreground == null) {
          try {
            foreground = await SyncCore.open(config, libraryPath: library);
          } on CacheSearchException catch (e) {
            if (e.code != 'busy' || wait.elapsed >= const Duration(seconds: 2)) rethrow;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }
        await foreground.close();
      } finally {
        if (hold.existsSync()) hold.deleteSync();
        await admission;
        await core.close();
      }
    }, skip: !nativeTests);
  }
}
