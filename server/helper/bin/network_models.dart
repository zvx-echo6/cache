import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;

import '../../../app/lib/models/network_protocol.dart';
import '../../../app/lib/settings/key_names.dart';
import '../../../packages/cache_search/lib/src/errors.dart';
import 'keystore.dart';
import 'line_protocol.dart';

/// Authenticated /api/core network.* ops. The helper makes upstream requests,
/// so keys never reach browser responses, AppFs, settings sync or exports.
class NetworkOps implements OpHandler {
  NetworkOps(this.keys, {NetworkClient Function()? client})
    : client = client ?? NetworkClient.new;
  final KeyStore keys;
  final NetworkClient Function() client;
  final Map<String, _Generation> _runs = {};
  int _next = 0;

  void close() {
    for (final r in _runs.values) {
      r.stop();
    }
    _runs.clear();
  }

  void _generate(_Generation run, Map model, Map<String, dynamic> request) {
    run.subscription = run.client
        .generate(
          networkBase(model['address'] as String),
          keys.get(_secretName(model['address'] as String)),
          model['id'] as String,
          request,
        )
        .listen(
          (r) {
            run.reply = {
              'message': r.message,
              'done': r.done,
              'promptTokens': r.promptTokens,
              'generatedTokens': r.generatedTokens,
            };
          },
          onError: (Object error) {
            run.reply = error is NetworkModelException
                ? {
                    'done': true,
                    'error': error.message,
                    'unreachable': error.unreachable,
                  }
                : {
                    'done': true,
                    'error': 'The model server sent an invalid reply.',
                  };
          },
        );
  }

  static const _config = 'network.config';
  static const _chunkPrefix = 'network.config.chunk.';
  static final _chunkName = RegExp(
    r'^network\.config\.chunk\.[0-9a-f]{64}\.[0-9]+$',
  );
  static String _key(String address) =>
      'network.key.${base64Url.encode(utf8.encode(address))}';

  Map<String, dynamic> _read() {
    final text = keys.get(_config);
    if (text == null) return {'models': <dynamic>[], 'selected': null};
    try {
      final stored = jsonDecode(text) as Map;
      final chunks = stored['chunks'];
      if (chunks is! List) return stored.cast<String, dynamic>();
      final data = StringBuffer();
      for (final name in chunks) {
        // A descriptor may only read its own metadata, never another secret.
        if (name is! String || !_chunkName.hasMatch(name)) {
          throw const FormatException();
        }
        final value = keys.get(name);
        if (value == null) throw const FormatException();
        data.write(value);
      }
      return (jsonDecode(data.toString()) as Map).cast<String, dynamic>();
    } catch (_) {
      throw const CacheSearchException(
        'io_error',
        'Network model settings could not be read.',
      );
    }
  }

  void _save(Map<String, dynamic> config) {
    final text = jsonEncode(config);
    final needed = <String>{};
    const size = 32 * 1024;
    if (text.length <= size) {
      keys.set(_config, text);
    } else {
      final hash = crypto.sha256.convert(utf8.encode(text));
      for (
        var start = 0, index = 0;
        start < text.length;
        start += size, index++
      ) {
        final name = '$_chunkPrefix$hash.$index';
        needed.add(name);
        final end = start + size < text.length ? start + size : text.length;
        keys.set(name, text.substring(start, end));
      }
      // Commit the descriptor last. A failed write leaves the previous catalog
      // readable; a later successful save also removes unreferenced chunks.
      keys.set(_config, jsonEncode({'chunks': needed.toList()}));
    }
    for (final name in keys.names().where(
      (name) => name.startsWith(_chunkPrefix) && !needed.contains(name),
    )) {
      keys.delete(name);
    }
  }

  static String _identity(Map m) => jsonEncode([m['address'], m['id']]);

  @override
  bool handles(String op) => op.startsWith('network.');

  @override
  Future<Object?> handle(String op, Map<String, dynamic> a) async {
    try {
      final config = _read();
      final models = (config['models'] as List).cast<Map>();
      switch (op) {
        case 'network.poll':
          final id = a['id'];
          final r = _runs[id];
          if (r == null) {
            throw const CacheSearchException(
              'not_found',
              'That model generation has ended.',
            );
          }
          final reply = r.reply;
          if (reply['done'] == true) {
            r.expiry?.cancel();
            _runs.remove(id);
          }
          return reply;
        case 'network.stop':
          final run = _runs.remove(a['id']);
          run?.stop();
          return null;
        case 'network.list':
          return config;
        case 'network.connect':
          if (a['address'] is! String ||
              (a['key'] != null && a['key'] is! String)) {
            throw const CacheSearchException(
              'bad_args',
              'An address and optional API key are required.',
            );
          }
          final base = networkBase(a['address'] as String);
          final key = a['key'] as String?;
          final c = client();
          final found = <Map<String, dynamic>>[];
          for (final id in await c.models(base, key)) {
            var supported = false;
            try {
              supported = await c.checkTools(base, key, id);
            } on NetworkModelException catch (e) {
              if (e.unreachable) rethrow;
            }
            found.add({
              'address': base.toString(),
              'id': id,
              'supportsTools': supported,
            });
          }
          if (found.isEmpty) {
            throw const NetworkModelException('The server has no models.');
          }
          // One fixed-length key name, independent of address length. The
          // configuration keeps the address; the credential has no export path.
          final name = _secretName(base.toString());
          if (key == null || key.isEmpty) {
            keys.delete(name);
          } else {
            keys.set(name, key);
          }
          final updated = [
            ...models.where((m) => m['address'] != base.toString()),
            ...found,
          ];
          config['models'] = updated;
          if (!updated.any(
            (m) =>
                _identity(m) == config['selected'] &&
                m['supportsTools'] == true,
          )) {
            config['selected'] = null;
          }
          _save(config);
          return config;
        case 'network.select':
          final selected = a['selected'];
          if (selected != null &&
              !models.any(
                (m) => _identity(m) == selected && m['supportsTools'] == true,
              )) {
            throw const CacheSearchException(
              'unsupported_model',
              'Choose a model that passed the tool check.',
            );
          }
          config['selected'] = selected;
          _save(config);
          return null;
        case 'network.remove':
          final address = a['address'];
          if (address is! String) {
            throw const CacheSearchException(
              'bad_args',
              'An address is required.',
            );
          }
          keys.delete(_secretName(address));
          config['models'] = models
              .where((m) => m['address'] != address)
              .toList();
          if (!((config['models'] as List).cast<Map>()).any(
            (m) => _identity(m) == config['selected'],
          )) {
            config['selected'] = null;
          }
          _save(config);
          return null;
        case 'network.start':
        case 'network.generate':
          final model = models
              .where(
                (m) =>
                    _identity(m) == a['selected'] && m['supportsTools'] == true,
              )
              .firstOrNull;
          if (model == null) {
            throw const CacheSearchException(
              'unsupported_model',
              'Choose a model that passed the tool check.',
            );
          }
          // Revalidate saved settings before starting a job or reading its key.
          networkBase(model['address'] as String);
          if (a['request'] is! Map) {
            throw const CacheSearchException(
              'bad_args',
              'A chat request is required.',
            );
          }
          if (op == 'network.start') {
            if (_runs.length >= 16) {
              throw const CacheSearchException(
                'busy',
                'Too many network model requests are running.',
              );
            }
            final id = '${++_next}';
            final run = _Generation(client());
            _runs[id] = run;
            run.expiry = Timer(const Duration(minutes: 5), () {
              _runs.remove(id);
              run.stop();
            });
            _generate(
              run,
              model,
              (a['request'] as Map).cast<String, dynamic>(),
            );
            return {'id': id};
          }
          try {
            final r = await client()
                .generate(
                  networkBase(model['address'] as String),
                  keys.get(_secretName(model['address'] as String)),
                  model['id'] as String,
                  (a['request'] as Map).cast<String, dynamic>(),
                  stream: false,
                )
                .last;
            return {
              'message': r.message,
              'promptTokens': r.promptTokens,
              'generatedTokens': r.generatedTokens,
            };
          } on NetworkModelException catch (e) {
            if (e.unreachable) return {'unreachable': true};
            rethrow;
          }
        default:
          throw const CacheSearchException(
            'bad_op',
            'Unknown network model operation.',
          );
      }
    } on NetworkModelException catch (e) {
      throw CacheSearchException(
        e.unreachable ? 'network_unreachable' : 'network_model',
        e.message,
      );
    }
  }

  // The existing reversible keystore name codec also bounds long names. Keep
  // this identical to native storage's logical credential naming.
  String _secretName(String address) => encodeKeyName(_key(address));
}

class _Generation {
  _Generation(this.client);
  final NetworkClient client;
  Timer? expiry;
  StreamSubscription<NetworkReply>? subscription;
  Map<String, dynamic> reply = {'done': false};
  void stop() {
    client.stop();
    unawaited(subscription?.cancel());
    expiry?.cancel();
  }
}
