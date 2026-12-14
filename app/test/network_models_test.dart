import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/chat/model_backend.dart';
import 'package:cache/app_state.dart';
import 'package:cache/platform/bench_options.dart';
import 'package:cache/models/network_models.dart';
import 'package:cache/models/network_protocol.dart';
import 'package:cache/video/token_store.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:cache_search/cache_search.dart' show CoreTransport;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

Map<String, dynamic> toolMessage({String arguments = '{"value":"cache"}'}) => {
  'role': 'assistant',
  'content': null,
  'tool_calls': [
    {
      'id': 'check-1',
      'type': 'function',
      'function': {'name': 'cache_tool_check', 'arguments': arguments},
    },
  ],
};
http.Response completion(Map<String, dynamic> m) => http.Response(
  jsonEncode({
    'choices': [
      {'message': m},
    ],
    'usage': {'prompt_tokens': 10, 'completion_tokens': 5},
  }),
  200,
);

class _Local implements ModelBackend {
  int calls = 0;
  @override
  Stream<PartialMessage> generate(Map<String, dynamic> request) async* {
    calls++;
    yield const PartialMessage(content: 'local', isFinal: true);
  }

  @override
  void stop() {}
}

class _FallbackSession implements LlamaSession {
  final loaded = <String>[];
  @override
  Future<ModelInfo> load(
    String path, {
    int nCtx = 8192,
    bool repackWeights = false,
    String? prefixDir,
    int prereadMbps = 0,
    int nUbatch = 0,
  }) async {
    loaded.add(path);
    return ModelInfo(
      description: 'local',
      nCtx: nCtx,
      chatFormat: 'tools',
      supportsTools: path.endsWith('good.gguf'),
    );
  }

  @override
  Stream<PartialMessage> generate(Map<String, dynamic> request) async* {
    yield const PartialMessage(content: 'local session', isFinal: true);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _StreamClient extends http.BaseClient {
  _StreamClient(this.text);
  final String text;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(
        Stream<List<int>>.fromIterable([
          for (final b in utf8.encode(text)) [b],
        ]),
        200,
        headers: {'content-type': 'text/event-stream'},
      );
}

class _Bridge implements CoreTransport {
  int polls = 0;
  final stopped = <String>[];
  @override
  Future<dynamic> call(String op, Map<String, dynamic> args) async {
    expect(jsonEncode(args), isNot(contains('private-key')));
    if (op == 'network.start') return {'id': 'run'};
    if (op == 'network.stop') {
      stopped.add(args['id'] as String);
      return null;
    }
    return {
      'done': ++polls == 2,
      'message': {
        'role': 'assistant',
        'content': polls == 1 ? 'Part' : 'Complete',
      },
    };
  }

  @override
  Future<void> close() async {}
}

void main() {
  group('address transport policy', () {
    for (final host in [
      'localhost',
      'LOCALHOST.',
      '127.0.0.1',
      '127.255.255.255',
      '10.0.0.0',
      '10.255.255.255',
      '172.16.0.0',
      '172.31.255.255',
      '192.168.0.0',
      '192.168.255.255',
      '100.64.0.0',
      '100.127.255.255',
      '169.254.0.0',
      '169.254.255.255',
      '[::1]',
      '[0:0:0:0:0:0:0:1]',
      '[fc00::]',
      '[fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff]',
      '[fe80::]',
      '[febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff]',
      '[fe80::1%25eth0]',
      '[::ffff:192.168.1.2]',
      '[::ffff:127.0.0.1]',
      'ollama.local',
      'LLM.LOCAL.',
    ]) {
      test('$host permits local HTTP and defaults to it', () {
        expect(networkBase('$host:1234/api').scheme, 'http');
        expect(networkBase('http://$host:1234/api').scheme, 'http');
        expect(networkBase('https://$host:1234/api').scheme, 'https');
        expect(networkBase('$host:1234/api').port, 1234);
        expect(networkBase('$host:1234/api').path, '/api/');
      });
    }
    for (final host in [
      'api.openai.com',
      'api.openrouter.ai',
      'host',
      '8.8.8.8',
      '126.255.255.255',
      '128.0.0.0',
      '9.255.255.255',
      '11.0.0.0',
      '172.15.255.255',
      '172.32.0.0',
      '192.167.255.255',
      '192.169.0.0',
      '100.63.255.255',
      '100.128.0.0',
      '169.253.255.255',
      '169.255.0.0',
      '0.0.0.0',
      '255.255.255.255',
      '[::]',
      '[2001:4860:4860::8888]',
      '[2001:4860:4860::8888%25eth0]',
      '[fbff:ffff::]',
      '[fe00::]',
      '[fe7f:ffff::]',
      '[fec0::]',
      '[::ffff:8.8.8.8]',
      'local',
      'notlocal',
      'llm.local.example.com',
      'localhost.example.com',
      '127.0.0.1.example.com',
      '2130706433',
      '0177.0.0.1',
    ]) {
      test('$host defaults to HTTPS and refuses explicit public HTTP', () {
        expect(networkBase('$host:1234/api').scheme, 'https');
        expect(networkBase('https://$host:1234/api').scheme, 'https');
        expect(
          () => networkBase('http://$host:1234/api'),
          throwsA(
            isA<NetworkModelException>().having(
              (e) => e.message,
              'clear instruction',
              contains('Use HTTPS'),
            ),
          ),
        );
      });
    }
  });

  test(
    'public HTTP cannot send a key through any client request entry point',
    () async {
      var clients = 0;
      final client = NetworkClient(
        client: () {
          clients++;
          return MockClient((_) async => throw StateError('must not send'));
        },
      );
      final unsafe = Uri.parse('http://api.openai.com/v1/');
      await expectLater(
        client.models(unsafe, 'never-send-key'),
        throwsA(isA<NetworkModelException>()),
      );
      await expectLater(
        client.checkTools(unsafe, 'never-send-key', 'model'),
        throwsA(isA<NetworkModelException>()),
      );
      for (final streaming in [true, false]) {
        await expectLater(
          client.generate(unsafe, 'never-send-key', 'model', {
            'messages': [],
          }, stream: streaming).toList(),
          throwsA(isA<NetworkModelException>()),
        );
      }
      final tokens = MemoryTokenStore();
      final network = NetworkModels(tokens: tokens, client: () => client);
      await expectLater(
        network.connect(unsafe.toString(), 'never-send-key'),
        throwsA(isA<NetworkModelException>()),
      );
      expect(clients, 0, reason: 'reject before constructing an HTTP client');
      expect(tokens.values, isEmpty);
    },
  );

  test('a bare public host sends credentials only over HTTPS', () async {
    var sent = 0;
    final client = NetworkClient(
      client: () => MockClient((r) async {
        sent++;
        expect(r.url.scheme, 'https');
        expect(r.url.host, 'api.openai.com');
        expect(r.headers['Authorization'], 'Bearer test-key');
        return http.Response('{"data":[]}', 200);
      }),
    );
    await client.models(networkBase('api.openai.com'), 'test-key');
    expect(sent, 1);
  });

  test(
    'installed-model fallback skips an unsupported local file and loads an eligible one',
    () async {
      final network = NetworkModels(
        tokens: MemoryTokenStore(),
        client: () => NetworkClient(
          client: () =>
              MockClient((_) async => throw const SocketException('offline')),
        ),
      );
      final session = _FallbackSession();
      final app = AppState(
        network: network,
        session: session,
        bench: () async => BenchOptions.off,
      );
      addTearDown(app.dispose);
      final bad = ModelEntry(path: '/models/bad.gguf', size: 1);
      final good = ModelEntry(path: '/models/good.gguf', size: 1);
      app.models = [bad, good];
      const remote = NetworkModel(
        address: 'https://host/v1/',
        id: 'remote',
        supportsTools: true,
      );
      network.models = [remote];
      await network.choose(remote);
      final result = await app.networkBackend!.generate({'messages': []}).last;
      expect(result.content, 'local session');
      expect(session.loaded, [bad.path, good.path]);
      expect(app.isUnsupported(bad), true);
      expect(app.active, same(good));
      expect(network.selected, remote);
    },
  );
  test(
    'fallback stays local through the turn and title; next turn retries network and clears its notice',
    () async {
      var online = false, upstreamCalls = 0;
      final network = NetworkModels(
        tokens: MemoryTokenStore(),
        client: () => NetworkClient(
          client: () => MockClient((_) async {
            upstreamCalls++;
            if (!online) throw const SocketException('offline');
            return completion({'role': 'assistant', 'content': 'network'});
          }),
        ),
      );
      const model = NetworkModel(
        address: 'https://host/v1/',
        id: 'm',
        supportsTools: true,
      );
      network.models = [model];
      final local = _Local();
      final backend = network.backend(model, fallback: () async => local);
      final lifecycle = backend as TurnModelBackend;
      lifecycle.beginTurn();
      expect((await backend.generate({'messages': []}).last).content, 'local');
      expect(network.notice, contains('on-device'));
      online = true;
      expect((await backend.generate({'messages': []}).last).content, 'local');
      expect(
        upstreamCalls,
        1,
        reason: 'a tool continuation or title does not retry upstream',
      );
      lifecycle.beginTurn();
      expect(network.notice, null);
      expect(
        (await backend.generate({'messages': []}).last).content,
        'network',
      );
      expect(upstreamCalls, 2);
    },
  );
  test(
    'browser streams through the helper and never reads a raw key',
    () async {
      final bridge = _Bridge();
      final backend = NetworkModelBackend(
        model: const NetworkModel(
          address: 'https://host/api/',
          id: 'm',
          supportsTools: true,
        ),
        client: NetworkClient(),
        readKey: () async => throw StateError('must not read private-key'),
        fallback: () async => null,
        say: (_) {},
        server: bridge,
      );
      final messages = await backend.generate({'messages': []}).toList();
      expect(messages.map((m) => m.content), ['Part', 'Complete']);
      expect(messages.last.isFinal, true);
      expect(bridge.stopped, ['run']);
    },
  );

  test(
    'unreachable without local model reports it; unsupported never starts or falls back',
    () async {
      var fallbackCalls = 0;
      final notices = <String>[];
      for (final supported in [true, false]) {
        final backend = NetworkModelBackend(
          model: NetworkModel(
            address: 'https://host/v1/',
            id: 'm',
            supportsTools: supported,
          ),
          client: NetworkClient(
            client: () =>
                MockClient((_) async => throw const SocketException('offline')),
          ),
          readKey: () async => null,
          fallback: () async {
            fallbackCalls++;
            return null;
          },
          say: notices.add,
        );
        await expectLater(
          backend.generate({'messages': []}).toList(),
          throwsA(isA<NetworkModelException>()),
        );
      }
      expect(fallbackCalls, 1);
      expect(notices.single, contains('Install an on-device model'));
    },
  );
  test('addresses preserve Open WebUI /api and explicit API prefixes', () {
    expect(
      networkBase('localhost:11434').toString(),
      'http://localhost:11434/v1/',
    );
    expect(
      networkBase('https://host/api/').resolve('models').path,
      '/api/models',
    );
    expect(
      networkBase('https://host/openai/v1').resolve('chat/completions').path,
      '/openai/v1/chat/completions',
    );
    for (final address in [
      'https://key@host',
      'https://host?key=secret',
      'file:///tmp/model',
    ]) {
      expect(() => networkBase(address), throwsA(isA<NetworkModelException>()));
    }
  });

  test(
    'non-streaming tools and key go only in the intended HTTP request',
    () async {
      final client = NetworkClient(
        client: () => MockClient((r) async {
          expect(r.url.toString(), 'https://host/api/chat/completions');
          expect(r.headers['Authorization'], 'Bearer secret-test-key');
          expect(r.followRedirects, false);
          final j = jsonDecode(r.body) as Map;
          expect(j['tools'], [networkTestTool]);
          expect(j.containsKey('enable_thinking'), false);
          expect(j.containsKey('max_tokens'), false);
          expect(j.containsKey('temperature'), false);
          expect(j.containsKey('rag'), false);
          expect(r.body, isNot(contains('secret-test-key')));
          return completion(toolMessage());
        }),
      );
      final replies = await client.generate(
        networkBase('https://host/api'),
        'secret-test-key',
        'tools',
        {
          'messages': [],
          'tools': [networkTestTool],
          'enable_thinking': false,
          'rag': 'forbidden',
          'max_tokens': 2048,
          'temperature': 0.7,
        },
        stream: false,
      ).toList();
      expect(replies.single.done, true);
      expect(replies.single.message['tool_calls'], toolMessage()['tool_calls']);
      expect(replies.single.promptTokens, 10);
    },
  );

  test(
    'stream fragments reconstruct parallel tool calls with stable IDs and usage',
    () async {
      final chunks = [
        {
          'choices': [
            {
              'delta': {
                'tool_calls': [
                  {
                    'index': 0,
                    'id': 'a',
                    'function': {'name': 'search', 'arguments': '{"q":'},
                  },
                ],
              },
            },
          ],
        },
        {
          'choices': [
            {
              'delta': {
                'content': 'Looking',
                'tool_calls': [
                  {
                    'index': 1,
                    'id': 'b',
                    'function': {'name': 'read', 'arguments': '{}'},
                  },
                  {
                    'index': 0,
                    'function': {'arguments': '"water"}'},
                  },
                ],
              },
            },
          ],
        },
        {
          'choices': [
            {'delta': {}, 'finish_reason': 'tool_calls'},
          ],
          'usage': {'prompt_tokens': 42, 'completion_tokens': 9},
        },
      ];
      final text =
          ': ping\r\n\r\n${chunks.map((j) => 'data: ${jsonEncode(j)}\r\n\r\n').join()}data: [DONE]\r\n\r\n';
      final client = NetworkClient(client: () => _StreamClient(text));
      final replies = await client.generate(networkBase('host'), null, 'm', {
        'messages': [],
      }).toList();
      expect(replies.last.done, true);
      expect(replies.last.promptTokens, 42);
      final calls = replies.last.message['tool_calls'] as List;
      expect(calls.map((c) => c['id']), ['a', 'b']);
      expect(calls[0]['function']['arguments'], '{"q":"water"}');
      expect(
        replies.first.message['tool_calls'][0]['function']['arguments'],
        '{"q":',
        reason: 'earlier snapshots must not mutate',
      );
    },
  );

  test(
    'tool check is one request and requires a valid named call with valid arguments',
    () async {
      for (final m in [
        toolMessage(),
        toolMessage(arguments: 'broken'),
        toolMessage(arguments: '{}'),
        {'role': 'assistant', 'content': 'I can use tools'},
        {
          ...toolMessage(),
          'tool_calls': [
            {
              'id': '',
              'type': 'function',
              'function': {
                'name': 'cache_tool_check',
                'arguments': '{"value":"cache"}',
              },
            },
          ],
        },
      ]) {
        var requests = 0;
        final client = NetworkClient(
          client: () => MockClient((r) async {
            requests++;
            expect(jsonDecode(r.body)['tool_choice'], 'required');
            return completion(m);
          }),
        );
        expect(
          await client.checkTools(networkBase('host'), null, 'm'),
          jsonEncode(m) == jsonEncode(toolMessage()),
        );
        expect(requests, 1);
      }
    },
  );

  test(
    'keys persist only in secret storage and unsupported models cannot be selected',
    () async {
      final tokens = MemoryTokenStore();
      final network = NetworkModels(
        tokens: tokens,
        client: () => NetworkClient(
          client: () => MockClient((r) async {
            if (r.method == 'GET') {
              return http.Response(
                '{"data":[{"id":"good"},{"id":"bad"}]}',
                200,
              );
            }
            return completion(
              jsonDecode(r.body)['model'] == 'good'
                  ? toolMessage()
                  : {'role': 'assistant', 'content': 'no'},
            );
          }),
        ),
      );
      await network.connect('host:1234', 'test-secret');
      expect(network.models.length, 2);
      expect(
        tokens.values[NetworkModels.configKey],
        isNot(contains('test-secret')),
      );
      expect(
        tokens.values[NetworkModels.secretKey('https://host:1234/v1/')],
        'test-secret',
      );
      await network.choose(network.models.firstWhere((m) => !m.supportsTools));
      expect(network.selected, null);
      await network.choose(network.models.firstWhere((m) => m.supportsTools));
      final restored = NetworkModels(tokens: tokens);
      await restored.load();
      expect(restored.selected?.id, 'good');
      await network.remove('https://host:1234/v1/');
      expect(tokens.values.values, isNot(contains('test-secret')));
    },
  );

  test(
    'unreachable model falls back; authentication and unsupported tools never do',
    () async {
      final local = _Local();
      final notices = <String>[];
      for (final status in [0, 401, 500]) {
        final backend = NetworkModelBackend(
          model: const NetworkModel(
            address: 'https://host/v1/',
            id: 'm',
            supportsTools: true,
          ),
          client: NetworkClient(
            client: () => MockClient((_) async {
              if (status == 0) throw const SocketException('secret-test-key');
              return http.Response('secret-test-key', status);
            }),
          ),
          readKey: () async => 'secret-test-key',
          fallback: () async => local,
          say: notices.add,
        );
        if (status == 0) {
          expect(
            (await backend.generate({'messages': []}).last).content,
            'local',
          );
        } else {
          await expectLater(
            backend.generate({'messages': []}).toList(),
            throwsA(
              isA<NetworkModelException>().having(
                (e) => e.toString(),
                'safe error',
                isNot(contains('secret-test-key')),
              ),
            ),
          );
        }
      }
      expect(local.calls, 1);
      expect(notices.single, contains('on-device'));
    },
  );

  test(
    'real local fake OpenAI server lists, checks tools and completes a tools turn',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final seen = <Map<String, dynamic>>[];
      final serving = server.listen((r) async {
        r.response.headers.contentType = ContentType.json;
        expect(r.headers.value('authorization'), null);
        if (r.uri.path.endsWith('/models')) {
          r.response.write('{"data":[{"id":"fake"}]}');
        } else {
          final request =
              jsonDecode(await utf8.decoder.bind(r).join())
                  as Map<String, dynamic>;
          seen.add(request);
          final messages = request['messages'] as List;
          r.response.write(
            jsonEncode({
              'choices': [
                {
                  'message': messages.any((m) => m['role'] == 'tool')
                      ? {'role': 'assistant', 'content': 'Stored source [1].'}
                      : toolMessage(),
                },
              ],
            }),
          );
        }
        await r.response.close();
      });
      try {
        final client = NetworkClient();
        final base = networkBase('http://127.0.0.1:${server.port}/api');
        expect(await client.models(base, null), ['fake']);
        expect(await client.checkTools(base, null, 'fake'), true);
        final result = await client.generate(base, null, 'fake', {
          'messages': [
            {'role': 'tool', 'tool_call_id': 'check-1', 'content': 'source'},
          ],
        }, stream: false).last;
        expect(result.message['content'], 'Stored source [1].');
        expect(seen.length, 2);
      } finally {
        await serving.cancel();
        await server.close(force: true);
      }
    },
  );
}
