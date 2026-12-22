import '../maps/geo.dart';

/// One published off-road pack: a state or province (plus about 50 km), one file.
class OffroadPack {
  const OffroadPack({
    required this.id,
    required this.name,
    required this.bbox,
    required this.build,
    required this.url,
    required this.bytes,
    required this.sha256,
    this.country,
    this.landAccess,
  });

  final String id;
  final String name;

  /// [west, south, east, north]: the area the pack covers.
  final List<double> bbox;
  final String build;

  /// `offroad.sqlite`: its address, size and SHA-256 as served.
  final String url;
  final int bytes;
  final String sha256;
  final String? country;

  /// "us" (US land-access data used) or "none".
  final String? landAccess;

  GeoBounds get bounds => GeoBounds(south: bbox[1], west: bbox[0], north: bbox[3], east: bbox[2]);

  /// Where the pack lives under the off-road folder: `<build>/<id>/offroad.sqlite`, the layout the router reads.
  String relativePath() => '$build/$id/offroad.sqlite';

  /// The catalogue identity from the installed directory layout, including older builds.
  static String? idFromPath(String path) {
    final parts = path.split('/');
    return parts.length == 3 && _safe.hasMatch(parts[0]) && _safe.hasMatch(parts[1]) &&
        parts[2] == 'offroad.sqlite' ? parts[1] : null;
  }

  static OffroadPack? fromJson(Map<String, dynamic> j) {
    final file = ((j['files'] as Map?)?['offroad.sqlite'] as Map?)?.cast<String, dynamic>();
    final bbox = j['bbox'];
    if (file == null || bbox is! List || bbox.length != 4) return null;
    final url = file['url'], sha = file['sha256'], bytes = file['bytes'];
    final id = j['id'], build = j['build'];
    if (url is! String || sha is! String || bytes is! num || id is! String || build is! String) return null;
    // the id and build are folder names on the phone
    if (!_safe.hasMatch(id) || !_safe.hasMatch(build)) return null;
    return OffroadPack(
      id: id,
      name: (j['name'] as String?) ?? id,
      bbox: [for (final v in bbox) (v as num).toDouble()],
      build: build,
      url: url,
      bytes: bytes.toInt(),
      sha256: sha.toLowerCase(),
      country: j['country'] as String?,
      landAccess: j['land_access'] as String?,
    );
  }

  static final RegExp _safe = RegExp(r'^[a-z0-9][a-z0-9._-]*$');
}
