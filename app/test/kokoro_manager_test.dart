import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache/browse/zim_download.dart' show CancelToken, DownloadException;
import 'package:cache/nav/voice/kokoro_manager.dart';
import 'package:cache/nav/voice/voice_catalogue.dart';
import 'package:cache/nav/voice/voice_fetcher.dart';
import 'package:cache/nav/voice/voice_manager.dart' show VoiceStatus;
import 'package:cache_voice/prepare.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'voice_fakes.dart' show FakeEspeakAssets;

String _hex(List<int> b) => sha256.convert(b).toString();

/// A small Kokoro voice for tests: five files, two of them over the 1 MiB the manager downloads as a big file.
class _Pack {
  _Pack() {
    bytes = {
      'model.onnx': Uint8List.fromList([for (var i = 0; i < (1 << 20) + 500; i++) (i * 31 + 7) & 0xFF]),
      'voices.bin': Uint8List.fromList([for (var i = 0; i < (1 << 20) + 9; i++) (i * 17 + 3) & 0xFF]),
      'tokens.txt': Uint8List.fromList(utf8.encode('; 1\n')),
      'lexicon-us-en.txt': Uint8List.fromList(utf8.encode('turn t ɜ ɹ n\n')),
      'LICENSE': Uint8List.fromList(utf8.encode('Apache')),
    };
    VoiceFile f(String name) => VoiceFile(name: name, url: 'https://voices.example/$name', size: bytes[name]!.length, sha256: _hex(bytes[name]!));
    entry = KokoroEntry(
      id: 'kokoro-test',
      name: 'Kokoro',
      version: 1,
      model: f('model.onnx'),
      voices: f('voices.bin'),
      tokens: f('tokens.txt'),
      lexicon: f('lexicon-us-en.txt'),
      licenceFile: f('LICENSE'),
      licence: 'Apache-2.0',
      credit: 'test',
      speakerId: 3,
      sampleRate: 24000,
      extraLexiconAsset: 'unused',
    );
  }

  late final Map<String, Uint8List> bytes;
  late final KokoroEntry entry;
}

class _Net implements VoiceFetcher {
  _Net(this.pack);
  final _Pack pack;
  final List<String> calls = [];

  /// Serve these bytes for the next big file of this name instead of the real ones.
  final Map<String, List<int>> wrong = {};
  int? dropBigAfter;

  @override
  Future<List<int>> small(Uri url, {required int maxBytes}) async {
    calls.add('small ${url.pathSegments.last}');
    return wrong.remove(url.pathSegments.last) ?? pack.bytes[url.pathSegments.last] ?? utf8.encode('x');
  }

  @override
  Future<void> big({required Uri url, required File part, required String sha256, void Function(int done, int total)? onProgress, CancelToken? cancel}) async {
    final name = url.pathSegments.last;
    calls.add('big $name');
    final body = wrong.remove(name) ?? pack.bytes[name]!;
    final have = part.existsSync() ? part.lengthSync() : 0;
    final end = dropBigAfter == null ? body.length : dropBigAfter!.clamp(0, body.length);
    final raf = part.openSync(mode: FileMode.append);
    try {
      raf.writeFromSync(body.sublist(have, end > have ? end : have));
    } finally {
      raf.closeSync();
    }
    onProgress?.call(part.lengthSync(), body.length);
    if (dropBigAfter != null && end < body.length) {
      dropBigAfter = null;
      throw const DownloadException('The connection failed.', code: 'network');
    }
    if (_hex(part.readAsBytesSync()) != sha256) {
      part.deleteSync();
      throw const DownloadException('mismatch', code: 'checksum');
    }
  }
}

void main() {
  late Directory support;
  late _Pack pack;
  late _Net net;
  late String extra;
  late bool blocked;
  late int freeBytes;
  late List<String> logs;

  setUp(() {
    support = Directory.systemTemp.createTempSync('kokoro_manager_');
    pack = _Pack();
    net = _Net(pack);
    extra = 'arrived ə ɹ ˈ I v d\n';
    blocked = false;
    freeBytes = 1 << 40;
    logs = [];
  });
  tearDown(() => support.deleteSync(recursive: true));

  KokoroVoiceManager make() => KokoroVoiceManager(
        supportDir: () async => support,
        fetcher: net,
        downloadsBlocked: () async => blocked,
        entry: pack.entry,
        espeak: EspeakDataInstaller(assets: FakeEspeakAssets()),
        freeSpace: (_) => freeBytes,
        extraLexicon: () async => extra,
        log: logs.add,
      );

  test('downloads the pinned files as they are, writes the lexicon additions, and is ready with every path the engine needs', () async {
    final m = make();
    expect(m.status, VoiceStatus.unknown);
    await m.refresh();
    expect(m.status, VoiceStatus.absent);
    expect(await m.ensure(), isTrue);
    expect(m.status, VoiceStatus.ready);
    final v = m.prepared!;
    final dir = '${support.path}/voices/kokoro-test';
    expect(v.modelPath, '$dir/model.onnx');
    expect(v.tokensPath, '$dir/tokens.txt');
    expect(v.kokoro!.voicesPath, '$dir/voices.bin');
    expect(v.kokoro!.lexiconPaths, ['$dir/lexicon-us-en.txt', '$dir/extra-lexicon.txt']);
    expect(v.kokoro!.speakerId, 3);
    expect(File('$dir/extra-lexicon.txt').readAsStringSync(), extra);
    expect(File('$dir/model.onnx').readAsBytesSync(), pack.bytes['model.onnx']);
    expect(File('$dir/model.onnx.part').existsSync(), isFalse);
    expect(net.calls, containsAll(['big model.onnx', 'big voices.bin', 'small tokens.txt', 'small LICENSE']));
    expect(v.espeakDataDir, isNotEmpty);
    final log = logs.join('\n');
    expect(log, contains('download started, 5 of 5 files'));
    expect(log, contains('download 25%'));
    expect(log, contains('download 75%'));
    expect(log, contains('file 1 of 5: size and SHA-256 checked, ok'));
    expect(log, contains('file 5 of 5: size and SHA-256 checked, ok'));
    expect(log, contains('download complete, every file matches'));
    expect(log, isNot(contains('https://')), reason: 'no URL in the log');
  });

  test('a finished voice is found on disk at the next start with nothing downloaded', () async {
    await make().ensure();
    net.calls.clear();
    final again = make();
    await again.refresh();
    expect(again.status, VoiceStatus.ready);
    expect(net.calls.where((c) => c.startsWith('big') || c.contains('tokens')), isEmpty);
  });

  test('new lexicon additions in an app update are written without downloading anything', () async {
    await make().ensure();
    net.calls.clear();
    extra = 'arrived ə ɹ ˈ I v d\nminutes m ˈ ɪ n ɪ t s\n';
    final again = make();
    await again.refresh();
    expect(again.status, VoiceStatus.ready);
    expect(File('${support.path}/voices/kokoro-test/extra-lexicon.txt').readAsStringSync(), extra);
    expect(net.calls.where((c) => c.startsWith('big')), isEmpty);
  });

  test('a file with the wrong hash is deleted and never used; the voice is not ready and a later try is set', () async {
    net.wrong['tokens.txt'] = utf8.encode('; 9\n');
    final m = make();
    expect(await m.ensure(), isFalse);
    expect(m.status, VoiceStatus.failed);
    expect(m.prepared, isNull);
    expect(File('${support.path}/voices/kokoro-test/tokens.txt').existsSync(), isFalse);
    expect(m.retryIn, isNotNull);
    expect(logs.join('\n'), contains('did not match its pinned size and SHA-256'));
    expect(logs.join('\n'), contains('size or SHA-256 check FAILED'));
  });

  test('a big file with the wrong hash is deleted by the downloader and the voice is not ready', () async {
    net.wrong['model.onnx'] = Uint8List.fromList([for (var i = 0; i < (1 << 20) + 500; i++) 7]);
    final m = make();
    expect(await m.ensure(), isFalse);
    expect(m.status, VoiceStatus.failed);
    expect(File('${support.path}/voices/kokoro-test/model.onnx').existsSync(), isFalse);
    expect(m.prepared, isNull);
  });

  test('a download that stopped is continued where it was, and the files already finished are not fetched again', () async {
    net.dropBigAfter = 400000;
    final m = make();
    expect(await m.ensure(), isFalse);
    expect(m.status, VoiceStatus.failed);
    final part = File('${support.path}/voices/kokoro-test/model.onnx.part');
    expect(part.existsSync(), isTrue);
    expect(part.lengthSync(), 400000);
    final retry = make();
    expect(await retry.retry(), isTrue);
    expect(retry.status, VoiceStatus.ready);
  });

  test('the data policy blocks the download: nothing is fetched and the voice waits for Wi-Fi', () async {
    blocked = true;
    final m = make();
    expect(await m.ensure(), isFalse);
    expect(m.status, VoiceStatus.waitingForWifi);
    expect(net.calls, isEmpty);
  });

  test('not enough room: nothing is fetched', () async {
    freeBytes = 1000;
    final m = make();
    expect(await m.ensure(), isFalse);
    expect(m.status, VoiceStatus.noSpace);
    expect(net.calls, isEmpty);
  });

  test('a voice of another catalogue version is fetched again', () async {
    await make().ensure();
    final changed = KokoroVoiceManager(
      supportDir: () async => support,
      fetcher: net,
      downloadsBlocked: () async => false,
      entry: KokoroEntry(
        id: pack.entry.id, name: 'K', version: 2, model: pack.entry.model, voices: pack.entry.voices, tokens: pack.entry.tokens,
        lexicon: pack.entry.lexicon, licenceFile: pack.entry.licenceFile, licence: 'x', credit: 'x', speakerId: 3, sampleRate: 24000, extraLexiconAsset: 'x',
      ),
      espeak: EspeakDataInstaller(assets: FakeEspeakAssets()),
      freeSpace: (_) => 1 << 40,
      extraLexicon: () async => extra,
    );
    await changed.refresh();
    expect(changed.status, VoiceStatus.absent);
  });
}
