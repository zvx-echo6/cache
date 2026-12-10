import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache_voice/prepare.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../browse/zim_download.dart' show CancelToken, DownloadException, FreeSpace, downloadMargin;
import '../../files.dart' show writeBytesAtomic, writeStringAtomic;
import '../../net/fetch.dart' show FetchException;
import '../../settings/space.dart' show usableBytesOnDisk;
import 'voice_catalogue.dart';
import 'voice_fetcher.dart';

/// A small file came down with a size or hash other than the catalogue's.
class _PinMismatch implements Exception {
  _PinMismatch(this.name);
  final String name;
}

/// Where a voice is.
enum VoiceStatus {
  /// Not looked at yet.
  unknown,

  /// Not on this phone.
  absent,

  /// Its files are coming down.
  downloading,

  /// Downloaded; being made ready for the engine.
  preparing,

  /// Ready to load.
  ready,

  /// Waiting for Wi-Fi (the data policy blocks the download on mobile data).
  waitingForWifi,

  /// Not enough free space; it is tried again later.
  noSpace,

  /// The last try failed ([VoiceManager.reason]); it is tried again later.
  failed,
}

/// Keeps one catalogue voice on the phone: downloads its pinned files into `voices/<id>/` (resumable, checked against the
/// catalogue's SHA-256), prepares the model for the engine, and says when it is ready.
///
/// A prepared voice is the model with sherpa-onnx's metadata appended (`model.onnx`), `tokens.txt`, the voice's `.onnx.json` and
/// `MODEL_CARD`, and `manifest.json`, which is written last, so only a finished voice has one. The unprepared model is deleted
/// once the prepared one is in place. espeak-ng's data folder is `voices/espeak-ng-data` (shared by the voices).
///
/// Downloads follow the data policy: with it blocking, nothing starts, and one that is running is stopped (keeping what it has).
/// Every way it can fail ends with the voice not ready and a later try: a wrong hash is deleted and never used; no room means skip;
/// a download that stopped is continued; a prepare that was cut off by the app being killed is redone at the next start (the
/// manifest is not there).
class VoiceManager extends ChangeNotifier {
  VoiceManager({
    required this.supportDir,
    required this.fetcher,
    required this.downloadsBlocked,
    this.entry = kDefaultVoice,
    EspeakDataInstaller? espeak,
    FreeSpace? freeSpace,
    this.log,
    DateTime Function()? clock,
    this.failedRetryAfter = const Duration(hours: 1),
    this.networkRetryAfter = const Duration(minutes: 1),
    this.noSpaceRetryAfter = const Duration(minutes: 10),
    this.waitingRetryAfter = const Duration(seconds: 30),
  })  : _espeak = espeak ?? EspeakDataInstaller(),
        _freeSpace = freeSpace ?? usableBytesOnDisk,
        _clock = clock ?? DateTime.now;

  /// The app's support folder (it exists).
  final Future<Directory> Function() supportDir;
  final VoiceFetcher fetcher;

  /// The data policy: true while a big download may not use this connection (`DataPolicy.blocksDownload`).
  final Future<bool> Function() downloadsBlocked;
  final VoiceEntry entry;
  final EspeakDataInstaller _espeak;
  final FreeSpace _freeSpace;

  /// Timings and reasons for the app log (never anything the person said).
  final void Function(String line)? log;
  final DateTime Function() _clock;
  final Duration failedRetryAfter;
  final Duration networkRetryAfter;
  final Duration noSpaceRetryAfter;
  final Duration waitingRetryAfter;

  VoiceStatus status = VoiceStatus.unknown;

  /// Why the last try did not end ready, in words for the log, or null.
  String? reason;

  /// Bytes of the model file downloaded so far, and its size (while [status] is downloading).
  int done = 0;
  int total = 0;

  /// The voice, when [status] is ready.
  PreparedVoice? get prepared => status == VoiceStatus.ready ? _prepared : null;
  PreparedVoice? _prepared;

  Future<bool>? _running;
  CancelToken? _cancel;
  DateTime? _notBefore;
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _cancel?.cancel();
    super.dispose();
  }

  void _set(VoiceStatus s, {String? why}) {
    status = s;
    reason = why;
    if (why != null) log?.call('Voice ${entry.id}: ${s.name} ($why)');
    if (!_disposed) notifyListeners();
  }

  Future<Directory> _voiceDir() async {
    final dir = Directory('${(await supportDir()).path}/voices/${entry.id}');
    return dir;
  }

  File _file(Directory dir, String name) => File('${dir.path}/$name');

  /// Looks at the disk: ready when a finished voice of this catalogue version is there, else absent. Starts nothing.
  Future<void> refresh() async {
    if (_running != null) return;
    try {
      final dir = await _voiceDir();
      if (await _finished(dir)) {
        await _markReady(dir);
      } else {
        _prepared = null;
        _set(VoiceStatus.absent);
      }
    } catch (e) {
      _set(VoiceStatus.failed, why: 'could not look at the voice folder (${e.runtimeType})');
    }
  }

  /// Makes sure the voice is on the phone: nothing to do when it is, otherwise one try (downloads wait for the data policy, space
  /// and the retry times). Never throws. True when the voice is ready. [force] skips the waiting for space and for Wi-Fi (a
  /// connection or setting changed); a failed try is not repeated before its retry time either way.
  Future<bool> ensure({bool force = false}) {
    final running = _running;
    if (running != null) return running;
    if (status == VoiceStatus.ready) return Future.value(true);
    final until = _notBefore;
    if (until != null && _clock().isBefore(until)) {
      final blockedFailure = status == VoiceStatus.failed;
      if (blockedFailure || !force) return Future.value(false);
    }
    final f = _try().whenComplete(() => _running = null);
    _running = f;
    return f;
  }

  /// The data policy now blocks downloads: a download that is running stops and keeps what it has.
  void pauseForPolicy() => _cancel?.cancel();

  Future<bool> _try() async {
    try {
      return await _pass();
    } on DownloadException catch (e) {
      return _downloadFailed(e);
    } on FetchException catch (e) {
      return _failed('the connection failed (${e.failure.name})', networkRetryAfter);
    } on ModelPrepException {
      // The unprepared model did not match its hash: deleted, never used.
      return _failed('the downloaded model did not match its SHA-256 and was deleted', failedRetryAfter);
    } on _PinMismatch catch (e) {
      return _failed('${e.name} did not match its pinned size and SHA-256 and was not kept', failedRetryAfter);
    } on FileSystemException catch (e) {
      final full = (e.osError?.errorCode ?? 0) == 28;
      if (full) _set(VoiceStatus.noSpace, why: 'the phone ran out of space');
      if (full) {
        _notBefore = _clock().add(noSpaceRetryAfter);
        return false;
      }
      return _failed('a file could not be written (${e.osError?.errorCode ?? 0})', failedRetryAfter);
    } catch (e) {
      return _failed('${e.runtimeType}', failedRetryAfter);
    } finally {
      _cancel = null;
    }
  }

  bool _downloadFailed(DownloadException e) {
    switch (e.code) {
      case 'no_space':
        _notBefore = _clock().add(noSpaceRetryAfter);
        _set(VoiceStatus.noSpace, why: 'not enough free space');
        return false;
      case 'cancelled':
        _notBefore = _clock().add(waitingRetryAfter);
        _set(VoiceStatus.waitingForWifi, why: 'the download was stopped for the data policy');
        return false;
      case 'checksum':
        return _failed('the downloaded model did not match its SHA-256 and was deleted', failedRetryAfter);
      default:
        return _failed('the download stopped (${e.code})', networkRetryAfter);
    }
  }

  bool _failed(String why, Duration retryAfter) {
    _notBefore = _clock().add(retryAfter);
    _set(VoiceStatus.failed, why: why);
    return false;
  }

  Future<bool> _pass() async {
    final dir = await _voiceDir();
    if (await _finished(dir)) {
      await _markReady(dir);
      return true;
    }
    if (await downloadsBlocked()) {
      _notBefore = _clock().add(waitingRetryAfter);
      _set(VoiceStatus.waitingForWifi, why: 'the data policy blocks downloads');
      return false;
    }

    final config = _file(dir, entry.config.name);
    final card = _file(dir, entry.card.name);
    final source = _file(dir, 'source.onnx');
    final part = _file(dir, 'source.onnx.part');

    // Room for what is still to come: the small files, the rest of the model, and the prepared copy beside it.
    var needed = entry.model.size + downloadMargin(entry.model.size);
    if (!await _fileOk(config, entry.config)) needed += entry.config.size;
    if (!await _fileOk(card, entry.card)) needed += entry.card.size;
    if (!source.existsSync()) needed += entry.model.size - (part.existsSync() ? part.lengthSync().clamp(0, entry.model.size) : 0);
    final free = _freeSpace((await supportDir()).path);
    if (free != null && free < needed) {
      _notBefore = _clock().add(noSpaceRetryAfter);
      _set(VoiceStatus.noSpace, why: 'needs ${needed ~/ (1 << 20)} MB, ${free ~/ (1 << 20)} MB free');
      return false;
    }

    // The folder is made only now that a download begins.
    await dir.create(recursive: true);
    _set(VoiceStatus.downloading);
    done = 0;
    total = entry.model.size;
    for (final (file, pin) in [(config, entry.config), (card, entry.card)]) {
      if (await _fileOk(file, pin)) continue;
      final bytes = await fetcher.small(Uri.parse(pin.url), maxBytes: pin.size + 1);
      if (bytes.length != pin.size || sha256.convert(bytes).toString() != pin.sha256) {
        throw _PinMismatch(pin.name);
      }
      await writeBytesAtomic(file, bytes);
    }

    if (!source.existsSync()) {
      done = part.existsSync() ? part.lengthSync() : 0;
      notifyListeners();
      final cancel = _cancel = CancelToken();
      await fetcher.big(
        url: Uri.parse(entry.model.url),
        part: part,
        sha256: entry.model.sha256,
        cancel: cancel,
        onProgress: (d, t) {
          done = d;
          total = t;
          if (!_disposed) notifyListeners();
        },
      );
      _cancel = null;
      part.renameSync(source.path);
    }

    _set(VoiceStatus.preparing);
    final voiceConfig = PiperVoiceConfig.fromJsonString(await config.readAsString());
    final model = _file(dir, 'model.onnx');
    // A prepare the app was killed in leaves its half behind: it is redone from the downloaded model.
    final stale = File('${model.path}.part');
    if (stale.existsSync()) stale.deleteSync();
    try {
      await prepareSherpaModel(sourcePath: source.path, expectedSha256: entry.model.sha256, destPath: model.path, config: voiceConfig);
    } on ModelPrepException {
      for (final f in [source, model]) {
        if (f.existsSync()) f.deleteSync();
      }
      rethrow;
    }
    await writeStringAtomic(_file(dir, 'tokens.txt'), sherpaTokensTxt(voiceConfig));
    await _espeak.ensureInstalled(await _voicesRoot());
    final manifest = {
      'voice': entry.id,
      'version': entry.version,
      'sourceSha256': entry.model.sha256,
      'modelBytes': model.lengthSync(),
      'modelSha256': (await sha256.bind(model.openRead()).first).toString(),
    };
    // Last: only a finished voice has a manifest.
    await writeStringAtomic(_file(dir, 'manifest.json'), jsonEncode(manifest));
    if (source.existsSync()) source.deleteSync();
    await _markReady(dir);
    return true;
  }

  Future<String> _voicesRoot() async {
    final root = Directory('${(await supportDir()).path}/voices');
    await root.create(recursive: true);
    return root.path;
  }

  /// A pinned small file is there, whole and as pinned.
  Future<bool> _fileOk(File f, VoiceFile pin) async {
    if (!f.existsSync() || f.lengthSync() != pin.size) return false;
    return sha256.convert(await f.readAsBytes()).toString() == pin.sha256;
  }

  /// A finished voice of this catalogue version: a manifest, the prepared model at its size, its tokens and the voice's json.
  Future<bool> _finished(Directory dir) async {
    final manifest = _file(dir, 'manifest.json');
    if (!manifest.existsSync()) return false;
    try {
      final m = jsonDecode(await manifest.readAsString()) as Map<String, dynamic>;
      if (m['voice'] != entry.id || m['version'] != entry.version || m['sourceSha256'] != entry.model.sha256) return false;
      final model = _file(dir, 'model.onnx');
      if (!model.existsSync() || model.lengthSync() != m['modelBytes']) return false;
      final tokens = _file(dir, 'tokens.txt');
      if (!tokens.existsSync() || tokens.lengthSync() == 0) return false;
      return await _fileOk(_file(dir, entry.config.name), entry.config);
    } catch (_) {
      return false;
    }
  }

  Future<void> _markReady(Directory dir) async {
    final espeakDir = await _espeak.ensureInstalled(await _voicesRoot());
    _prepared = PreparedVoice(
      id: entry.id,
      modelPath: '${dir.path}/model.onnx',
      tokensPath: '${dir.path}/tokens.txt',
      configPath: '${dir.path}/${entry.config.name}',
      espeakDataDir: espeakDir,
      noiseScale: entry.noiseScale,
      noiseScaleW: entry.noiseScaleW,
      lengthScale: entry.lengthScale,
      sampleRate: entry.sampleRate,
    );
    _notBefore = null;
    if (status != VoiceStatus.ready) log?.call('Voice ${entry.id}: ready');
    _set(VoiceStatus.ready);
  }
}
