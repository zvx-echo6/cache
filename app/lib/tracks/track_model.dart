/// The checkpoint shared by Maps and Places. Geometry is loaded separately.
class TrackSummary {
  TrackSummary.fromJson(Map json)
      : id = json['id'] as String,
        state = json['state'] as String,
        startedLocal = json['started_local'] as String,
        checkpoint = DateTime.fromMillisecondsSinceEpoch(json['checkpoint_ms'] as int, isUtc: true),
        ended = json['ended_ms'] == null ? null :
            DateTime.fromMillisecondsSinceEpoch(json['ended_ms'] as int, isUtc: true),
        active = Duration(milliseconds: json['active_ms'] as int),
        sampling = TrackSampling.values.byName(json['sampling'] as String),
        reason = json['reason'] as String?,
        timing = json['timing'] as String? ?? 'recorded',
        epoch = json['epoch'] as int,
        count = json['count'] as int,
        lineCount = json['lines'] as int,
        timedCount = json['timed'] as int,
        metres = (json['metres'] as num).toDouble(),
        partial = json['partial'] == true,
        ascent = (json['ascent'] as num?)?.toDouble(),
        descent = (json['descent'] as num?)?.toDouble(),
        heightPartial = json['height_partial'] == true;

  final String id, state, startedLocal;
  final DateTime checkpoint;
  final DateTime? ended;
  final Duration active;
  final TrackSampling sampling;
  final String? reason;
  final String timing;
  bool get timeEstimated => timing == 'estimated' || timing == 'incomplete';
  final int epoch, count, lineCount, timedCount;
  final double metres;
  final bool partial;
  final double? ascent, descent;
  final bool heightPartial;

  bool get recording => state == 'recording';
  bool get hasLine => lineCount > 0;
  Duration get elapsed {
    final duration = (ended ?? checkpoint).difference(DateTime.parse(startedLocal));
    return duration < active ? active : duration;
  }

  double? get secondsPerMetre =>
      !partial && timing != 'unknown' && timing != 'incomplete' && metres >= 50 && active > Duration.zero ? active.inMilliseconds / (1000 * metres) : null;
}

enum TrackSampling { balanced, detail, saver }

class TrackPoint {
  const TrackPoint({
    required this.latitude,
    required this.longitude,
    this.time,
    this.elapsed,
    this.accuracy,
    this.deviceAltitude,
    this.verticalAccuracy,
    this.elevation,
    this.heightSource,
    this.heightReference,
  });

  TrackPoint.fromJson(Map json)
      : latitude = (json['lat'] as num).toDouble(),
        longitude = (json['lon'] as num).toDouble(),
        time = json['time_ms'] == null ? null :
            DateTime.fromMillisecondsSinceEpoch(json['time_ms'] as int, isUtc: true),
        elapsed = json['elapsed_ms'] == null ? null : Duration(milliseconds: json['elapsed_ms'] as int),
        accuracy = (json['accuracy'] as num?)?.toDouble(),
        deviceAltitude = (json['device_altitude'] as num?)?.toDouble(),
        verticalAccuracy = (json['vertical_accuracy'] as num?)?.toDouble(),
        elevation = (json['elevation'] as num?)?.toDouble(),
        heightSource = json['height_source'] as String?,
        heightReference = json['height_reference'] as String?;

  final double latitude, longitude;
  final DateTime? time;
  final Duration? elapsed;
  final double? accuracy, deviceAltitude, verticalAccuracy, elevation;
  final String? heightSource, heightReference;

  Map<String, Object?> toJson() => {
    'lat': latitude, 'lon': longitude, 'time_ms': time?.millisecondsSinceEpoch,
    'elapsed_ms': elapsed?.inMilliseconds, 'accuracy': accuracy, 'device_altitude': deviceAltitude,
    'vertical_accuracy': verticalAccuracy, 'elevation': elevation, 'height_source': heightSource,
    'height_reference': heightReference,
  };
}

typedef TrackSegment = ({String reason, List<TrackPoint> points});

class TrackGeometry {
  const TrackGeometry(this.track, this.segments, {this.firstContinues = false});

  TrackGeometry.fromJson(Map json)
      : firstContinues = json['first_continues'] == true,
        track = TrackSummary.fromJson(json['track'] as Map),
        segments = [
          for (final segment in json['segments'] as List)
            (reason: segment['reason'] as String,
              points: [for (final point in segment['points'] as List) TrackPoint.fromJson(point as Map)]),
        ];

  final TrackSummary track;
  final List<TrackSegment> segments;
  final bool firstContinues;
}
