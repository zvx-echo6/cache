import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../notebook/notebook_model.dart';
import '../theme.dart';
import 'track_model.dart';

const emptyTracksGeoJson = <String, dynamic>{'type': 'FeatureCollection', 'features': <Object>[]};

/// A notebook edit can change which tracks are visible. Only new or changed
/// tracks need a geometry read, and zoom only changes the display copy.
class SavedTrackGeometryCache {
  Map<String, ({int revision, TrackGeometry geometry})> _entries = {};

  Iterable<TrackGeometry> get geometry => _entries.values.map((entry) => entry.geometry);

  Future<void> refresh(List<NbEntry> entries, Future<TrackGeometry> Function(String) load) async {
    final next = <String, ({int revision, TrackGeometry geometry})>{};
    for (final entry in entries) {
      final cached = _entries[entry.id];
      next[entry.id] = cached != null && cached.revision == entry.rev
          ? cached
          : (revision: entry.rev, geometry: await load(entry.id));
    }
    _entries = next;
  }
}

/// Preserve segment endpoints. Reduce the number of vertices only in display
/// copies, leaving the recorded coordinates intact for details and export.
List<TrackPoint> displayTrackPoints(List<TrackPoint> points, int limit) {
  if (points.length <= limit) return points;
  final stride = ((points.length - 1) / (limit - 1)).ceil();
  return [for (var i = 0; i < points.length - 1; i += stride) points[i], points.last];
}

Map<String, dynamic> trackGeoJson(Iterable<TrackGeometry> tracks, {int perSegment = 2000}) {
  final features = <Map<String, dynamic>>[];
  for (final track in tracks) {
    for (final segment in track.segments) {
      final points = displayTrackPoints(segment.points, perSegment);
      if (points.length < 2) continue;
      var coords = <List<double>>[[points.first.longitude, points.first.latitude]];
      void finish() {
        if (coords.length < 2) return;
        features.add({
          'type': 'Feature',
          'properties': {'entry': track.track.id},
          'geometry': {'type': 'LineString', 'coordinates': coords},
        });
      }
      for (var i = 1; i < points.length; i++) {
        final a = points[i - 1], b = points[i];
        final delta = b.longitude - a.longitude;
        if (delta.abs() > 180) {
          final edge = delta > 180 ? -180.0 : 180.0;
          final wrappedDelta = delta - 360 * delta.sign;
          if (wrappedDelta != 0) {
            final latitude = a.latitude + (b.latitude - a.latitude) * (edge - a.longitude) / wrappedDelta;
            coords.add([edge, latitude]);
            finish();
            coords = [[-edge, latitude]];
          } else {
            finish();
            coords = [[b.longitude, a.latitude]];
          }
        }
        coords.add([b.longitude, b.latitude]);
      }
      finish();
    }
  }
  return {'type': 'FeatureCollection', 'features': features};
}

typedef TrackBounds = ({double south, double west, double north, double east});

/// A minimal longitude arc across all segments. East may be beyond 180°;
/// this keeps an antimeridian crossing centred on the actual track.
TrackBounds? trackBounds(Iterable<TrackSegment> segments) {
  var south = 90.0, north = -90.0;
  final longitudes = <double>[];
  for (final segment in segments) {
    for (final p in segment.points) {
      south = math.min(south, p.latitude);
      north = math.max(north, p.latitude);
      longitudes.add(p.longitude);
    }
  }
  if (longitudes.isEmpty) return null;
  longitudes.sort();
  var west = longitudes.first, east = longitudes.last;
  var gap = west + 360 - east;
  for (var i = 1; i < longitudes.length; i++) {
    final nextGap = longitudes[i] - longitudes[i - 1];
    if (nextGap > gap) {
      gap = nextGap;
      west = longitudes[i];
      east = longitudes[i - 1] + 360;
    }
  }
  return (south: south, north: north, west: west, east: east);
}

class TrackPreview extends StatelessWidget {
  const TrackPreview({super.key, required this.geometry});
  final TrackGeometry geometry;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Semantics(
      image: true,
      label: 'Track preview with ${geometry.segments.length} segments',
      child: DecoratedBox(
        decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(12)),
        child: CustomPaint(
          painter: _TrackPainter(geometry, k.accent),
          child: const SizedBox(width: double.infinity, height: 176),
        ),
      ),
    );
  }
}

class _TrackPainter extends CustomPainter {
  _TrackPainter(this.geometry, this.color);
  final TrackGeometry geometry;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = trackBounds(geometry.segments);
    if (bounds == null || size.width < 36 || size.height < 36) return;
    double y(double lat) {
      final radians = lat.clamp(-85.05, 85.05) * math.pi / 180;
      return 180 / math.pi * math.log(math.tan(math.pi / 4 + radians / 2));
    }
    final south = y(bounds.south), north = y(bounds.north);
    final spanX = bounds.east - bounds.west, spanY = north - south;
    final scale = math.min(
      spanX == 0 ? double.infinity : (size.width - 36) / spanX,
      spanY == 0 ? double.infinity : (size.height - 36) / spanY,
    );
    final z = scale.isFinite ? scale : 1.0;
    Offset project(TrackPoint p) {
      final lon = p.longitude < bounds.west ? p.longitude + 360 : p.longitude;
      return Offset(size.width / 2 + (lon - bounds.west - spanX / 2) * z,
                    size.height / 2 - (y(p.latitude) - south - spanY / 2) * z);
    }
    final line = Paint()..color = color..strokeWidth = 3..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round..strokeCap = StrokeCap.round;
    final dot = Paint()..color = color;
    for (final segment in geometry.segments) {
      final points = displayTrackPoints(segment.points, 1600);
      if (points.isEmpty) continue;
      final first = project(points.first);
      final path = Path()..moveTo(first.dx, first.dy);
      for (final point in points.skip(1)) {
        final p = project(point);
        path.lineTo(p.dx, p.dy);
      }
      canvas.drawPath(path, line);
      canvas.drawCircle(first, 3, dot);
      canvas.drawCircle(project(points.last), 3, dot);
    }
  }

  @override
  bool shouldRepaint(_TrackPainter oldDelegate) => oldDelegate.geometry != geometry || oldDelegate.color != color;
}
