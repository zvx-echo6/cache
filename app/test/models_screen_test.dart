import 'dart:convert';
import 'dart:io';

import 'package:cache/app_state.dart';
import 'package:cache/chat/chat_controller.dart';
import 'package:cache/keyboard.dart';
import 'package:cache/models/device_memory.dart';
import 'package:cache/models/hf_hub.dart';
import 'package:cache/models/model_downloads.dart';
import 'package:cache/models/recommendations.dart';
import 'package:cache/screens/ask_screen.dart';
import 'package:cache/screens/models_screen.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support/act_core_stand_in.dart';

/// Records what would be downloaded instead of downloading it.
class _RecordingDownloads extends ModelDownloads {
  _RecordingDownloads({required super.app});

  final started = <HfFile>[];

  @override
  Future<void> start(HfFile f, {bool anyway = false}) async => started.add(f);
}

const _gb = 1 << 30;

String _list(List<Map<String, Object?>> models, {int format = 1}) => jsonEncode({'format': format, 'models': models});

Map<String, Object?> _entry(String name, String file, int size, {String kind = 'works_not_tuned', String? sha}) => {
  'name': name,
  'repo': 'acme/$name-GGUF',
  'file': file,
  'size': size,
  'sha256': sha,
  'kind': kind,
  'note': 'A note about $name.',
};

void main() {
  late Directory dir;
  late AppState app;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('models-screen');
    app = AppState(settingsDirOverride: dir, modelsDirOverride: Directory('${dir.path}/models'));
    app.modelsDir = Directory('${dir.path}/models')..createSync();
  });
  tearDown(() {
    ModelDownloads.shared = null;
    dir.deleteSync(recursive: true);
  });

  Future<void> show(WidgetTester tester, Widget home) async {
    tester.view.physicalSize = const Size(1290, 2796);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: home));
    await tester.pump();
  }


  testWidgets('Models keeps bottom controls above visible Android navigation', (tester) async {
    tester.view.padding = const FakeViewPadding(bottom: 90);
    tester.view.viewPadding = const FakeViewPadding(bottom: 90);
    ModelDownloads.shared = _RecordingDownloads(app: app);
    final recs = RecommendedModels(
      builtIn: () async => _list([for (var i = 0; i < 12; i++) _entry('Model $i', 'm$i.gguf', _gb)]),
      fetch: () async => throw const SocketException('offline'),
    );
    await show(tester, ModelsScreen(app: app, recommended: recs, memory: 8 * _gb));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.byKey(const ValueKey('choose-file')), 300);
    final scroll = tester.state<ScrollableState>(find.byType(Scrollable).first);
    scroll.position.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    final button = tester.getBottomRight(find.byKey(const ValueKey('choose-file')));
    expect(button.dy, lessThanOrEqualTo(932 - 30), reason: 'the navigation inset must not cover Choose a file');
  });

  group('recommendations file', () {
    test('a list of the old Gemma 1.0 shape (fixture) parses as Recommended (E2B tuned for Cache, stock E4B) and Experimental (the two uncensored, and the E2B Q6 tuned for Cache)', () {
      final docs = File('test/fixtures/models-recommended-gemma-1.0.json').readAsStringSync();
      expect(File('assets/models/recommended.json').readAsStringSync(), File('../docs/models-recommended.json').readAsStringSync(),
          reason: 'copy docs/models-recommended.json to app/assets/models/recommended.json when it changes');
      final r = parseRecommendations(docs)!;
      String where(ModelRecommendation m) => m.url != null ? '${m.url}' : '${m.repo}@${m.revision}/${m.file}';
      expect(r.map(where), [
        'https://data.cached.info/models/cache-1.0/e2b-stock-cache-1.0-Q4_K_M.gguf',
        'unsloth/gemma-4-E4B-it-GGUF@bfc15c382204943c3a8fff0c750b94ae2364d7a3/gemma-4-E4B-it-Q4_K_M.gguf',
        'https://data.cached.info/models/cache-1.0/e2b-trevorjs-cache-1.0-Q4_K_M.gguf',
        'TrevorJS/gemma-4-E4B-it-uncensored-GGUF@771f130d4c49735ace331f68a80f7ae31387e51c/gemma-4-E4B-it-uncensored-Q4_K_M.gguf',
        'https://data.cached.info/models/cache-1.0/e2b-stock-cache-1.0-Q6_K.gguf',
      ]);
      expect(r.map((m) => m.section), [
        RecommendationSection.recommended,
        RecommendationSection.recommended,
        RecommendationSection.experimental,
        RecommendationSection.experimental,
        RecommendationSection.experimental,
      ]);
      expect(r.map((m) => m.sha256), [
        'bd342122ed2381d4b3d2aa87b0e4273cbfdf79058a72b126975baa0509c2ab2f',
        '85a896a047553e842f25297ee5b031d64ff30147d9c4af17b1e4b394cd1fab87',
        'cf255f6f71b6415c66fae529fb52f659c14d82741e98e07e38dabb685bccd0b8',
        'b2a89ec2df7f13440c723fb3fda2c531696cbe8e20ed2f1122f97a43aaafcb50',
        '09694d33cbca622556148e5e56fe97f1ecfeadbbdfbd24c4df6ede0708a6e330',
      ]);
      expect(r.map((m) => m.size), [3427879936, 4977171584, 3427873312, 5335285280, 3845346304]);
      expect(r.map((m) => m.uncensored), [false, false, true, true, false], reason: 'the E2B Q6 under Experimental is not uncensored');
      expect(r[0].kind, RecommendationKind.tunedForCache);
      expect(r[0].licence, 'Apache-2.0 (Gemma 4 E2B), fine-tuned by Cache');
      expect(r.any((m) => m.file.contains('Qwen')), isFalse);
      // A direct entry downloads from its own address; a Hugging Face entry from its pinned commit.
      final hub = HfHub();
      expect('${hub.downloadUrl(r[0].hfFile)}', 'https://data.cached.info/models/cache-1.0/e2b-stock-cache-1.0-Q4_K_M.gguf');
      expect('${hub.downloadUrl(r[1].hfFile)}', 'https://huggingface.co/unsloth/gemma-4-E4B-it-GGUF/resolve/bfc15c382204943c3a8fff0c750b94ae2364d7a3/gemma-4-E4B-it-Q4_K_M.gguf');
      expect(r[0].hfFile.fileName, 'e2b-stock-cache-1.0-Q4_K_M.gguf');
      expect(r[4].kind, RecommendationKind.tunedForCache);
      expect(r[4].licence, 'Apache-2.0 (Gemma 4 E2B), fine-tuned by Cache');
      expect('${hub.downloadUrl(r[4].hfFile)}', 'https://data.cached.info/models/cache-1.0/e2b-stock-cache-1.0-Q6_K.gguf');
    });

    test('an entry may carry its own settings; the five listed carry none (the usual ones apply)', () {
      final r = parseRecommendations(File('test/fixtures/models-recommended-gemma-1.0.json').readAsStringSync())!;
      expect(r.every((m) => m.settings.isEmpty && !m.settings.fetchFirst), isTrue);
      expect(r.first.settings.requestExtras, isEmpty, reason: 'requests go out exactly as today');
      final s = ModelSettings.fromJson({'temp': 1.0, 'top_k': 64, 'top_p': 0.95, 'min_p': 0.05, 'repeat_penalty': 1.0, 'n_ctx': 8192, 'max_tokens': 2048, 'stop': ['<x>'], 'fetch_first': true});
      expect([s.temp, s.topK, s.topP, s.minP, s.repeatPenalty, s.nCtx, s.maxTokens, s.stop, s.fetchFirst], [1.0, 64, 0.95, 0.05, 1.0, 8192, 2048, ['<x>'], true]);
      expect(s.requestExtras, {'temperature': 1.0});
    });

    test('a direct entry needs https and its checksum; a format 1 file is still read', () {
      Map<String, Object?> direct(String url, {String? sha}) => {'name': 'd', 'url': url, 'file': 'd.gguf', 'size': 10, 'sha256': sha, 'kind': 'tuned_for_cache'};
      final r = parseRecommendations(jsonEncode({
        'format': 2,
        'models': [direct('https://x.test/d.gguf', sha: 'a' * 64), direct('http://x.test/d.gguf', sha: 'a' * 64), direct('https://x.test/d.gguf')],
      }))!;
      expect(r, hasLength(1));
      expect(r.single.url, Uri.parse('https://x.test/d.gguf'));
      expect(parseRecommendations(_list([_entry('a', 'a.gguf', 10)], format: 1))!.single.section, RecommendationSection.recommended);
    });

    test('another format is not used; entries this app cannot use are left out', () {
      expect(parseRecommendations(_list([_entry('a', 'a.gguf', 10)], format: 3)), isNull);
      expect(parseRecommendations('not json'), isNull);
      final r = parseRecommendations(_list([
        _entry('ok', 'ok.gguf', 10, sha: 'f' * 64),
        _entry('kind', 'k.gguf', 10, kind: 'cache_pick'),
        _entry('nosize', 'n.gguf', 0),
        _entry('notgguf', 'n.bin', 10),
        _entry('badsha', 'b.gguf', 10, sha: 'xyz'),
      ]))!;
      expect(r.map((m) => m.name), ['ok', 'badsha']);
      expect(r.first.sha256, 'f' * 64);
      expect(r.last.sha256, isNull);
      expect(r.first.hfFile.fileName, 'ok.gguf');
    });

    test('the built-in list shows first and the published one replaces it; a failed fetch keeps the built-in one', () async {
      final ok = RecommendedModels(
        builtIn: () async => _list([_entry('built', 'b.gguf', 10)]),
        fetch: () async => _list([_entry('net', 'n.gguf', 10, kind: 'tuned_for_cache')]),
      );
      await ok.load();
      expect(ok.models.map((m) => m.name), ['net']);
      expect(ok.fromNetwork, isTrue);
      expect(ok.noneTuned, isFalse);
      final offline = RecommendedModels(
        builtIn: () async => _list([_entry('built', 'b.gguf', 10)]),
        fetch: () async => throw const SocketException('offline'),
      );
      await offline.load();
      expect(offline.models.map((m) => m.name), ['built']);
      expect(offline.fromNetwork, isFalse);
      expect(offline.noneTuned, isTrue);
      final bad = RecommendedModels(builtIn: () async => _list([_entry('built', 'b.gguf', 10)]), fetch: () async => '{"format": 9}');
      await bad.load();
      expect(bad.models.map((m) => m.name), ['built']);
    });
  });

  testWidgets('Experimental: "Not part of the standard set"; the uncensored entries carry the Uncensored tag, the E2B Q6 none', (tester) async {
    ModelDownloads.shared = _RecordingDownloads(app: app);
    final docs = File('test/fixtures/models-recommended-gemma-1.0.json').readAsStringSync();
    final recs = RecommendedModels(builtIn: () async => docs, fetch: () async => throw const SocketException('offline'));
    await show(tester, ModelsScreen(app: app, recommended: recs, memory: 8 * _gb));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.byKey(const ValueKey('recommended-e2b-stock-cache-1.0-Q6_K.gguf')), 200, scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    expect(find.text('Not part of the standard set. Some are uncensored and not recommended.'), findsOneWidget);
    expect(find.text('These models are uncensored. They are not recommended.'), findsNothing);
    expect(find.byKey(const ValueKey('uncensored-e2b-trevorjs-cache-1.0-Q4_K_M.gguf')), findsOneWidget);
    expect(find.byKey(const ValueKey('uncensored-gemma-4-E4B-it-uncensored-Q4_K_M.gguf')), findsOneWidget);
    expect(find.byKey(const ValueKey('uncensored-e2b-stock-cache-1.0-Q6_K.gguf')), findsNothing);
    expect(find.text('Uncensored'), findsNWidgets(2));
  });

  testWidgets('Models leads with Recommended: size, fit, label, then Search Hugging Face and Choose a file; a tap downloads',
      (tester) async {
    final d = _RecordingDownloads(app: app);
    ModelDownloads.shared = d;
    final recs = RecommendedModels(
      builtIn: () async => _list([_entry('Small', 'small-Q4_K_M.gguf', 3 * _gb), _entry('Big', 'big-Q4_K_M.gguf', 5 * _gb)]),
      fetch: () async => throw const SocketException('offline'),
    );
    await show(tester, ModelsScreen(app: app, recommended: recs, memory: 8 * _gb));
    await tester.pumpAndSettle();
    expect(find.text('RECOMMENDED'), findsOneWidget);
    expect(find.text('The model is the AI that answers your questions. It runs on this device, so it works with no signal. File sizes use storage; fit labels refer to RAM (working memory).'), findsOneWidget);
    expect(find.text('Small'), findsOneWidget);
    expect(find.text('A note about Small.'), findsOneWidget);
    expect(find.text('3.0 GB · Fits device RAM', findRichText: true), findsOneWidget);
    expect(find.text('5.0 GB · May be tight on RAM', findRichText: true), findsOneWidget);
    expect(find.text('Works with Cache, not tuned'), findsNWidgets(2));
    expect(find.text('Search Hugging Face'), findsOneWidget);
    expect(find.text('Choose a file'), findsOneWidget);
    expect(tester.getTopLeft(find.text('RECOMMENDED')).dy, lessThan(tester.getTopLeft(find.text('Search Hugging Face')).dy));

    // A tap opens the download pop-up; Download starts it.
    await tester.tap(find.text('Small'));
    await tester.pumpAndSettle();
    expect(find.text('Download small-Q4_K_M.gguf?'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('confirm-download')));
    await tester.pumpAndSettle();
    expect(d.started.map((f) => '${f.repo}/${f.path}'), ['acme/Small-GGUF/small-Q4_K_M.gguf']);
    await tester.tap(find.byKey(const ValueKey('model-big-Q4_K_M.gguf-download')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-download')));
    await tester.pumpAndSettle();
    expect(d.started.last.fileName, 'big-Q4_K_M.gguf');
    expect(app.active, isNull, reason: 'no model is ever chosen for the user');
  });

  testWidgets('a model tuned for Cache says so in its name and licence line, not in a second line', (tester) async {
    ModelDownloads.shared = _RecordingDownloads(app: app);
    final recs = RecommendedModels(
      builtIn: () async => _list([{..._entry('Gemma 4 E2B · tuned for Cache', 't.gguf', _gb, kind: 'tuned_for_cache'), 'licence': 'Apache-2.0 (Gemma 4 E2B), fine-tuned by Cache'}]),
      fetch: () async => throw const SocketException('offline'),
    );
    await show(tester, ModelsScreen(app: app, recommended: recs, memory: 8 * _gb));
    await tester.pumpAndSettle();
    expect(find.text('Gemma 4 E2B · tuned for Cache'), findsOneWidget);
    expect(find.text('Tuned for Cache'), findsNothing);
    expect(find.text('Apache-2.0 (Gemma 4 E2B), fine-tuned by Cache'), findsOneWidget);
  });

  testWidgets('a resting model shows as chosen, an active one as Active', (tester) async {
    File('${app.modelsDir!.path}/gemma-4-E2B-it-Q4_K_M.gguf').writeAsBytesSync(List.filled(2048, 1));
    await tester.runAsync(app.init);
    app.resting = app.models.single;
    await show(tester, ModelsScreen(app: app, memory: 8 * _gb));
    expect(find.textContaining('Chosen · loads when you ask'), findsOneWidget);
    expect(find.textContaining('Tap to use'), findsNothing);
    expect(find.textContaining('Active'), findsNothing);
    app.resting = null;
    app.active = app.models.single;
    await show(tester, ModelsScreen(app: app, memory: 8 * _gb));
    expect(find.textContaining('Active'), findsOneWidget);
    expect(find.textContaining('Chosen · loads when you ask'), findsNothing);
  });

  testWidgets('the active model can be unloaded; Ask then says no model is loaded, with Load', (tester) async {
    File('${app.modelsDir!.path}/gemma-4-E2B-it-Q4_K_M.gguf').writeAsBytesSync(List.filled(2048, 1));
    await tester.runAsync(app.init);
    app.active = app.models.single;
    final generation = app.modelGeneration;
    await show(tester, ModelsScreen(app: app, memory: 8 * _gb));
    expect(find.text('ON THIS DEVICE'), findsOneWidget);
    expect(find.textContaining('Active'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('unload-model')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    expect(app.active, isNull);
    expect(app.modelGeneration, generation + 1);
    expect(find.byKey(const ValueKey('unload-model')), findsNothing);
    expect(find.textContaining('Tap to use'), findsOneWidget);
    // The settings are written in the background: wait for the file (a slow runner took longer than the 50 ms above).
    final settings = File('${dir.path}/settings.json');
    await tester.runAsync(() async {
      for (var i = 0; i < 100 && !settings.existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    final saved = jsonDecode(settings.readAsStringSync()) as Map;
    expect(saved['lastModel'], isNull, reason: 'the next start does not load it again');

    await show(tester, AskScreen(app: app, chat: ChatController(actCore: const ActCoreStandIn(), tools: const [])));
    expect(find.text('No model'), findsWidgets);
    // A model is still on this device: not no-model mode, so Ask shows the fix at the top (1.0.30).
    expect(find.text('No model is loaded.'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Load gemma-4-E2B-it-Q4_K_M'), findsOneWidget);
  });

  testWidgets('Ask: the model name has its arrow and opens the model, the memory it takes, Unload and Manage models', (tester) async {
    File('${app.modelsDir!.path}/gemma-4-E2B-it-Q4_K_M.gguf').writeAsBytesSync(List.filled(2048, 1));
    await tester.runAsync(app.init);
    app.active = app.models.single;
    await show(tester, AskScreen(app: app, chat: ChatController(actCore: const ActCoreStandIn(), tools: const [])));
    expect(find.byIcon(Icons.keyboard_arrow_down), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('model-name')));
    await tester.pumpAndSettle();
    expect(find.textContaining('loaded · about 2 KB of memory'), findsOneWidget);
    expect(find.text('Unload: free the memory'), findsOneWidget);
    expect(find.text('Manage models'), findsOneWidget);
    await tester.tap(find.text('Manage models'));
    await tester.pumpAndSettle();
    expect(find.text('Models'), findsOneWidget);
  });

  testWidgets('empty Ask: "Get a model" when none is downloaded, and it opens Models', (tester) async {
    await show(tester, AskScreen(app: app, chat: ChatController(actCore: const ActCoreStandIn(), tools: const [])));
    expect(find.widgetWithText(FilledButton, 'Get a model'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('ask-open-models')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.text('Models'), findsOneWidget);
    expect(find.text('Choose a file'), findsOneWidget);
  });

  testWidgets('a tap outside a text field, or a scroll, closes the keyboard; Done on a single-line field does too', (tester) async {
    final focus = FocusNode();
    final other = FocusNode();
    addTearDown(focus.dispose);
    addTearDown(other.dispose);
    await tester.pumpWidget(MaterialApp(
      actions: keyboardActions,
      scrollBehavior: const CacheScrollBehavior(),
      home: Scaffold(
        body: Column(
          children: [
            TextField(key: const ValueKey('field'), focusNode: focus, maxLines: 4, minLines: 1),
            TextField(key: const ValueKey('single'), focusNode: other),
            Expanded(child: ListView(children: [for (var i = 0; i < 60; i++) SizedBox(height: 60, child: Text('row $i'))])),
          ],
        ),
      ),
    ));
    await tester.tap(find.byKey(const ValueKey('field')));
    await tester.pump();
    expect(focus.hasFocus, isTrue);
    await tester.tap(find.text('row 3'));
    await tester.pump();
    expect(focus.hasFocus, isFalse, reason: 'a tap outside');

    await tester.tap(find.byKey(const ValueKey('field')));
    await tester.pump();
    expect(focus.hasFocus, isTrue);
    await tester.drag(find.text('row 5'), const Offset(0, -300));
    await tester.pump();
    expect(focus.hasFocus, isFalse, reason: 'a scroll');

    await tester.tap(find.byKey(const ValueKey('single')));
    await tester.pump();
    expect(other.hasFocus, isTrue);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(other.hasFocus, isFalse, reason: 'Done');
  });

  test('phone memory: read on Android, Linux, iPhone and Mac; null where there is no sysctl', () async {
    final m = await totalMemoryBytes();
    if (Platform.isAndroid || Platform.isLinux || Platform.isIOS || Platform.isMacOS) {
      expect(m, greaterThan(0));
    } else {
      expect(m, isNull);
    }
    if (Platform.isMacOS || Platform.isIOS) {
      expect(sysctlMemsize(), greaterThan(_gb));
    } else if (Platform.isWindows) {
      expect(sysctlMemsize(), isNull);
    }
  });
}
