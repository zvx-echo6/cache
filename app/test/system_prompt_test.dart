import 'package:cache/chat/system_prompt.dart';
import 'package:cache/search/core_config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'dart:io';

import 'support/parity_fixtures.dart';

void main() {
  test(
    'compact prompt keeps grounding, citations, context and response guidance',
    () {
      final p = buildSystemPrompt();
      expect(p, contains('answer only from their results'));
      expect(p, contains('Search offline first'));
      expect(p, contains('current information is needed'));
      expect(p, contains('web search is unavailable'));
      expect(p, contains('Cite every sourced fact'));
      expect(p, contains("not in the user's sources"));
      expect(p, contains('data expired or was not downloaded'));
      expect(p, contains('small talk or feelings'));
      expect(p, contains('complete, practical answers'));
      expect(p, isNot(contains('Current local date')));
      expect(p, isNot(contains('current location')));
      expect(
        p,
        contains('Read a source only when its snippet is insufficient'),
      );
      expect(p, contains('answer directly without describing tool plans'));
    },
  );

  test('the system prompt is identical for any date and either location state: only the question line carries them', () {
    // buildSystemPrompt takes neither a date nor a location, so the saved prompt start cannot depend on them.
    for (final voice in [false, true]) {
      expect(buildSystemPrompt(voice: voice), buildSystemPrompt(voice: voice));
    }
    final days = [DateTime(2026, 10, 26, 9, 5), DateTime(2026, 10, 27, 10, 6), DateTime(2027, 1, 1, 23, 59)];
    final lines = <String>{};
    for (final day in days) {
      for (final loc in [true, false]) {
        final line = buildTimeLine(now: day, locationKnown: loc);
        lines.add(line);
        expect(buildSystemPrompt(), isNot(contains(line)));
      }
    }
    expect(lines, hasLength(6), reason: 'each date and location state gives its own question line');
  });

  test('the time line carries the date, clock time, offset and location state', () {
    final loc = buildTimeLine(now: DateTime(2026, 12, 27, 14, 20), locationKnown: true);
    expect(
      loc,
      matches(RegExp(
          r"^Local time: Sunday, 27 December 2026, 14:20 \(UTC[+-]\d\d:\d\d\)\. The phone's current location is known; "
          r"the tools use it when you leave the place out, so don't ask the person where they are\.$")),
    );
    final noLoc = buildTimeLine(now: DateTime(2026, 10, 29, 9, 5), locationKnown: false);
    expect(noLoc, matches(RegExp(r"^Local time: Thursday, 29 October 2026, 09:05 \(UTC[+-]\d\d:\d\d\)\. The phone's current location is not known\.$")));
    expect(withTimeLine('Local time: X', 'Q?'), 'Local time: X\n\nQ?');
  });

  test('frozen with the harness port: the system prompt is the old one without its date and location lines', () {
    // The fixtures keep the old full prompt; the stable prompt is its first five lines (the last two were the date and location).
    List<String> head(String name) => parityText(name).split('\n').take(5).toList();
    expect(buildSystemPrompt(), head('system-date-loc-text.txt').join('\n'));
    expect(buildSystemPrompt(voice: true), [...head('system-date-noloc-voice.txt'), kVoiceLine].join('\n'));
  });

  test(
    'the prompt stays compact apart from the Maps handoff',
    () {
      for (final loc in [true, false]) {
        for (final voice in [false, true]) {
          final baseline = parityText(
            'system-${loc ? 'loc' : 'noloc'}-${voice ? 'voice' : 'text'}.txt',
          );
          final compact = buildSystemPrompt(voice: voice);
          const mapsHandoff = 'Never give directions, routes or travel times: name the place and cite it, '
              'and the person taps it to open it in Maps for directions. ';
          expect(compact, contains(mapsHandoff));
          expect(compact.replaceFirst(mapsHandoff, '').length, lessThan(baseline.length));
          expect(compact.contains(kVoiceLine), voice);
        }
      }
    },
  );

  test('the voice line is the last line, only in voice mode', () {
    final text = buildSystemPrompt();
    final voice = buildSystemPrompt(voice: true);
    expect(text, isNot(contains(kVoiceLine)));
    expect(voice, '$text\n$kVoiceLine');
    expect(
      kVoiceLine,
      'The user is talking to you by voice and will hear your answer read aloud: keep it short, two to four plain spoken sentences, '
      'with no tables, lists, headings or links. Keep the citation numbers; they are not read aloud.',
    );
  });

  test('isoWithOffset has the local offset', () {
    expect(
      isoWithOffset(DateTime(2026, 10, 26, 9, 5, 7)),
      matches(RegExp(r'^2026-10-26T09:05:07[+-]\d\d:\d\d$')),
    );
  });

  test(
    'core config points at the region downloads, never a hand-placed packs folder',
    () {
      final dir = Directory.systemTemp.createTempSync('cfg');
      try {
        final files = Directory('${dir.path}/files')..createSync();
        final support = Directory('${dir.path}/support')..createSync();
        // Nothing installed: routing is still configured, on the region engine's folder (an empty tiles).
        expect(
          ((buildCoreExtras(filesDir: files, supportDir: support)['routing']
                  as Map)['valhalla']
              as Map)['tiles'],
          '',
        );
        Directory(
          '${files.path}/packs/idaho/valhalla',
        ).createSync(recursive: true);
        File('${files.path}/packs/idaho/places.sqlite').writeAsStringSync('');
        File(
          '${files.path}/packs/idaho/valhalla/tiles.tar',
        ).writeAsStringSync('');
        final c = buildCoreExtras(filesDir: files, supportDir: support);
        expect(
          (c['places'] as Map)['packs'],
          isEmpty,
          reason: 'hand-placed packs are not read: places come from regions',
        );
        expect(
          ((c['routing'] as Map)['valhalla'] as Map)['shim'],
          'libvalhalla_shim.so',
        );
        expect((c['routing'] as Map)['offroad'], {
          'dir': '${support.path}/regions/offroad',
        });
        expect((c['live'] as Map)['sources_dir'], '${files.path}/live-defs');
      } finally {
        dir.deleteSync(recursive: true);
      }
    },
  );
}
