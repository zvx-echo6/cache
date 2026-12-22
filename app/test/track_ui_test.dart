import 'package:cache/location/position_source.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/notebook/notebook_model.dart';
import 'package:cache/theme.dart';
import 'package:cache/tracks/track_map.dart';
import 'package:cache/tracks/track_model.dart';
import 'package:cache/tracks/track_recorder.dart';
import 'package:cache/tracks/track_strip.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/notebook_fake.dart';

const fmt = Fmt(UnitSystem.metric);

TrackSummary summary({bool partial = false, String id = 'track'}) => TrackSummary.fromJson({
  'id': id, 'state': 'paused', 'reason': 'interrupted',
  'started_local': '2026-12-21T15:00:00-07:00', 'checkpoint_ms': 1797890520000,
  'active_ms': 120000, 'epoch': 1, 'sampling': 'balanced', 'count': 4,
  'lines': 2, 'timed': 4, 'metres': 200, 'partial': partial, 'ascent': 2, 'descent': 0,
});

class _Recorder extends TrackRecorder {
  _Recorder() : super(
    backend: FakeNotebookBackend(), position: GeolocatorSource(), stream: (_) => const Stream.empty(),
    serviceChanges: () => const Stream.empty(), foreground: () => true, android: true, ios: false,
  );

  int saves = 0;
  @override
  Future<void> stop() async => saves++;
}

void main() {
  test('time pace uses metres and active time and is hidden for a partial track', () {
    expect(trackPace(fmt, summary()), '10:00/km');
    expect(trackPace(fmt, summary(partial: true)), '—');
  });

  test('display splits the antimeridian and each recorded gap', () {
    const segments = [
      (reason: 'start', points: [
        TrackPoint(latitude: 42, longitude: 179.8), TrackPoint(latitude: 42.1, longitude: -179.9),
      ]),
      (reason: 'gap', points: [
        TrackPoint(latitude: 42.3, longitude: 179.6), TrackPoint(latitude: 42.4, longitude: 179.9),
      ]),
      (reason: 'resume', points: [TrackPoint(latitude: 42.6, longitude: 179.9)]),
    ];
    final bounds = trackBounds(segments)!;
    expect(bounds.east - bounds.west, closeTo(.5, 1e-4));
    final features = trackGeoJson([TrackGeometry(summary(), segments)])['features'] as List;
    expect(features, hasLength(3));
    final first = features[0]['geometry']['coordinates'] as List;
    final second = features[1]['geometry']['coordinates'] as List;
    expect(first.last[0], 180);
    expect(second.first[0], -180);
    expect(first.last[1], second.first[1]);
    expect(features[2]['properties']['entry'], 'track');
  });

  test('saved tracks load geometry only for new or revised entries across zoom bands', () async {
    final cache = SavedTrackGeometryCache();
    final reads = <String>[];
    NbEntry entry(String id, {int rev = 1}) => NbEntry.fromJson({
      'id': id, 'notebook_id': 'tracks', 'occurred_at': '2026-12-21T15:00:00-07:00', 'rev': rev,
    });
    Future<TrackGeometry> load(String id) async {
      reads.add(id);
      return TrackGeometry(summary(id: id), [(reason: 'start', points: [
        for (var i = 0; i < 10; i++) TrackPoint(latitude: 42, longitude: -115 + i / 100),
      ])]);
    }

    await cache.refresh([entry('one'), entry('two')], load);
    int vertices(int limit) {
      final features = trackGeoJson(cache.geometry, perSegment: limit)['features'] as List;
      return (features.first['geometry']['coordinates'] as List).length;
    }
    expect(vertices(3), 3);
    expect(vertices(10), 10);
    await cache.refresh([entry('one'), entry('two')], load);
    expect(reads, ['one', 'two']);
    await cache.refresh([entry('one', rev: 2), entry('two')], load);
    expect(reads, ['one', 'two', 'one']);
    await cache.refresh([entry('two')], load);
    expect(cache.geometry.single.track.id, 'two');
    await cache.refresh([entry('one', rev: 2), entry('two')], load);
    expect(reads, ['one', 'two', 'one', 'one']);
  });

  testWidgets('an idle recording problem can be dismissed', (tester) async {
    final recorder = _Recorder()..problem = 'Location access is needed to record.';
    addTearDown(recorder.dispose);
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: Scaffold(
      body: ListenableBuilder(listenable: recorder, builder: (_, _) => TrackStrip(recorder: recorder, fmt: fmt)),
    )));
    expect(find.text(recorder.problem!), findsOneWidget);
    await tester.tap(find.byTooltip('Dismiss recording message'));
    await tester.pump();
    expect(recorder.problem, isNull);
    expect(find.text('Location access is needed to record.'), findsNothing);
  });

  testWidgets('the paused strip wraps at large text size with one-tap save in Tactical', (tester) async {
    final recorder = _Recorder()..summary = summary()..active = const Duration(minutes: 2);
    addTearDown(recorder.dispose);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.tactical),
      home: MediaQuery(
        data: const MediaQueryData(size: Size(640, 360), textScaler: TextScaler.linear(2)),
        child: Scaffold(body: Align(alignment: Alignment.topLeft, child: SizedBox(
          width: 340, height: 235, child: TrackStrip(recorder: recorder, fmt: fmt),
        ))),
      ),
    ));
    expect(tester.takeException(), isNull);
    expect(find.text('Resume'), findsOneWidget);
    expect(find.text('Save'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('Average pace 10:00/km')), findsOneWidget);
    await tester.tap(find.text('Save'));
    expect(recorder.saves, 1);
    semantics.dispose();
  });
}
