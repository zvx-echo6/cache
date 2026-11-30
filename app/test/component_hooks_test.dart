import 'dart:async';

import 'package:cache/chat/tool.dart';
import 'package:cache/chat/tool_loop.dart';
import 'package:cache/search/app_search.dart';
import 'package:cache/search/app_search_providers.dart';
import 'package:cache/nav/nav_backend.dart';
import 'package:cache/search/core_numbering.dart';
import 'package:cache/search/core_tool_host.dart';
import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../packages/cache_search/test/component_recording_fixture.dart';
import 'tool_loop_test.dart' show FakeBackend, FakeSearch, GatedSearch, answer;
import 'act_core_test.dart' show actNative;

class _Provider implements AppSearchProvider {
  _Provider(this.run);
  final Future<List<AppSearchResult>> Function() run;
  @override
  String get module => 'private-module';
  @override
  IconData get icon => Icons.search;
  @override
  Future<List<AppSearchResult>> search(String query, {int limit = 8}) => run();
}

class _BrokenTool extends Tool {
  @override
  String get name => 'search';
  @override
  String get description => 'private-description';
  @override
  Map<String, dynamic> get parameters => {};
  @override
  Future<List<SourceResult>> run(Map<String, dynamic> args) async => throw StateError('private-error');
}

class _OpaqueHost implements ToolHost {
  _OpaqueHost(this.body);
  final String body;
  @override
  Future<List<Map<String, dynamic>>> schemas() async => [];
  @override
  Future<HostToolResult> call(String name, Map<String, dynamic> args, DateTime now) async =>
      HostToolResult(content: body, ids: []);
  @override
  Future<void> dispose() async {}
}

class _FallbackPlaces extends MapBackend {
  _FallbackPlaces(this.savedFails);
  final bool savedFails;
  @override
  bool get available => true;
  @override
  Future<List<SavedPlaceRecord>> savedPlaces() async {
    if (savedFails) throw StateError('private-saved-error');
    return [const SavedPlaceRecord(key: 'private-key', name: 'private-place', lat: 1, lon: 2)];
  }
  @override
  Future<MapSearchResponse> search(String query, {GeoPoint? near, int limit = 8, bool meaning = true}) async {
    if (!savedFails) throw StateError('private-nearby-error');
    return MapSearchResponse(query: query, kind: 'place', meaning: 'off', results: []);
  }
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  test('Places records swallowed saved/nearby failures while retaining exact fallback results', () async {
    for (final savedFails in [true, false]) {
      for (final enabled in [false, true]) {
        final r = componentRecording();
        final provider = PlacesSearchProvider(backend: _FallbackPlaces(savedFails),
          near: () => null, open: (_) {}, diagnostics: enabled ? () => r : null);
        final result = await AppSearch([provider], diagnostics: enabled ? () => r : null).search('private-place');
        expect(result.map((e) => e.title), savedFails ? isEmpty : ['private-place']);
        final inner = componentEnds(r).where((e) => e.suboperation != DiagnosticSuboperation.searchProvider).toList();
        expect(inner.map((e) => e.outcome), enabled ? (savedFails
          ? [DiagnosticOutcome.failed, DiagnosticOutcome.succeeded]
          : [DiagnosticOutcome.succeeded, DiagnosticOutcome.failed]) : isEmpty);
        if (enabled) {
          final starts = r.snapshot().records.where((e) => e.kind == DiagnosticRecordKind.spanStart).toList();
          expect(starts[1].parent?.spanId, starts.first.context.spanId);
          expect(starts[2].parent?.spanId, starts.first.context.spanId);
        }
        expect(componentExport(r), isNot(contains('private-')));
        await r.stop(drainBudget: const Duration(seconds: 1));
      }
    }
  });

  test('host structured action failure stays failure despite successful invocation', () async {
    for (final enabled in [false, true]) {
      final r = componentRecording();
      final core = await SearchCore.open([], native: actNative);
      final numbering = CoreNumbering(core.newConversation);
      final host = CoreToolHost(core: core, numbering: numbering,
        diagnostics: enabled ? () => r : null,
        runAction: (_, _) async => {'ok': false, 'status': 'failed',
          'error': {'type': 'private-error-type', 'detail': 'private-error-detail'}});
      final result = await host.call('act', {'action': 'private-action'}, DateTime(2026));
      expect(result.content, contains('private-error-detail'));
      expect(componentEnds(r).map((e) => e.outcome), enabled ? [DiagnosticOutcome.failed] : isEmpty);
      if (enabled) expect(componentEnds(r).single.reason, DiagnosticReason.unknown);
      expect(componentExport(r), isNot(contains('private-')));
      await numbering.dispose(); await core.close();
      await r.stop(drainBudget: const Duration(seconds: 1));
    }
  });

  test('search timeout/error/empty success remain empty with distinct export outcomes', () async {
    for (final enabled in [false, true]) {
      final r = componentRecording();
      final late = Completer<List<AppSearchResult>>();
      final search = AppSearch([
        _Provider(() => Future<List<AppSearchResult>>.error(StateError('private-error'))),
        _Provider(() async => []),
        _Provider(() => late.future),
      ], diagnostics: enabled ? () => r : null, timeout: const Duration(milliseconds: 10));
      expect(await search.search('private-query'), isEmpty);
      late.complete([]);
      await Future<void>.delayed(Duration.zero);
      expect(componentEnds(r).map((e) => e.outcome).toSet(), enabled
          ? {DiagnosticOutcome.failed, DiagnosticOutcome.succeeded, DiagnosticOutcome.timedOut} : isEmpty);
      expect(r.snapshot().manifest.inFlight, isEmpty);
      expect(r.snapshot().manifest.loss[DiagnosticLoss.duplicateTerminal] ?? 0, 0);
      expect(componentExport(r), isNot(contains('private-')));
      await r.stop(drainBudget: const Duration(seconds: 1));
    }
  });

  test('search sync throw and partial callback error preserve original errors', () async {
    final r = componentRecording();
    final error = StateError('private-sync');
    var afterCalled = false;
    final search = AppSearch([
      _Provider(() => throw error),
      _Provider(() async { afterCalled = true; return []; }),
    ], diagnostics: () => r);
    await expectLater(search.search('private-query'), throwsA(same(error)));
    expect(afterCalled, false);
    expect(componentEnds(r).single.outcome, DiagnosticOutcome.failed);
    final callbackError = StateError('private-callback');
    final success = AppSearch([_Provider(() async => [AppSearchResult(
      title: 'private-title', module: 'private-module', icon: Icons.search, score: 1, open: () {})])], diagnostics: () => r);
    await expectLater(success.search('q', onPartial: (_) => throw callbackError), throwsA(same(callbackError)));
    // The provider succeeded; the caller's callback failed outside that span.
    expect(componentEnds(r).last.outcome, DiagnosticOutcome.succeeded);
    expect(componentExport(r), isNot(contains('private-')));
    await r.stop(drainBudget: const Duration(seconds: 1));
  });

  test('tools capture errors before fallback, preserve requests, never infer opaque prose', () async {
    for (final enabled in [false, true]) {
      final r = componentRecording();
      for (final mode in ['throw', 'missing', 'list', 'opaque']) {
        final backend = FakeBackend([(_) => answer('private-answer')]);
        final loop = ToolLoop(backend: backend,
          tools: mode == 'throw' ? [_BrokenTool()] : mode == 'list' ? [FakeSearch([[]])] : [],
          host: mode == 'opaque' ? _OpaqueHost('Error: private-opaque-text') : null,
          diagnostics: enabled ? () => r : null);
        final updates = await loop.ask('private-question', seed: (
          name: mode == 'missing' ? 'private-unknown-tool' : 'search', arguments: '{"query":"private-argument"}')).toList();
        expect(updates.last.error, null);
        final messages = backend.requests.single['messages'] as List;
        final body = (messages.firstWhere((m) => m['role'] == 'tool') as Map)['content'];
        expect(body, switch (mode) {
          'throw' => 'Error: the tool failed (Bad state: private-error).',
          'missing' => 'Error: there is no tool called private-unknown-tool.',
          'list' => 'No results.',
          _ => 'Error: private-opaque-text',
        });
        await loop.dispose();
      }
      expect(componentEnds(r).map((e) => e.outcome), enabled ? [
        DiagnosticOutcome.failed, DiagnosticOutcome.failed,
        DiagnosticOutcome.succeeded, DiagnosticOutcome.completedUnknown,
      ] : isEmpty);
      expect(componentExport(r), isNot(contains('private-')));
      expect(r.snapshot().manifest.inFlight, isEmpty);
      if (enabled) {
        expect(componentExport(r), contains('"outcome":"completedUnknown"'));
        expect(componentExport(r), isNot(contains('unfinished at stop')));
      }
      await r.stop(drainBudget: const Duration(seconds: 1));
    }
  });

  test('stopping turn does not cancel an admitted tool or transfer its span to next recorder', () async {
    final first = componentRecording(), second = componentRecording(generation: 2);
    var current = first;
    final tool = GatedSearch();
    final backend = FakeBackend([(_) => answer('unused')]);
    final loop = ToolLoop(backend: backend, tools: [tool], diagnostics: () => current);
    final done = loop.ask('private-question', seed: (name: 'search', arguments: '{}')).toList();
    await tool.entered.future;
    expect(first.snapshot().manifest.inFlight, hasLength(1));
    current = second;
    loop.stop();
    tool.release.complete();
    await done;
    expect(tool.finished, 1);
    expect(backend.requests, isEmpty);
    expect(componentEnds(first).single.outcome, DiagnosticOutcome.succeeded);
    expect(componentEnds(second), isEmpty);
    await loop.dispose();
    await first.stop(drainBudget: const Duration(seconds: 1));
    await second.stop(drainBudget: const Duration(seconds: 1));
  });
}
