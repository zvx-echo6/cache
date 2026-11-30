@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'package:cache/app_state.dart';
import 'package:cache/chat/chat_controller.dart';
import 'package:cache/pdf/index/pdf_index_app.dart';
import 'package:cache/pdf/index/pdf_index_core.dart';
import 'package:cache/sources/sources_state.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../packages/cache_search/test/component_recording_fixture.dart';
import 'chat_fakes.dart';
import 'support/act_core_stand_in.dart';

class _Native implements CsNative {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
  @override
  int open(String config) => 1;
  @override
  int setSources(int handle, String config) => 0;
  @override
  String? status(int handle) => jsonEncode({'sources': []});
  @override
  String? lastError(int handle) => null;
  @override
  int clearLocation(int handle) => 0;
  @override
  void close(int handle) {}
}

CsNative _native() => _Native();
void main() {
  test(
    'default model session observes a live getter without loading; injected session preserved',
    () async {
      DiagnosticRecorder? current;
      final app = AppState(diagnostics: () => current);
      expect(app.session.observe!(LlamaOperation.load), isNull);
      final first = componentRecording();
      current = first;
      final old = app.session.observe!(LlamaOperation.load)!;
      await first.stop(drainBudget: const Duration(seconds: 1));
      final second = componentRecording(generation: 2);
      current = second;
      old.end(LlamaOutcome.succeeded);
      app.session.observe!(LlamaOperation.load)!.end(LlamaOutcome.succeeded);
      expect(
        componentEnds(second).single.suboperation,
        DiagnosticSuboperation.modelLoad,
      );
      final injected = LlamaSession();
      final other = AppState(session: injected, diagnostics: () => current);
      expect(identical(other.session, injected), isTrue);
      expect(injected.observe, isNull);
      await second.stop(drainBudget: const Duration(seconds: 1));
      app.session.dispose();
      injected.dispose();
      app.dispose();
      other.dispose();
    },
  );
  test(
    'existing Sources core and PDF factory use replacement getter without reopening',
    () async {
      final dir = Directory.systemTemp.createTempSync(
        'recording-constructors-',
      );
      DiagnosticRecorder? current;
      final sources = SourcesState(
        zimsDirOverride: dir,
        indexesDirOverride: dir,
        nativeFactory: _native,
        coreExtras: const {},
        diagnostics: () => current,
      );
      try {
        await sources.init();
        final core = sources.core!;
        await core.status();
        final first = componentRecording();
        current = first;
        await core.status();
        expect(
          componentEnds(
            first,
          ).any((r) => r.suboperation == DiagnosticSuboperation.coreStatus),
          isTrue,
        );
        await first.stop(drainBudget: const Duration(seconds: 1));
        final second = componentRecording(generation: 2);
        current = second;
        await core.status();
        expect(identical(sources.core, core), isTrue);
        expect(
          componentEnds(
            second,
          ).any((r) => r.suboperation == DiagnosticSuboperation.coreStatus),
          isTrue,
        );
        final pdf = appPdfIndex(
          sources: sources,
          core: const PdfIndexCoreMissing(),
          diagnostics: () => current,
        );
        expect(identical(pdf.diagnostics!(), second), isTrue);
        pdf.dispose();
        await second.stop(drainBudget: const Duration(seconds: 1));
        await core.close();
      } finally {
        sources.dispose();
        await dir.delete(recursive: true);
      }
    },
  );
  test(
    'ChatController forwards the getter to real ToolLoop across recording restart',
    () async {
      DiagnosticRecorder? current;
      final search = BatchSearch([[], []]);
      final chat =
          ChatController(
            actCore: const ActCoreStandIn(),
            tools: [search],
            diagnostics: () => current,
          )..setBackend(
            ScriptedBackend([
              (_) => callSearch('PRIVATE query'),
              (_) => say('done'),
              (_) => callSearch('PRIVATE query2'),
              (_) => say('done2'),
            ]),
          );
      try {
        final first = componentRecording();
        current = first;
        await chat.send('PRIVATE question');
        expect(
          componentEnds(
            first,
          ).any((r) => r.suboperation == DiagnosticSuboperation.toolSearch),
          isTrue,
        );
        await first.stop(drainBudget: const Duration(seconds: 1));
        final second = componentRecording(generation: 2);
        current = second;
        await chat.send('PRIVATE question2');
        expect(search.calls, 2);
        expect(
          componentEnds(
            second,
          ).any((r) => r.suboperation == DiagnosticSuboperation.toolSearch),
          isTrue,
        );
        expect(
          componentExport(first) + componentExport(second),
          isNot(contains('PRIVATE')),
        );
        await second.stop(drainBudget: const Duration(seconds: 1));
      } finally {
        chat.dispose();
      }
    },
  );
}
