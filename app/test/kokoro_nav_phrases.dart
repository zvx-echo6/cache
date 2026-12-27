import 'dart:io';

import 'package:cache/nav/guidance.dart';
import 'package:cache/nav/units.dart';
import 'package:cache_search/cache_search.dart';

import 'nav_fakes.dart';

/// Every phrase the navigation voice can say that the app itself words: the prompts of [GuidanceEngine.promptsFor] over routes of
/// every way of travel (with an off-road leg), in both unit systems, with each of Valhalla's English instruction sentences
/// (`test/fixtures/valhalla_en_us_instructions.txt`) as a maneuver, the distances, durations, heights and compass words, and the
/// arrival line.
List<String> navigationPhrases() {
  final out = <String>[];
  final instructions = File('test/fixtures/valhalla_en_us_instructions.txt').readAsLinesSync().where((l) => l.trim().isNotEmpty).toList();
  for (final units in UnitSystem.values) {
    final fmt = Fmt(units);
    for (var m = 0; m <= 30000; m += 5) {
      out.add(fmt.spoken(m.toDouble()));
    }
    for (var s = 0; s <= 40 * 3600; s += 30) {
      out.add(fmt.spokenDuration(s));
    }
    for (var h = 0; h <= 3000; h += 5) {
      out.add(fmt.spokenHeight(h));
    }
    for (final c in ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW', null]) {
      out.add('head ${cardinalWord(c)}');
    }
    for (final mode in ['drive', 'walk', 'bike', 'offroad_foot', 'offroad_moto']) {
      for (final offroad in [false, true]) {
        final json = fakeRouteJson(mode: mode, offroad: offroad);
        final ms = (json['maneuvers'] as List).cast<Map<String, dynamic>>();
        // Valhalla's sentences take the place of the instruction of every road maneuver after the start, one route per sentence.
        for (var at = 0; at < instructions.length; at += 8) {
          final copy = {...json, 'maneuvers': [for (final m in ms) {...m}]};
          final mans = (copy['maneuvers'] as List).cast<Map<String, dynamic>>();
          for (var i = 0; i < mans.length; i++) {
            if (mans[i]['kind'] == 'road' && !(mans[i]['type'] as String).startsWith('destination')) {
              mans[i]['instruction'] = instructions[(at + i) % instructions.length];
            }
          }
          final route = MapRoute.fromJson(copy);
          final g = GuidanceEngine(fmt: fmt, mode: mode, destination: 'Cassia Regional Hospital', maneuvers: route.maneuvers);
          final plan = g.promptsFor(route);
          out.addAll(plan.opening);
          for (final group in plan.groups) {
            out.addAll(group.prompts);
          }
        }
      }
    }
  }
  out.addAll(instructions);
  out.add('Starting navigation to your destination.');
  out.add('You have arrived.');
  return out.toSet().toList();
}

/// The words of [phrases] (lower case, letters and apostrophes), each once, sorted. Numbers are not words here: they go through
/// espeak-ng whatever the lexicon holds.
List<String> wordsOf(Iterable<String> phrases) {
  final words = <String>{};
  for (final p in phrases) {
    for (final m in RegExp(r"(?<![0-9A-Za-z])[A-Za-z]+(?:'[A-Za-z]+)*(?![0-9A-Za-z])").allMatches(p)) {
      words.add(m[0]!.toLowerCase());
    }
  }
  return words.toList()..sort();
}
