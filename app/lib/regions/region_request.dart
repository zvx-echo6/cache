import '../maps/geo.dart';
import 'offroad_catalogue.dart' show OffroadPack;

/// The requested parts of one region, used by both the local and linked records.
/// Inventory and job status are kept separately from these selections.
class RegionRequest {
  RegionRequest({
    this.routing = false,
    this.places = false,
    this.mapRequested = false,
    this.mapDeferred = false,
    List<RequestedOffroadPack>? offroad,
  }) : offroad = offroad ?? [];

  bool routing;
  bool places;

  /// Null preserves the inventory-based Map rule for older records.
  bool? mapRequested;
  bool mapDeferred;
  final List<RequestedOffroadPack> offroad;

  bool get isEmpty => !routing && !places && mapRequested != true && offroad.isEmpty;

  factory RegionRequest.fromJson(Map<String, dynamic> json) => RegionRequest(
    routing: json['routing'] == true,
    places: json['places'] == true,
    mapRequested: json['mapRequested'] as bool?,
    mapDeferred: json['mapDeferred'] == true,
    offroad: [
      for (final pack in (json['offroad'] as List? ?? const []))
        if (pack is Map) RequestedOffroadPack.fromJson(pack.cast<String, dynamic>()),
    ],
  );

  // Retain the field names older linked devices and local files already use.
  Map<String, dynamic> toJson() => {
    'routing': routing,
    'places': places,
    'mapRequested': ?mapRequested,
    if (mapDeferred) 'mapDeferred': true,
    if (offroad.isNotEmpty) 'offroad': [for (final pack in offroad) pack.toJson()],
  };
}

/// An off-road pack a region downloads: where it goes, where it comes from, and the size and SHA-256 it must have.
class RequestedOffroadPack {
  RequestedOffroadPack({required this.path, required this.name, required this.url, required this.bytes, required this.sha256, this.terrainBounds});

  factory RequestedOffroadPack.fromPack(OffroadPack p, {GeoBounds? terrainBounds}) => RequestedOffroadPack(
    path: p.relativePath(), name: p.name, url: p.url, bytes: p.bytes, sha256: p.sha256, terrainBounds: terrainBounds,
  );

  final String path;
  final String name;
  final String url;
  final int bytes;
  final String sha256;
  GeoBounds? terrainBounds;

  Map<String, dynamic> toJson() => {
    'path': path, 'name': name, 'url': url, 'bytes': bytes, 'sha256': sha256, 'terrainBounds': ?terrainBounds?.toJson(),
  };

  factory RequestedOffroadPack.fromJson(Map<String, dynamic> j) => RequestedOffroadPack(
    path: j['path'] as String? ?? '',
    name: j['name'] as String? ?? '',
    url: j['url'] as String? ?? '',
    bytes: (j['bytes'] as num?)?.toInt() ?? 0,
    sha256: j['sha256'] as String? ?? '',
    terrainBounds: j['terrainBounds'] is Map<String, dynamic> ? GeoBounds.fromJson(j['terrainBounds'] as Map<String, dynamic>) : null,
  );
}
