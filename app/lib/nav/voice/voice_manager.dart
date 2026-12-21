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
import '../../platform/file_worker.dart';
import 'voice_catalogue.dart';
import 'voice_fetcher.dart';

Future<String> _hashVoiceModel(String path) async =>
    (await sha256.bind(File(path).openRead()).first).toString();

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
  })  : _espeak = espeak ?? EspeakDataInstaller(assets: FlutterEspeakAssets(
          (path) => fetcher.small(Uri.parse('$kPronunciationFilesUrl/$path'), maxBytes: 1 << 20),
        )),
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

  // Rechecking a ready package after a resume or network change should not
  // need to hash the 63 MB model again unless its file or receipt changed.
  ({String path, int size, DateTime modified, DateTime changed, String digest})? _verifiedStamp;
  int _pronunciationBytes = 0;
  int? _missingBytes;
  int get packageBytes => entry.totalBytes + _pronunciationBytes;
  int get downloadBytes => status == VoiceStatus.ready ? 0 : _missingBytes ?? packageBytes;
  Duration? get retryIn => _notBefore?.difference(_clock());

  Future<void>? _inspection;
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
  Future<void> refresh() {
    if (_disposed) return Future.value();
    final running = _running;
    if (running != null) return running.then((_) {});
    return _inspection ??= _inspect().whenComplete(() => _inspection = null);
  }

  Future<void> _inspect() async {
    try {
      final dir = await _voiceDir();
      final files = await _inventory(dir);
      if (files.prepared && files.remaining == 0 && _tokensPresent(dir)) {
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
    if (_disposed) return Future.value(false);
    final inspection = _inspection;
    if (inspection != null) return inspection.then((_) => ensure(force: force));
    final running = _running;
    if (running != null) return running;
    if (status == VoiceStatus.ready) return Future.value(true);
    final until = _notBefore;
    if (until != null && _clock().isBefore(until)) {
      final blockedFailure = status == VoiceStatus.failed;
      if (blockedFailure || !force) return Future.value(false);
    }
    _notBefore = null;
    _cancel = CancelToken();
    final f = _try().whenComplete(() => _running = null);
    _running = f;
    return f;
  }

  /// An explicit retry of this region's directions can clear a timed failure.
  Future<bool> retry() {
    _notBefore = null;
    return ensure();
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
      if (full) {
        _notBefore = _clock().add(noSpaceRetryAfter);
        _set(VoiceStatus.noSpace, why: 'the phone ran out of space');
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
    final files = await _inventory(dir);
    if (files.prepared && files.remaining == 0 && _tokensPresent(dir)) {
      await _markReady(dir);
      return true;
    }
    final cancel = _cancel!;
    if (_disposed || await downloadsBlocked() || cancel.isCancelled) {
      _notBefore = _clock().add(waitingRetryAfter);
      _set(VoiceStatus.waitingForWifi, why: 'the data policy blocks downloads');
      return false;
    }

    final config = _file(dir, entry.config.name);
    final card = _file(dir, entry.card.name);
    final source = _file(dir, 'source.onnx');
    final part = _file(dir, 'source.onnx.part');
    final localWork = (files.prepared ? 0 : entry.model.size) +
        (files.reusable && !source.existsSync() ? entry.model.size : 0);
    final needed = files.remaining + localWork + downloadMargin(entry.model.size);
    final free = _freeSpace((await supportDir()).path);
    if (free != null && free < needed) {
      _notBefore = _clock().add(noSpaceRetryAfter);
      _set(VoiceStatus.noSpace, why: 'needs ${needed ~/ (1 << 20)} MB, ${free ~/ (1 << 20)} MB free');
      return false;
    }

    // The folder is made only now that a download begins.
    await dir.create(recursive: true);
    done = 0;
    total = _missingBytes!;
    _set(VoiceStatus.downloading);
    void checkAllowed() {
      if (cancel.isCancelled) throw const DownloadException('Stopped', code: 'cancelled');
    }
    void advance(int bytes) {
      done = bytes.clamp(0, total);
      _missingBytes = total - done;
      if (!_disposed) notifyListeners();
    }
    for (final (file, pin) in [(config, entry.config), (card, entry.card)]) {
      if (await _fileOk(file, pin)) continue;
      checkAllowed();
      final bytes = await fetcher.small(Uri.parse(pin.url), maxBytes: pin.size + 1);
      if (bytes.length != pin.size || sha256.convert(bytes).toString() != pin.sha256) {
        throw _PinMismatch(pin.name);
      }
      await writeBytesAtomic(file, bytes);
      advance(done + bytes.length);
    }

    if (files.reusable && !source.existsSync()) {
      // The prepared ONNX is the original file followed by engine metadata. A
      // config-only update can prepare it again without transferring the model.
      final copy = _file(dir, 'source.onnx.tmp');
      await _file(dir, 'model.onnx').openRead(0, entry.model.size).pipe(copy.openWrite());
      await copy.rename(source.path);
    }
    if (!files.prepared && !source.existsSync()) {
      final previous = part.existsSync() ? part.lengthSync() : 0;
      final smallBytes = done;
      checkAllowed();
      await fetcher.big(
        url: Uri.parse(entry.model.url),
        part: part,
        sha256: entry.model.sha256,
        cancel: cancel,
        onProgress: (d, _) => advance(smallBytes + d - previous),
      );
      part.renameSync(source.path);
    }

    _set(VoiceStatus.preparing);
    final voiceConfig = PiperVoiceConfig.fromJsonString(await config.readAsString());
    final model = _file(dir, 'model.onnx');
    // A prepare the app was killed in leaves its half behind: it is redone from the downloaded model.
    if (!files.prepared) {
      try {
        await prepareSherpaModel(sourcePath: source.path, expectedSha256: entry.model.sha256, destPath: model.path, config: voiceConfig);
      } on ModelPrepException {
        if (source.existsSync()) source.deleteSync();
        rethrow;
      }
    }
    await writeStringAtomic(_file(dir, 'tokens.txt'), sherpaTokensTxt(voiceConfig));
    await _espeak.ensureInstalled(await _voicesRoot(), beforeFetch: checkAllowed);
    final manifest = {
      'voice': entry.id,
      'version': entry.version,
      'sourceSha256': entry.model.sha256,
      'configSha256': entry.config.sha256,
      'modelBytes': model.lengthSync(),
      'modelSha256': await voiceFileWorker.run(model.path, _hashVoiceModel),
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

  bool _tokensPresent(Directory dir) {
    final tokens = _file(dir, 'tokens.txt');
    return tokens.existsSync() && tokens.lengthSync() > 0;
  }

  Future<({bool prepared, bool reusable, int remaining})> _inventory(Directory dir) async {
    final pronunciation = await _espeak.sizes(dir.parent.path);
    _pronunciationBytes = pronunciation.total;
    var missing = pronunciation.missing;
    for (final pin in [entry.config, entry.card]) {
      if (!await _fileOk(_file(dir, pin.name), pin)) missing += pin.size;
    }
    final receipt = await _verifiedModel(dir);
    final prepared = receipt != null && receipt['version'] == entry.version &&
        (receipt['configSha256'] == null || receipt['configSha256'] == entry.config.sha256);
    if (receipt == null && !_file(dir, 'source.onnx').existsSync()) {
      final part = _file(dir, 'source.onnx.part');
      missing += entry.model.size - (part.existsSync() ? part.lengthSync().clamp(0, entry.model.size) : 0);
    }
    _missingBytes = missing;
    return (prepared: prepared, reusable: receipt != null && !prepared, remaining: missing);
  }

  Future<Map<String, dynamic>?> _verifiedModel(Directory dir) async {
    final manifest = _file(dir, 'manifest.json');
    if (!manifest.existsSync()) return null;
    try {
      final m = jsonDecode(await manifest.readAsString()) as Map<String, dynamic>;
      if (m['voice'] != entry.id || m['sourceSha256'] != entry.model.sha256) return null;
      final model = _file(dir, 'model.onnx');
      final stat = await model.stat();
      final digest = m['modelSha256'];
      if (stat.type != FileSystemEntityType.file || stat.size != m['modelBytes'] || digest is! String) return null;
      final stamp = (path: model.path, size: stat.size, modified: stat.modified, changed: stat.changed, digest: digest);
      if (_verifiedStamp != stamp) {
        if (await voiceFileWorker.run(model.path, _hashVoiceModel) != digest) return null;
        final after = await model.stat();
        if (after.type != stat.type || after.size != stat.size ||
            after.changed != stat.changed || after.modified != stat.modified) {
          return null;
        }
        _verifiedStamp = stamp;
      }
      return m;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  Future<void> _markReady(Directory dir) async {
    final espeakDir = await _espeak.ensureInstalled(await _voicesRoot(), beforeFetch: () {
      throw StateError('Pronunciation file changed during inspection');
    });
    if (status == VoiceStatus.ready && _prepared?.modelPath == _file(dir, 'model.onnx').path) return;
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
    _missingBytes = 0;
    if (status != VoiceStatus.ready) log?.call('Voice ${entry.id}: ready');
    _set(VoiceStatus.ready);
  }
}
