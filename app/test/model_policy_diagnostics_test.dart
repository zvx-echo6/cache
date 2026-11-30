import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/app_state.dart';
import 'package:cache/models/search_model.dart';
import 'package:cache/platform/memory.dart';
import 'package:cache/platform/model_release.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';

import '../../packages/cache_search/test/component_recording_fixture.dart';

class _Embedder extends CacheEmbedder {
  _Embedder(String path) : super(modelPath: path);
  int warms = 0, frees = 0, embeds = 0;
  Object? failure;
  Completer<void>? warming;
  @override
  Future<void> warm() async {
    warms++;
    if (failure case final e?) throw e;
    await warming?.future;
  }
  @override
  Future<List<double>> embed(String text) async {
    embeds++;
    if (failure case final e?) throw e;
    return [0.25, 0.5];
  }
  @override
  void free() => frees++;
}

class _ManualTimer implements Timer {
  _ManualTimer(this.callback);
  final void Function() callback;
  bool active = true;
  void fire() { if (active) { active = false; callback(); } }
  @override
  void cancel() => active = false;
  @override
  bool get isActive => active;
  @override
  int get tick => active ? 0 : 1;
}

String _server(String state) => jsonEncode({'ok': true, 'result': {
  'state': state, 'file': 'private-model.gguf', 'size': 17, 'library_found': true,
}});

List<DiagnosticRecord> _ends(DiagnosticRecorder r, DiagnosticSuboperation sub) =>
    componentEnds(r).where((e) => e.suboperation == sub).toList();

void main() {
  late Directory dir;
  late AppState app;
  late List<_Embedder> made;
  setUp(() async {
    dir = Directory.systemTemp.createTempSync('model-policy-diagnostics');
    Directory('${dir.path}/models').createSync();
    app = AppState(settingsDirOverride: dir, modelsDirOverride: Directory('${dir.path}/models'));
    made = [];
    await app.init();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  _Embedder make(String path) { final e = _Embedder(path); made.add(e); return e; }
  Future<SearchModel> model({DiagnosticRecorderGetter? diagnostics,
      Future<MemoryReading?> Function()? memory, bool withFile = true}) async {
    if (withFile) {
      File('${dir.path}/models/bge-m3-Q8_0.gguf').writeAsBytesSync([1]);
      await app.refreshModels();
    }
    final m = SearchModel(app: app, modelsDir: () async => app.modelsDir!, make: make,
        remote: false, diagnostics: diagnostics,
        readMemoryNow: memory ?? () async => MemoryReading(avail: 8 << 30, total: 16 << 30),
        readCounters: () => {});
    addTearDown(m.dispose);
    return m;
  }

  test('default off and throwing getter preserve vector, warm and release calls', () async {
    for (final getter in <DiagnosticRecorderGetter?>[null, () => throw StateError('observer only')]) {
      final m = await model(diagnostics: getter);
      expect((await m.vectorFor(m.defaultModel, 'PRIVATE QUERY'))!.vector, [0.25, 0.5]);
      await m.warmLoad();
      m.onMemoryWarning();
      expect(made.last.embeds, 1);
      expect(made.last.warms, 1);
      expect(made.last.frees, 1);
    }
  });

  test('missing model and memory holds are typed without changing fallback', () async {
    final r = componentRecording();
    final m = await model(diagnostics: () => r, memory: () async => null);
    await m.warmLoad();
    expect(_ends(r, DiagnosticSuboperation.searchModelWarmLoad).single.outcome, DiagnosticOutcome.held);
    expect(made, isEmpty);
    final missing = SearchEmbedder(modelsDir: () async => Directory('${dir.path}/absent'), diagnostics: () => r);
    expect(await missing.embed('PRIVATE QUERY'), isNull);
    expect(await missing.warm(), isFalse);
    expect(missing.release(), isFalse);
    expect(_ends(r, DiagnosticSuboperation.searchEmbed).single.reason, DiagnosticReason.unavailable);
  });

  test('typed remote model missing is failed before null fallback; opaque error unchanged', () async {
    final r = componentRecording();
    final e = SearchEmbedder(modelsDir: () async => dir, remote: true, make: make, diagnostics: () => r);
    // Make the lazy instance, then provide the same typed machine exception.
    await e.embed('PRIVATE QUERY');
    made.single.failure = const EmbedRemoteException('model_missing', 'PRIVATE ERROR /secret/path');
    expect(await e.embed('PRIVATE QUERY'), isNull);
    final missing = _ends(r, DiagnosticSuboperation.searchEmbed).last;
    expect(missing.outcome, DiagnosticOutcome.failed);
    expect(missing.reason, DiagnosticReason.unavailable);
    final error = StateError('PRIVATE ERROR /secret/path');
    made.single.failure = error;
    await expectLater(e.embed('PRIVATE QUERY'), throwsA(same(error)));
    final exported = componentExport(r);
    for (final value in ['PRIVATE QUERY', 'PRIVATE ERROR', '/secret/path', 'bge-m3']) {
      expect(exported, isNot(contains(value)));
    }
  });

  test('warm captures once before queue and does not forward to a successor after memory await', () async {
    final a = componentRecording(), b = componentRecording(generation: 2);
    var current = a;
    var reads = 0;
    final memory = Completer<MemoryReading?>();
    final m = await model(diagnostics: () { reads++; return current; }, memory: () => memory.future);
    final first = m.warmLoad();
    final second = m.warmLoad();
    await pumpEventQueue();
    expect(reads, 2);
    a.stop(drainBudget: Duration.zero); current = b;
    memory.complete(MemoryReading(avail: 8 << 30, total: 16 << 30));
    await Future.wait([first, second]);
    expect(made.single.warms, 1);
    expect(componentEnds(b), isEmpty);
    expect(b.snapshot().records.where((e) => e.kind == DiagnosticRecordKind.spanStart), isEmpty);
    await m.vectorFor(m.defaultModel, 'new independent query');
    expect(_ends(b, DiagnosticSuboperation.searchModelVector).single.outcome, DiagnosticOutcome.succeeded);
  });

  test('release during warm preserves stale completion and unload request only', () async {
    final a = componentRecording(), b = componentRecording(generation: 2);
    var current = a;
    final m = await model(diagnostics: () => current);
    // Create without warming so a controlled SDK warm can be held.
    await m.vectorFor(m.defaultModel, 'PRIVATE QUERY');
    final warming = made.single.warming = Completer<void>();
    final run = m.warmLoad();
    await pumpEventQueue();
    expect(made.single.warms, 1);
    m.onLifecycle(AppLifecycleState.paused);
    a.stop(drainBudget: Duration.zero); current = b;
    warming.complete();
    await run;
    expect(made.single.frees, 2, reason: 'original release-first-wins path remains');
    expect(componentEnds(b), isEmpty);
    expect(_ends(a, DiagnosticSuboperation.searchEmbedRelease).single.outcome, DiagnosticOutcome.completedUnknown);
  });

  test('memory completion after lifecycle release stays skipped and makes no embedder', () async {
    final r = componentRecording();
    final memory = Completer<MemoryReading?>();
    final m = await model(diagnostics: () => r, memory: () => memory.future);
    final run = m.warmLoad();
    await pumpEventQueue();
    m.onMemoryWarning();
    memory.complete(MemoryReading(avail: 8 << 30, total: 16 << 30));
    await run;
    expect(made, isEmpty);
    expect(_ends(r, DiagnosticSuboperation.searchModelWarmLoad).single.outcome, DiagnosticOutcome.staleResult);
  });

  test('server errors are observed before swallowed fallback and no raw HTTP data exported', () async {
    final r = componentRecording();
    var bad = false;
    final m = SearchModel(app: app, modelsDir: () async => dir, remote: true, diagnostics: () => r,
      serverHttp: (method, path, body) async {
        if (bad) throw StateError('PRIVATE ERROR /secret');
        return (status: 200, body: _server('ready'));
      });
    addTearDown(m.dispose);
    await m.refreshServer(); bad = true;
    await m.refreshServer();
    expect(m.state, SearchModelState.ready, reason: 'old status is retained by original fallback');
    expect(_ends(r, DiagnosticSuboperation.searchModelServerRefresh).map((e) => e.outcome),
        [DiagnosticOutcome.succeeded, DiagnosticOutcome.failed]);
    expect(componentExport(r), isNot(contains('PRIVATE')));
    expect(componentExport(r), isNot(contains('private-model')));
  });

  test('server polling forwards frozen recorder and reports acceptance without publication', () async {
    final a = componentRecording(), b = componentRecording(generation: 2);
    var current = a;
    final response = Completer<({int status, String body})>();
    var calls = 0;
    final m = SearchModel(app: app, modelsDir: () async => dir, remote: true, diagnostics: () => current,
      pollInterval: Duration.zero, serverHttp: (method, path, body) async {
        calls++;
        if (method == 'POST') return response.future;
        return (status: 200, body: _server('ready'));
      });
    addTearDown(m.dispose);
    final run = m.ensure();
    a.stop(drainBudget: Duration.zero); current = b;
    response.complete((status: 200, body: _server('downloading')));
    await run;
    expect(calls, 2); expect(m.state, SearchModelState.ready);
    expect(componentEnds(b), isEmpty);
    await m.refreshServer();
    expect(_ends(b, DiagnosticSuboperation.searchModelServerRefresh).single.outcome, DiagnosticOutcome.succeeded);
  });

  test('background release evaluates policy once and leaves asynchronous error unhandled', () async {
    final r = componentRecording();
    late _ManualTimer timer;
    var loadedReads = 0, busyReads = 0, releases = 0;
    final failure = StateError('original unawaited error');
    final observed = Completer<Object>();
    runZonedGuarded(() {
      final release = Completer<void>();
      final policy = BackgroundModelRelease(
        diagnostics: () => r, loaded: () { loadedReads++; return true; },
        busy: () { busyReads++; return false; }, release: () { releases++; return release.future; },
        timer: (_, callback) => timer = _ManualTimer(callback));
      policy.toBackground(); timer.fire(); policy.dispose();
      release.completeError(failure);
    }, (error, stack) { observed.complete(error); });
    expect(await observed.future, same(failure));
    expect(loadedReads, 1); expect(busyReads, 2); expect(releases, 1);
    expect(_ends(r, DiagnosticSuboperation.backgroundModelRelease).single.outcome, DiagnosticOutcome.completedUnknown);
  });

  test('background request admission stays with original session after delayed completion', () async {
    final a = componentRecording(), b = componentRecording(generation: 2);
    var current = a;
    late _ManualTimer timer;
    final completion = Completer<void>();
    final policy = BackgroundModelRelease(diagnostics: () => current, busy: () => false, loaded: () => true,
        release: () => completion.future, timer: (_, callback) => timer = _ManualTimer(callback));
    addTearDown(policy.dispose);
    policy.toBackground(); timer.fire();
    a.stop(drainBudget: Duration.zero); current = b; completion.complete();
    await pumpEventQueue();
    expect(componentEnds(b), isEmpty);
    expect(_ends(a, DiagnosticSuboperation.backgroundModelRelease).single.outcome, DiagnosticOutcome.completedUnknown);
  });

  testWidgets('idle release busy hold then admission preserve timer cadence and getter scope', (tester) async {
    final a = componentRecording(), b = componentRecording(generation: 2);
    var current = a;
    var busy = true;
    var released = 0, gets = 0;
    final policy = AskIdleRelease(diagnostics: () { gets++; return current; }, busy: () => busy,
        loaded: () => true, release: () async { released++; }, idle: const Duration(seconds: 2));
    policy.askShown(true); policy.askShown(false);
    await tester.pump(const Duration(seconds: 2));
    expect(released, 0);
    expect(_ends(a, DiagnosticSuboperation.askIdleModelRelease).single.outcome, DiagnosticOutcome.held);
    a.stop(drainBudget: Duration.zero); current = b; busy = false;
    await tester.pump(const Duration(seconds: 2));
    expect(released, 1); expect(gets, 2);
    expect(_ends(b, DiagnosticSuboperation.askIdleModelRelease).single.outcome, DiagnosticOutcome.completedUnknown);
    policy.dispose();
  });
}
