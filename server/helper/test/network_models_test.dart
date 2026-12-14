import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../../../app/lib/models/network_protocol.dart';
import '../bin/keystore.dart';
import '../bin/network_models.dart';
import '../bin/server_settings_sync.dart';

class _ControlledClient extends NetworkClient {
  final output = StreamController<NetworkReply>();
  bool stopped = false;
  @override
  Future<List<String>> models(Uri base, String? key) async => ['m'];
  @override
  Future<bool> checkTools(Uri base, String? key, String model) async => true;
  @override
  Stream<NetworkReply> generate(
    Uri base,
    String? key,
    String model,
    Map<String, dynamic> request, {
    bool stream = true,
  }) => output.stream;
  @override
  void stop() {
    stopped = true;
    unawaited(output.close());
  }
}

class _CatalogClient extends NetworkClient {
  int checks = 0;
  @override
  Future<List<String>> models(Uri base, String? key) async =>
      List.generate(1500, (i) => 'model-$i');
  @override
  Future<bool> checkTools(Uri base, String? key, String model) async {
    checks++;
    return true;
  }
}

void main() {
  test(
    'large catalogs survive restart beyond the secret-value limit and release old metadata chunks',
    () async {
      final dir = Directory.systemTemp.createTempSync('network-catalog');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/keys.json');
      final keys = KeyStore(file);
      final client = _CatalogClient();
      final ops = NetworkOps(keys, client: () => client);
      await ops.handle('network.connect', {
        'address': 'http://host',
        'key': 'catalog-test-secret',
      });
      expect(client.checks, 1500);
      expect(jsonDecode(keys.get('network.config')!), contains('chunks'));
      final restored = NetworkOps(KeyStore(file));
      final catalog = await restored.handle('network.list', {}) as Map;
      expect((catalog['models'] as List).length, 1500);
      expect(jsonEncode(catalog), isNot(contains('catalog-test-secret')));
      await ops.handle('network.select', {
        'selected': jsonEncode(['http://host/v1/', 'model-1499']),
      });
      final descriptor = jsonDecode(keys.get('network.config')!) as Map;
      expect(
        keys
            .names()
            .where((n) => n.startsWith('network.config.chunk.'))
            .toSet(),
        (descriptor['chunks'] as List).toSet(),
      );
      await ops.handle('network.remove', {'address': 'http://host/v1/'});
      expect(
        keys.names().where((n) => n.startsWith('network.config.chunk.')),
        isEmpty,
      );
      expect(file.readAsStringSync(), isNot(contains('catalog-test-secret')));
    },
  );

  test(
    'catalog descriptors cannot read a credential as a metadata chunk',
    () async {
      final dir = Directory.systemTemp.createTempSync(
        'network-catalog-boundary',
      );
      addTearDown(() => dir.deleteSync(recursive: true));
      final keys = KeyStore(File('${dir.path}/keys.json'));
      keys.set('private-key', '{"secret":"never return"}');
      keys.set('network.config', '{"chunks":["private-key"]}');
      await expectLater(
        NetworkOps(keys).handle('network.list', {}),
        throwsA(anything),
      );
    },
  );
  test(
    'streaming browser jobs release the helper between polls and stop only their own run',
    () async {
      final dir = Directory.systemTemp.createTempSync('network-jobs');
      addTearDown(() => dir.deleteSync(recursive: true));
      final client = _ControlledClient();
      final ops = NetworkOps(
        KeyStore(File('${dir.path}/keys.json')),
        client: () => client,
      );
      addTearDown(ops.close);
      await ops.handle('network.connect', {'address': 'http://host'});
      final run =
          await ops.handle('network.start', {
                'selected': jsonEncode(['http://host/v1/', 'm']),
                'request': {'messages': []},
              })
              as Map;
      expect(await ops.handle('network.list', {}), isA<Map>());
      client.output.add(
        const NetworkReply({'role': 'assistant', 'content': 'partial'}),
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        await ops.handle('network.poll', {'id': run['id']}),
        containsPair('done', false),
      );
      await ops.handle('network.stop', {'id': run['id']});
      expect(client.stopped, true);
      await expectLater(
        ops.handle('network.poll', {'id': run['id']}),
        throwsA(anything),
      );
    },
  );
  test(
    'headless connect/select/generate persists keys without returning or syncing them',
    () async {
      final dir = Directory.systemTemp.createTempSync('network-ops');
      addTearDown(() => dir.deleteSync(recursive: true));
      final keys = KeyStore(File('${dir.path}/keys.json'));
      final ops = NetworkOps(
        keys,
        client: () => NetworkClient(
          client: () => MockClient((r) async {
            expect(r.headers['Authorization'], 'Bearer private-test-key');
            if (r.method == 'GET') {
              return http.Response('{"data":[{"id":"m"}]}', 200);
            }
            return http.Response(
              '{"choices":[{"message":{"role":"assistant","content":"","tool_calls":[{"id":"c","type":"function","function":{"name":"cache_tool_check","arguments":"{\\"value\\":\\"cache\\"}"}}]}}]}',
              200,
            );
          }),
        ),
      );
      final config =
          await ops.handle('network.connect', {
                'address': 'http://host/api',
                'key': 'private-test-key',
              })
              as Map;
      expect(jsonEncode(config), isNot(contains('private-test-key')));
      final selected = jsonEncode(['http://host/api/', 'm']);
      await ops.handle('network.select', {'selected': selected});
      final restored = NetworkOps(KeyStore(File('${dir.path}/keys.json')));
      expect(
        (await restored.handle('network.list', {}) as Map)['selected'],
        selected,
      );
      expect(
        keys.names().every((k) => !ServerSettingsSync.isSyncedKeyName(k)),
        true,
      );
      expect(
        () => keys.handle('keys.get', {'name': 'network.config'}),
        throwsA(anything),
      );
      final result = await ops.handle('network.generate', {
        'selected': selected,
        'request': {'messages': []},
      });
      expect(jsonEncode(result), isNot(contains('private-test-key')));
      await ops.handle('network.remove', {'address': 'http://host/api/'});
      expect(
        File('${dir.path}/keys.json').readAsStringSync(),
        isNot(contains('private-test-key')),
      );
    },
  );
}
