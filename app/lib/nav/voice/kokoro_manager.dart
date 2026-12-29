import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache_voice/prepare.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../../browse/zim_download.dart' show CancelToken, DownloadException, FreeSpace, downloadMargin;
import '../../files.dart' show writeBytesAtomic, writeStringAtomic;
import '../../net/fetch.dart' show FetchException;
import '../../settings/space.dart' show usableBytesOnDisk;
import 'voice_catalogue.dart';
import 'voice_fetcher.dart';
import 'voice_manager.dart' show VoiceStatus;

class _PinMismatch implements Exception {
  _PinMismatch(this.name);
  final String name;
}

/// Keeps the Kokoro voice on the phone: downloads its pinned files into `voices/<id>/` (the big ones resumable, every file checked
/// against the catalogue's size and SHA-256 before it is kept), writes the app's own lexicon additions next to the official lexicon,
/// and says when the voice is ready. The files are used as downloaded: there is no preparing step.
///
/// Same rules as [VoiceManager] (Joe): downloads follow the data policy, a wrong hash is deleted and never used, no room means skip,
/// a download that stopped is continued, and every failure ends with the voice not ready and a later try. `manifest.json` is written
/// last, so only a finished voice has one; a file is trusted when its size and the hash recorded for it in the manifest are the
/// pin's (the 325 MB model is not hashed again at every start).
class KokoroVoiceManager extends ChangeNotifier {
  KokoroVoiceManager({
    required this.supportDir,
    required this.fetcher,
    required this.downloadsBlocked,
    this.entry = kKokoroVoice,
    EspeakDataInstaller? espeak,
    FreeSpace? freeSpace,
    Future<String> Function()? extraLexicon,
    this.log,
    DateTime Function()? clock,
    this.failedRetryAfter = const Duration(hours: 1),
    this.networkRetryAfter = const Duration(minutes: 1),
    this.noSpaceRetryAfter = const Duration(minutes: 10),
    this.waitingRetryAfter = const Duration(seconds: 30),
  })  : _espeak = espeak ??
            EspeakDataInstaller(assets: FlutterEspeakAssets(
              (path) => fetcher.small(Uri.parse('$kPronunciationFilesUrl/$path'), maxBytes: 1 << 20),
            )),
        _freeSpace = freeSpace ?? usableBytesOnDisk,
        _extraLexicon = extraLexicon ?? (() => rootBundle.loadString(entry.extraLexiconAsset)),
        _clock = clock ?? DateTime.now;

  final Future<Directory> Function() supportDir;
  final VoiceFetcher fetcher;
  final Future<bool> Function() downloadsBlocked;
  final KokoroEntry entry;
  final EspeakDataInstaller _espeak;
  final FreeSpace _freeSpace;
  final Future<String> Function() _extraLexicon;
  final void Function(String line)? log;
  final DateTime Function() _clock;
  final Duration failedRetryAfter;
  final Duration networkRetryAfter;
  final Duration noSpaceRetryAfter;
  final Duration waitingRetryAfter;

  VoiceStatus status = VoiceStatus.unknown;
  String? reason;

  /// Bytes downloaded so far and in all (while [status] is downloading).
  int done = 0;
  int total = 0;

  PreparedVoice? get prepared => status == VoiceStatus.ready ? _prepared : null;
  PreparedVoice? _prepared;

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

  Future<Directory> _voiceDir() async => Directory('${(await supportDir()).path}/voices/${entry.id}');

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
      if (await _complete(dir)) {
        await _markReady(dir);
      } else {
        _prepared = null;
        _set(VoiceStatus.absent);
      }
    } catch (e) {
      _set(VoiceStatus.failed, why: 'could not look at the voice folder (${e.runtimeType})');
    }
  }

  /// One try now unless the voice is ready or a retry time has not come. Never throws. True when the voice is ready.
  Future<bool> ensure({bool force = false}) {
    if (_disposed) return Future.value(false);
    final inspection = _inspection;
    if (inspection != null) return inspection.then((_) => ensure(force: force));
    final running = _running;
    if (running != null) return running;
    if (status == VoiceStatus.ready) return Future.value(true);
    final until = _notBefore;
    if (until != null && _clock().isBefore(until)) {
      if (status == VoiceStatus.failed || !force) return Future.value(false);
    }
    _notBefore = null;
    _cancel = CancelToken();
    final f = _try().whenComplete(() => _running = null);
    _running = f;
    return f;
  }

  Future<bool> retry() {
    _notBefore = null;
    return ensure();
  }

  void pauseForPolicy() => _cancel?.cancel();

  Future<bool> _try() async {
    try {
      return await _pass();
    } on DownloadException catch (e) {
      return _downloadFailed(e);
    } on FetchException catch (e) {
      return _failed('the connection failed (${e.failure.name})', networkRetryAfter);
    } on _PinMismatch catch (e) {
      return _failed('${e.name} did not match its pinned size and SHA-256 and was not kept', failedRetryAfter);
    } on FileSystemException catch (e) {
      if ((e.osError?.errorCode ?? 0) == 28) {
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
        log?.call('Voice ${entry.id}: a downloaded file failed its SHA-256 check and was deleted');
        return _failed('a downloaded file did not match its SHA-256 and was deleted', failedRetryAfter);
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
    if (await _complete(dir)) {
      await _markReady(dir);
      return true;
    }
    final cancel = _cancel!;
    if (_disposed || await downloadsBlocked() || cancel.isCancelled) {
      _notBefore = _clock().add(waitingRetryAfter);
      _set(VoiceStatus.waitingForWifi, why: 'the data policy blocks downloads');
      return false;
    }
    final manifest = await _readManifest(dir);
    final missing = [for (final f in entry.files) if (!_fileOk(dir, f, manifest)) f];
    final need = missing.fold<int>(0, (n, f) => n + f.size);
    final free = _freeSpace((await supportDir()).path);
    final needed = need + downloadMargin(entry.model.size);
    if (free != null && free < needed) {
      _notBefore = _clock().add(noSpaceRetryAfter);
      _set(VoiceStatus.noSpace, why: 'needs ${needed ~/ (1 << 20)} MB, ${free ~/ (1 << 20)} MB free');
      return false;
    }

    await dir.create(recursive: true);
    done = 0;
    total = need;
    _set(VoiceStatus.downloading);
    log?.call('Voice ${entry.id}: download started, ${missing.length} of ${entry.files.length} files, ${(need / 1048576).round()} MB to fetch');
    var milestone = 0;
    final doneByFile = <String, int>{};
    void advance() {
      done = doneByFile.values.fold(0, (a, b) => a + b).clamp(0, total);
      while (total > 0 && milestone < 3 && done * 4 >= total * (milestone + 1)) {
        milestone++;
        log?.call('Voice ${entry.id}: download ${milestone * 25}% (${(done / 1048576).round()} of ${(total / 1048576).round()} MB)');
      }
      if (!_disposed) notifyListeners();
    }

    final hashes = <String, String>{...?manifest?.files};
    var fileNo = 0;
    for (final pin in missing) {
      fileNo++;
      if (cancel.isCancelled) throw const DownloadException('Stopped', code: 'cancelled');
      final target = _file(dir, pin.name);
      if (target.existsSync()) target.deleteSync();
      if (pin.size <= (1 << 20)) {
        final bytes = await fetcher.small(Uri.parse(pin.url), maxBytes: pin.size + 1);
        if (bytes.length != pin.size || sha256.convert(bytes).toString() != pin.sha256) {
          log?.call('Voice ${entry.id}: file $fileNo of ${missing.length}: size or SHA-256 check FAILED, not kept');
          throw _PinMismatch(pin.name);
        }
        await writeBytesAtomic(target, bytes);
        doneByFile[pin.name] = pin.size;
        advance();
      } else {
        final part = _file(dir, '${pin.name}.part');
        final previous = part.existsSync() ? part.lengthSync() : 0;
        await fetcher.big(
          url: Uri.parse(pin.url),
          part: part,
          sha256: pin.sha256,
          cancel: cancel,
          onProgress: (d, _) {
            doneByFile[pin.name] = (d - previous).clamp(0, pin.size);
            advance();
          },
        );
        part.renameSync(target.path);
        doneByFile[pin.name] = pin.size;
        advance();
      }
      log?.call('Voice ${entry.id}: file $fileNo of ${missing.length}: size and SHA-256 checked, ok');
      hashes[pin.name] = pin.sha256;
      // Recorded as each file is finished, so a stop part-way keeps the hashes of what is there.
      await _writeManifest(dir, hashes, complete: false);
    }

    final extra = await _extraLexicon();
    await writeStringAtomic(_file(dir, 'extra-lexicon.txt'), extra);
    await _espeak.ensureInstalled(await _voicesRoot(), beforeFetch: () {
      if (cancel.isCancelled) throw const DownloadException('Stopped', code: 'cancelled');
    });
    await _writeManifest(dir, hashes, complete: true, extraSha: sha256.convert(utf8.encode(extra)).toString());
    log?.call('Voice ${entry.id}: download complete, every file matches its pinned size and SHA-256');
    await _markReady(dir);
    return true;
  }

  Future<String> _voicesRoot() async {
    final root = Directory('${(await supportDir()).path}/voices');
    await root.create(recursive: true);
    return root.path;
  }

  Future<void> _writeManifest(Directory dir, Map<String, String> files, {required bool complete, String? extraSha}) =>
      writeStringAtomic(_file(dir, 'manifest.json'), jsonEncode({
        'voice': entry.id,
        'version': entry.version,
        'complete': complete,
        'files': files,
        'extraSha256': ?extraSha,
      }));

  Future<({Map<String, String> files, bool complete, String? extraSha})?> _readManifest(Directory dir) async {
    final f = _file(dir, 'manifest.json');
    if (!f.existsSync()) return null;
    try {
      final m = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      if (m['voice'] != entry.id || m['version'] != entry.version) return null;
      return (
        files: {for (final e in (m['files'] as Map<String, dynamic>).entries) e.key: e.value as String},
        complete: m['complete'] == true,
        extraSha: m['extraSha256'] as String?,
      );
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  bool _fileOk(Directory dir, VoiceFile pin, ({Map<String, String> files, bool complete, String? extraSha})? manifest) {
    final f = _file(dir, pin.name);
    return f.existsSync() && f.lengthSync() == pin.size && manifest?.files[pin.name] == pin.sha256;
  }

  /// A finished voice of this version is on disk: every file as pinned, the manifest complete, the lexicon additions current.
  Future<bool> _complete(Directory dir) async {
    final manifest = await _readManifest(dir);
    if (manifest == null || !manifest.complete) return false;
    for (final pin in entry.files) {
      if (!_fileOk(dir, pin, manifest)) return false;
    }
    // espeak-ng's data (shared with Joe) is part of the package: when it is missing the voice is not complete.
    if ((await _espeak.sizes((await _voicesRoot()))).missing != 0) return false;
    final extra = _file(dir, 'extra-lexicon.txt');
    if (!extra.existsSync()) return false;
    final current = sha256.convert(utf8.encode(await _extraLexicon())).toString();
    if (manifest.extraSha != current) {
      // The app's lexicon additions changed with an update: written again, nothing is downloaded.
      await writeStringAtomic(extra, await _extraLexicon());
      await _writeManifest(dir, manifest.files, complete: true, extraSha: current);
    }
    return true;
  }

  Future<void> _markReady(Directory dir) async {
    final espeakDir = await _espeak.ensureInstalled(await _voicesRoot(), beforeFetch: () {
      throw StateError('Pronunciation file changed during inspection');
    });
    if (status == VoiceStatus.ready && _prepared?.modelPath == _file(dir, entry.model.name).path) return;
    _prepared = PreparedVoice(
      id: entry.id,
      modelPath: '${dir.path}/${entry.model.name}',
      tokensPath: '${dir.path}/${entry.tokens.name}',
      configPath: '',
      espeakDataDir: espeakDir,
      noiseScale: 0,
      noiseScaleW: 0,
      lengthScale: 1,
      sampleRate: entry.sampleRate,
      kokoro: KokoroFiles(
        voicesPath: '${dir.path}/${entry.voices.name}',
        lexiconPaths: ['${dir.path}/${entry.lexicon.name}', '${dir.path}/extra-lexicon.txt'],
        speakerId: entry.speakerId,
      ),
    );
    _notBefore = null;
    if (status != VoiceStatus.ready) log?.call('Voice ${entry.id}: ready');
    _set(VoiceStatus.ready);
  }
}
