import 'dart:math' as math;

import 'package:cache_search/cache_search.dart';

import '../groups/groups_map_state.dart';
import '../groups/groups_text.dart' show agoText, memberName;
import '../notebook/places.dart' show distanceM;
import 'saved_first.dart';

/// Search uses device-deduplicated group positions, including those hidden on the map.
List<MapPlace> memberSearchResults(String query, Iterable<MapMember> members, GeoPoint? near, DateTime now) {
  final matches = <(int, MapPlace)>[];
  for (final m in members) {
    final p = m.position;
    if (!p.hasPlace) continue;
    final match = savedMatch(m.name, query);
    final rawMatch = savedMatch(memberName(p.name), query);
    if (match == null && rawMatch == null) continue;
    final rank = math.min(match ?? 3, rawMatch ?? 3);
    final away = near == null ? null : distanceM(near.lat, near.lon, p.lat!, p.lon!);
    final close = away == null ? 0.5 : math.exp(-away / 25000);
    final age = agoText(p.at, now);
    matches.add((rank, MapPlace(
      id: 'member:${m.key}', ref: m.key, type: 'member', source: 'member', name: m.name, kind: 'Group',
      detail: [m.groupName, m.lastKnown ? 'Last known $age' : age, if (m.approximate) 'Approximate area'].join(' · '),
      lat: p.lat!, lon: p.lon!, distanceM: away, approximate: m.approximate, hidden: m.hidden,
      matched: rank <= 1 ? 'name' : 'text', score: 0.42 + 0.3 * close,
    )));
  }
  matches.sort((a, b) {
    final byName = a.$1.compareTo(b.$1);
    if (byName != 0) return byName;
    final byScore = b.$2.score.compareTo(a.$2.score);
    return byScore != 0 ? byScore : a.$2.id.compareTo(b.$2.id);
  });
  return [for (final m in matches.take(3)) m.$2];
}

/// After categories and exact towns, promote up to three personal name starts and up to
/// three exact public places. The remaining rows compete by relevance.
List<MapPlace> mapSearchResults(String query, List<MapPlace> saved, List<MapPlace> found, List<MapPlace> members) {
  if (found.length == 1 && found.first.isCoordinates) return found;
  String key(String name) => searchWords(name).join();
  final wanted = key(query);
  bool same(MapPlace a, MapPlace b) => key(a.name) == key(b.name)
      && distanceM(a.lat, a.lon, b.lat, b.lon) <= 10;
  final coreSaved = found.where((p) => p.isMine && p.matched == 'saved');
  final fallback = [
    for (final p in savedFirst(query, saved, const []))
      if (!coreSaved.any((f) => same(p, f))) p,
  ];
  final priority = <MapPlace>[];
  final exactPlaces = <MapPlace>[];
  final pins = <MapPlace>[];
  final own = <MapPlace>[];
  final ordinary = <MapPlace>[];
  final mirrors = [...coreSaved, ...fallback];
  for (final p in [...fallback, ...found, ...members]) {
    if (p.isCategory) {
      priority.add(p);
    } else if (p.type == 'town' && key(p.name) == wanted) {
      priority.add(p);
    } else if (p.type == 'place' && p.matched != 'saved' && !p.isMine && !p.isMember && mirrors.any((s) => same(s, p))) {
      continue;
    } else if ((p.matched == 'saved' || (p.isMine || p.isMember) && p.matched == 'name')
        && wanted.isNotEmpty && key(p.name).startsWith(wanted)) {
      (p.matched == 'saved' || p.ref?.startsWith('entry:') == true ? pins : own).add(p);
    } else if (p.type == 'place' && !p.isMine && !p.isMember && p.matched != 'saved' && key(p.name) == wanted) {
      exactPlaces.add(p);
    } else {
      ordinary.add(p);
    }
  }
  final lead = [...pins, ...own];
  final exact = exactPlaces.indexed.toList()..sort((a, b) {
    final distance = (a.$2.distanceM ?? double.infinity).compareTo(b.$2.distanceM ?? double.infinity);
    return distance != 0 ? distance : a.$1.compareTo(b.$1);
  });
  final lower = [...lead.skip(3), for (final (_, p) in exact.skip(3)) p, ...ordinary].indexed.toList()
    ..sort((a, b) {
      double score(MapPlace p) => p.matched == 'saved' && !p.isMine ? 0.57 : p.score;
      final byScore = score(b.$2).compareTo(score(a.$2));
      return byScore != 0 ? byScore : a.$1.compareTo(b.$1);
    });
  return [
    ...priority, ...lead.take(3), for (final (_, p) in exact.take(3)) p, for (final (_, p) in lower) p,
  ];
}
