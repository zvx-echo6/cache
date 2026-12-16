import 'package:cache_search/cache_search.dart';
import 'package:cache_voice/prepare.dart' show PhoneOverride;

import '../roads/road_geo.dart' as geo;
import 'named_prompt.dart';
import 'street_names.dart';
import 'voice_guidance/voice_callouts.dart' show calloutNamePrompt;
import 'voice_guidance/voice_note.dart';
import 'voice_guidance/voice_wording.dart' show landmarkNamePrompt;

typedef VoiceNameHit = ({int id, int start, int end, String ipa});
typedef VoiceNamesReply = ({int generation, List<VoiceNameHit> hits});
typedef VoiceNamesResolver =
    Future<VoiceNamesReply?> Function(List<VoiceName> names);

/// One selected route and one delivered generation. A replaced cache is
/// detached immediately, even if lookups for it are still running.
class RouteVoiceNames {
  RouteVoiceNames(this.route, this.generation, this.resolve);

  final MapRoute route;
  final int generation;
  final VoiceNamesResolver resolve;
  final _requested = <VoiceName>{};
  final _hits = <VoiceName, List<VoiceNameHit>>{};
  bool _closed = false;

  void close() {
    _closed = true;
    _requested.clear();
    _hits.clear();
  }

  Future<void> prefetch(Iterable<NamedPrompt> prompts) async {
    if (_closed) return;
    final wanted = [
      for (final p in prompts)
        for (final r in p.ranges)
          if (_requested.add(r.name)) r.name,
    ];
    // The region call accepts at most 256 items. Keep the destination and the
    // first maneuvers in the first batch, and stop asking once superseded.
    const batchSize = 256;
    for (var i = 0; i < wanted.length && !_closed; i += batchSize) {
      final names = wanted.sublist(i, (i + batchSize).clamp(0, wanted.length));
      try {
        final reply = await resolve(names);
        if (_closed) return;
        if (reply == null || reply.generation != generation) {
          _requested.removeAll(wanted.skip(i));
          return;
        }
        for (final hit in reply.hits) {
          if (hit.id < 0 || hit.id >= names.length) continue;
          final name = names[hit.id];
          if (hit.start < 0 ||
              hit.end <= hit.start ||
              hit.end > name.text.length ||
              hit.ipa.isEmpty) {
            continue;
          }
          (_hits[name] ??= []).add(hit);
        }
      } catch (_) {
        // Regional data is optional. Leave this batch eligible for a future refresh.
        _requested.removeAll(wanted.skip(i));
        return;
      }
    }
  }

  Iterable<PhoneOverride> phonesFor(NamedPrompt prompt) sync* {
    for (final r in prompt.ranges) {
      final hits = _hits[r.name];
      if (hits == null) continue;
      final offset = r.start - r.sourceStart;
      for (final hit in hits) {
        final start = offset + hit.start, end = offset + hit.end;
        if (start >= r.start && end <= r.end) {
          yield PhoneOverride(start, end, hit.ipa);
        }
      }
    }
  }
}

Iterable<NamedPrompt> routeNamePrompts(MapRoute route) sync* {
  yield destinationPrompt(route);
  for (final m in route.maneuvers) {
    yield m.spokenPrompt;
    if (m.kind == 'offroad_follow' && m.followName != null) {
      yield followRoadPrompt(m.followName!, m.index, m.voicePoint);
    }
  }
}

Iterable<NamedPrompt> noteNamePrompts(Map<VoiceNote, GeoPoint> points) sync* {
  for (final MapEntry(key: note, value: point) in points.entries) {
    if (note.isLandmark) {
      yield landmarkNamePrompt(note, point);
    } else {
      yield calloutNamePrompt(note, point);
    }
  }
}

/// Use the actual place point first. For notes with only a distance along
/// the route, walk the route geometry once in increasing distance order.
Map<VoiceNote, GeoPoint> noteNamePoints(MapRoute route, List<VoiceNote> notes) {
  final points = <VoiceNote, GeoPoint>{};
  final along = <(double, VoiceNote)>[];
  for (final note in notes) {
    if (!note.isLandmark &&
        note.kind != VoiceNote.town &&
        note.kind != VoiceNote.scenery) {
      continue;
    }
    final place = note.place;
    final point = voiceNamePoint(place?.lat, place?.lon);
    if (point != null) {
      points[note] = point;
    } else {
      final at = note.atM ?? (note.isLandmark ? note.toM : null);
      if (at != null && at.isFinite && at >= 0) along.add((at, note));
    }
  }
  if (along.isEmpty) return points;
  final line = route.points;
  if (line.length < 2) return points;
  along.sort((a, b) => a.$1.compareTo(b.$1));
  var next = 0, start = 0.0;
  for (var i = 1; i < line.length && next < along.length; i++) {
    final a = line[i - 1], b = line[i];
    final length = geo.distanceM(geo.LL(a.lat, a.lon), geo.LL(b.lat, b.lon));
    if (length <= 0) continue;
    final end = start + length;
    // The core rounds note distances to metres, including the final point.
    while (next < along.length &&
        along[next].$1 <= end + (i == line.length - 1 ? 0.5 : 0)) {
      final (at, note) = along[next++];
      final t = ((at - start) / length).clamp(0.0, 1.0);
      final point = voiceNamePoint(
        a.lat + (b.lat - a.lat) * t,
        a.lon + (b.lon - a.lon) * t,
      );
      if (point != null) points[note] = point;
    }
    start = end;
  }
  return points;
}
