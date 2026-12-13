import 'dart:convert';
import 'dart:io';

import '../../app_fs.dart';

/// The places the person said were the wrong landmark ("Landmark was wrong" in the drive summary): kept on this phone, never
/// synced, and only for the places build they were hidden under. When the places data is updated to a new build the list is
/// cleared, so a place that was fixed or renamed in the new data can be used again.
class VoiceHiddenPlaces {
  VoiceHiddenPlaces({Directory? dirOverride}) : _dir = dirOverride ?? testDir;

  /// Tests: the folder every store uses when none is given.
  static Directory? testDir;

  static const String fileName = 'voice_hidden_places.json';

  final Directory? _dir;
  String? _build;
  final Set<String> _ids = {};
  bool _loaded = false;

  AppFs get _fs => createAppFs(supportOverride: _dir);

  Future<void> _load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final text = await _fs.readString(AppRoot.support, fileName);
      if (text == null) return;
      final j = jsonDecode(text);
      if (j is Map) {
        _build = j['build'] is String ? j['build'] as String : null;
        _ids.addAll([for (final x in (j['ids'] is List ? j['ids'] as List : const [])) if (x is String) x]);
      }
    } catch (_) {
      // A damaged file is as if there were none.
    }
  }

  Future<void> _save() async {
    try {
      await _fs.writeString(AppRoot.support, fileName, jsonEncode({'build': _build, 'ids': _ids.toList()..sort()}));
    } catch (_) {}
  }

  /// The ids hidden under places build [build] (the places data now on the phone). A different build clears the list. When the
  /// build is not known (null) nothing is cleared and the stored ones are used.
  Future<Set<String>> idsFor(String? build) async {
    await _load();
    if (build != null && _build != null && _build != build) {
      _ids.clear();
      _build = build;
      await _save();
    } else if (build != null && _build == null && _ids.isNotEmpty) {
      // Ids from before the build was known belong to the build on the phone now.
      _build = build;
      await _save();
    }
    return {..._ids};
  }

  /// Hides a place until the next places update.
  Future<void> hide(String placeId, {String? build}) async {
    await _load();
    if (build != null && _build != null && _build != build) _ids.clear();
    _build = build ?? _build;
    if (_ids.add(placeId) || build != null) await _save();
  }

  /// Whether the place is hidden (loaded ids only; call [idsFor] first).
  bool isHidden(String placeId) => _ids.contains(placeId);
}
