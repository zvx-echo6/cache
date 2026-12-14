import 'dart:async';
import 'dart:convert';

import 'package:cache_llama/cache_llama.dart';
import 'package:cache_search/cache_search.dart'
    show CoreTransport, HttpTransport;
import 'package:flutter/foundation.dart';

import '../chat/model_backend.dart';
import '../settings/token_store_open.dart';
import '../video/token_store.dart';
import 'network_protocol.dart';

class NetworkModel {
  const NetworkModel({
    required this.address,
    required this.id,
    required this.supportsTools,
  });
  final String address;
  final String id;
  final bool supportsTools;
  String get key => jsonEncode([address, id]);
  Map<String, dynamic> toJson() => {
    'address': address,
    'id': id,
    'supportsTools': supportsTools,
  };
  static NetworkModel fromJson(Map j) => NetworkModel(
    address: j['address'] as String,
    id: j['id'] as String,
    supportsTools: j['supportsTools'] == true,
  );
}

/// Native configuration lives beside secrets in platform secure storage, never
/// settings files, sync or exports. Browser configuration stays on the helper.
class NetworkModels extends ChangeNotifier {
  NetworkModels({
    TokenStore? tokens,
    CoreTransport? server,
    NetworkClient Function()? client,
  }) : _tokens = tokens ?? platformTokenStore(),
       _server = server ?? (kIsWeb ? HttpTransport() : null),
       client = client ?? NetworkClient.new;
  final TokenStore _tokens;
  final CoreTransport? _server;
  final NetworkClient Function() client;
  List<NetworkModel> models = [];
  NetworkModel? selected;
  String? notice;
  static const configKey = 'network.config';
  static String secretKey(String address) =>
      'network.key.${base64Url.encode(utf8.encode(address))}';

  Future<void> load() async {
    final Object? j;
    if (_server != null) {
      j = await _server.call('network.list', {});
    } else {
      final text = await _tokens.read(configKey);
      j = text == null ? null : jsonDecode(text);
    }
    if (j is Map) {
      models = [
        for (final m in j['models'] as List? ?? const [])
          NetworkModel.fromJson(m as Map),
      ];
      final chosen = j['selected'];
      selected = models
          .where((m) => m.key == chosen && m.supportsTools)
          .firstOrNull;
      notifyListeners();
    }
  }

  Future<void> connect(String address, String key) async {
    final base = networkBase(address);
    if (_server != null) {
      await _server.call('network.connect', {
        'address': base.toString(),
        'key': key,
      });
      await load();
      return;
    }
    final c = client();
    final ids = await c.models(base, key);
    final found = <NetworkModel>[];
    for (final id in ids) {
      var supports = false;
      try {
        supports = await c.checkTools(base, key, id);
      } on NetworkModelException catch (e) {
        if (e.unreachable) rethrow;
        // A model that rejects tools is ineligible; never silently substitute it.
      }
      found.add(
        NetworkModel(address: base.toString(), id: id, supportsTools: supports),
      );
    }
    if (found.isEmpty) {
      throw const NetworkModelException('The server has no models.');
    }
    if (key.isEmpty) {
      await _tokens.delete(secretKey(base.toString()));
    } else {
      await _tokens.write(secretKey(base.toString()), key);
    }
    models = [...models.where((m) => m.address != base.toString()), ...found];
    if (!models.any((m) => m.key == selected?.key && m.supportsTools)) {
      selected = null;
    }
    await _save();
    notifyListeners();
  }

  Future<void> choose(NetworkModel? model) async {
    if (model != null &&
        (!model.supportsTools ||
            !models.any((m) => m.key == model.key && m.supportsTools))) {
      return;
    }
    if (_server != null) {
      await _server.call('network.select', {'selected': model?.key});
    }
    selected = model;
    notice = null;
    await _save();
    notifyListeners();
  }

  Future<void> remove(String address) async {
    if (_server != null) {
      await _server.call('network.remove', {'address': address});
      await load();
      return;
    }
    await _tokens.delete(secretKey(address));
    models = models.where((m) => m.address != address).toList();
    if (selected?.address == address) selected = null;
    await _save();
    notifyListeners();
  }

  Future<void> _save() async {
    if (_server == null) {
      await _tokens.write(
        configKey,
        jsonEncode({
          'models': [for (final m in models) m.toJson()],
          'selected': selected?.key,
        }),
      );
    }
  }

  void say(String text) {
    notice = text;
    notifyListeners();
  }

  ModelBackend backend(
    NetworkModel model, {
    required Future<ModelBackend?> Function() fallback,
  }) => NetworkModelBackend(
    model: model,
    client: client(),
    readKey: () => _tokens.read(secretKey(model.address)),
    server: _server,
    fallback: fallback,
    say: say,
    onBeginTurn: () {
      if (notice != null) {
        notice = null;
        notifyListeners();
      }
    },
  );
}

class NetworkModelBackend implements ModelBackend, TurnModelBackend {
  NetworkModelBackend({
    required this.model,
    required this.client,
    required this.readKey,
    required this.fallback,
    required this.say,
    this.server,
    this.onBeginTurn,
  });
  final NetworkModel model;
  final NetworkClient client;
  final Future<String?> Function() readKey;
  final Future<ModelBackend?> Function() fallback;
  final void Function(String) say;
  final CoreTransport? server;
  final void Function()? onBeginTurn;
  ModelBackend? _local;
  bool _stopped = false;
  String? _serverRun;

  @override
  void beginTurn() {
    _local = null;
    onBeginTurn?.call();
  }

  Future<void> _stopServer(String id) async {
    try {
      await server?.call('network.stop', {'id': id});
    } catch (_) {}
  }

  @override
  Stream<PartialMessage> generate(Map<String, dynamic> request) async* {
    if (!model.supportsTools) {
      throw const NetworkModelException(
        'This model does not support Cache tools.',
      );
    }
    _stopped = false;
    final chosenLocal = _local;
    if (chosenLocal != null) {
      yield* chosenLocal.generate(request);
      return;
    }
    try {
      if (server != null) {
        final started =
            await server!.call('network.start', {
                  'selected': model.key,
                  'request': request,
                })
                as Map;
        final id = _serverRun = started['id'] as String;
        try {
          while (!_stopped) {
            final r = await server!.call('network.poll', {'id': id}) as Map;
            if (_stopped) return;
            if (r['error'] != null) {
              throw NetworkModelException(
                r['error'] as String,
                unreachable: r['unreachable'] == true,
              );
            }
            if (r['message'] is Map) {
              yield PartialMessage.fromJson(
                (r['message'] as Map).cast<String, dynamic>(),
                isFinal: r['done'] == true,
                promptTokens: (r['promptTokens'] as num?)?.toInt() ?? 0,
                generatedTokens: (r['generatedTokens'] as num?)?.toInt() ?? 0,
              );
            }
            if (r['done'] == true) return;
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        } finally {
          _serverRun = null;
          await _stopServer(id);
        }
      } else {
        final key = await readKey();
        if (_stopped) return;
        await for (final r in client.generate(
          Uri.parse(model.address),
          key,
          model.id,
          request,
        )) {
          yield PartialMessage.fromJson(
            r.message,
            isFinal: r.done,
            promptTokens: r.promptTokens,
            generatedTokens: r.generatedTokens,
          );
        }
      }
    } on NetworkModelException catch (e) {
      if (_stopped) return;
      if (!e.unreachable) rethrow;
      final local = await fallback();
      if (_stopped) return;
      if (local == null) {
        say(
          'The network model is unreachable. Install an on-device model to use Ask offline.',
        );
        rethrow;
      }
      _local = local;
      say(
        'The network model is unreachable. Using the on-device model for this answer.',
      );
      yield* local.generate(request);
    }
  }

  @override
  void stop() {
    _stopped = true;
    final id = _serverRun;
    if (id != null) unawaited(_stopServer(id));
    client.stop();
    _local?.stop();
  }
}
