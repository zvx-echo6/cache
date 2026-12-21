import 'dart:math' as math;

import 'package:cache_search/cache_search.dart';

import '../groups/groups_map_state.dart';
import '../groups/groups_text.dart' show agoText, memberName;
import '../notebook/places.dart' show distanceM;
import 'saved_first.dart';

/// Search uses the visible, device-deduplicated locations that the map draws.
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
    matches.add((rank, MapPlace(
      id: 'member:${m.key}', ref: m.key, type: 'member', source: 'member', name: m.name, kind: 'Group',
      detail: [m.groupName, agoText(p.at, now), if (m.approximate) 'Approximate area'].join(' · '),
      lat: p.lat!, lon: p.lon!, distanceM: away, approximate: m.approximate,
      matched: rank == 0 ? 'name' : 'text', score: 0.42 + 0.3 * close,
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

/// Core results already carry personal-name priority. Place an exact member after those names,
/// let partial member matches compete with other results, and prefer an entry card for a saved pin.
List<MapPlace> mapSearchResults(String query, List<MapPlace> saved, List<MapPlace> found, List<MapPlace> members) {
  if (found.length == 1 && found.first.isCoordinates) return found;
  bool same(MapPlace a, MapPlace b) => searchWords(a.name).join() == searchWords(b.name).join()
      && distanceM(a.lat, a.lon, b.lat, b.lon) <= 10;
  final savedRows = [
    ...found.where((p) => p.isMine && p.matched == 'saved'),
    for (final p in savedFirst(query, saved, const []))
      if (!found.any((f) => f.isMine && f.matched == 'saved' && same(p, f))) p,
  ];
  final ownNames = <MapPlace>[];
  final other = <MapPlace>[];
  for (final p in found) {
    if (savedRows.any((s) => same(s, p))) continue;
    if (p.isMine && p.matched == 'name') {
      ownNames.add(p);
    } else {
      other.add(p);
    }
  }
  final partial = members.where((m) => m.matched != 'name').toList()
    ..sort((a, b) => b.score.compareTo(a.score));
  var i = 0;
  final ordinary = <MapPlace>[];
  for (final p in other) {
    if (!p.isCategory) {
      while (i < partial.length && partial[i].score > p.score) {
        ordinary.add(partial[i++]);
      }
    }
    ordinary.add(p);
  }
  return [
    ...savedRows, ...ownNames, ...members.where((m) => m.matched == 'name'), ...ordinary, ...partial.skip(i),
  ];
}
