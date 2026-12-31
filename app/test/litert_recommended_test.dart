import 'dart:convert';
import 'dart:io';

import 'package:cache/app_state.dart';
import 'package:cache/models/hf_hub.dart';
import 'package:cache/models/model_downloads.dart';
import 'package:cache/models/recommendations.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

class _Wifi implements ConnectionProbe {
  @override
  Future<ConnectionKind> current() async => ConnectionKind.wifi;
  @override
  Stream<ConnectionKind> get changes => const Stream.empty();
}

String _sha(List<int> b) => sha256.convert(b).toString();

final _model = List<int>.generate(50000, (i) => (i * 7) % 251);
final _vocab = List<int>.generate(9000, (i) => (i * 13) % 241);

Map<String, Object?> _lite({Object? vocab = _noVocab, String file = 'm.litertlm', String? url}) => {
  'name': 'LiteRT model',
  'url': url ?? 'https://data.cached.info/models/cache-1.5/$file',
  'file': file,
  'size': 1000,
  'sha256': 'a' * 64,
  'kind': 'tuned_for_cache',
  if (!identical(vocab, _noVocab)) 'vocab': vocab,
};
const Object _noVocab = Object();

Map<String, Object?> _goodVocab() => {'url': 'https://data.cached.info/models/cache-1.5/m.litertlm.vocab', 'size': 2000, 'sha256': 'b' * 64};

String _list(List<Map<String, Object?>> models) => jsonEncode({'format': 2, 'models': models});

void main() {
  group('a .litertlm entry', () {
    test('is taken when LiteRT is built in, with its vocabulary beside the model name', () {
      final r = parseRecommendations(_list([_lite(vocab: _goodVocab())]), liteRt: true)!;
      expect(r, hasLength(1));
      expect(r.single.file, 'm.litertlm');
      final v = r.single.hfFile.vocab!;
      expect(v.fileName, 'm.litertlm.vocab');
      expect(v.size, 2000);
      expect(v.sha256, 'b' * 64);
      expect('${HfHub().downloadUrl(v)}', 'https://data.cached.info/models/cache-1.5/m.litertlm.vocab');
    });

    test('is skipped when LiteRT is not built in; a .gguf next to it is unchanged', () {
      final gguf = {..._lite(file: 'g.gguf')};
      final text = _list([_lite(vocab: _goodVocab()), gguf]);
      expect(parseRecommendations(text, liteRt: false)!.map((m) => m.file), ['g.gguf']);
      expect(parseRecommendations(text, liteRt: true)!.map((m) => m.file), ['m.litertlm', 'g.gguf']);
    });

    test('is skipped when its vocabulary is missing or invalid', () {
      for (final bad in <Object?>[
        _noVocab,
        null,
        'x',
        {'url': 'http://data.cached.info/v', 'size': 10, 'sha256': 'b' * 64},
        {'url': 'https://data.cached.info/v', 'size': 0, 'sha256': 'b' * 64},
        {'url': 'https://data.cached.info/v', 'size': 10},
        {'url': 'https://data.cached.info/v', 'size': 10, 'sha256': 'B' * 64},
        {'url': 'https://data.cached.info/v', 'size': 10, 'sha256': 'b' * 63},
        {'size': 10, 'sha256': 'b' * 64},
      ]) {
        expect(parseRecommendations(_list([_lite(vocab: bad)]), liteRt: true), isEmpty, reason: '$bad');
      }
    });

    test('a vocabulary on a .gguf entry is ignored, even an invalid one', () {
      final r = parseRecommendations(_list([{..._lite(file: 'g.gguf'), 'vocab': 'junk'}, {..._lite(file: 'h.gguf'), 'vocab': _goodVocab()}]), liteRt: true)!;
      expect(r.map((m) => m.file), ['g.gguf', 'h.gguf']);
      expect(r.every((m) => m.vocab == null && m.hfFile.vocab == null), isTrue);
    });

    test('RecommendedModels follows its own liteRt setting', () async {
      final text = _list([_lite(vocab: _goodVocab())]);
      final on = RecommendedModels(builtIn: () async => text, fetch: () async => throw const SocketException('offline'), liteRt: true);
      final off = RecommendedModels(builtIn: () async => text, fetch: () async => throw const SocketException('offline'), liteRt: false);
      await on.load();
      await off.load();
      expect(on.models, hasLength(1));
      expect(off.models, isEmpty);
    });
  });

  group('a download of a .litertlm model with its vocabulary', () {
    late HttpServer server;
    late Directory dir;
    late AppState app;
    late AppSettings settings;
    var vocabStatus = 200;

    Future<void> serve(HttpRequest req) async {
      final r = req.response;
      final List<int>? body = switch (req.uri.path) { '/m.litertlm' => _model, '/m.litertlm.vocab' => _vocab, _ => null };
      if (body == null || (req.uri.path.endsWith('.vocab') && vocabStatus != 200)) {
        r.statusCode = req.uri.path.endsWith('.vocab') ? vocabStatus : 404;
      } else {
        r.headers.set('accept-ranges', 'bytes');
        final range = req.headers.value(HttpHeaders.rangeHeader);
        var from = 0;
        if (range != null) {
          from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
          r.statusCode = 206;
          r.headers.set('content-range', 'bytes $from-${body.length - 1}/${body.length}');
        }
        r.contentLength = body.length - from;
        if (req.method != 'HEAD') r.add(body.sublist(from));
      }
      await r.close();
    }

    setUp(() async {
      vocabStatus = 200;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen(serve);
      dir = Directory.systemTemp.createTempSync('litert-reclist');
      app = AppState(settingsDirOverride: dir, modelsDirOverride: Directory('${dir.path}/models'), liteRtEnabled: true);
      app.modelsDir = Directory('${dir.path}/models')..createSync();
      settings = AppSettings(settingsDirOverride: dir);
      await settings.init();
    });
    tearDown(() async {
      await server.close(force: true);
      dir.deleteSync(recursive: true);
    });

    HfFile file({String? vocabSha}) {
      final base = 'http://127.0.0.1:${server.port}';
      return HfFile(
        repo: '',
        path: 'm.litertlm',
        size: _model.length,
        sha256: _sha(_model),
        url: Uri.parse('$base/m.litertlm'),
        vocab: HfFile(repo: '', path: 'm.litertlm.vocab', size: _vocab.length, sha256: vocabSha ?? _sha(_vocab), url: Uri.parse('$base/m.litertlm.vocab')),
      );
    }

    ModelDownloads downloads() => ModelDownloads(app: app, policy: DataPolicy(settings: settings, probe: _Wifi()));

    List<String> names() => [for (final e in app.modelsDir!.listSync().whereType<File>()) e.path.split(RegExp(r'[\\/]')).last]..sort();

    test('lands the model and its .vocab together, checked, as one task', () async {
      final d = downloads();
      final progress = <int>[];
      d.addListener(() {
        if (d.current != null) progress.add(d.total);
      });
      await d.start(file());
      expect(d.error, isNull);
      expect(names(), ['m.litertlm', 'm.litertlm.vocab']);
      expect(sha256.convert(File('${app.modelsDir!.path}/m.litertlm.vocab').readAsBytesSync()).toString(), _sha(_vocab));
      expect(app.models.map((m) => m.fileName), ['m.litertlm']);
      expect(d.finished?.fileName, 'm.litertlm');
      expect(progress.toSet(), {_model.length + _vocab.length}, reason: 'one progress for both files');
      expect(Directory('${app.modelsDir!.path}/.partial').listSync(), isEmpty);
    });

    test('a vocabulary that fails its checksum fails the task and publishes nothing', () async {
      final d = downloads();
      await d.start(file(vocabSha: 'c' * 64));
      expect(d.error, contains('checksum'));
      expect(names(), isEmpty, reason: 'neither the model nor a sidecar is in the models folder');
      expect(app.models, isEmpty);
      expect(d.finished, isNull);
    });

    test('a vocabulary that cannot be fetched fails the task and publishes nothing', () async {
      vocabStatus = 404;
      final d = downloads();
      await d.start(file());
      expect(d.error, isNotNull);
      expect(names(), isEmpty);
      expect(app.models, isEmpty);
    });

    test('deleting the model deletes its .vocab', () async {
      final d = downloads();
      await d.start(file());
      expect(await app.deleteModel(app.models.single), isTrue);
      expect(names(), isEmpty);
    });
  });
}
