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

void main() {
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
