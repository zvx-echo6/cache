import 'dart:isolate';

import '../maps/layers/layer_engine.dart';
import '../nav/elevation/elevation_profile.dart';
import '../nav/elevation/route_sampler.dart';
import '../notebook/places.dart' show distanceM;
import 'track_model.dart';

typedef TrackElevation = ({
  List<({int seq, double metres})> terrain,
  double? ascent,
  double? descent,
  bool partial,
});

/// Resolve installed heights off the main isolate, once at save. The loopback
/// route's local flag rules out any provider call on a cache miss.
Future<TrackElevation> trackElevation(LayerEngine engine, List<TrackSegment> segments) {
  final layer = engine.ready ? engine.profileElevation : null;
  final url = layer == null ? null : engine.tilesUrl(layer.id);
  final uri = url == null ? null : Uri.tryParse(url.replaceAll(RegExp(r'\{[zxy]\}'), '0'));
  final local = uri?.host == '127.0.0.1' && uri!.port != 0;
  final path = local ? '$url${url!.contains('?') ? '&' : '?'}local=1' : null;
  final zoom = layer?.profileZoom ?? 12;
  return Isolate.run(() => _read(segments, path, zoom));
}

Future<TrackElevation> _read(List<TrackSegment> segments, String? url, int zoom) async {
  final tiles = url == null ? null : LocalServerDemTiles(url, timeout: const Duration(milliseconds: 500));
  try {
    return await trackElevationTotals(segments, tiles: tiles, zoom: zoom);
  } finally {
    tiles?.close();
  }
}

Future<TrackElevation> trackElevationTotals(List<TrackSegment> segments, {DemTiles? tiles, int zoom = 12}) async {
  final deadline = Stopwatch()..start();
  final terrain = <({int seq, double metres})>[];
  var sequence = 0;
  final window = tiles == null ? null : DemGridWindow(tiles, zoom);
  var ascent = 0.0, descent = 0.0;
  var partial = false, measured = false;
  for (final segment in segments) {
    final points = segment.points;
    var offset = 0.0;
    final distances = <double>[];
    for (var i = 0; i < points.length; i++) {
      if (i > 0) {
        final a = points[i - 1], b = points[i];
        offset += distanceM(a.latitude, a.longitude, b.latitude, b.longitude);
      }
      distances.add(offset);
    }
    final heights = [for (final p in points) p.elevation ?? double.nan];
    final sources = [for (final p in points) (p.heightSource, p.heightReference)];
    if (tiles != null) {
      var i = 0;
      while (i < points.length) {
        if (heights[i].isFinite) {
          i++;
          continue;
        }
        final start = i++;
        while (i < points.length && !heights[i].isFinite) {
          i++;
        }
        if (i - start < 3 || deadline.elapsed > const Duration(seconds: 8)) continue;
        for (var at = start; at < i && deadline.elapsed < const Duration(seconds: 8); at += 128) {
          final end = (at + 128).clamp(at, i);
          final sampled = await sampleHeights([
            for (var j = at; j < end; j++)
              (lat: points[j].latitude, lon: points[j].longitude, distM: distances[j]),
          ], tiles, zoom: zoom, window: window);
          for (var j = at; j < end; j++) {
            final height = sampled[j - at];
            if (!height.isFinite) continue;
            heights[j] = height;
            sources[j] = ('terrain', 'msl');
            terrain.add((seq: sequence + j, metres: height));
          }
        }
      }
    }
    var i = 0;
    while (i < points.length) {
      if (!heights[i].isFinite) {
        partial |= points.length > 1;
        i++;
        continue;
      }
      final start = i++;
      while (i < points.length && heights[i].isFinite && sources[i] == sources[start]) {
        i++;
      }
      if (start > 0 && heights[start - 1].isFinite) partial = true;
      if (i - start < 2) continue;
      final totals = climbAndDescent(smoothProfile(distances.sublist(start, i), heights.sublist(start, i)));
      ascent += totals.climb;
      descent += totals.descent;
      measured = true;
    }
    sequence += points.length;
  }
  return (terrain: terrain, ascent: measured ? ascent : null, descent: measured ? descent : null, partial: partial);
}
