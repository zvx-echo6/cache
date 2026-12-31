import 'package:cache/location/position_source.dart';
import 'package:cache/maps/ui/map_widgets.dart';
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

  testWidgets('the record button on the map draws its dot in the emergency red, in light and dark', (tester) async {
    for (final id in [CacheThemeId.light, CacheThemeId.dark]) {
      final theme = buildTheme(id);
      await tester.pumpWidget(MaterialApp(theme: theme, home: Scaffold(body: Builder(builder: (context) => Column(children: [
        MapButton(key: const ValueKey('rec'), icon: Icons.fiber_manual_record, iconColor: context.t.emergency, tooltip: 'Record track', onPressed: () {}),
        MapButton(key: const ValueKey('other'), icon: Icons.layers_outlined, tooltip: 'Layers', onPressed: () {}),
      ])))));
      await tester.pumpAndSettle(); // the theme change animates
      final k = theme.extension<CacheTokens>()!;
      Color colour(String key) => tester.widget<Icon>(find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(Icon))).color!;
      expect(colour('rec'), k.emergency);
      expect(colour('other'), k.text, reason: 'the other map buttons are unchanged');
    }
    expect(buildTheme(CacheThemeId.light).extension<CacheTokens>()!.emergency, const Color(0xFFB3281E));
    expect(buildTheme(CacheThemeId.dark).extension<CacheTokens>()!.emergency, const Color(0xFFFF7A6E));
  });

  Future<void> pumpStrip(WidgetTester tester, _Recorder recorder, {String? Function(String)? name}) =>
    tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: Scaffold(
      body: ListenableBuilder(listenable: recorder, builder: (_, _) => TrackStrip(recorder: recorder, fmt: fmt, notebookName: name)),
    )));
  NbEntry savedEntry() => NbEntry.fromJson({'id': 'saved', 'notebook_id': 'tracks-book', 'occurred_at': '2026-12-21T15:00:00-07:00'});

  testWidgets('after Stop the strip names the notebook the track went to, renamed or not', (tester) async {
    final recorder = _Recorder()..lastSaved = savedEntry();
    addTearDown(recorder.dispose);
    await pumpStrip(tester, recorder);
    expect(find.text('Saved to Tracks'), findsOneWidget);
    expect(find.text('Track saved'), findsNothing);
    await pumpStrip(tester, recorder, name: (id) => id == 'tracks-book' ? 'Trail log' : null);
    expect(find.text('Saved to Trail log'), findsOneWidget);
    await pumpStrip(tester, recorder, name: (_) => null);
    expect(find.text('Saved to Tracks'), findsOneWidget);
  });

  testWidgets('the strip repeats the location explanation only when the recorder asks for it', (tester) async {
    final recorder = _Recorder()..summary = summary()..showScope = true;
    addTearDown(recorder.dispose);
    await pumpStrip(tester, recorder);
    expect(find.text(trackLocationDisclosure), findsOneWidget);
    recorder.showScope = false;
    await pumpStrip(tester, recorder);
    expect(find.text(trackLocationDisclosure), findsNothing);
  });

  group('starting a recording', () {
    Future<_StartRig> rig({bool granted = false}) async => _StartRig(granted: granted);

    test('the explanation dialog is the one time: the strip text is not also asked for', () async {
      final r = await rig();
      addTearDown(r.dispose);
      await r.recorder.start(explain: () async => true);
      expect(r.recorder.recording, isTrue);
      expect(r.recorder.showScope, isFalse);
      expect(r.recorder.problem, isNull);
    });

    test('with permission already given there is no dialog, and the strip carries the explanation once', () async {
      final r = await rig(granted: true);
      addTearDown(r.dispose);
      var asked = 0;
      await r.recorder.start(explain: () async { asked++; return true; });
      expect(asked, 0);
      expect(r.recorder.recording, isTrue);
      expect(r.recorder.showScope, isTrue);
    });

    test('Not now says "Recording not started" and starts nothing', () async {
      final r = await rig();
      addTearDown(r.dispose);
      await r.recorder.start(explain: () async => false);
      expect(r.recorder.problem, 'Recording not started');
      expect(r.recorder.summary, isNull);
      expect(r.recorder.recording, isFalse);
      expect(r.backend.started, 0);
      expect(r.position.prompts, 0, reason: 'the system prompt is not shown after Not now');
    });

    test('the notice can be dismissed and a later start works', () async {
      final r = await rig();
      addTearDown(r.dispose);
      await r.recorder.start(explain: () async => false);
      r.recorder.dismissProblem();
      expect(r.recorder.problem, isNull);
      await r.recorder.start(explain: () async => true);
      expect(r.recorder.recording, isTrue);
      expect(r.recorder.problem, isNull);
    });
  });
}

class _TrackBackend extends FakeNotebookBackend {
  int started = 0;
  @override
  Future<Map<String, dynamic>> call(String op, [Map<String, dynamic> args = const {}]) async {
    switch (op) {
      case 'track_recover':
        return {};
      case 'track_preferences':
        return {'scope_seen': false, 'sampling': 'balanced'};
      case 'track_start':
        started++;
        return {
          'id': 'live', 'state': 'recording', 'started_local': args['started_local'], 'checkpoint_ms': args['checkpoint_ms'],
          'active_ms': 0, 'epoch': 0, 'sampling': 'balanced', 'count': 0, 'lines': 0, 'timed': 0, 'metres': 0, 'partial': false,
        };
    }
    return super.call(op, args);
  }
}

class _Position implements PositionSource {
  _Position(this.granted);
  final bool granted;
  int prompts = 0;
  @override
  Future<LocationPermissionState> permission() async => granted || prompts > 0 ? LocationPermissionState.granted : LocationPermissionState.notAsked;
  @override
  Future<LocationPermissionState> requestPermission() async {
    prompts++;
    return LocationPermissionState.granted;
  }

  @override
  Future<bool> serviceEnabled() async => true;
  @override
  Future<Fix> current() => throw StateError('Recording must not await a first fix');
  @override
  Stream<Fix> stream() => const Stream.empty();
  @override
  Future<void> openAppSettings() async {}
  @override
  Future<void> openLocationSettings() async {}
}

class _StartRig {
  _StartRig({required bool granted}) : position = _Position(granted) {
    recorder = TrackRecorder(
      backend: backend, position: position, stream: (_) => const Stream.empty(),
      serviceChanges: () => const Stream.empty(), foreground: () => true, android: true, ios: false,
      elapsedMs: () async => 0,
    );
  }
  final backend = _TrackBackend();
  final _Position position;
  late final TrackRecorder recorder;
  void dispose() => recorder.dispose();
}
