// The LiteRT-LM wiring in the app (plan section 7): the models listing with LiteRT on and off, the vocabulary sidecar hidden, the engine
// swap in both directions (one engine at a time), release and unload freeing the LiteRT engine, the memory estimate, the bench's
// backend option, and the backend choice function main.dart uses. The Kotlin side is a recording channel; the template layer a stand-in.
import 'dart:io';

import 'package:cache/app_state.dart';
import 'package:cache/chat/local_llama_backend.dart';
import 'package:cache/chat/model_name.dart';
import 'package:cache/chat/prompt_read_ahead.dart' show LocalReadAhead;
import 'package:cache/chat/tool_loop.dart';
import 'package:cache/chat/tools_text.dart';
import 'package:cache/litert/litert_flag.dart';
import 'package:cache/litert/litert_runtime.dart';
import 'package:cache/litert/litert_wiring.dart';
import 'package:cache/litert/litertlm_header.dart';
import 'package:cache/litert/prompt_template.dart';
import 'package:cache/platform/bench_options.dart';
import 'package:cache/platform/memory.dart';
import 'package:cache/platform/memory_need.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'tool_loop_test.dart' show FakeBackend, FakeSearch, answer, r, toolCall;

const _info = ModelInfo(description: 'Gemma 4 E2B', nCtx: 8192, chatFormat: 'gemma', supportsTools: true);
const _mb = 1 << 20;

/// What happened, in order: `session.load`, `session.unload`, `litert.load`, `litert.unload`.
class _Log {
  final List<String> events = [];
  final List<Map<Object?, Object?>> litertLoads = [];
  final List<String?> templates = [];
}

class _Session implements LlamaSession {
  _Session(this.log);

  final _Log log;
  bool loaded = false;

  @override
  Future<ModelInfo> load(String path, {int nCtx = 8192, bool repackWeights = false, String? prefixDir, int prereadMbps = 0, int nUbatch = 0}) async {
    log.events.add('session.load');
    loaded = true;
    return _info;
  }

  @override
  Future<void> unload() async {
    log.events.add('session.unload');
    loaded = false;
  }

  @override
  bool get isLoaded => loaded;

  @override
  Stream<int?> get queuePosition => const Stream<int?>.empty();

  @override
  dynamic noSuchMethod(Invocation i) => null;
}

class _Template implements PromptTemplate {
  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation i) => null;
}

void main() {
  late Directory dir;
  late Directory models;
  late _Log log;
  late _Session session;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    dir = Directory.systemTemp.createTempSync('litert-app-state');
    models = Directory('${dir.path}/models')..createSync();
    log = _Log();
    session = _Session(log);
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('cache/litert'), (call) async {
      log.events.add('litert.${call.method}');
      if (call.method == 'load') {
        log.litertLoads.add(call.arguments as Map<Object?, Object?>);
        return {'backend': 'cpu', 'loadMs': 3};
      }
      return null;
    });
    m.setMockStreamHandler(const EventChannel('cache/litert/stream'), MockStreamHandler.inline(onListen: (a, s) {}, onCancel: (a) {}));
  });

  tearDown(() {
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('cache/litert'), null);
    m.setMockStreamHandler(const EventChannel('cache/litert/stream'), null);
    dir.deleteSync(recursive: true);
  });

  void file(String name, [int bytes = 4]) => File('${models.path}/$name').writeAsBytesSync(List.filled(bytes, 1));

  LiteRtRuntime runtime() => LiteRtRuntime(
        loadTemplate: (vocab, template) {
          log.templates.add(template);
          return _Template();
        },
        readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: 'THE-MODELS-OWN-JINJA', hasPromptTemplates: false),
        findVocab: (path, extra) => '$path.vocab',
      );

  AppState app({bool liteRt = true, LiteRtRuntime? rt}) => AppState(
        settingsDirOverride: dir,
        modelsDirOverride: models,
        session: session,
        liteRtEnabled: liteRt,
        liteRt: rt,
        memory: () async => MemoryReading(avail: 6 << 30, total: 8 << 30, threshold: 200 * _mb),
        bench: () async => BenchOptions.off,
      )..liteRtCacheDir = (() async => '${dir.path}/cache');

  Future<AppState> started({bool liteRt = true}) async {
    final a = app(liteRt: liteRt, rt: runtime());
    await a.init();
    return a;
  }

  group('the models listing', () {
    test('with LiteRT off nothing changes: .gguf only, a .litertlm file and its sidecar are not listed', () async {
      file('chat-Q4_K_M.gguf');
      file('lfm.litertlm');
      file('lfm.litertlm.vocab');
      final a = await started(liteRt: false);
      expect(a.models.map((e) => e.fileName), ['chat-Q4_K_M.gguf']);
    });

    test('with LiteRT on a .litertlm file is listed by its name without the extension; the sidecar stays hidden', () async {
      file('chat-Q4_K_M.gguf');
      file('LFM2.5-2.6B-int4.litertlm');
      file('LFM2.5-2.6B-int4.litertlm.vocab');
      final a = await started();
      expect(a.models.map((e) => e.fileName), ['chat-Q4_K_M.gguf', 'LFM2.5-2.6B-int4.litertlm']);
      expect(a.models.last.name, 'LFM2.5-2.6B-int4');
      expect(a.models.any((e) => e.fileName.endsWith('.vocab')), isFalse);
    });

    test('the default of liteRtEnabled is the build flag on this platform: off on a Linux desktop', () {
      expect(AppState(settingsDirOverride: dir, session: session).liteRtEnabled, Platform.isAndroid || Platform.isIOS);
    });

    test('LiteRT runs on Android and iOS only, and not in a build with it turned off', () {
      bool on({bool build = true, bool web = false, bool android = false, bool ios = false}) =>
          liteRtFor(build: build, web: web, android: android, ios: ios);
      expect(on(android: true), isTrue);
      expect(on(ios: true), isTrue);
      expect(on(), isFalse, reason: 'Linux, macOS, Windows');
      expect(on(web: true), isFalse);
      expect(on(web: true, android: true), isFalse);
      expect(on(build: false, android: true), isFalse);
      expect(on(build: false, ios: true), isFalse);
      expect(kLiteRtBuild, isTrue, reason: 'on by default');
    });

    test('isLiteRtModel goes by the extension, and names lose .litertlm', () {
      expect(AppState.isLiteRtModel('/m/a.litertlm'), isTrue);
      expect(AppState.isLiteRtModel('/m/A.LITERTLM'), isTrue);
      expect(AppState.isLiteRtModel('/m/a.gguf'), isFalse);
      expect(AppState.isLiteRtModel('/m/a.litertlm.vocab'), isFalse);
      expect(quantFromFileName('LFM2.5-2.6B-Q4_K_M.litertlm'), 'Q4_K_M');
    });
  });

  group('sidecar import and delete', () {
    test('importing a .litertlm.vocab through copyIn keeps its exact name, does not throw, and stays unlisted', () async {
      final a = await started();
      final src = File('${dir.path}/picked.bin')..writeAsBytesSync([1, 2, 3, 4, 5]);
      final r = await a.copyIn(src, name: 'LFM2.5-2.6B-int4.litertlm.vocab');
      expect(r, isNull);
      expect(File('${models.path}/LFM2.5-2.6B-int4.litertlm.vocab').readAsBytesSync(), [1, 2, 3, 4, 5]);
      expect(a.loadError, isNull);
      expect(a.models.any((e) => e.fileName.endsWith('.vocab')), isFalse);
    });

    test('deleting a .litertlm model deletes its .litertlm.vocab sidecar too', () async {
      file('LFM2.5-2.6B-int4.litertlm');
      file('LFM2.5-2.6B-int4.litertlm.vocab');
      file('other.litertlm.vocab');
      final a = await started();
      final entry = a.models.singleWhere((e) => e.fileName == 'LFM2.5-2.6B-int4.litertlm');
      expect(await a.deleteModel(entry), isTrue);
      expect(File('${models.path}/LFM2.5-2.6B-int4.litertlm').existsSync(), isFalse);
      expect(File('${models.path}/LFM2.5-2.6B-int4.litertlm.vocab').existsSync(), isFalse);
      expect(File('${models.path}/other.litertlm.vocab').existsSync(), isTrue);
    });
  });

  group('one engine at a time', () {
    test('a .litertlm model: llama.cpp lets go first, then LiteRT loads it with the vocabulary template and the cache folder', () async {
      file('chat.gguf');
      file('lfm.litertlm');
      final a = await started();
      await a.activate(a.models.firstWhere((e) => e.fileName == 'lfm.litertlm'));
      expect(a.loadError, isNull);
      expect(log.events, ['session.unload', 'litert.load']);
      expect(log.litertLoads.single['path'], '${models.path}/lfm.litertlm');
      expect(log.litertLoads.single['maxNumTokens'], kContextTokens);
      expect(log.litertLoads.single['cacheDir'], '${dir.path}/cache');
      expect(log.templates.single, isNull, reason: 'the Ask build takes the sidecar vocabulary template, not the file\'s own Jinja');
      expect(a.active?.fileName, 'lfm.litertlm');
      expect(a.activeInfo?.chatFormat, 'litert');
    });

    test('then a .gguf model: LiteRT is freed before llama.cpp loads', () async {
      file('chat.gguf');
      file('lfm.litertlm');
      final a = await started();
      await a.activate(a.models.firstWhere((e) => e.fileName == 'lfm.litertlm'));
      log.events.clear();
      await a.activate(a.models.firstWhere((e) => e.fileName == 'chat.gguf'));
      // (the runtime sends its own stop before the unload)
      expect(log.events.where((e) => e != 'litert.stop'), ['litert.unload', 'session.load']);
      expect(a.active?.fileName, 'chat.gguf');
    });

    test('a .litertlm that fails to load leaves the active .gguf model active and loaded, and shows the error', () async {
      file('chat.gguf');
      file('stock.litertlm');
      final rt = LiteRtRuntime(
        loadTemplate: (vocab, template) => _Template(),
        readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: 'J', hasPromptTemplates: true),
        findVocab: (path, extra) => '$path.vocab',
      );
      final a = app(rt: rt);
      await a.init();
      await a.activate(a.models.firstWhere((e) => e.fileName == 'chat.gguf'));
      final generation = a.modelGeneration;
      log.events.clear();
      await a.activate(a.models.firstWhere((e) => e.fileName == 'stock.litertlm'));
      expect(a.loadError, contains('prompt templates'));
      expect(a.failed?.fileName, 'stock.litertlm');
      expect(a.active?.fileName, 'chat.gguf');
      expect(a.activeInfo, isNotNull);
      expect(log.events.last, 'session.load', reason: 'the previous model is loaded again after the failed attempt let go of it');
      expect(a.modelGeneration, generation);
    });

    test('a .litertlm whose engine fails to start leaves the previous .litertlm active', () async {
      file('good.litertlm');
      file('bad.litertlm');
      final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      m.setMockMethodCallHandler(const MethodChannel('cache/litert'), (call) async {
        log.events.add('litert.${call.method}');
        if (call.method == 'load') {
          final path = (call.arguments as Map<Object?, Object?>)['path'] as String;
          if (path.endsWith('bad.litertlm')) throw PlatformException(code: 'load', message: 'engine creation failed');
          return {'backend': 'cpu', 'loadMs': 3};
        }
        return null;
      });
      final a = await started();
      await a.activate(a.models.firstWhere((e) => e.fileName == 'good.litertlm'));
      await a.activate(a.models.firstWhere((e) => e.fileName == 'bad.litertlm'));
      expect(a.loadError, contains('engine creation failed'));
      expect(a.failed?.fileName, 'bad.litertlm');
      expect(a.active?.fileName, 'good.litertlm');
      expect(log.events.where((e) => e == 'litert.load').length, 4, reason: 'good, bad on the GPU then the CPU, good again');
    });

    test('a .gguf model with LiteRT never used makes no LiteRT call at all', () async {
      file('chat.gguf');
      final a = await started();
      await a.activate(a.models.single);
      expect(log.events, ['session.load']);
    });

    test('unload() and release() free the LiteRT engine too', () async {
      file('lfm.litertlm');
      final a = await started();
      await a.activate(a.models.single);
      log.events.clear();
      await a.release();
      expect(log.events, contains('litert.unload'));
      expect(log.events, contains('session.unload'));
      expect(a.resting?.fileName, 'lfm.litertlm');
      await a.activate(a.resting!);
      log.events.clear();
      await a.unload();
      expect(log.events, contains('litert.unload'));
      expect(a.active, isNull);
    });
  });

  group('memory', () {
    test('a .litertlm file is the file plus 512 MB on cpu, plus 1024 MB on gpu, and the log line says estimate', () {
      final cpu = memoryNeedForLiteRt(2000 * _mb);
      final gpu = memoryNeedForLiteRt(2000 * _mb, gpu: true);
      expect(cpu.total, 2512 * _mb);
      expect(gpu.total, 3024 * _mb);
      expect(cpu.logLine, 'Memory need: 2512 MB (file + 512 MB, cpu) estimate');
      expect(gpu.logLine, endsWith('estimate'));
    });

    test('memoryNeedForFile and needOf take the .litertlm branch (no header read)', () async {
      file('lfm.litertlm', 1000);
      final path = '${models.path}/lfm.litertlm';
      expect((await memoryNeedForFile(path, fallbackBytes: 1000)), isNotNull);
      expect((await memoryNeedForFile(path, fallbackBytes: 1000))!.total, 1000 + 512 * _mb);
      expect((await memoryNeedForFile(path, fallbackBytes: 1000, gpu: true))!.total, 1000 + 1024 * _mb);
      final a = await started();
      expect((await a.needOf(a.models.single))!.total, 1000 + 1024 * _mb, reason: 'the GPU is the default backend');
    });
  });

  group('the bench\'s backend option', () {
    const channel = MethodChannel('cache/bench');
    void answer(Object? Function() f) => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (c) async => f());
    tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    test('cache_litert_backend counts in the test APK, is logged in the options line, and anything else is null', () async {
      answer(() => {'testApk': true, 'cache_litert_backend': 'gpu'});
      final o = await readBenchOptions(android: true);
      expect(o.litertBackend, 'gpu');
      expect('$o', contains('cache_litert_backend=gpu'));
      answer(() => {'testApk': true});
      expect((await readBenchOptions(android: true)).litertBackend, isNull);
      expect('${await readBenchOptions(android: true)}', 'preread_mbps=0');
      answer(() => {'testApk': true, 'cache_litert_backend': 'tpu'});
      expect((await readBenchOptions(android: true)).litertBackend, isNull);
      answer(() => {'testApk': false, 'cache_litert_backend': 'gpu'});
      expect((await readBenchOptions(android: true)).litertBackend, isNull);
    });

    test('the load passes the bench\'s backend to the engine', () async {
      file('lfm.litertlm');
      final a = AppState(
        settingsDirOverride: dir,
        modelsDirOverride: models,
        session: session,
        liteRtEnabled: true,
        liteRt: runtime(),
        bench: () async => const BenchOptions(litertBackend: 'gpu'),
      )..liteRtCacheDir = (() async => '${dir.path}/cache');
      await a.init();
      await a.activate(a.models.single);
      expect(log.litertLoads.single['backend'], 'gpu');
    });
  });

  group('the backend choice (main.dart)', () {
    test('no active model: no backend; a .gguf: the llama backend with its queue; a .litertlm: the LiteRT backend, no queue', () async {
      file('chat.gguf');
      file('lfm.litertlm');
      final a = await started();
      expect(chatBackendFor(a).backend, isNull);
      expect(activeModelIsLiteRt(a), isFalse);
      await a.activate(a.models.firstWhere((e) => e.fileName == 'chat.gguf'));
      var c = chatBackendFor(a);
      expect(c.backend, isA<LocalLlamaBackend>());
      expect(c.queuePosition, isNotNull);
      await a.activate(a.models.firstWhere((e) => e.fileName == 'lfm.litertlm'));
      c = chatBackendFor(a);
      expect(c.backend, isA<LiteRtBackend>());
      expect(c.queuePosition, isNull);
      expect(activeModelIsLiteRt(a), isTrue);
    });

    /// The requests of one question asked with [name] active, the model answering a native `search` call and then text.
    Future<({String? family, List<Map<String, dynamic>> requests, FakeSearch search, String answered})> asked(String name, {bool? toolsText}) async {
      file(name);
      final a = await started();
      await a.activate(a.models.firstWhere((e) => e.fileName == name));
      final backend = FakeBackend([(_) => toolCall('water'), (_) => answer('Boil it [1].')]);
      final search = FakeSearch([[r('T', 'S')]]);
      final loop = ToolLoop(backend: backend, tools: [search], toolsText: toolsText, toolFamily: chatToolFamilyFor(a));
      final updates = await loop.ask('water?').toList();
      return (family: chatToolFamilyFor(a), requests: backend.requests, search: search, answered: updates.last.text);
    }

    String systemOf(Map<String, dynamic> request) => ((request['messages'] as List).first as Map)['content'] as String;

    test('text tools requested, active LFM .litertlm: family lfm2, tool signatures in the system prompt, no tools field', () async {
      final got = await asked('LFM2.5-2.6B.litertlm', toolsText: true);
      expect(got.family, 'lfm2');
      for (final request in got.requests) {
        expect(request.containsKey('tools'), isFalse);
        expect(systemOf(request), contains('\nTools:\n'));
      }
    });

    test('by default a LiteRT model gets the text tools: signatures in the system prompt, no tools field, and the backend told so', () async {
      final got = await asked('LFM2.5-2.6B.litertlm');
      for (final request in got.requests) {
        expect(request.containsKey('tools'), isFalse);
        expect(systemOf(request), contains('\nTools:\n'));
      }
      final a = await started();
      await a.activate(a.models.firstWhere((e) => e.fileName == 'LFM2.5-2.6B.litertlm'));
      expect(liteRtTextTools(a), isTrue);
      expect((chatBackendFor(a).backend! as LiteRtBackend).textTools, isTrue);
    });

    test('Gemma LiteRT sends structured tools and parses calls with the template', () async {
      const name = 'gemma4-e2b-cache-r3-c8k-int8.litertlm';
      final got = await asked(name);
      expect(got.family, isNull);
      expect(got.requests, hasLength(2));
      for (final request in got.requests) {
        expect(request['tools'], isA<List>());
        expect(systemOf(request), isNot(contains('Tools:')));
      }
      expect(got.answered, 'Boil it [1].');

      final a = await started();
      await a.activate(a.models.firstWhere((e) => e.fileName == name));
      expect(liteRtTextTools(a), isFalse);
      expect((chatBackendFor(a).backend! as LiteRtBackend).textTools, isFalse);
    });

    test('by default a GGUF model keeps the structured tools', () async {
      final got = await asked('LFM2.5-2.6B-cache-r3-Q4_K_M.gguf');
      for (final request in got.requests) {
        expect(request['tools'], isA<List>());
        expect(systemOf(request), isNot(contains('Tools:')));
      }
    });

    test('CACHE_TOOLS_TEXT off turns the text tools off for a LiteRT model', () async {
      expect(toolsTextFor(''), isTrue);
      expect(toolsTextFor('true'), isTrue);
      expect(toolsTextFor('lfm2'), isTrue);
      expect(toolsTextFor('gemma4'), isTrue);
      expect(toolsTextFor('false'), isFalse);
      expect(toolsTextFor('0'), isFalse);
      final got = await asked('LFM2.5-2.6B.litertlm', toolsText: toolsTextFor('false'));
      for (final request in got.requests) {
        expect(request['tools'], isA<List>());
        expect(systemOf(request), isNot(contains('Tools:')));
      }
    });

    test('text tools requested, active LFM r3 .gguf: structured tools and no signatures, as without the switch', () async {
      const name = 'LFM2.5-2.6B-cache-r3-Q4_K_M.gguf';
      final got = await asked(name, toolsText: true);
      final plain = await asked(name, toolsText: false);
      expect(got.requests.length, plain.requests.length);
      for (var i = 0; i < got.requests.length; i++) {
        expect(got.requests[i]['tools'], isA<List>());
        expect(got.requests[i]['tools'], plain.requests[i]['tools']);
        expect(systemOf(got.requests[i]), isNot(contains('Tools:')));
        expect(systemOf(got.requests[i]), systemOf(plain.requests[i]));
      }
    });

    test('text tools requested, active Gemma .gguf: structured tools, and the native tool call is run as before', () async {
      final got = await asked('gemma-4-E2B-it-Q4_K_M.gguf', toolsText: true);
      for (final request in got.requests) {
        expect(request['tools'], isA<List>());
        expect(systemOf(request), isNot(contains('Tools:')));
      }
      expect(got.search.calls, 1);
      expect(got.answered, 'Boil it [1].');
    });

    test('the read ahead engine follows the active model', () async {
      file('chat.gguf');
      file('lfm.litertlm');
      final a = await started();
      final engine = readAheadEngineFor(a, llama: LocalReadAhead(session, busy: () => false), busy: () => false);
      await a.activate(a.models.firstWhere((e) => e.fileName == 'chat.gguf'));
      expect(engine.isLoaded, isTrue, reason: 'the llama session is loaded');
      await a.activate(a.models.firstWhere((e) => e.fileName == 'lfm.litertlm'));
      expect(session.loaded, isFalse);
      expect(engine.isLoaded, isTrue, reason: 'the LiteRT runtime is loaded');
      await a.unload();
      expect(engine.isLoaded, isFalse);
    });
  });
}
