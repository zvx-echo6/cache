import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache/app_state.dart';
import 'package:cache/browse/zim_download.dart';
import 'package:cache/models/hf_hub.dart';
import 'package:cache/models/model_downloads.dart';
import 'package:cache/pdf/index/pdf_diagnostics.dart';
import 'package:cache/library/add_pdf/add_pdf_engines.dart';
import 'package:cache/library/add_pdf/add_pdf_calls.dart';
import 'package:cache/library/add_pdf/watch_background.dart';
import 'package:cache/background/background_lock.dart';
import 'package:cache/platform/battery.dart';
import 'package:cache/search/index_throttle.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../packages/cache_search/test/component_recording_fixture.dart';
import 'browse/zim_download_test.dart' show FakeKiwix, FakeMirrors, MirrorMode;

class _Hub extends HfHub {
  _Hub(this.url);
  final Uri url;
  @override
  Uri downloadUrl(HfFile file) => url;
}
class _Mobile implements ConnectionProbe {
  @override
  Future<ConnectionKind> current() async => ConnectionKind.mobile;
  @override
  Stream<ConnectionKind> get changes => const Stream.empty();
}

class _ProbeCalls implements IngestCalls {
  _ProbeCalls(this.reply);
  final Future<Map<String, dynamic>> Function() reply;
  @override
  Future<Map<String, dynamic>> call(String op, Map<String, dynamic> args, {bool pdfium = true}) => reply();
}

void main() {
  test('model restart before its owned default downloader cannot enter successor recording', () async {
    final first = componentRecording(), second = componentRecording(generation: 2);
    var current = first;
    Future<DiagnosticSnapshot>? stopped;
    var switched = false;
    final body = Uint8List.fromList(List.generate(2048, (i) => i % 251));
    final root = Directory.systemTemp.createTempSync('private-restart-');
    final models = Directory('${root.path}/models')..createSync();
    final app = AppState(settingsDirOverride: root, modelsDirOverride: models)..modelsDir = models;
    final fake = FakeKiwix(body); await fake.start();
    // Deliberately use the controller's owned default downloader, not a fake.
    final d = ModelDownloads(app: app, hub: _Hub(fake.url), diagnostics: () => current);
    d.addListener(() {
      if (!switched && d.busy) {
        switched = true;
        stopped = first.stop(drainBudget: const Duration(seconds: 1));
        current = second;
      }
    });
    final file = HfFile(repo: 'private-repo', path: 'private-model.gguf', size: body.length,
      sha256: sha256.convert(body).toString());
    await d.start(file);
    await stopped;
    expect(switched, true);
    expect(d.error, null);
    expect(await File('${models.path}/${file.fileName}').readAsBytes(), body);
    expect(second.snapshot().records.where((e) => e.operation != null), isEmpty,
      reason: 'the old operation must not start a download, verify or publish in the successor');
    expect(first.snapshot().records.where((e) => e.suboperation == DiagnosticSuboperation.downloadFile), isEmpty,
      reason: 'recording was stopped before the actual downloader began');
    // A later independent request still uses the unchanged live constructor getter.
    await d.start(file);
    expect(componentEnds(second).any((e) => e.suboperation == DiagnosticSuboperation.downloadFile), true);
    expect(componentEnds(second).any((e) => e.suboperation == DiagnosticSuboperation.modelPublish), true);
    expect(await File('${models.path}/${file.fileName}').readAsBytes(), body);
    d.dispose(); app.dispose(); await fake.stop(); root.deleteSync(recursive: true);
    await second.stop(drainBudget: const Duration(seconds: 1));
  });

  test('mirror failure is recorded before fallback, independently of final verification success', () async {
    final r = componentRecording();
    final root = Directory.systemTemp.createTempSync('private-mirror-');
    final fake = FakeMirrors(Uint8List.fromList(List.generate(1024, (i) => i % 251)), mirror1: MirrorMode.notFound);
    await fake.start();
    final result = await ZimDownloader(freeSpace: (_) => 1 << 30, diagnostics: () => r)
        .download(url: fake.url, part: File('${root.path}/private-file.part'));
    expect(result.verified, true);
    final attempts = componentEnds(r).where((e) => e.suboperation == DiagnosticSuboperation.downloadMirror).toList();
    expect(attempts.map((e) => e.outcome), [DiagnosticOutcome.failed, DiagnosticOutcome.succeeded]);
    expect(attempts.first.reason, DiagnosticReason.transport);
    expect(attempts.first.measures[DiagnosticMeasure.osCode], 404);
    expect(componentEnds(r).last.outcome, DiagnosticOutcome.succeeded);
    expect(componentExport(r), isNot(contains('private-')));
    expect(componentExport(r), isNot(contains('127.0.0.1')));
    await fake.stop(); root.deleteSync(recursive: true);
    await r.stop(drainBudget: const Duration(seconds: 1));
  });

  test('real checksum receipt is distinct from publication; failures and disabled results unchanged', () async {
    final body = Uint8List.fromList(List.generate(4096, (i) => i % 251));
    for (final enabled in [false, true]) {
      for (final mode in ['verified', 'unverified', 'checksum', 'capacity', 'cancelled']) {
        final r = componentRecording();
        final root = Directory.systemTemp.createTempSync('private-download-');
        final fake = FakeKiwix(body, corrupt: mode == 'checksum');
        await fake.start();
        final part = File('${root.path}/private-file.part');
        final d = ZimDownloader(diagnostics: enabled ? () => r : null,
            freeSpace: (_) => mode == 'capacity' ? 0 : 1 << 30);
        final cancel = CancelToken();
        if (mode == 'cancelled') cancel.cancel();
        final operation = d.download(url: fake.url, part: part, cancel: cancel,
            expectedSha256: mode == 'unverified' ? null : sha256.convert(body).toString());
        if (mode == 'verified' || mode == 'unverified') {
          final result = await operation;
          expect(result.verified, mode == 'verified');
          expect(await part.readAsBytes(), body);
          if (enabled) {
            expect(componentEnds(r).last.flags[DiagnosticFlag.verified], mode == 'verified');
            expect(r.snapshot().records.any((e) => e.phase == DiagnosticPhase.verified), mode == 'verified');
          }
        } else {
          final code = mode == 'checksum' ? 'checksum' : mode == 'capacity' ? 'no_space' : 'cancelled';
          await expectLater(operation, throwsA(isA<DownloadException>().having((e) => e.code, 'code', code)));
          expect(part.existsSync(), false);
          if (enabled) {
            expect(componentEnds(r).last.reason, switch (mode) {
            'checksum' => DiagnosticReason.verification, 'capacity' => DiagnosticReason.capacity,
            _ => DiagnosticReason.cancelled,
            });
          }
        }
        expect(r.snapshot().records.any((e) => e.phase == DiagnosticPhase.published), false);
        expect(componentExport(r), isNot(contains('private-')));
        expect(componentExport(r), isNot(contains('127.0.0.1')));
        await fake.stop(); root.deleteSync(recursive: true);
        await r.stop(drainBudget: const Duration(seconds: 1));
      }
    }
  });

  test('model SHA failure never publishes, while successful rename is observed after verification', () async {
    final body = Uint8List.fromList(List.generate(2048, (i) => i % 251));
    for (final enabled in [false, true]) {
      for (final corrupt in [false, true]) {
        final r = componentRecording();
        final root = Directory.systemTemp.createTempSync('private-model-');
        final models = Directory('${root.path}/models')..createSync();
        final app = AppState(settingsDirOverride: root, modelsDirOverride: models)..modelsDir = models;
        final fake = FakeKiwix(body, corrupt: corrupt); await fake.start();
        final d = ModelDownloads(app: app, diagnostics: enabled ? () => r : null,
          hub: _Hub(fake.url), downloader: ZimDownloader(freeSpace: (_) => 1 << 30, diagnostics: enabled ? () => r : null));
        final file = HfFile(repo: 'private-repo', path: 'private-model.gguf', size: body.length, sha256: sha256.convert(body).toString());
        await d.start(file);
        expect(File('${models.path}/${file.fileName}').existsSync(), !corrupt);
        expect(d.error != null, corrupt);
        if (enabled) {
          final events = r.snapshot().records;
          final published = events.where((e) => e.phase == DiagnosticPhase.published);
          expect(published.length, corrupt ? 0 : 1);
          if (!corrupt) {
            expect(published.single.sequence,
              greaterThan(events.singleWhere((e) => e.phase == DiagnosticPhase.verified).sequence));
          }
        }
        expect(componentExport(r), isNot(contains('private-')));
        d.dispose(); app.dispose(); await fake.stop(); root.deleteSync(recursive: true);
        await r.stop(drainBudget: const Duration(seconds: 1));
      }
    }
  });

  test('model mobile-data hold is not download success', () async {
    final r = componentRecording();
    final root = Directory.systemTemp.createTempSync('private-held-');
    final models = Directory('${root.path}/models')..createSync();
    final app = AppState(settingsDirOverride: root, modelsDirOverride: models)..modelsDir = models;
    final settings = AppSettings(settingsDirOverride: root); await settings.init();
    final d = ModelDownloads(app: app, policy: DataPolicy(settings: settings, probe: _Mobile()), diagnostics: () => r);
    await d.start(const HfFile(repo: 'private', path: 'private.gguf', size: 100));
    expect(d.blocked, isNotNull);
    expect(componentEnds(r).single.outcome, DiagnosticOutcome.held);
    expect(r.snapshot().records.any((e) => e.phase == DiagnosticPhase.published), false);
    d.dispose(); app.dispose(); root.deleteSync(recursive: true);
    await r.stop(drainBudget: const Duration(seconds: 1));
  });

  test('PDF operation preserves original errors and exposes waiting without inventing success', () async {
    final r = componentRecording();
    final gate = Completer<int>();
    final pending = tracePdfOperation('private-step', () => gate.future, diagnostics: () => r,
      suboperation: DiagnosticSuboperation.pdfList, memory: () async => 'private-memory', pendingEvery: const Duration(milliseconds: 5));
    expect(r.snapshot().manifest.inFlight, hasLength(1));
    await Future<void>.delayed(const Duration(milliseconds: 12));
    expect(componentEnds(r), isEmpty);
    gate.complete(37); expect(await pending, 37);
    const error = CacheSearchException('busy', 'private-error/path');
    await expectLater(tracePdfOperation<void>('private-step', () => Future<void>.error(error),
      diagnostics: () => r, memory: () async => 'private-memory'), throwsA(same(error)));
    expect(componentEnds(r).map((e) => e.outcome), [DiagnosticOutcome.completedUnknown, DiagnosticOutcome.failed]);
    expect(componentEnds(r).last.reason, DiagnosticReason.coreBusy);
    expect(componentExport(r), isNot(contains('private-')));
    await r.stop(drainBudget: const Duration(seconds: 1));
  });

  test('classifier/probe failures remain null or unchanged structured results and redact source fields', () async {
    final r = componentRecording();
    final root = Directory.systemTemp.createTempSync('private-ingest-');
    final blocker = File('${root.path}/private-blocker')..writeAsStringSync('private-body');
    expect(await classifierFile(Directory(blocker.path), diagnostics: () => r,
      load: (_) async => ByteData(8)), null);
    expect(componentEnds(r).last.reason, DiagnosticReason.io);
    final result = <String, dynamic>{'pdfium': {'ok': true}, 'model': {'ok': true, 'matches': false, 'sha256': 'private-digest'},
      'classifier': {'ok': true}, 'private-field': 'private-path'};
    expect(await addPdfSelfCheck(_ProbeCalls(() async => result), {}, diagnostics: () => r), same(result));
    expect(componentEnds(r).last.reason, DiagnosticReason.verification);
    expect(await addPdfSelfCheck(_ProbeCalls(() => Completer<Map<String, dynamic>>().future), {},
      diagnostics: () => r, timeout: const Duration(milliseconds: 5)), null);
    expect(componentEnds(r).last.outcome, DiagnosticOutcome.timedOut);
    expect(componentExport(r), isNot(contains('private-')));
    root.deleteSync(recursive: true); await r.stop(drainBudget: const Duration(seconds: 1));
  });

  test('watched-folder fallback, handoff errors and held add keep their original behavior', () async {
    final r = componentRecording();
    final root = Directory.systemTemp.createTempSync('private-watch-');
    Directory('${root.path}/ingest').createSync();
    File('${root.path}/ingest/watched.json').writeAsStringSync('private-invalid-json');
    expect(await readWatchedFolders(root.path, diagnostics: () => r), isEmpty);
    expect(componentEnds(r).last.reason, DiagnosticReason.decode);
    final error = StateError('private-queue-error');
    await expectLater(backgroundHandOff(closed: Future.value(), save: () async {}, atFront: () => false,
      release: () {}, hasWork: () => true, queueAdd: () => Future<void>.error(error), diagnostics: () => r), throwsA(same(error)));
    final throttle = IndexThrottle(read: () async => const BatteryReading(percent: 80, charging: true, thermal: Thermal.severe), mobile: true);
    expect(await watchAddJob(support: root.path, lock: BackgroundLock(root), throttle: throttle,
      queue: ({bool next = false, Duration delay = Duration.zero}) async {}, diagnostics: () => r), 'held: heat');
    expect(componentEnds(r).last.outcome, DiagnosticOutcome.held);
    expect(componentExport(r), isNot(contains('private-')));
    throttle.dispose(); root.deleteSync(recursive: true);
    await r.stop(drainBudget: const Duration(seconds: 1));
  });
}
