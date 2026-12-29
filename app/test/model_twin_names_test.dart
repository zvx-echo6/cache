// Two recommended files read the same ("Gemma 4 E2B · Q4_K_M") and could not be told apart. A recommended model now shows its
// name from the recommended list ("Gemma 4 E2B · tuned for Cache") with its size and quantisation under it ("3.2 GB · Q4_K_M");
// any other model keeps the name from its GGUF's general.name, as before. Checked at every place a model's name shows.

import 'dart:io';

import 'package:cache/app_state.dart';
import 'package:cache/chat/chat_controller.dart';
import 'package:cache/models/model_downloads.dart';
import 'package:cache/models/recommendations.dart';
import 'package:cache/platform/memory.dart';
import 'package:cache/screens/ask_screen.dart';
import 'package:cache/screens/models_screen.dart';
import 'package:cache/screens/settings/assistant_page.dart';
import 'package:cache/theme.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/act_core_stand_in.dart';
import 'support/gguf_bytes.dart';
import 'support/settings_rig.dart';

const _stockFile = 'e2b-stock-cache-1.0-Q4_K_M.gguf';
const _trevorFile = 'e2b-trevorjs-cache-1.0-Q4_K_M.gguf';
const _q6File = 'e2b-stock-cache-1.0-Q6_K.gguf';
const _smolFile = 'SmolLM2-135M-Instruct-Q4_0.gguf';

// The sizes the list gives these files.
const _stockSize = 3427879936;
const _trevorSize = 3427873312;
const _q6Size = 3845346304;

const _gemma = ModelInfo(description: 'gemma4 E2B Q4_K - Medium', nCtx: 8192, chatFormat: 'gemma', supportsTools: true);
const _smol = ModelInfo(description: 'llama 256M Q4_0', nCtx: 8192, chatFormat: 'x', supportsTools: true);

class _Session implements LlamaSession {
  _Session(this.info);
  ModelInfo info;
  @override
  Future<ModelInfo> load(String path, {int nCtx = 8192, bool repackWeights = false, String? prefixDir, int prereadMbps = 0, int nUbatch = 0}) async => info;
  @override
  Future<void> unload() async {}
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

/// The old Gemma 1.0 list kept as a fixture (test/fixtures/models-recommended-gemma-1.0.json), read as the app's built-in copy.
Future<RecommendedModels> _realList() async {
  final list = RecommendedModels(
    builtIn: () async => File('test/fixtures/models-recommended-gemma-1.0.json').readAsStringSync(),
    fetch: () async => throw const SocketException('offline'),
  );
  await list.load();
  return list;
}

/// Wires an app to [list] as main.dart does.
void _wire(AppState app, RecommendedModels list) {
  app.isRecommended = (e) => list.isRecommendedFile(e.fileName);
  app.recommendedName = (e) => list.nameOfFile(e.fileName);
  app.recommendedReady = list.ready;
}

ModelEntry _entry(Directory dir, String file, int size) => ModelEntry(path: '${dir.path}/$file', size: size);

void main() {
  late Directory dir;
  late AppState app;
  late RecommendedModels list;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('twin-names');
    app = AppState(
      settingsDirOverride: dir,
      modelsDirOverride: Directory('${dir.path}/models'),
      memory: () async => const MemoryReading(avail: 8 << 30, total: 16 << 30, threshold: 200 << 20),
      session: _Session(_gemma),
    );
    app.modelsDir = Directory('${dir.path}/models')..createSync();
    list = await _realList();
    _wire(app, list);
  });
  tearDown(() {
    ModelDownloads.shared = null;
    dir.deleteSync(recursive: true);
  });

  group('the names', () {
    test('the two recommended Q4 files, and the Q6, read differently: the list names, with size and quant under', () {
      final stock = _entry(app.modelsDir!, _stockFile, _stockSize);
      final trevor = _entry(app.modelsDir!, _trevorFile, _trevorSize);
      final q6 = _entry(app.modelsDir!, _q6File, _q6Size);
      expect(app.displayName(stock), 'Gemma 4 E2B · tuned for Cache');
      expect(app.displayName(trevor), 'Gemma 4 E2B uncensored · tuned for Cache');
      expect(app.displayName(q6), 'Gemma 4 E2B Q6 · tuned for Cache');
      expect(app.sizeLine(stock), '3.2 GB · Q4_K_M');
      expect(app.sizeLine(trevor), '3.2 GB · Q4_K_M');
      expect(app.sizeLine(q6), '3.6 GB · Q6_K');
    });

    test('a list name that already ends with the quant does not repeat it on the second line', () {
      final e4b = _entry(app.modelsDir!, 'gemma-4-E4B-it-Q4_K_M.gguf', 4977171584);
      final e4bUnc = _entry(app.modelsDir!, 'gemma-4-E4B-it-uncensored-Q4_K_M.gguf', 5335285280);
      final e2b = _entry(app.modelsDir!, _stockFile, _stockSize);
      expect(app.displayName(e4b), 'Gemma 4 E4B · Q4_K_M');
      expect(app.sizeLine(e4b), '4.6 GB');
      expect(app.displayName(e4bUnc), 'Gemma 4 E4B uncensored · Q4_K_M');
      expect(app.sizeLine(e4bUnc), '5.0 GB');
      expect(app.sizeLine(e2b), '3.2 GB · Q4_K_M');
    });

    test('after a load the same names stand (llama.cpp\'s description does not decide)', () async {
      final f = File('${app.modelsDir!.path}/$_stockFile')..writeAsBytesSync(ggufBytes([kvString('general.name', 'Cache Merge E2B Stock')]));
      final e = ModelEntry(path: f.path, size: _stockSize);
      app.models = [e];
      await app.activate(e);
      expect(app.displayName(e), 'Gemma 4 E2B · tuned for Cache');
      expect(app.plainName(e), 'Gemma 4 E2B', reason: 'plainName is the short name, as on rel-1.1');
      expect(app.headerName(e), 'Gemma 4 E2B');
      expect(app.sizeLine(e), '3.2 GB · Q4_K_M');
    });

    test('plainName is the short name as on rel-1.1: the stored one, else the file name; never the list name', () {
      final e = _entry(app.modelsDir!, _stockFile, _stockSize);
      expect(app.plainName(e), 'e2b-stock-cache-1.0-Q4_K_M');
    });

    test('a name stored by an earlier build is not shown for a recommended file', () async {
      final e = _entry(app.modelsDir!, _stockFile, _stockSize);
      expect(app.displayName(e), isNot('Gemma 4 E2B · Q4_K_M'));
      expect(app.displayName(e), 'Gemma 4 E2B · tuned for Cache');
    });

    test('a model that is not recommended keeps general.name and the quant, with the size alone under', () async {
      (app.session as _Session).info = _smol;
      final f = File('${app.modelsDir!.path}/$_smolFile')..writeAsBytesSync(ggufBytes([kvString('general.name', 'SmolLM2 135M Instruct')]));
      final e = ModelEntry(path: f.path, size: 120 << 20);
      app.models = [e];
      await app.activate(e);
      expect(app.displayName(e), 'SmolLM2 135M Instruct · Q4_0');
      expect(app.sizeLine(e), '120 MB');
    });
  });

  group('every place a model\'s name shows', () {
    Future<void> show(WidgetTester tester, Widget home) async {
      tester.view.physicalSize = const Size(1290, 2796);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: home));
      await tester.pump();
    }

    Widget ask() => AskScreen(app: app, chat: ChatController(actCore: const ActCoreStandIn(), tools: const []));

    testWidgets('Ask header and its menu: the short name, not the list name', (tester) async {
      final f = File('${app.modelsDir!.path}/$_trevorFile')..writeAsBytesSync(ggufBytes([kvString('general.name', 'Cache Merge E2B Uncensored')]));
      final e = ModelEntry(path: f.path, size: _trevorSize);
      app.models = [e];
      await tester.runAsync(() => app.activate(e));
      await show(tester, ask());
      expect(find.descendant(of: find.byKey(const ValueKey('model-name')), matching: find.text('Gemma 4 E2B')), findsOneWidget);
      expect(find.textContaining('tuned for Cache'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('model-name')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Gemma 4 E2B · loaded'), findsOneWidget);
      expect(find.textContaining('tuned for Cache'), findsNothing);
    });

    testWidgets('Ask > Switch model: the two Q4 files are told apart, with the size and quant under', (tester) async {
      final q6 = _entry(app.modelsDir!, _q6File, _q6Size);
      final stock = _entry(app.modelsDir!, _stockFile, _stockSize);
      final trevor = _entry(app.modelsDir!, _trevorFile, _trevorSize);
      app.models = [q6, stock, trevor];
      await show(tester, ask());
      await tester.tap(find.byKey(const ValueKey('model-name')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('model-menu-switch')));
      await tester.pumpAndSettle();
      expect(find.text('Gemma 4 E2B · tuned for Cache'), findsOneWidget);
      expect(find.text('Gemma 4 E2B uncensored · tuned for Cache'), findsOneWidget);
      expect(find.text('Gemma 4 E2B Q6 · tuned for Cache'), findsOneWidget);
      expect(find.text('3.2 GB · Q4_K_M'), findsNWidgets(2));
      expect(find.text('3.6 GB · Q6_K'), findsOneWidget);
      expect(find.text('Gemma 4 E2B · Q4_K_M'), findsNothing);
    });

    testWidgets('Ask > Switch model: a model that is not recommended shows as before', (tester) async {
      final stock = _entry(app.modelsDir!, _stockFile, _stockSize);
      final smol = ModelEntry(path: '${app.modelsDir!.path}/$_smolFile', size: 120 << 20);
      File(smol.path).writeAsBytesSync(ggufBytes([kvString('general.name', 'SmolLM2 135M Instruct')]));
      (app.session as _Session).info = _smol;
      await tester.runAsync(() => app.activate(smol));
      app.models = [stock, smol];
      app.active = stock;
      await show(tester, ask());
      await tester.tap(find.byKey(const ValueKey('model-name')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('model-menu-switch')));
      await tester.pumpAndSettle();
      expect(find.text('SmolLM2 135M Instruct · Q4_0'), findsOneWidget);
      expect(find.text('120 MB'), findsOneWidget);
    });

    testWidgets('Models (on this device): the list name, with the size and quant', (tester) async {
      final stock = _entry(app.modelsDir!, _stockFile, _stockSize);
      final trevor = _entry(app.modelsDir!, _trevorFile, _trevorSize);
      app.models = [stock, trevor];
      await show(tester, ModelsScreen(app: app, recommended: list, memory: 16 << 30));
      expect(find.text('Gemma 4 E2B · tuned for Cache'), findsWidgets);
      expect(find.text('Gemma 4 E2B uncensored · tuned for Cache'), findsWidgets);
      expect(find.textContaining('3.2 GB · Q4_K_M · Tap to use'), findsNWidgets(2));
    });

    testWidgets('Ask settings: the list name as the row, size and quant in its status', (tester) async {
      final r = await SettingsRig.create(tester);
      _wire(r.app, list);
      final e = _entry(r.modelsDir, _stockFile, _stockSize);
      r.app.models = [e];
      r.app.active = e;
      await r.show(tester, AssistantPage(deps: r.deps));
      await tester.pump();
      expect(find.text('Gemma 4 E2B · tuned for Cache'), findsOneWidget);
      expect(find.textContaining('3.2 GB · Q4_K_M'), findsOneWidget);
      await r.dispose(tester);
    });

    testWidgets('Ask settings, a resting model: the model row names it by the list name, with Loads when you open Ask', (tester) async {
      final r = await SettingsRig.create(tester);
      _wire(r.app, list);
      final e = _entry(r.modelsDir, _trevorFile, _trevorSize);
      r.app.models = [e];
      r.app.resting = e;
      await r.show(tester, AssistantPage(deps: r.deps));
      await tester.pump();
      expect(find.text(r.app.displayName(e)), findsOneWidget);
      expect(find.textContaining('Loads when you open Ask'), findsOneWidget);
      await r.dispose(tester);
    });
  });

  // On a cold start the chosen model is only resting: nothing has asked for the recommended list yet (it was read only when a model
  // loaded or Models opened), so the row showed the stored name. The app now follows the list from the start.
  group('a resting recommended model, the list not read yet', () {
    late RecommendedModels cold;
    late int fetched;
    setUp(() {
      fetched = 0;
      cold = RecommendedModels(
        builtIn: () async => File('test/fixtures/models-recommended-gemma-1.0.json').readAsStringSync(),
        fetch: () async {
          fetched++;
          throw const SocketException('offline');
        },
      );
    });

    testWidgets('Ask settings: the list name and "3.2 GB · Q4_K_M · Loads when you open Ask"', (tester) async {
      final r = await SettingsRig.create(tester);
      r.app.followRecommended(cold);
      final e = _entry(r.modelsDir, _stockFile, _stockSize);
      r.app.models = [e];
      r.app.resting = e;
      await r.show(tester, AssistantPage(deps: r.deps));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      expect(find.text('Gemma 4 E2B · tuned for Cache'), findsOneWidget);
      expect(find.text('On this device · 3.2 GB · Q4_K_M · Loads when you open Ask'), findsOneWidget);
      expect(fetched, 0, reason: 'starting up reads the built-in copy only, never the network');
      await r.dispose(tester);
    });

    testWidgets('a model that is not recommended is as before (no quant, its stored name)', (tester) async {
      final r = await SettingsRig.create(tester);
      r.app.followRecommended(cold);
      final e = _entry(r.modelsDir, _smolFile, 120 << 20);
      r.app.models = [e];
      r.app.resting = e;
      await r.show(tester, AssistantPage(deps: r.deps));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      expect(find.text('On this device · 120 MB · Loads when you open Ask'), findsOneWidget);
      await r.dispose(tester);
    });
  });
}
