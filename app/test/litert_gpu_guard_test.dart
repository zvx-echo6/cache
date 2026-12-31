import 'dart:io';

import 'package:cache/app_fs.dart';
import 'package:cache/litert/gpu_load_guard.dart';
import 'package:cache/litert/litert_runtime.dart';
import 'package:cache/litert/litertlm_header.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'litert_runtime_test.dart' show FakeTemplate;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('the GPU load guard', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('gpu-guard'));
    tearDown(() => dir.deleteSync(recursive: true));

    Future<(GpuLoadGuard, bool)> start() async {
      final g = GpuLoadGuard(createAppFs(supportOverride: dir));
      return (g, await g.recover());
    }

    test('a load interrupted by leaving the front is forgiven once, and the second unfinished load is held', () async {
      var (g, _) = await start();
      g.begin('/m/a.litertlm');
      g.away();
      final (second, held) = await start();
      expect(held, isFalse);
      expect(second.retrying, isTrue);
      expect(second.cpuOnly('a.litertlm'), isFalse);
      second.begin('/m/a.litertlm');
      second.away();
      final (third, again) = await start();
      expect(again, isTrue);
      expect(third.cpuOnly('a.litertlm'), isTrue);
    });

    test('a load that dies at the front is held at once', () async {
      final (g, _) = await start();
      g.begin('/m/a.litertlm');
      g.away();
      g.front();
      final (next, held) = await start();
      expect(held, isTrue);
      expect(next.cpuOnly('a.litertlm'), isTrue);
    });

    test('a load begun while already away counts as interrupted', () async {
      final (g, _) = await start();
      g.away();
      g.begin('/m/a.litertlm');
      expect((await start()).$2, isFalse);
    });

    test('a load that returns forgets the forgiven one', () async {
      final (g, _) = await start();
      g.begin('/m/a.litertlm');
      g.away();
      final (second, _) = await start();
      second.begin('/m/a.litertlm');
      second.end();
      second.begin('/m/a.litertlm');
      second.away();
      expect((await start()).$2, isFalse);
    });
  });

  test("the bridge's own lines go into the app log at their level", () async {
    const channel = MethodChannel('cache/litert');
    MockStreamHandlerEventSink? sink;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockStreamHandler(const EventChannel('cache/litert/stream'), MockStreamHandler.inline(onListen: (a, s) => sink = s, onCancel: (a) {}));
    messenger.setMockMethodCallHandler(channel, (c) async {
      if (c.method != 'load') return null;
      sink!.success({'log': 'gpu load: engine_create start atMs=3', 'level': 'info'});
      sink!.success({'log': 'load failed: no accelerator', 'level': 'warning'});
      return {'backend': 'gpu', 'loadMs': 1};
    });
    final lines = <String>[];
    final print = debugPrint;
    debugPrint = (s, {wrapWidth}) => lines.add(s ?? '');
    try {
      final runtime = LiteRtRuntime(
        loadTemplate: (v, t) => FakeTemplate(),
        readHeader: (_) => const LiteRtLmHeader(jinjaTemplate: null, hasPromptTemplates: false),
        findVocab: (p, g) => '$p.vocab',
        findBanIds: (_) => const [],
      );
      await runtime.load('/m/a.litertlm', nCtx: 4096, cacheDir: '/c', backend: 'gpu');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    } finally {
      debugPrint = print;
      messenger.setMockMethodCallHandler(channel, null);
    }
    expect(lines.where((l) => l.contains('INFO LiteRT native: gpu load: engine_create start atMs=3')), hasLength(1));
    expect(lines.where((l) => l.contains('WARNING LiteRT native: load failed: no accelerator')), hasLength(1));
  });
}
