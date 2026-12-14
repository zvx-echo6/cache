import 'dart:async';
import 'dart:convert';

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
          Uri.parse(model['address'] as String),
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
  static String _key(String address) =>
      'network.key.${base64Url.encode(utf8.encode(address))}';

  Map<String, dynamic> _read() {
    final text = keys.get(_config);
    return text == null
        ? {'models': <dynamic>[], 'selected': null}
        : (jsonDecode(text) as Map).cast<String, dynamic>();
  }

  void _save(Map<String, dynamic> config) =>
      keys.set(_config, jsonEncode(config));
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
                  Uri.parse(model['address'] as String),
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
