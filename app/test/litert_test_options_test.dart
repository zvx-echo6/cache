import 'dart:io';

import 'package:cache/app_state.dart';
import 'package:cache/chat/chat_controller.dart';
import 'package:cache/chat/litert_test_options.dart';
import 'package:cache/chat/system_prompt.dart';
import 'package:cache/chat/tool_loop.dart';
import 'package:cache/litert/litert_runtime.dart';
import 'package:cache/litert/litert_wiring.dart';
import 'package:cache/litert/litertlm_header.dart';
import 'package:cache/platform/bench_options.dart';
import 'package:cache/screens/settings/litert_test_options.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'litert_runtime_test.dart' show FakeTemplate;
import 'support/act_core_stand_in.dart';
import 'tool_loop_test.dart';

const _toolWords = ['tool', 'search', 'Read a source'];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the no-tools prompt has no sentence about tools, searching or reading', () {
    for (final voice in [false, true]) {
      final plain = buildNoToolsSystemPrompt(voice: voice);
      for (final w in _toolWords) {
        expect(plain.toLowerCase(), isNot(contains(w.toLowerCase())));
      }
      expect(plain, contains('Cite every sourced fact'));
      expect(plain.contains(kVoiceLine), voice);
    }
    final line = buildTimeLine(now: DateTime(2026, 12, 30, 14, 0), locationKnown: true);
    expect(withoutToolTimeSentence(line), endsWith("The phone's current location is known."));
    expect(withoutToolTimeSentence(line), isNot(contains('tool')));
  });

  group('the final try', () {
    Future<List<Map<String, dynamic>>> run(FinalTry? mode, {bool textTools = true}) async {
      final backend = FakeBackend([(_) => toolCall('a'), (_) => toolCall('b'), (_) => toolCall('c'), (_) => toolCall('d'), (_) => answer('Done.')]);
      final textBackend = FakeBackend([
        for (final q in ['a', 'b', 'c', 'd']) (_) => answer("<|tool_call_start|>[search(query='$q')]<|tool_call_end|>"),
        (_) => answer('Done.'),
      ]);
      final used = textTools ? textBackend : backend;
      await ToolLoop(
        backend: used,
        tools: [FakeSearch([[r('T', 'S')]])],
        toolsText: textTools,
        toolFamily: textTools ? 'lfm2' : null,
        systemPrompt: buildSystemPrompt,
        timeLine: () => buildTimeLine(now: DateTime(2026, 12, 30, 14, 0), locationKnown: true),
        finalTry: mode == null ? null : () => mode,
      ).ask('how?').toList();
      return used.requests;
    }

    String text(Map<String, dynamic> request) => [for (final m in request['messages'] as List) '${(m as Map)['content']}'].join('\n');
    String system(Map<String, dynamic> request) => ((request['messages'] as List).first as Map)['content'] as String;

    test('flattened is as before', () async {
      final retry = (await run(FinalTry.flattened)).last;
      expect(system(retry), buildSystemPrompt());
      expect(text(retry), contains('the tools use it'));
      expect(retry.containsKey(kCloseThinkKey), isFalse);
    });

    test('no tools: the other prompt and time line', () async {
      final requests = await run(FinalTry.noTools);
      expect(system(requests.last), buildNoToolsSystemPrompt());
      expect(text(requests.last), isNot(contains('the tools use it')));
      expect(requests.last.containsKey(kCloseThinkKey), isFalse);
      // Only the last try changes.
      expect(system(requests.first), startsWith(buildSystemPrompt()));
    });

    test('prefill asks for the closed think block, and both does both', () async {
      final prefill = (await run(FinalTry.prefill)).last;
      expect(system(prefill), buildSystemPrompt());
      expect(prefill[kCloseThinkKey], isTrue);
      final both = (await run(FinalTry.noToolsPrefill)).last;
      expect(system(both), buildNoToolsSystemPrompt());
      expect(both[kCloseThinkKey], isTrue);
    });

    test('native tools are not affected', () async {
      final requests = await run(FinalTry.noToolsPrefill, textTools: false);
      expect(system(requests.last), buildSystemPrompt());
      expect(requests.any((q) => q.containsKey(kCloseThinkKey)), isFalse);
    });
  });

  group('the prompt the engine gets', () {
    for (final close in [false, true]) {
      test(close ? 'closed think ending when asked' : 'open think ending as before', () async {
        String? prompt;
        final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        m.setMockMethodCallHandler(const MethodChannel('cache/litert'), (c) async {
          if (c.method == 'load') return {'backend': 'gpu', 'loadMs': 1};
          if (c.method == 'generate') {
            prompt = (c.arguments as Map)['prompt'] as String;
            throw PlatformException(code: 'x', message: 'stop here');
          }
          return null;
        });
        m.setMockStreamHandler(const EventChannel('cache/litert/stream'), MockStreamHandler.inline(onListen: (a, s) {}, onCancel: (a) {}));
        final rt = LiteRtRuntime(
          loadTemplate: (v, t) => FakeTemplate(endsWith: '<think>'),
          readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false),
          findVocab: (p, g) => '$p.vocab',
        );
        await rt.load('/m/a.litertlm', nCtx: 8192, cacheDir: '/c');
        expect(rt.backend, 'gpu');
        await expectLater(
            rt.generate({
              'messages': [
                {'role': 'user', 'content': 'q'},
              ],
              if (close) kCloseThinkKey: true,
            }).toList(),
            throwsStateError);
        expect(prompt, endsWith(close ? '<think></think>' : '<think>'));
      });
    }
  });

  group('settings', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('litert-options'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('kept across starts in a test build, never read in another', () async {
      final a = AppSettings(settingsDirOverride: dir, testOptions: true);
      await a.init();
      expect(a.liteRtBackendChoice, isNull);
      a
        ..setLiteRtBackend('cpu')
        ..setLiteRtFinalTry(FinalTry.prefill);
      final b = AppSettings(settingsDirOverride: dir, testOptions: true);
      await b.init();
      expect(b.liteRtBackendChoice, 'cpu');
      expect(b.liteRtFinalTry, FinalTry.prefill);
      final release = AppSettings(settingsDirOverride: dir, testOptions: false);
      await release.init();
      expect(release.liteRtBackendChoice, isNull);
      expect(release.liteRtFinalTry, FinalTry.flattened);
    });

    testWidgets('the block shows only in a test build', (tester) async {
      for (final on in [false, true]) {
        final app = AppState(liteRtEnabled: true);
        await tester.pumpWidget(MaterialApp(
          theme: buildTheme(CacheThemeId.values.first),
          home: Scaffold(
            body: SingleChildScrollView(
              child: LiteRtTestOptions(settings: AppSettings(testOptions: on), app: app, chat: ChatController(actCore: const ActCoreStandIn(), tools: const [])),
            ),
          ),
        ));
        expect(find.text('Backend: GPU'), on ? findsOneWidget : findsNothing);
        expect(find.text('Both of these'), on ? findsOneWidget : findsNothing);
      }
    });
  });

  group('the backend', () {
    late Directory dir;
    late List<String?> loads;
    var gpuFails = false;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('litert-backend');
      Directory('${dir.path}/models').createSync();
      File('${dir.path}/models/a.litertlm').writeAsBytesSync([1, 2, 3, 4]);
      loads = [];
      gpuFails = false;
      final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      m.setMockMethodCallHandler(const MethodChannel('cache/litert'), (c) async {
        if (c.method != 'load') return null;
        final backend = (c.arguments as Map)['backend'] as String?;
        loads.add(backend);
        if (gpuFails && backend == 'gpu') throw PlatformException(code: 'load_failed', message: 'no delegate');
        return {'backend': backend, 'loadMs': 1};
      });
      m.setMockStreamHandler(const EventChannel('cache/litert/stream'), MockStreamHandler.inline(onListen: (a, s) {}, onCancel: (a) {}));
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<AppState> load({bool android = false, bool acceptance = false, BenchOptions bench = BenchOptions.off, String? setting}) async {
      final a = AppState(
        settingsDirOverride: dir,
        modelsDirOverride: Directory('${dir.path}/models'),
        liteRtEnabled: true,
        android: android,
        internalAcceptance: acceptance,
        bench: () async => bench,
        liteRt: LiteRtRuntime(
          loadTemplate: (v, t) => FakeTemplate(),
          readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false),
          findVocab: (p, g) => '$p.vocab',
        ),
      )..liteRtCacheDir = (() async => '${dir.path}/cache');
      a.liteRtBackendSetting = () => setting;
      await a.init();
      await a.activate(a.models.single);
      return a;
    }

    test('GPU by default; Android only in test and internal-acceptance builds', () async {
      await load();
      await load(android: true);
      await load(android: true, acceptance: true);
      await load(android: true, bench: const BenchOptions(testApk: true));
      expect(loads.toSet().length, 2);
      expect(loads.where((b) => b == 'cpu'), hasLength(1));
    });

    test('the setting reaches the bridge, and the adb extra wins until it is changed', () async {
      await load(setting: 'cpu');
      expect(loads.last, 'cpu');
      final a = await load(setting: 'cpu', bench: const BenchOptions(litertBackend: 'gpu', testApk: true));
      expect(loads.last, 'gpu');
      await a.liteRtBackendChanged();
      expect(a.liteRtBackend, 'cpu');
      expect(a.active, isNull);
    });

    test('a GPU load that fails falls back to the CPU with a message', () async {
      gpuFails = true;
      final a = await load();
      expect(loads.sublist(loads.length - 2), ['gpu', 'cpu']);
      expect(a.active, isNotNull);
      expect(a.liteRtNote, 'GPU not available: using CPU');
    });
  });

  test('the read ahead starts once per loaded model, without Ask', () {
    var generation = 1;
    String? model;
    final starts = <String>[];
    final ahead = LoadedReadAhead(generation: () => generation, loadedModel: () => model, start: starts.add);
    ahead.check();
    expect(starts, isEmpty);
    model = 'a.litertlm';
    ahead.check();
    ahead.check();
    model = null;
    generation++;
    ahead.check();
    model = 'a.litertlm';
    generation++;
    ahead.check();
    model = 'b.litertlm';
    generation++;
    ahead.check();
    expect(starts, ['app start', 'model reload', 'model change']);
  });
}
