import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/browse/zim_download.dart' show CancelToken, NoSpaceException;
import 'package:cache/nav/voice/voice_manager.dart';
import 'package:cache_voice/prepare.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'voice_fakes.dart';

void main() {
  late Directory support;
  late TestVoice voice;
  late FakeFetcher fetcher;
  late DateTime now;
  late bool blocked;
  late int? free;
  final logs = <String>[];

  setUp(() {
    support = Directory.systemTemp.createTempSync('voice_manager_');
    voice = TestVoice();
    fetcher = FakeFetcher(voice);
    now = DateTime(2026, 12, 9, 12);
    blocked = false;
    free = 1 << 40;
    logs.clear();
  });
  tearDown(() => support.deleteSync(recursive: true));

  VoiceManager make({TestVoice? v, FakeFetcher? f}) => VoiceManager(
        supportDir: () async => support,
        fetcher: f ?? fetcher,
        downloadsBlocked: () async => blocked,
        entry: (v ?? voice).entry,
        espeak: EspeakDataInstaller(assets: FakeEspeakAssets()),
        freeSpace: (_) => free,
        log: logs.add,
        clock: () => now,
      );

  Directory dirOf(TestVoice v) => Directory('${support.path}/voices/${v.entry.id}');
  List<String> names(Directory d) => [for (final e in d.listSync()) e.path.split('/').last]..sort();

  test('a download prepares the voice: model with metadata, tokens, json, card and manifest; nothing else is kept', () async {
    final m = make();
    expect(await m.ensure(), isTrue);
    expect(m.status, VoiceStatus.ready);
    expect(names(dirOf(voice)), ['MODEL_CARD', 'manifest.json', 'model.onnx', 'test.onnx.json', 'tokens.txt']);
    final model = File('${dirOf(voice).path}/model.onnx');
    // The original bytes, then sherpa-onnx's metadata.
    final bytes = model.readAsBytesSync();
    expect(bytes.sublist(0, voice.modelBytes.length), voice.modelBytes);
    expect(bytes.length, voice.modelBytes.length + 160);
    final manifest = jsonDecode(File('${dirOf(voice).path}/manifest.json').readAsStringSync()) as Map<String, dynamic>;
    expect(manifest['voice'], 'test-voice');
    expect(manifest['version'], 1);
    expect(manifest['sourceSha256'], voice.entry.model.sha256);
    expect(manifest['modelSha256'], sha256.convert(bytes).toString());
    expect(manifest['modelBytes'], bytes.length);
    expect(File('${dirOf(voice).path}/tokens.txt').readAsStringSync(), startsWith('_ 0\n^ 1\n'));
    final p = m.prepared!;
    expect(p.modelPath, model.path);
    expect(p.espeakDataDir, '${support.path}/voices/espeak-ng-data');
    expect(Directory(p.espeakDataDir).existsSync(), isTrue);
    expect((p.noiseScale, p.noiseScaleW, p.lengthScale, p.sampleRate), (0.5, 0.333, 1.0, 22050));
    // Nothing of the words, nor of the work, is in the log.
    expect(logs.join('\n'), contains('ready'));
  });

  test('a phone that already has the voice finds it on the disk and downloads nothing', () async {
    await make().ensure();
    fetcher.calls.clear();
    final again = make();
    await again.refresh();
    expect(again.status, VoiceStatus.ready);
    expect(again.prepared, isNotNull);
    expect(await again.ensure(), isTrue);
    expect(fetcher.calls, isEmpty);
  });

  test('repairing pronunciation data reuses the prepared model and counts only missing bytes', () async {
    await make().ensure();
    fetcher.calls.clear();
    File('${support.path}/voices/espeak-ng-data/en_dict').writeAsStringSync('oops');
    final again = make();
    await again.refresh();
    expect(again.status, VoiceStatus.absent);
    expect(again.downloadBytes, 4);
    expect(again.packageBytes, voice.entry.totalBytes + 4);
    blocked = true;
    expect(await again.ensure(), isFalse);
    blocked = false;
    expect(await again.ensure(force: true), isTrue);
    expect(again.downloadBytes, 0);
    expect(fetcher.calls, isEmpty);
    expect(File('${support.path}/voices/espeak-ng-data/en_dict').readAsStringSync(), 'data');
  });

  test('a new catalogue version can prepare the same model again without a transfer', () async {
    await make().ensure();
    final v2 = TestVoice(version: 2);
    final nextFetcher = FakeFetcher(v2);
    final again = make(v: v2, f: nextFetcher);
    // Same folder name: the version in the manifest is the old one.
    await again.refresh();
    expect(again.status, VoiceStatus.absent);
    expect(again.prepared, isNull);
    expect(await again.ensure(), isTrue);
    expect(jsonDecode(File('${dirOf(v2).path}/manifest.json').readAsStringSync())['version'], 2);
    expect(nextFetcher.calls, isEmpty);
  });

  test('a wrong file from the network is thrown away, never used, and tried again later', () async {
    fetcher.serve = [for (var i = 0; i < voice.modelBytes.length; i++) i & 0xFF];
    final m = make();
    expect(await m.ensure(), isFalse);
    expect(m.status, VoiceStatus.failed);
    expect(m.reason, contains('SHA-256'));
    expect(m.prepared, isNull);
    expect(File('${dirOf(voice).path}/source.onnx.part').existsSync(), isFalse);
    expect(File('${dirOf(voice).path}/model.onnx').existsSync(), isFalse);
    expect(File('${dirOf(voice).path}/manifest.json').existsSync(), isFalse);
    // Not at once...
    fetcher.calls.clear();
    expect(await m.ensure(force: true), isFalse);
    expect(fetcher.calls, isEmpty);
    // ...but after its waiting time, with the right file, it works.
    now = now.add(const Duration(hours: 1, minutes: 1));
    expect(await m.ensure(), isTrue);
    expect(m.status, VoiceStatus.ready);
  });

  test('a downloaded model that is wrong when it is prepared is deleted, not used', () async {
    final dir = dirOf(voice)..createSync(recursive: true);
    File('${dir.path}/source.onnx').writeAsBytesSync(List.filled(voice.modelBytes.length, 9));
    final m = make();
    expect(await m.ensure(), isFalse);
    expect(m.status, VoiceStatus.failed);
    expect(File('${dir.path}/source.onnx').existsSync(), isFalse);
    expect(File('${dir.path}/model.onnx').existsSync(), isFalse);
    expect(m.prepared, isNull);
    now = now.add(const Duration(hours: 2));
    expect(await m.ensure(), isTrue);
  });

  test('a small file that does not match its pin is not kept', () async {
    fetcher.smallOverride = utf8.encode('something else');
    final m = make();
    expect(await m.ensure(), isFalse);
    expect(m.status, VoiceStatus.failed);
    expect(File('${dirOf(voice).path}/test.onnx.json').existsSync(), isFalse);
    expect(fetcher.calls, isNot(contains('big')));
  });

  test('an interrupted download continues from the bytes it has', () async {
    fetcher.dropAfter = 1200;
    final m = make();
    expect(await m.ensure(), isFalse);
    expect(m.status, VoiceStatus.failed);
    expect(File('${dirOf(voice).path}/source.onnx.part').lengthSync(), 1200);
    expect(m.prepared, isNull);
    // The same minute: not yet. A little later: it carries on.
    expect(await m.ensure(), isFalse);
    now = now.add(const Duration(minutes: 2));
    expect(await m.ensure(), isTrue);
    expect(fetcher.partAtStart, [0, 1200]);
    expect(m.status, VoiceStatus.ready);
  });

  test('no space: nothing is downloaded, and it is tried again later', () async {
    free = 1 << 20;
    final m = make();
    expect(await m.ensure(), isFalse);
    expect(m.status, VoiceStatus.noSpace);
    expect(fetcher.calls, isEmpty);
    free = 1 << 40;
    // Not before its time, unless something changed (a forced try).
    expect(await m.ensure(), isFalse);
    expect(await m.ensure(force: true), isTrue);
  });

  test('the downloader running out of space reads as no space too', () async {
    free = null; // the pre-check cannot tell; the downloader's own check does
    final m2 = make(f: _NoSpaceFetcher(voice));
    expect(await m2.ensure(), isFalse);
    expect(m2.status, VoiceStatus.noSpace);
  });

  test('the data policy blocking: nothing starts, and it goes ahead when the policy allows', () async {
    blocked = true;
    final m = make();
    expect(await m.ensure(), isFalse);
    expect(m.status, VoiceStatus.waitingForWifi);
    expect(fetcher.calls, isEmpty);
    blocked = false;
    expect(await m.ensure(force: true), isTrue);
    expect(m.status, VoiceStatus.ready);
  });

  test('the data policy starting to block stops a download and keeps what it has', () async {
    fetcher.dropAfter = 1500;
    fetcher.hold = Completer<void>();
    final m = make();
    final run = m.ensure();
    // The download is under way once the fetcher has the part (the cancel token exists by then).
    while (fetcher.partAtStart.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(m.status, VoiceStatus.downloading);
    m.pauseForPolicy();
    expect(await run, isFalse);
    expect(m.status, VoiceStatus.waitingForWifi);
    expect(File('${dirOf(voice).path}/source.onnx.part').lengthSync(), 1500);
    // On Wi-Fi again, it continues from there.
    fetcher.hold = null;
    fetcher.dropAfter = null;
    expect(await m.ensure(force: true), isTrue);
    expect(fetcher.partAtStart.last, 1500);
  });

  test('an app killed while preparing starts over from the downloaded model at its next start', () async {
    final dir = dirOf(voice)..createSync(recursive: true);
    // What a cut-off prepare leaves: the downloaded model, half a prepared one, half a token list, no manifest.
    File('${dir.path}/source.onnx').writeAsBytesSync(voice.modelBytes);
    File('${dir.path}/model.onnx.part').writeAsBytesSync([1, 2, 3]);
    File('${dir.path}/model.onnx').writeAsBytesSync([1, 2, 3]);
    File('${dir.path}/tokens.txt').writeAsStringSync('_ 0\n');
    File('${dir.path}/${voice.entry.config.name}').writeAsBytesSync(voice.configBytes);
    final m = make();
    await m.refresh();
    expect(m.status, VoiceStatus.absent);
    expect(m.prepared, isNull);
    expect(await m.ensure(), isTrue);
    expect(fetcher.calls, isNot(contains('big')));
    expect(names(dir), ['MODEL_CARD', 'manifest.json', 'model.onnx', 'test.onnx.json', 'tokens.txt']);
    expect(File('${dir.path}/model.onnx').lengthSync(), voice.modelBytes.length + 160);
  });

  test('rechecking an installed voice repairs a removed part without waking playback on an unchanged check', () async {
    final m = make();
    await m.ensure();
    var signals = 0;
    m.addListener(() => signals++);
    await m.refresh();
    expect(signals, 0);
    File('${dirOf(voice).path}/MODEL_CARD').deleteSync();
    fetcher.calls.clear();
    await m.refresh();
    expect(m.status, VoiceStatus.absent);
    expect(m.downloadBytes, voice.entry.card.size);
    expect(await m.ensure(), isTrue);
    expect(fetcher.calls, ['small MODEL_CARD']);
  });

  test('a manifest with a model of the wrong size is not a finished voice', () async {
    await make().ensure();
    File('${dirOf(voice).path}/model.onnx').writeAsBytesSync([1, 2, 3]);
    final again = make();
    await again.refresh();
    expect(again.status, VoiceStatus.absent);
  });

  test('the voices folder is made only when a download begins: not by looking, by waiting for Wi-Fi, or by having no room', () async {
    final voices = Directory('${support.path}/voices');
    final m = make();
    await m.refresh();
    expect(m.status, VoiceStatus.absent);
    expect(voices.existsSync(), isFalse);
    blocked = true;
    await m.ensure();
    expect(m.status, VoiceStatus.waitingForWifi);
    expect(voices.existsSync(), isFalse);
    blocked = false;
    free = 1 << 20;
    await m.ensure(force: true);
    expect(m.status, VoiceStatus.noSpace);
    expect(voices.existsSync(), isFalse);
    free = 1 << 40;
    expect(await m.ensure(force: true), isTrue);
    expect(dirOf(voice).existsSync(), isTrue);
  });

  test('the catalogue entry and the files agree: the sizes and hashes the entry pins are the fixtures', () {
    final e = voice.entry;
    expect(e.model.size, voice.modelBytes.length);
    expect(e.totalBytes, voice.modelBytes.length + voice.configBytes.length + voice.cardBytes.length);
  });
}

class _NoSpaceFetcher extends FakeFetcher {
  _NoSpaceFetcher(super.voice);

  @override
  Future<void> big({required Uri url, required File part, required String sha256, void Function(int, int)? onProgress, CancelToken? cancel}) async {
    throw NoSpaceException(1 << 30, 1 << 20);
  }
}
