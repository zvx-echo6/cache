// Flutter-free protocol shared with the Linux helper. Never include response
// bodies, request headers, addresses or transport exceptions in errors/logs.
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

class NetworkModelException implements Exception {
  const NetworkModelException(this.message, {this.unreachable = false});
  final String message;
  final bool unreachable;
  @override
  String toString() => message;
}

Uri networkBase(String address) {
  final text = address.trim();
  final explicitScheme = text.contains('://');
  var u = Uri.tryParse(explicitScheme ? text : 'https://$text');
  if (u == null ||
      !{'http', 'https'}.contains(u.scheme) ||
      u.host.isEmpty ||
      u.userInfo.isNotEmpty ||
      u.hasQuery ||
      u.hasFragment) {
    throw const NetworkModelException(
      'Enter an HTTP or HTTPS server address, without a key or query in it.',
    );
  }
  final local = _localHost(u.host);
  if (!explicitScheme && local) u = u.replace(scheme: 'http');
  if (u.scheme == 'http' && !local) {
    throw const NetworkModelException(
      'Use HTTPS for public model servers. Plain HTTP is only allowed for local addresses.',
    );
  }
  var path = u.path.replaceFirst(RegExp(r'/+$'), '');
  // A bare host follows the standard /v1 API. Preserve explicitly supplied
  // paths, including Open WebUI's /api and provider-specific base paths.
  if (path.isEmpty) path = '/v1';
  return u.replace(path: '$path/');
}

// Classify the address as typed; never trust DNS resolution to downgrade HTTPS.
// Shared by native clients and the helper, without dart:io so it works on web.
bool _localHost(String host) {
  var h = host.toLowerCase();
  if (h.startsWith('[') && h.endsWith(']')) h = h.substring(1, h.length - 1);
  if (h.endsWith('.')) h = h.substring(0, h.length - 1);
  if (h == 'localhost' || (h.endsWith('.local') && h.length > 6)) return true;
  if (h.contains(':')) {
    try {
      // URI parsing has already validated any zone ID. It selects an interface,
      // not an address range, and must not change the public/local decision.
      final b = Uri.parseIPv6Address(h.split('%').first);
      if (b.take(15).every((v) => v == 0) && b[15] == 1) return true;
      if ((b[0] & 0xfe) == 0xfc) return true; // fc00::/7 (ULA).
      if (b[0] == 0xfe && (b[1] & 0xc0) == 0x80) return true; // fe80::/10.
      // IPv4-mapped IPv6 must satisfy the same IPv4 policy, including public IPs.
      return b.take(10).every((v) => v == 0) &&
          b[10] == 0xff &&
          b[11] == 0xff &&
          _localV4(b.sublist(12));
    } on FormatException {
      return false;
    }
  }
  try {
    return _localV4(Uri.parseIPv4Address(h));
  } on FormatException {
    return false;
  }
}

bool _localV4(List<int> b) =>
    b[0] == 127 ||
    b[0] == 10 ||
    (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
    (b[0] == 192 && b[1] == 168) ||
    (b[0] == 100 && b[1] >= 64 && b[1] <= 127) ||
    (b[0] == 169 && b[1] == 254);

const networkTestTool = {
  'type': 'function',
  'function': {
    'name': 'cache_tool_check',
    'description': 'Check that this model can use Cache tools.',
    'parameters': {
      'type': 'object',
      'properties': {
        'value': {
          'type': 'string',
          'enum': ['cache'],
        },
      },
      'required': ['value'],
      'additionalProperties': false,
    },
  },
};

class NetworkReply {
  const NetworkReply(
    this.message, {
    this.done = false,
    this.promptTokens = 0,
    this.generatedTokens = 0,
  });
  final Map<String, dynamic> message;
  final bool done;
  final int promptTokens;
  final int generatedTokens;
}

class NetworkClient {
  NetworkClient({
    http.Client Function()? client,
    this.timeout = const Duration(seconds: 60),
  }) : _client = client ?? http.Client.new;
  final http.Client Function() _client;
  final Duration timeout;
  http.Client? _running;
  bool _stopped = false;

  Map<String, String> _headers(String? key) => {
    'Content-Type': 'application/json',
    if (key != null && key.isNotEmpty) 'Authorization': 'Bearer $key',
  };

  Future<List<String>> models(Uri base, String? key) async {
    base = networkBase(base.toString());
    final c = _client();
    try {
      final request = http.Request('GET', base.resolve('models'))
        ..followRedirects = false
        ..headers.addAll(_headers(key));
      final response = await c.send(request).timeout(timeout);
      final r = await http.Response.fromStream(response).timeout(timeout);
      _status(r.statusCode);
      final j = jsonDecode(r.body) as Map;
      final data = j['data'] as List;
      return {
        for (final m in data)
          if (m is Map && m['id'] is String && (m['id'] as String).isNotEmpty)
            m['id'] as String,
      }.toList()..sort();
    } on NetworkModelException {
      rethrow;
    } on FormatException {
      throw const NetworkModelException(
        'The server returned an invalid model list.',
      );
    } on TypeError {
      throw const NetworkModelException(
        'The server returned an invalid model list.',
      );
    } catch (_) {
      throw const NetworkModelException(
        'The model server could not be reached.',
        unreachable: true,
      );
    } finally {
      c.close();
    }
  }

  static void _status(int status) {
    if (status >= 200 && status < 300) return;
    throw NetworkModelException(
      status == 401 || status == 403
          ? 'The model server refused the API key.'
          : 'The model server answered HTTP $status.',
    );
  }

  Future<bool> checkTools(Uri base, String? key, String model) async {
    final replies = await generate(base, key, model, const {
      'messages': [
        {
          'role': 'user',
          'content':
              'Call cache_tool_check with value cache. Do not answer in text.',
        },
      ],
      'tools': [networkTestTool],
      'tool_choice': 'required',
    }, stream: false).toList();
    final calls = replies.last.message['tool_calls'];
    if (calls is! List || calls.length != 1) return false;
    final c = calls.single;
    if (c is! Map ||
        c['type'] != 'function' ||
        c['id'] is! String ||
        (c['id'] as String).isEmpty) {
      return false;
    }
    final f = c['function'];
    if (f is! Map ||
        f['name'] != 'cache_tool_check' ||
        f['arguments'] is! String) {
      return false;
    }
    try {
      final a = jsonDecode(f['arguments'] as String);
      return a is Map && a.length == 1 && a['value'] == 'cache';
    } catch (_) {
      return false;
    }
  }

  void stop() {
    _stopped = true;
    _running?.close();
  }

  Stream<NetworkReply> generate(
    Uri base,
    String? key,
    String model,
    Map<String, dynamic> request, {
    bool stream = true,
  }) async* {
    // Validate again at the request boundary, including previously saved URLs.
    // Reject before constructing a client or attaching any credentials.
    base = networkBase(base.toString());
    final c = _client();
    _running = c;
    _stopped = false;
    final message = <String, dynamic>{'role': 'assistant', 'content': ''};
    final calls = <int, Map<String, dynamic>>{};
    int prompt = 0, generated = 0;
    Map<String, dynamic> snapshot() =>
        jsonDecode(
              jsonEncode({
                ...message,
                if (calls.isNotEmpty)
                  'tool_calls': [
                    for (final i in calls.keys.toList()..sort()) calls[i],
                  ],
              }),
            )
            as Map<String, dynamic>;
    try {
      // Keep the cross-server request minimal. Token-limit and sampling options
      // vary between implementations/models; server defaults apply. Eligibility
      // must depend on a tool call, not an unrelated generation option.
      // No provider-side knowledge, RAG or local llama.cpp extensions are sent.
      final body = <String, dynamic>{
        'model': model,
        'stream': stream,
        for (final k in ['messages', 'tools', 'tool_choice'])
          if (request.containsKey(k)) k: request[k],
      };
      final r = http.Request('POST', base.resolve('chat/completions'))
        ..followRedirects = false
        ..headers.addAll(_headers(key))
        ..body = jsonEncode(body);
      final response = await c.send(r).timeout(timeout);
      _status(response.statusCode);
      final s = response.stream.timeout(timeout);
      if (!stream ||
          !(response.headers['content-type'] ?? '').contains(
            'text/event-stream',
          )) {
        final j = jsonDecode(await utf8.decoder.bind(s).join()) as Map;
        final choice = (j['choices'] as List).first as Map;
        final m = (choice['message'] as Map).cast<String, dynamic>();
        yield NetworkReply(
          m,
          done: true,
          promptTokens: (j['usage']?['prompt_tokens'] as num?)?.toInt() ?? 0,
          generatedTokens:
              (j['usage']?['completion_tokens'] as num?)?.toInt() ?? 0,
        );
        return;
      }
      var finished = false;
      final event = <String>[];
      await for (final line
          in s.transform(utf8.decoder).transform(const LineSplitter())) {
        if (_stopped) break;
        if (line.startsWith('data:')) {
          event.add(line.substring(5).trimLeft());
          continue;
        }
        if (line.isNotEmpty || event.isEmpty) continue;
        final data = event.join('\n');
        event.clear();
        if (data == '[DONE]') {
          finished = true;
          break;
        }
        final j = jsonDecode(data) as Map;
        final usage = j['usage'];
        if (usage is Map) {
          prompt = (usage['prompt_tokens'] as num?)?.toInt() ?? prompt;
          generated =
              (usage['completion_tokens'] as num?)?.toInt() ?? generated;
        }
        final choices = j['choices'] as List? ?? const [];
        if (choices.isEmpty) continue;
        final choice = choices.first as Map;
        final delta = choice['delta'] as Map? ?? const {};
        for (final k in ['content', 'reasoning_content']) {
          if (delta[k] is String) message[k] = '${message[k] ?? ''}${delta[k]}';
        }
        for (final t in delta['tool_calls'] as List? ?? const []) {
          final i = (t['index'] as num).toInt();
          final call = calls.putIfAbsent(
            i,
            () => {
              'id': '',
              'type': 'function',
              'function': <String, dynamic>{'name': '', 'arguments': ''},
            },
          );
          if (t['id'] is String) call['id'] = '${call['id']}${t['id']}';
          final f = t['function'];
          if (f is Map) {
            for (final k in ['name', 'arguments']) {
              if (f[k] is String) {
                call['function'][k] = '${call['function'][k]}${f[k]}';
              }
            }
          }
        }
        if (choice['finish_reason'] != null) finished = true;
        yield NetworkReply(snapshot());
      }
      if (!finished && !_stopped) {
        throw const NetworkModelException(
          'The model server ended its reply early.',
        );
      }
      yield NetworkReply(
        snapshot(),
        done: true,
        promptTokens: prompt,
        generatedTokens: generated,
      );
    } on NetworkModelException {
      rethrow;
    } on FormatException {
      throw const NetworkModelException(
        'The model server sent an invalid reply.',
      );
    } on TypeError {
      throw const NetworkModelException(
        'The model server sent an invalid reply.',
      );
    } catch (_) {
      if (_stopped) {
        yield NetworkReply(snapshot(), done: true);
      } else {
        throw const NetworkModelException(
          'The model server could not be reached.',
          unreachable: true,
        );
      }
    } finally {
      if (identical(_running, c)) _running = null;
      c.close();
    }
  }
}
