import 'package:cache_search/cache_search.dart';

enum VoiceNameKind { road, place }

/// A name at its source, independent of where the wording puts it. Coordinates
/// and source distinguish even identical spellings on the same route.
typedef VoiceName = ({
  String source,
  VoiceNameKind kind,
  String text,
  GeoPoint point,
});

GeoPoint? voiceNamePoint(Object? lat, Object? lon) {
  if (lat is! num ||
      lon is! num ||
      !lat.isFinite ||
      !lon.isFinite ||
      lat.abs() > 90 ||
      lon.abs() > 180 ||
      (lat == 0 && lon == 0)) {
    return null;
  }
  return GeoPoint(lat.toDouble(), lon.toDouble());
}

/// A half-open UTF-16 range in a prompt. [sourceStart] tracks its offset in the
/// lookup text when prompt composition has trimmed one end of the name.
typedef NameRange = ({int start, int end, VoiceName name, int sourceStart});

final class NamedPrompt {
  NamedPrompt(this.text, Iterable<NameRange> ranges)
    : ranges = List.unmodifiable(ranges);
  const NamedPrompt.plain(this.text) : ranges = const [];

  factory NamedPrompt.name(
    String text,
    String source,
    VoiceNameKind kind,
    GeoPoint? point,
  ) {
    if (point == null || text.trim().isEmpty) return NamedPrompt.plain(text);
    return NamedPrompt(text, [
      (
        start: 0,
        end: text.length,
        name: (source: source, kind: kind, text: text, point: point),
        sourceStart: 0,
      ),
    ]);
  }

  final String text;
  final List<NameRange> ranges;

  NamedPrompt operator +(NamedPrompt next) => NamedPrompt(text + next.text, [
    ...ranges,
    for (final r in next.ranges)
      (
        start: text.length + r.start,
        end: text.length + r.end,
        name: r.name,
        sourceStart: r.sourceStart,
      ),
  ]);

  NamedPrompt wrap(String prefix, String suffix) =>
      NamedPrompt(prefix + text + suffix, [
        for (final r in ranges)
          (
            start: prefix.length + r.start,
            end: prefix.length + r.end,
            name: r.name,
            sourceStart: r.sourceStart,
          ),
      ]);

  NamedPrompt slice(int start, [int? stop]) {
    final end = stop ?? text.length;
    if (start == 0 && end == text.length) return this;
    return NamedPrompt(text.substring(start, end), [
      for (final r in ranges)
        if (start < end && r.start < end && r.end > start)
          (
            start: r.start.clamp(start, end) - start,
            end: r.end.clamp(start, end) - start,
            name: r.name,
            sourceStart:
                r.sourceStart + (start - r.start).clamp(0, r.end - r.start),
          ),
    ]);
  }

  NamedPrompt _initialCase(String Function(String) change) {
    if (text.isEmpty) return this;
    final first = change(text[0]);
    if (first.length != 1) return slice(1).wrap(first, '');
    return NamedPrompt(first + text.substring(1), ranges);
  }

  NamedPrompt asClause() {
    final start = text.length - text.trimLeft().length;
    final trimmed = text.trimRight();
    if (start >= trimmed.length) return const NamedPrompt.plain('');
    return slice(
      start,
      trimmed.endsWith('.') ? trimmed.length - 1 : trimmed.length,
    )._initialCase((s) => s.toLowerCase());
  }

  NamedPrompt capitalized() => _initialCase((s) => s.toUpperCase());

  NamedPrompt sentence() => text.isEmpty ? this : capitalized().wrap('', '.');

  NamedPrompt collapseSpacePairs() {
    if (!text.contains('  ')) return this;
    final pairs = '  '.allMatches(text).toList();
    int shifted(int offset) =>
        offset - pairs.where((m) => m.end <= offset).length;
    return NamedPrompt(text.replaceAll('  ', ' '), [
      for (final r in ranges)
        if (!pairs.any((m) => m.start < r.end && m.end > r.start))
          (
            start: shifted(r.start),
            end: shifted(r.end),
            name: r.name,
            sourceStart: r.sourceStart,
          ),
    ]);
  }
}

NamedPrompt destinationPrompt(MapRoute route) => NamedPrompt.name(
  route.destinationName,
  'destination',
  VoiceNameKind.place,
  voiceNamePoint(route.to['lat'], route.to['lon']),
);
