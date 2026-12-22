import 'package:cache_search/cache_search.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import 'voice_guidance/voice_note.dart';

/// The map's three calls to the core, behind a seam so the screens and tests do not need a native library. The real one is
/// [CoreMapBackend] (cs_map_search, cs_map_route, cs_map_progress); tests give a fake.
abstract class MapBackend {
  /// True when the core can search and route (a places pack and the routing data are installed and the core is new enough).
  bool get available;

  Future<MapSearchResponse> search(String query, {GeoPoint? near, int limit, bool meaning});

  /// The place the places build linked a base-map chip to, by what the chip's tile carries: its `kind`, name and point. No place when
  /// the build has no link for it (no guessing: the card then says there are no other details). `linksPresent` false: the places data
  /// is from before the links (see [MapPoiLink]).
  Future<MapPoiLink> poiLink({required String kind, required String name, required double lat, required double lon});

  /// The complete route; [from] is where to start (the app sends its own GPS fix). A route that cannot be made comes back
  /// with `ok` false and its errors. [driveChoice] probes installed roads for alternatives to the next stop.
  Future<MapRoute> route({Map<String, dynamic>? from, required Map<String, dynamic> to, List<Map<String, dynamic>> via, String mode, String? landAccess, int alternatives, bool avoidHighways, bool avoidTolls, bool driveChoice = false, String? baseRouteId});

  Future<MapProgress> progress(MapRoute route, {required double lat, required double lon, double? accuracyM, DateTime? now, bool reset, bool sendRoute});

  /// The voice notes for a route (turn and arrival landmarks): the core's `map_voice_notes`. [departEpochS] is when the trip starts, in
  /// Unix seconds. [travel] is drive, bike, walk, offroad_drive or offroad_foot. [hiddenPlaceIds] are places the user hid. No notes
  /// (an empty list, never an error) when the core has nothing for the route or its answer cannot be read.
  Future<List<VoiceNote>> voiceNotes(MapRoute route, {required int departEpochS, String travel, List<String> hiddenPlaceIds});

  /// Saves a place to the user's saved places.
  Future<void> savePlace({required String name, required double lat, required double lon, String? label});

  /// The user's saved places.
  Future<List<SavedPlaceRecord>> savedPlaces();

  /// Removes a saved place by its key.
  Future<void> deletePlace(String key);

  /// Lets go of the road router and its tile cache (native memory a route leaves in use); the next route opens it again. Called
  /// once guidance is over and no route is on screen. True when there was a router to let go.
  Future<bool> releaseRouter();
}

/// The query as the phone's embedder (bge-m3) makes it, or null when the embedder is not loaded: the core then searches by
/// keywords and says so.
typedef QueryEmbedder = Future<MapQueryVector?> Function(String text);

/// [MapBackend] on the search core.
class CoreMapBackend implements MapBackend {
  CoreMapBackend(this._core, {this.embedder, bool Function()? isAvailable}) : _isAvailable = isAvailable ?? (() => true);

  final SearchCore Function() _core;
  final QueryEmbedder? embedder;
  final bool Function() _isAvailable;
  int _mapSearchGeneration = 0;

  @override
  bool get available => _isAvailable();

  @override
  Future<MapSearchResponse> search(String query, {GeoPoint? near, int limit = 10, bool meaning = true}) =>
      _search(query, near: near, limit: limit, meaning: meaning, mapItems: false);

  /// The Maps field includes sources that the shared Home and map-label lookup do not request.
  Future<MapSearchResponse> searchMap(String query, {GeoPoint? near, required int limit, required bool meaning}) =>
      _search(query, near: near, limit: limit, meaning: meaning, mapItems: true);

  Future<void> releaseMapSearch() async {
    _mapSearchGeneration++;
    try {
      await _core().releaseMapSearch();
    } catch (_) {
      // Older cores do not provide a layer index to release.
    }
  }

  Future<MapSearchResponse> _search(String query, {GeoPoint? near, required int limit, required bool meaning, required bool mapItems}) async {
    final generation = _mapSearchGeneration;
    MapQueryVector? vector;
    if (meaning && embedder != null && query.trim().isNotEmpty) {
      try {
        vector = await embedder!(query);
      } catch (_) {
        vector = null;
      }
    }
    if (mapItems && generation != _mapSearchGeneration) {
      return MapSearchResponse(query: query, kind: 'text', meaning: 'off', results: const []);
    }
    final core = _core();
    try {
      return await core.mapSearch(query, near: near, limit: limit, meaning: meaning, queryVector: vector, mapItems: mapItems);
    } on CacheSearchException catch (e) {
      if (!mapItems || e.code != 'bad_json' || !e.message.contains('map_items: not allowed')) rethrow;
      // An older server still answers the same field with its original results.
      return core.mapSearch(query, near: near, limit: limit, meaning: meaning, queryVector: vector);
    }
  }

  @override
  Future<MapPoiLink> poiLink({required String kind, required String name, required double lat, required double lon}) =>
      _core().mapPoiLink(kind: kind, name: name, lat: lat, lon: lon);

  @override
  Future<MapRoute> route({Map<String, dynamic>? from, required Map<String, dynamic> to, List<Map<String, dynamic>> via = const [], String mode = 'drive', String? landAccess, int alternatives = 2, bool avoidHighways = false, bool avoidTolls = false, bool driveChoice = false, String? baseRouteId}) =>
      _core().mapRoute(from: from, to: to, via: via, mode: mode, landAccess: landAccess, alternatives: alternatives, avoidHighways: avoidHighways, avoidTolls: avoidTolls, driveChoice: driveChoice, baseRouteId: baseRouteId);

  @override
  Future<MapProgress> progress(MapRoute route, {required double lat, required double lon, double? accuracyM, DateTime? now, bool reset = false, bool sendRoute = false}) =>
      _core().mapProgress(route, lat: lat, lon: lon, accuracyM: accuracyM, now: now, reset: reset, sendRoute: sendRoute);

  @override
  Future<List<VoiceNote>> voiceNotes(MapRoute route, {required int departEpochS, String travel = 'drive', List<String> hiddenPlaceIds = const []}) async {
    try {
      final reply = await _core().mapVoiceNotes(route, departEpochS: departEpochS, travel: travel, hiddenPlaceIds: hiddenPlaceIds);
      return VoiceNote.listFromJson(reply);
    } catch (e) {
      debugPrint('voice notes: the core gave none: $e');
      return const [];
    }
  }

  @override
  Future<void> savePlace({required String name, required double lat, required double lon, String? label}) async {
    await _core().savePlace(name: name, lat: lat, lon: lon, label: label);
  }

  @override
  Future<List<SavedPlaceRecord>> savedPlaces() => _core().savedPlaces();

  @override
  Future<void> deletePlace(String key) => _core().deleteSavedPlace(key);

  @override
  Future<bool> releaseRouter() => _core().releaseRouter();
}
