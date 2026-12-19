import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../app_fs_base.dart';
import '../sharing/groups_models.dart';

/// What the player remembers on this device (never synced; kept beside the app's other files, not in the shared videos folder):
/// where each video was left, and the last captions choice.
class VideoPrefs {
  /// Kept in [file]; null keeps it in memory only (tests). A browser keeps it through [fs] in the support folder on the server,
  /// as `video-prefs.json` (the phone's file name), so every browser of that server shares it.
  VideoPrefs({this.file, this.fs});

  final File? file;
  final AppFs? fs;

  /// The prefs file's name in the support folder.
  static const String fileName = 'video-prefs.json';

  /// At most this many videos keep a place; the oldest goes first.
  static const int maxPositions = 300;

  /// A place this close to the end is not kept (the video was watched).
  static const Duration endMargin = Duration(seconds: 10);

  /// A place this close to the start is not worth resuming.
  static const Duration minResume = Duration(seconds: 5);

  Future<Set<GroupVideoKey>> applyGroupDeletes(
    GroupSyncUpdate update, {
    Set<GroupVideoKey> locallySaved = const {},
    Directory? videosRoot,
  }) async {
    if (!update.snapshot.enabled || !update.snapshot.available) return const {};
    final removed = {
      for (final video in update.removedVideos.difference(locallySaved))
        if (!_hasLocalVideo(videosRoot, video.$1, video.$2)) video,
    };
    if (removed.isEmpty) return removed;
    await load();
    for (final (instance, uuid) in removed) {
      clearPosition(keyOf(instance: instance, uuid: uuid));
    }
    await _writing;
    return removed;
  }

  static bool _hasLocalVideo(Directory? root, String instance, String uuid) {
    if (root == null) return false;
    if (!root.existsSync()) return true;
    bool isSegment(String value) => value.isNotEmpty && value != '.' && value != '..' && !value.contains(r'\') && !value.contains('/');
    return isSegment(instance) && isSegment(uuid) &&
        File('${root.path}/downloads/$instance/$uuid/manifest.json').existsSync();
  }

  final Map<String, ({int ms, String at})> _positions = {};
  String? _captions;
  bool _loaded = false;
  Future<void>? _writing;
  bool _dirty = false;

  /// Reads the file once; a missing or damaged file is an empty record.
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final f = file;
    final fs = this.fs;
    if (f == null && fs == null) return;
    try {
      final text = f != null ? await f.readAsString() : await fs!.readString(AppRoot.support, fileName);
      if (text == null) return;
      final j = jsonDecode(text) as Map<String, dynamic>;
      final p = (j['positions'] as Map?)?.cast<String, dynamic>() ?? const {};
      for (final e in p.entries) {
        final v = (e.value as Map).cast<String, dynamic>();
        _positions[e.key] = (ms: (v['ms'] as num).toInt(), at: (v['at'] ?? '') as String);
      }
      final c = j['captions'];
      _captions = c is String ? c : null;
      final q = j['quality'];
      _qualityChoice = q is String ? q : null;
    } catch (_) {}
  }

  /// The key of a video: a PeerTube video by its site and id (the saved copy and the stream share it), a ZIM video by its address.
  static String keyOf({String? instance, required String uuid}) => instance == null ? uuid : 'pt:$instance/$uuid';

  /// Where [key] was left, or null.
  Duration? positionOf(String key) {
    final p = _positions[key];
    return p == null ? null : Duration(milliseconds: p.ms);
  }

  /// Keeps [position] for [key]; within [endMargin] of [duration] (or under [minResume]) the place is cleared instead.
  void setPosition(String key, Duration position, Duration duration) {
    if (position < minResume || (duration > Duration.zero && position >= duration - endMargin)) {
      clearPosition(key);
      return;
    }
    final had = _positions.remove(key);
    _positions[key] = (ms: position.inMilliseconds, at: DateTime.now().toUtc().toIso8601String());
    while (_positions.length > maxPositions) {
      _positions.remove(_positions.keys.first);
    }
    if (had?.ms != position.inMilliseconds) _save();
  }

  void clearPosition(String key) {
    if (_positions.remove(key) != null) _save();
  }

  /// The last stream quality chosen: null when never chosen, "auto", or a resolution ("720").
  String? get quality => _qualityChoice;
  String? _qualityChoice;

  set quality(String? choice) {
    if (_qualityChoice == choice) return;
    _qualityChoice = choice;
    _save();
  }

  /// The last captions choice: null when never chosen (captions start off), "off", or a language code.
  String? get captions => _captions;

  set captions(String? choice) {
    if (_captions == choice) return;
    _captions = choice;
    _save();
  }

  void _save() {
    if (file == null && fs == null) return;
    _dirty = true;
    _writing ??= _write();
  }

  Future<void> _write() async {
    try {
      while (_dirty) {
        _dirty = false;
        final body = jsonEncode({
          'version': 1,
          'captions': _captions,
          'quality': _qualityChoice,
          'positions': {for (final e in _positions.entries) e.key: {'ms': e.value.ms, 'at': e.value.at}},
        });
        final fs = this.fs;
        if (file == null && fs != null) {
          await fs.writeStringAtomic(AppRoot.support, fileName, body);
          continue;
        }
        final f = file!;
        await f.parent.create(recursive: true);
        final tmp = File('${f.path}.tmp');
        await tmp.writeAsString(body, flush: true);
        await tmp.rename(f.path);
      }
    } catch (_) {
      // A place not kept is not worth an error.
    } finally {
      _writing = null;
    }
  }

  /// Waits for a pending write (tests).
  Future<void> flush() async => _writing;
}
