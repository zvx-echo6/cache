import 'dart:async';
import 'dart:io';

import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter/foundation.dart';
import '../app_fs.dart';

import '../settings/data_policy.dart';
import '../settings/space.dart';
import 'caption_search.dart';
import 'format.dart';
import 'token_store.dart';
import '../platform.dart' as plat;
import 'video_media.dart';
import '../sharing/groups_models.dart';
import 'video_prefs.dart';
import '../platform/app_log.dart' show logError;

/// What a person is told when a video call fails.
String videoErrorText(Object e) {
  if (e is CacheSearchException) {
    switch (e.code) {
      case 'fetch_failed':
        return "Can't reach the video site. Check the connection and try again.";
      case 'quota':
        return 'The video site asked us to slow down. Try again in a minute.';
      case 'auth_failed':
        return 'The video site needs you to sign in again.';
      case 'otp_required':
        return 'This account needs its two-factor code.';
      case 'not_found':
        return e.message.contains('add it first') ? 'That video site is not in the list.' : 'Not found on the video site.';
      case 'unsupported':
        return e.message;
      case 'no_space':
        return 'Not enough free space on this device.';
      case 'bad_response':
        return "That address doesn't look like a PeerTube site.";
      case 'bad_json':
        return e.message;
      case 'damaged':
        return 'The file did not arrive intact. Try again.';
    }
    return e.message.isEmpty ? e.code : e.message;
  }
  return e.toString();
}

enum DownloadPhase { running, done, failed, cancelled }

/// One heading of the saved videos (a channel; null when there is only one) and its videos, newest first.
class SavedGroup {
  const SavedGroup(this.heading, this.videos);

  final String? heading;
  final List<DownloadedVideo> videos;
}

/// "Spanish captions did not save." (or "English and Spanish captions did not save.") for a saved video missing some.
String missingCaptionsLine(DownloadedVideo d) {
  final names = [for (final c in d.missingCaptions) c.label.isEmpty ? c.language : c.label];
  if (names.isEmpty) return '';
  final list = names.length == 1 ? names.first : '${names.sublist(0, names.length - 1).join(', ')} and ${names.last}';
  return '$list captions did not save.';
}

/// One download the app started. The partial file stays on disk after a cancel or a failure, so [VideoState.retry]
/// continues where it stopped.
class DownloadTask {
  DownloadTask({required this.instance, required this.uuid, required this.title, required this.choice, required this.label, this.expectedSize});

  final String instance;
  final String uuid;
  final String title;
  final String choice;

  /// "480p", "Audio only".
  final String label;
  final int? expectedSize;
  DownloadPhase phase = DownloadPhase.running;
  int done = 0;
  int total = 0;
  String? error;
  VideoJob? job;

  // The recorder owns active spans; a retained UI row must not own a recording.
  WeakReference<DiagnosticSpan>? _diagnosticSpan;
  WeakReference<DiagnosticRecorder>? _diagnosticRecorder;

  void _pruneDiagnostic() {
    if (_diagnosticSpan?.target?.isOpen != true || _diagnosticRecorder?.target == null) {
      _diagnosticSpan = null;
      _diagnosticRecorder = null;
    }
  }

  void _observe(DiagnosticRecorder? recorder, DiagnosticSuboperation operation) {
    final span = _videoSpan(recorder, operation);
    _diagnosticSpan = span == null ? null : WeakReference(span);
    _diagnosticRecorder = span == null || recorder == null ? null : WeakReference(recorder);
  }

  void _retire(DiagnosticSpan? observed) {
    if (identical(_diagnosticSpan?.target, observed)) {
      _diagnosticSpan = null;
      _diagnosticRecorder = null;
    }
  }

  /// Stopped before it began because the phone is on mobile data and downloads on mobile data are off.
  bool blockedByMobile = false;

  /// Pause was tapped and the download is still stopping.
  bool pausing = false;

  double? get fraction => total <= 0 ? null : (done / total).clamp(0.0, 1.0);
  bool get isActive => phase == DownloadPhase.running;
  String get key => '$instance/$uuid';
}

/// The video connector as the app uses it: instances, logins (tokens in secure storage), browse calls with the
/// token and one automatic refresh, downloads with progress, the saved videos, and citation links.
class VideoState extends ChangeNotifier {
  VideoState({this.dirOverride, this.nativeFactory, TokenStore? tokens, this.policy, VideoPrefs? prefs, this.captionSearch = const CaptionSearchMissing(), this.spaceOf, this.indexesDir, this.webFs, this.diagnostics, this.deleteReachesOtherDevices})
      : tokens = tokens ?? const SecureTokenStore(),
        // ignore: prefer_initializing_formals
        _prefs = prefs;

  /// Whether deleting a saved video also deletes it from linked devices sharing Videos.
  final bool Function()? deleteReachesOtherDevices;
  GroupDeletion? groupDeletion;

  GroupDeleteTarget _videoTarget(DownloadedVideo video) =>
      (folder: 'videos', name: '${video.instance}/${video.uuid}', path: video.path);

  void _forgetSavedVideo(String instance, String uuid) {
    tasks.removeWhere((t) => t.instance == instance && t.uuid == uuid && !t.isActive);
    prefs.clearPosition(VideoPrefs.keyOf(instance: instance, uuid: uuid));
  }

  /// A group hold has already removed the published files. Clean up the
  /// playback position and task row using the last committed unit paths.
  Future<void> applyGroupChanges(GroupSyncUpdate update) async {
    if (!update.snapshot.enabled || !update.snapshot.available) return;
    if (ready) await refresh(requireReadable: update.full);
    final locallySaved = {for (final video in saved) (video.instance, video.uuid)};
    final installed = {...locallySaved, ...update.installedVideos};
    final removed = update.removedVideos;
    final missingFinished = <GroupVideoKey>{};
    if (update.full) {
      for (final task in tasks.where((t) => t.phase == DownloadPhase.done)) {
        final key = (task.instance, task.uuid);
        if (!installed.contains(key)) missingFinished.add(key);
      }
    }
    tasks.removeWhere((t) => !t.isActive &&
        (removed.contains((t.instance, t.uuid)) || missingFinished.contains((t.instance, t.uuid))));
    await prefs.applyGroupDeletes(update, locallySaved: locallySaved, missingFinished: missingFinished, videosRoot: dir);
    if (!_disposed && (removed.isNotEmpty || missingFinished.isNotEmpty)) notifyListeners();
  }

  /// Where each video was left and the captions choice, on this device only (beside the app's other files, never in the shared
  /// videos folder). Tests give one in memory.
  VideoPrefs get prefs => _prefs ??= VideoPrefs();
  VideoPrefs? _prefs;

  /// Search saved videos by caption text (the core's captions index; [CaptionSearchMissing] until it is in the core).
  CaptionSearch captionSearch;

  /// The storage the videos go to (tests set it); null: the videos folder's own.
  final Space Function()? spaceOf;

  /// The storage a download would use, or null when it cannot be read.
  Space? get space {
    try {
      if (spaceOf != null) return spaceOf!();
      final d = dir;
      return d == null ? null : Space.of(d.path);
    } catch (_) {
      return null;
    }
  }

  /// The device's indexes folder (the core's indexes_dir): a saved video's captions are indexed there (captions_index).
  final Future<Directory?> Function()? indexesDir;

  /// Whether a download may start on the current connection (mobile data switches). Null: always.
  final DataPolicy? policy;

  /// The folder the saved videos are in, once started. Null in a browser (a `Directory` of the server's folder cannot be opened
  /// there): see [dirPath].
  Directory? dir;

  /// The saved videos' folder as a path: the phone's `<files>/videos`; in a browser, `<docs>/videos` on the server, which is where a
  /// video that arrives by sync lands too.
  String? get dirPath => dir?.path ?? _webDirPath;
  String? _webDirPath;

  /// A browser's file seam for the prefs (tests); null: the app's own.
  final AppFs? webFs;

  /// Test hooks.
  final Directory? dirOverride;
  final CsNativeFactory? nativeFactory;
  final TokenStore tokens;
  final DiagnosticRecorderGetter? diagnostics;

  VideoCore? _core;
  bool get ready => _core != null;

  /// Why videos cannot be used on this device, or null.
  String? unavailable;
  List<VideoInstance> instances = [];
  List<DownloadedVideo> saved = [];
  final List<DownloadTask> tasks = [];
  final Map<String, String> _users = {};
  Timer? _poll;
  bool _disposed = false;

  VideoCore get core => _core ?? (throw const CacheSearchException('internal', 'Videos are not available on this device'));

  static CsNative _defaultNative() => FfiCsNative.open();

  Future<void> init({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoInit);
    try {
      if (plat.isWeb) {
        await _initWeb(diagnostics: () => recorder);
        return;
      }
      final Directory dir;
      if (dirOverride != null) {
        dir = dirOverride!;
      } else {
        dir = Directory('${await appFilesPath()}/videos');
      }
      this.dir = dir;
      await dir.create(recursive: true);
      if (_prefs == null && dirOverride == null) {
        try {
          _prefs = VideoPrefs(file: File('${await appSupportPath()}${Platform.pathSeparator}video-prefs.json'));
        } catch (e) { span?.event(DiagnosticPhase.ignored, reason: _videoReason(e)); }
      }
      await prefs.load();
      final opening = _videoSpan(recorder, DiagnosticSuboperation.videoCoreOpen);
      try {
        _core = await VideoCore.open(dir.path, indexesDir: (await indexesDir?.call())?.path, native: nativeFactory ?? _defaultNative);
        _videoEnd(opening, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
      } catch (e) {
        _videoFailure(opening, e);
        _videoFailure(span, e);
        unavailable = e is CacheSearchException ? e.message : 'Videos are not available on this device';
        notifyListeners();
        return;
      }
      await refresh(diagnostics: () => recorder);
      unawaited(_repairSaved(diagnostics: () => recorder));
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// Saved HLS videos from before saved videos were rewritten as plain MP4 (Android's player read them as their first few
  /// seconds) are rewritten once, in the background after start: on the video engine's own thread, one at a time, after a pause
  /// so the start itself is not slowed. The list is read again when it ends.
  Future<void> _repairSaved({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoRepair);
    try {
      if (!saved.any((v) => v.source.startsWith('hls') && !v.remuxed)) { _videoEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable); return; }
      await Future<void>.delayed(repairAfter);
      final core = _core;
      if (core == null) { _videoEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable); return; }
      try {
        final job = await core.startRepair();
        if (job == null) { _videoEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable); return; }
        try {
          while (true) {
            final p = await job.progress();
            if (p.isFinished) { _videoJobEnd(span, p); break; }
            await Future<void>.delayed(const Duration(seconds: 2));
          }
        } finally {
          await job.free();
        }
        await refresh(diagnostics: () => recorder);
      } catch (e) {
        _videoCaughtFailure(span, recorder, DiagnosticSuboperation.videoRepair, e);
        logError('Saved videos could not be rewritten as plain MP4', error: e);
      }
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// How long after start the saved videos are looked at (shorter in tests).
  Duration repairAfter = const Duration(seconds: 30);

  /// A browser: the engine is on the server (its helper's video core), the videos are saved into `<docs>/videos` there, and the
  /// downloads run on the server, so they go on with no tab open.
  Future<void> _initWeb({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoInit);
    try {
      _prefs ??= VideoPrefs(fs: webFs ?? createAppFs());
      await prefs.load();
      final opening = _videoSpan(recorder, DiagnosticSuboperation.videoCoreOpen);
      try {
        final core = await VideoCore.open('', native: nativeFactory ?? _defaultNative);
        _core = core;
        _webDirPath = core.dir;
        VideoMedia.root = core.dir;
        _videoEnd(opening, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
      } catch (e) {
        _videoFailure(opening, e);
        _videoFailure(span, e);
        unavailable = e is CacheSearchException ? e.message : 'Videos are not available on this device';
        notifyListeners();
        return;
      }
      await refresh(diagnostics: () => recorder);
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// A browser: the server's downloads this tab does not know (started in another tab or before a reload) join [tasks]. A finished
  /// one already in [saved] is let go without a row.
  Future<void> _adoptServerJobs({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoAdoptJobs);
    try {
      if (!plat.isWeb) { _videoEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unsupported); return; }
      try {
        for (final j in await core.jobs()) {
          final i = j.info;
          if (taskFor(i.instance, i.video) != null) continue;
          final t = taskFromServerJob(i);
          t._observe(recorder, DiagnosticSuboperation.videoAdoptJobs);
          final observation = t._diagnosticSpan?.target;
          observation?.event(DiagnosticPhase.received);
          if (t.phase == DownloadPhase.running) {
            t.job = j.job;
            tasks.add(t);
            _ensurePolling();
          } else {
            switch (t.phase) {
              case DownloadPhase.running: break;
              case DownloadPhase.done: _videoEnd(observation, DiagnosticOutcome.succeeded);
              case DownloadPhase.cancelled: _videoEnd(observation, DiagnosticOutcome.cancelled, DiagnosticReason.coreCancelled);
              case DownloadPhase.failed: _videoFailure(observation, CacheSearchException(i.errorCode ?? 'internal', ''));
            }
            t._retire(observation);
            await j.job.free();
            if (!(t.phase == DownloadPhase.done && savedFor(i.instance, i.video) != null)) tasks.add(t);
          }
        }
      } catch (e) { _videoFailure(span, e); }
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// A download task for what the server reports of a download.
  static DownloadTask taskFromServerJob(VideoJobInfo i) {
    final t = DownloadTask(instance: i.instance, uuid: i.video, title: i.title, choice: i.choice, label: i.label)
      ..done = i.done
      ..total = i.total;
    switch (i.state) {
      case 'running':
        t.phase = DownloadPhase.running;
      case 'done':
        t.phase = DownloadPhase.done;
      case 'cancelled':
        t.phase = DownloadPhase.cancelled;
      default:
        t.phase = DownloadPhase.failed;
        t.error = videoErrorText(CacheSearchException(i.errorCode ?? 'internal', i.errorMessage ?? ''));
    }
    return t;
  }

  /// Reloads the instance list and the saved videos from the core.
  Future<void> refresh({DiagnosticRecorderGetter? diagnostics, bool requireReadable = false}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoRefresh);
    try {
      try {
        instances = await core.instances();
        saved = await core.downloads();
        for (final i in instances) {
          final u = await _readToken(_k(i.id, 'user'), diagnostics: () => recorder);
          if (u != null) _users[i.id] = u;
        }
      } catch (e) {
        if (requireReadable) rethrow;
        _videoFailure(span, e);
      }
      await _adoptServerJobs(diagnostics: () => recorder);
      if (!_disposed) notifyListeners();
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// A device-to-device sync added, changed or removed files in these shared folders: the saved videos are read again when
  /// the videos folder is one, so the Videos page shows what arrived without a restart (a download does the same by [refresh]).
  Future<void> shareChanged(Set<String> shareIds) async {
    final recorder = diagnosticRecorder(diagnostics);
    if (shareIds.contains('videos')) await refresh(diagnostics: () => recorder);
  }

  static String _k(String instance, String what) => 'video.$instance.$what';

  /// The signed-in user of an instance, or null.
  String? userOf(String instance) => _users[instance];

  VideoInstance? instanceById(String id) {
    for (final i in instances) {
      if (i.id == id) return i;
    }
    return null;
  }

  int get savedBytes => saved.fold(0, (a, d) => a + d.size);

  // ---- instances and login

  Future<VideoInstance> addInstance(String url) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoInstanceAdd);
    try {
      final i = await core.addInstance(url);
      await refresh(diagnostics: () => recorder);
      return i;
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  Future<void> removeInstance(String id, {bool deleteDownloads = false}) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoInstanceRemove);
    try {
      final groups = groupDeletion;
      if (deleteDownloads && groups != null && groups.enabled()) {
        final installed = (await core.downloads()).where((d) => d.instance == id).toList();
        final held = await groups.holdAll(installed.map(_videoTarget).toList());
        if (held.isEmpty) {
          await core.removeInstance(id, deleteDownloads: true);
        } else {
          for (final d in installed) {
            if (!held.contains(_videoTarget(d))) await core.delete(d.instance, d.uuid);
            _forgetSavedVideo(d.instance, d.uuid);
          }
          for (final task in tasks.where((t) => t.instance == id).toList()) {
            if (task.isActive) await cancel(task, diagnostics: () => recorder);
            if (!installed.any((d) => d.uuid == task.uuid)) await core.delete(id, task.uuid);
            dismiss(task);
          }
          await core.removeInstance(id);
        }
      } else {
        await core.removeInstance(id, deleteDownloads: deleteDownloads);
      }
      await _forget(id, diagnostics: () => recorder);
      _users.remove(id);
      await refresh(diagnostics: () => recorder);
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  Future<void> _forget(String id, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoTokenWrite);
    try {
      for (final w in ['access', 'refresh', 'user']) {
        await tokens.delete(_k(id, w));
      }
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  Future<void> login(String instance, String username, String password, {String? otp}) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoLogin);
    try {
      final t = await core.login(instance, username, password, otp: otp);
      await _store(instance, t, diagnostics: () => recorder);
      await tokens.write(_k(instance, 'user'), username);
      _users[instance] = username;
      notifyListeners();
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// How the site lets people sign in (its public config); the user name and password form alone when it cannot be read.
  Future<VideoAuthMethods> authMethods(String instance) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoAuthMethods);
    try {
      try {
        return await core.authMethods(instance);
      } catch (e) {
        _videoFailure(span, e);
        return const VideoAuthMethods(password: true, external: [], returnPrefix: '');
      }
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// Finishes a sign-in with the site's external auth plugin: trades the one-time token its /login page got for the usual
  /// tokens, kept in secure storage like a password login (the refresh token works the same).
  Future<void> loginExternal(String instance, String username, String externalAuthToken) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoLoginExternal);
    try {
      final t = await core.loginExternal(instance, username, externalAuthToken);
      await _store(instance, t, diagnostics: () => recorder);
      await tokens.write(_k(instance, 'user'), username);
      _users[instance] = username;
      notifyListeners();
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  Future<void> logout(String instance, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoLogout);
    try {
      await _forget(instance, diagnostics: () => recorder);
      _users.remove(instance);
      notifyListeners();
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  Future<void> _store(String instance, VideoTokens t, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoTokenWrite);
    try {
      await tokens.write(_k(instance, 'access'), t.accessToken);
      if (t.refreshToken != null) await tokens.write(_k(instance, 'refresh'), t.refreshToken!);
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  Future<String?> _readToken(String key, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoTokenRead);
    try {
      return await tokens.read(key);
    } catch (e) { _videoFailure(span, e); rethrow; }
    finally { _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); }
  }

  /// Runs [call] with the instance's access token (null when signed out). If the instance refuses the token, the
  /// refresh token is traded for a new one and the call is repeated once; if that fails too the login is dropped.
  Future<T> withToken<T>(String instance, Future<T> Function(String? token) call, {DiagnosticRecorderGetter? diagnostics, DiagnosticSuboperation operation = DiagnosticSuboperation.videoTokenRead}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _videoSpan(recorder, operation);
    try {
      final access = await _readToken(_k(instance, 'access'), diagnostics: () => recorder);
      try {
        return await call(access);
      } on CacheSearchException catch (e) {
        span?.event(DiagnosticPhase.received, reason: diagnosticCoreFailureReason(e.code));
        final refresh = await _readToken(_k(instance, 'refresh'), diagnostics: () => recorder);
        if (e.code != 'auth_failed' || access == null || refresh == null) rethrow;
        try {
          final refreshing = _videoSpan(recorder, DiagnosticSuboperation.videoTokenRefresh);
          final VideoTokens t;
          try {
            t = await core.refresh(instance, refresh);
            _videoEnd(refreshing, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
          } catch (e) { _videoFailure(refreshing, e); rethrow; }
          await _store(instance, t, diagnostics: () => recorder);
          return await call(t.accessToken);
        } on CacheSearchException catch (e) {
          _videoFailure(span, e);
          await logout(instance, diagnostics: () => recorder);
          rethrow;
        }
      }
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  // ---- browse

  Future<ChannelPage> channels(String instance, {String? search, int start = 0}) =>
      withToken(instance, (t) => core.channels(instance, search: search, start: start, token: t), operation: DiagnosticSuboperation.videoBrowseChannels);

  Future<VideoPage> list(String instance, {String? channel, int start = 0}) =>
      withToken(instance, (t) => core.list(instance, channel: channel, start: start, token: t), operation: DiagnosticSuboperation.videoBrowseList);

  Future<VideoPage> search(String instance, String query, {int start = 0}) =>
      withToken(instance, (t) => core.search(instance, query, start: start, token: t), operation: DiagnosticSuboperation.videoSearch);

  Future<VideoDetails> details(String instance, String uuid) => withToken(instance, (t) => core.get(instance, uuid, token: t), operation: DiagnosticSuboperation.videoDetails);

  // ---- downloads

  DownloadTask? taskFor(String instance, String uuid) {
    for (final t in tasks.reversed) {
      if (t.instance == instance && t.uuid == uuid) return t;
    }
    return null;
  }

  DownloadedVideo? savedFor(String instance, String uuid) {
    for (final d in saved) {
      if (d.instance == instance && d.uuid == uuid) return d;
    }
    return null;
  }

  /// Starts downloading [option] of [d]. The sizes shown to the user come from the same list.
  Future<DownloadTask> download(VideoDetails d, VideoOption option, {bool anyway = false}) async {
    final recorder = diagnosticRecorder(diagnostics);
    tasks.removeWhere((t) => t.instance == d.instance && t.uuid == d.uuid && !t.isActive);
    final task = DownloadTask(instance: d.instance, uuid: d.uuid, title: d.title, choice: option.key, label: option.label, expectedSize: option.size);
    tasks.add(task);
    await _start(task, anyway: anyway, diagnostics: () => recorder);
    return task;
  }

  /// Continues a cancelled or failed download from the partial file.
  Future<void> retry(DownloadTask task, {bool anyway = false}) async {
    final recorder = diagnosticRecorder(diagnostics);
    task
      ..phase = DownloadPhase.running
      ..error = null;
    await _start(task, anyway: anyway, diagnostics: () => recorder);
  }

  Future<void> _start(DownloadTask task, {bool anyway = false, DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    task._observe(recorder, DiagnosticSuboperation.videoDownloadStart);
    final span = task._diagnosticSpan?.target;
    try {
      task.blockedByMobile = false;
      notifyListeners();
      try {
        await policy?.checkDownload(anyway: anyway);
      } on MobileDataBlocked catch (e) {
        _videoEnd(span, DiagnosticOutcome.held, DiagnosticReason.policyHeld);
        task
          ..phase = DownloadPhase.failed
          ..blockedByMobile = true
          ..error = e.message;
        notifyListeners();
        return;
      }
      try {
        final token = await _readToken(_k(task.instance, 'access'), diagnostics: () => recorder);
        task.job = await core.startDownload(task.instance, task.uuid, choice: task.choice, token: token, title: task.title, label: task.label);
        span?.event(DiagnosticPhase.admitted);
        _ensurePolling();
      } catch (e) {
        _videoFailure(span, e);
        task
          ..phase = DownloadPhase.failed
          ..error = videoErrorText(e);
      }
      notifyListeners();
    } catch (e) { _videoFailure(span, e); rethrow; }
    finally { task._pruneDiagnostic(); }
  }

  void _ensurePolling() {
    _poll ??= Timer.periodic(const Duration(milliseconds: 500), (_) => pollOnce());
  }

  /// Reads the progress of every running download once.
  Future<void> pollOnce({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    var anyRunning = false;
    var finished = false;
    for (final t in tasks.where((t) => t.isActive && t.job != null)) {
      t._pruneDiagnostic();
      final observation = t._diagnosticSpan?.target;
      try {
        final p = await t.job!.progress();
        t
          ..done = p.done
          ..total = p.total;
        switch (p.state) {
          case JobState.running:
            anyRunning = true;
          case JobState.done:
            t.phase = DownloadPhase.done;
            finished = true;
          case JobState.cancelled:
            t.phase = DownloadPhase.cancelled;
          case JobState.failed:
            t.phase = DownloadPhase.failed;
            t.error = videoErrorText(CacheSearchException(p.errorCode ?? 'internal', p.errorMessage ?? ''));
        }
        if (t.phase != DownloadPhase.running) {
          _videoJobEnd(observation, p);
          t._retire(observation);
          await t.job!.free();
          t.job = null;
        }
      } catch (e) {
        _videoCaughtFailure(observation, recorder, DiagnosticSuboperation.videoDownloadTerminal, e);
        t._retire(observation);
        t
          ..phase = DownloadPhase.failed
          ..error = videoErrorText(e);
      }
    }
    if (!anyRunning) {
      _poll?.cancel();
      _poll = null;
    }
    if (finished) await refresh(diagnostics: () => recorder);
    if (!_disposed) notifyListeners();
  }

  /// Stops a running download; the partial file is kept so [retry] continues it.
  Future<void> cancel(DownloadTask task, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoDownloadCancel);
    try {
      await task.job?.cancel();
      await pollOnce(diagnostics: () => recorder);
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// Pauses a running download: it stops and keeps what it has (its row reads Paused); [retry] continues it.
  Future<void> pause(DownloadTask task) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoDownloadPause);
    try {
      task.pausing = true;
      notifyListeners();
      try {
        await cancel(task, diagnostics: () => recorder);
      } finally {
        task.pausing = false;
        notifyListeners();
      }
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// Removes a download and what it saved: a running one stops first; the partial file goes with it.
  Future<void> remove(DownloadTask task) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoDownloadRemove);
    try {
      if (task.isActive) await cancel(task, diagnostics: () => recorder);
      final groups = groupDeletion;
      final installed = groups?.enabled() == true
          ? (await core.downloads()).where((d) => d.instance == task.instance && d.uuid == task.uuid).firstOrNull
          : null;
      if (installed != null) {
        await deleteSaved(installed);
        tasks.remove(task);
        notifyListeners();
        return;
      }
      try {
        await core.delete(task.instance, task.uuid);
      } catch (e) { _videoFailure(span, e); }
      task._diagnosticSpan = null;
      task._diagnosticRecorder = null;
      tasks.remove(task);
      notifyListeners();
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// Removes a finished or failed task from the list.
  void dismiss(DownloadTask task) {
    task._diagnosticSpan = null;
    task._diagnosticRecorder = null;
    tasks.remove(task);
    notifyListeners();
  }

  Future<void> deleteSaved(DownloadedVideo d, {bool groupDelete = true}) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoSavedDelete);
    try {
      final target = _videoTarget(d);
      final held = groupDelete && (await groupDeletion?.hold(target.folder, target.name, path: target.path) ?? false);
      if (!held) await core.delete(d.instance, d.uuid);
      _forgetSavedVideo(d.instance, d.uuid);
      await refresh(diagnostics: () => recorder);
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// The saved videos whose captions are being fetched again.
  final Set<String> fetchingCaptions = {};

  /// Fetches again only the captions [d] is missing (the video file stays); null when that worked, else what to tell the person.
  Future<String?> fetchMissingCaptions(DownloadedVideo d) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoCaptionsFetch);
    try {
      final key = '${d.instance}/${d.uuid}';
      fetchingCaptions.add(key);
      notifyListeners();
      try {
        final token = await _readToken(_k(d.instance, 'access'), diagnostics: () => recorder);
        final after = await core.fetchMissingCaptions(d.instance, d.uuid, token: token);
        await refresh(diagnostics: () => recorder);
        _videoEnd(span, after.missingCaptions.isEmpty ? DiagnosticOutcome.succeeded : DiagnosticOutcome.completedUnknown,
            after.missingCaptions.isEmpty ? DiagnosticReason.none : DiagnosticReason.unknown);
        return after.missingCaptions.isEmpty ? null : "${missingCaptionsLine(after)} Check the connection and try again.";
      } catch (e) {
        _videoFailure(span, e);
        return videoErrorText(e);
      } finally {
        fetchingCaptions.remove(key);
        if (!_disposed) notifyListeners();
      }
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// The saved videos in groups for the list: by channel when they come from two or more channels (each group's newest first,
  /// the group with the most recently saved video first); one group with no heading otherwise.
  List<SavedGroup> savedGroups([List<DownloadedVideo>? list]) {
    final all = list ?? saved;
    String channelOf(DownloadedVideo d) => d.channelName.isNotEmpty ? d.channelName : (instanceById(d.instance)?.name ?? d.instance);
    String at(DownloadedVideo d) => d.downloadedAt ?? '';
    final sorted = [...all]..sort((a, b) => at(b).compareTo(at(a)));
    final groups = <String, List<DownloadedVideo>>{};
    for (final d in sorted) {
      groups.putIfAbsent(channelOf(d), () => []).add(d);
    }
    if (groups.length < 2) return [if (sorted.isNotEmpty) SavedGroup(null, sorted)];
    return [for (final e in groups.entries) SavedGroup(e.key, e.value)];
  }

  // ---- citations

  /// Where to open [video] (a link, uuid or short uuid) at [offsetS]: the saved file when it is downloaded, else a
  /// stream. [instance] only matters for a bare id.
  Future<VideoTarget> resolve(String video, {String? instance, double? offsetS}) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoResolve);
    try {
      final inst = instance ?? _instanceOfLink(video);
      final token = inst == null ? null : await _readToken(_k(inst, 'access'), diagnostics: () => recorder);
      return await core.resolve(video, instance: instance, offsetS: offsetS, token: token);
    } catch (e) {
      _videoFailure(span, e);
      rethrow;
    } finally {
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    }
  }

  /// The instance id (host, with `_port`) of a video link, or null for a bare id.
  static String? _instanceOfLink(String video) {
    final u = Uri.tryParse(video.trim());
    if (u == null || !u.hasScheme || u.host.isEmpty) return null;
    return u.hasPort ? '${u.host.toLowerCase()}_${u.port}' : u.host.toLowerCase();
  }

  @override
  void dispose() {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _videoSpan(recorder, DiagnosticSuboperation.videoCoreClose);
    try {
      _disposed = true;
      _poll?.cancel();
      _core?.close();
      super.dispose();
      _videoEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) { _videoFailure(span, e); rethrow; }
    finally {
      for (final task in tasks) {
        task._diagnosticSpan = null;
        task._diagnosticRecorder = null;
      }
    }
  }
}

/// "480p · 54 MB" for a download choice.
String optionLine(VideoOption o) => o.size == null ? o.label : '${o.label} · ${formatBytes(o.size!)}';

DiagnosticSpan? _videoSpan(DiagnosticRecorder? recorder, DiagnosticSuboperation operation) =>
    diagnosticBegin(() => recorder, DiagnosticOperation.job, suboperation: operation);
void _videoEnd(DiagnosticSpan? span, DiagnosticOutcome outcome, [DiagnosticReason reason = DiagnosticReason.none]) {
  if (span != null && span.isOpen) span.end(outcome, reason: reason);
}
DiagnosticReason _videoReason(Object error) => error is CacheSearchException ? diagnosticCoreFailureReason(error.code)
    : error is TimeoutException ? DiagnosticReason.timeout : error is FileSystemException ? DiagnosticReason.io
    : error is FormatException ? DiagnosticReason.decode : DiagnosticReason.exception;
void _videoFailure(DiagnosticSpan? span, Object error) => _videoEnd(span,
    error is CacheSearchException && diagnosticCoreFailureIsCancellation(error.code) ? DiagnosticOutcome.cancelled
        : error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed, _videoReason(error));
void _videoJobEnd(DiagnosticSpan? span, JobProgress progress) {
  switch (progress.state) {
    case JobState.running: break;
    case JobState.done: _videoEnd(span, DiagnosticOutcome.succeeded);
    case JobState.cancelled: _videoEnd(span, DiagnosticOutcome.cancelled, DiagnosticReason.coreCancelled);
    case JobState.failed: _videoFailure(span, CacheSearchException(progress.errorCode ?? 'internal', ''));
  }
}

// A completed native report stays completed if a later local cleanup fails.
// The catch is observed independently by this invocation, not attributed to a task.
void _videoCaughtFailure(DiagnosticSpan? original, DiagnosticRecorder? recorder,
    DiagnosticSuboperation operation, Object error) {
  _videoFailure(original?.isOpen == true ? original : _videoSpan(recorder, operation), error);
}
