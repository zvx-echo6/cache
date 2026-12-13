import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../../../app/lib/pdf/index/pdf_index_core.dart';
import '../../../packages/cache_search/lib/src/core_dispatch.dart';
import '../bin/core_open.dart';
import '../bin/host_load.dart';
import '../bin/index_driver.dart';
import '../bin/pdf_zim_indexer.dart';
import 'fake_native.dart';

Map<String, dynamic> _src(String name) => {'kind': 'zim', 'path': '/docs/$name', 'index_dir': '/idx/$name'};

Map<String, dynamic> _st(String name, {Map<String, dynamic>? index, Map<String, dynamic>? epub, Map<String, dynamic>? captions, Map<String, dynamic>? pdf}) => {
      'id': 'id-$name',
      'kind': 'zim',
      'path': '/docs/$name',
      'title': name,
      'indexed': true,
      'building': false,
      'stale': false,
      'opening': false,
      'updating': false,
      'docs': 1,
      'source_id': 'sid-$name',
      'index': index,
      'epubindex': epub,
      'captionsindex': captions,
      'pdfindex': pdf,
      'error': null,
    };

const _done = '{"state":"done","done":4,"total":4}';

/// The core's PDF calls for the driver: one PDF, listed by [zimPdfs].
class _PdfCore implements PdfIndexCore {
  final List<String> calls = [];
  bool has = true;

  @override
  bool get available => has;
  @override
  Future<bool> prepare() async => has;
  @override
  Future<ZimPdfList> zimPdfs(String zimId) async {
    calls.add('list:$zimId');
    return ZimPdfList(zimUuid: zimId, zimName: 'n', pdfs: zimId == 'id-none.zim' ? const [] : const [ZimPdf(path: 'a.pdf', title: '', size: 4)]);
  }

  @override
  Future<Uint8List> readEntry(String address) async => Uint8List(4);
  @override
  Future<PdfChunks> chunk(List<PdfPageText> pages) async => const PdfChunks(pieces: [{'i': 0, 'text': 'hello'}]);
  @override
  Future<PdfStaging> open({required String indexesDir, required String zimUuid, required String zimName, String? previousZimUuid, String? language}) async {
    calls.add('open:$zimUuid');
    return const PdfStaging(session: 1);
  }

  @override
  Future<PdfReused> reuse(int session, {required String path, required String sha256}) async => const PdfReused(reused: false);
  @override
  Future<PdfAdded> add(int session, {required String path, required String title, required List<Map<String, dynamic>> pieces, List<Map<String, dynamic>>? pages, int? size, String? sha256}) async {
    calls.add('add:$path');
    return const PdfAdded(pieces: 1, committed: 1);
  }

  @override
  Future<void> skip(int session, {required String path, required PdfSkipReason reason, int? size, String? sha256}) async {}
  @override
  Future<void> close(int session) async => calls.add('close');
  @override
  Future<void> discard({required String indexesDir, required String zimUuid}) async {}
  @override
  Future<PdfFinishJob> finish({required String indexesDir, required String zimUuid}) async {
    calls.add('finish');
    return _Job();
  }
}

class _Job implements PdfFinishJob {
  @override
  Future<PdfFinishProgress> progress() async => const PdfFinishProgress(state: PdfFinishState.done);
  @override
  Future<void> cancel() async {}
  @override
  Future<void> free() async {}
}

void main() {
  late FakeNative fake;
  late CoreDispatcher d;
  late Map<String, Map<String, dynamic>> status;
  late _PdfCore pdfCore;

  setUp(() {
    status = {};
    pdfCore = _PdfCore();
    fake = FakeNative()
      ..statusFn = (() => jsonEncode({'sources': status.values.toList()}))
      ..progressScript.add(_done);
    d = CoreDispatcher(() => fake);
    d.handle('open', {'sources': <Object>[], 'extra': null});
  });

  List<String> jobs() => fake.calls.where((c) => c.startsWith('jobStart:')).toList();
  Map<String, dynamic> params(String call, String kind) => jsonDecode(call.substring('jobStart:$kind:'.length)) as Map<String, dynamic>;

  IndexDriver make({HostLoad? load, bool withPdf = false}) => IndexDriver(
        d,
        every: const Duration(hours: 1),
        extra: {'indexes_dir': '/indexes'},
        load: load,
        pdf: withPdf ? PdfWork(core: pdfCore, read: (b, {required hashOnly}) async => PdfTextResult(status: 'ok', size: b.length, sha256: 'h', pages: const ['hello world']), indexesDir: '/indexes') : null,
      );

  test('an index built before snapshots is sealed (index_seal), with the phone\'s parameters; it is not tried again', () {
    status['a.zim'] = _st('a.zim', index: {'location': 'old', 'kind': 'zim', 'dir': '/idx/a.zim', 'needs_seal': true});
    final driver = make()..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    driver.tick();
    expect(jobs(), hasLength(1));
    expect(params(jobs().single, 'index_seal'), {'indexes_dir': '/indexes', 'kind': 'zim', 'source_id': 'sid-a.zim', 'index_dir': '/idx/a.zim'});
    expect(driver.progress.keys, ['seal:zim/sid-a.zim']);
    driver.tick();
    expect(driver.busy, isFalse);
    driver.tick();
    expect(jobs(), hasLength(1));
  });

  test('the EPUBs and the caption files of a ZIM are indexed with index_source, after the seals', () {
    status['a.zim'] = _st(
      'a.zim',
      index: {'location': 'new', 'kind': 'zim', 'needs_seal': true, 'dir': '/idx/a.zim'},
      epub: {'state': 'none', 'kind': 'zim-epub', 'source_id': 'sid-a.zim', 'needs_build': true},
      captions: {'state': 'none', 'kind': 'zim-captions', 'needs_build': true},
    );
    final driver = make()..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    driver.tick();
    expect(jobs().single, startsWith('jobStart:index_seal:'));
    driver.tick(); // the seal is done: the captions start
    expect(jobs(), hasLength(2));
    expect(params(jobs().last, 'index_source'), {'indexes_dir': '/indexes', 'kind': 'zim-captions', 'source_id': 'sid-a.zim'}, reason: 'the source id falls back to the ZIM\'s');
    driver.tick(); // the captions are done: the EPUBs start
    expect(jobs(), hasLength(3));
    expect(params(jobs().last, 'index_source'), {'indexes_dir': '/indexes', 'kind': 'zim-epub', 'source_id': 'sid-a.zim'});
    driver.tick();
    driver.tick();
    expect(jobs(), hasLength(3));
  });

  test('a saved video whose captions are not indexed is indexed with index_source (kind captions), after the ZIMs\' work', () {
    // The phone's AppIndexCoreCalls: each saved video whose cs_video_downloads `captions_index` says needs_build, with the videos
    // folder. The server keeps saved videos too (<docs>/videos), so the driver lists them as well.
    status['a.zim'] = _st('a.zim', epub: {'state': 'none', 'kind': 'zim-epub', 'source_id': 'sid-a.zim', 'needs_build': true});
    var saved = <Map<String, dynamic>>[
      {'instance': 'tube.example', 'uuid': 'u1', 'captions_index': {'source_id': 'tube.example/u1', 'kind': 'captions', 'files': 2, 'built': false, 'needs_build': true}},
      {'instance': 'tube.example', 'uuid': 'u2', 'captions_index': {'source_id': 'tube.example/u2', 'kind': 'captions', 'files': 1, 'built': true, 'needs_build': false}},
      {'instance': 'tube.example', 'uuid': 'u3'},
    ];
    final driver = IndexDriver(d, every: const Duration(hours: 1), extra: {'indexes_dir': '/indexes'}, savedVideos: () => saved, videoDir: '/docs/videos')
      ..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    driver.tick();
    expect(params(jobs().single, 'index_source')['kind'], 'zim-epub', reason: 'the ZIM first');
    driver.tick(); // the EPUBs are done: the video's captions start
    expect(jobs(), hasLength(2));
    expect(params(jobs().last, 'index_source'), {'indexes_dir': '/indexes', 'kind': 'captions', 'source_id': 'tube.example/u1', 'video_dir': '/docs/videos'});
    expect(driver.progress.keys, ['captions/tube.example/u1']);
    saved = [
      {...saved[0], 'captions_index': {'source_id': 'tube.example/u1', 'kind': 'captions', 'files': 2, 'built': true, 'needs_build': false}},
    ];
    driver.tick(); // done: the core is given the sources again, so it attaches the new index
    expect(fake.calls.where((c) => c.startsWith('setSources')), isNotEmpty);
    driver.tick();
    expect(jobs(), hasLength(2), reason: 'built, and the built one is not started');
  });

  test('a video saved later is indexed when the driver is kicked; one already tried is not started again until a rescan', () {
    var saved = <Map<String, dynamic>>[];
    final driver = IndexDriver(d, every: const Duration(hours: 1), extra: {'indexes_dir': '/indexes'}, savedVideos: () => saved, videoDir: '/docs/videos')
      ..useSources(const []);
    addTearDown(driver.stop);
    driver.tick();
    expect(jobs(), isEmpty);
    expect(driver.hasWork, isFalse);
    saved = [
      {'instance': 'tube.example', 'uuid': 'u9', 'captions_index': {'source_id': 'tube.example/u9', 'kind': 'captions', 'files': 1, 'built': false, 'needs_build': true}},
    ];
    expect(driver.hasWork, isTrue);
    driver.kick();
    driver.tick();
    expect(params(jobs().single, 'index_source')['source_id'], 'tube.example/u9');
    driver.tick(); // done, but the list still says needs_build (a failed publish): not again until the next rescan
    driver.tick();
    expect(jobs(), hasLength(1));
  });

  test('a saved-videos list that cannot be read leaves the other work as it is', () {
    status['a.zim'] = _st('a.zim', epub: {'state': 'none', 'kind': 'zim-epub', 'source_id': 's', 'needs_build': true});
    final driver = IndexDriver(d, every: const Duration(hours: 1), extra: {'indexes_dir': '/indexes'}, savedVideos: () => throw StateError('no video folder'))
      ..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    driver.tick();
    expect(params(jobs().single, 'index_source')['kind'], 'zim-epub');
    driver.tick();
    driver.tick();
    expect(jobs(), hasLength(1));
  });

  test('without an indexes folder there are no seals or index_source jobs', () {
    status['a.zim'] = _st('a.zim', epub: {'state': 'none', 'kind': 'zim-epub', 'needs_build': true});
    final driver = IndexDriver(d, every: const Duration(hours: 1))..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    driver.tick();
    expect(jobs(), isEmpty);
  });

  test('a job that takes a duty gets the host\'s at the start and again through cs_job_set when it changes', () {
    var temp = 40.0;
    final load = HostLoad(readTempC: () => temp, readMemory: () => null, every: Duration.zero);
    status['a.zim'] = _st('a.zim', epub: {'state': 'none', 'kind': 'zim-epub', 'source_id': 's', 'needs_build': true});
    fake.progressScript
      ..clear()
      ..add('{"state":"running","done":1,"total":4}');
    final driver = make(load: load)..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    driver.tick();
    expect(params(jobs().single, 'index_source')['duty'], {'work_ms': 2000, 'idle_ms': 1000});
    driver.tick();
    expect(fake.calls.where((c) => c.startsWith('jobSet')), isEmpty, reason: 'the duty did not change');
    temp = 82; // warm: slower
    driver.tick();
    final set = fake.calls.singleWhere((c) => c.startsWith('jobSet'));
    final pace = jsonDecode(set.substring(set.indexOf('{'))) as Map;
    expect(pace['paused'], isFalse);
    expect(pace['idle_ms'], greaterThan(1000));
  });

  test('a hot or memory-starved host starts nothing new, and the timer keeps looking', () {
    var temp = 100.0;
    final load = HostLoad(readTempC: () => temp, readMemory: () => null, every: Duration.zero);
    status['a.zim'] = _st('a.zim', index: {'location': 'old', 'kind': 'zim', 'dir': '/i', 'needs_seal': true});
    final driver = make(load: load)..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    driver.tick();
    expect(jobs(), isEmpty);
    expect(driver.running, isTrue);
    temp = 20; // heat eases off by halves: below the resume level on the next reading
    driver.tick();
    expect(jobs(), hasLength(1));
  });

  test('a hold is logged once when it starts and once when it ends, and index.state says why', () {
    var temp = 100.0;
    final load = HostLoad(readTempC: () => temp, readMemory: () => null, every: Duration.zero);
    status['a.zim'] = _st('a.zim', index: {'location': 'old', 'kind': 'zim', 'dir': '/i', 'needs_seal': true});
    final lines = <String>[];
    final driver = IndexDriver(d, every: const Duration(hours: 1), extra: {'indexes_dir': '/indexes'}, load: load, log: lines.add)..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    final op = IndexStateOp(driver);
    expect((op.handle('index.state', const {}) as Map).containsKey('hold'), isFalse);
    driver.tick();
    driver.tick();
    expect(lines.where((l) => l.startsWith('index work is held')), ['index work is held: the host is too hot']);
    expect(driver.hold, 'heat');
    expect((op.handle('index.state', const {}) as Map)['hold'], {'fraction': null, 'error': null, 'hold': 'heat'});
    temp = 20; // each reading halves the heat: 0.5 is under the level where work goes on
    driver.tick();
    driver.tick();
    expect(lines.where((l) => l.startsWith('index work goes on')), hasLength(1));
    expect(driver.hold, isNull);
    expect((op.handle('index.state', const {}) as Map).containsKey('hold'), isFalse);
  });

  test('a host short of memory holds index work, and the hold says memory', () {
    final load = HostLoad(readTempC: () => null, readMemory: () => (available: 100 << 20, total: 8 << 30), every: Duration.zero);
    status['a.zim'] = _st('a.zim', index: {'location': 'old', 'kind': 'zim', 'dir': '/i', 'needs_seal': true});
    final lines = <String>[];
    final driver = IndexDriver(d, every: const Duration(hours: 1), extra: {'indexes_dir': '/indexes'}, load: load, log: lines.add)..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    driver.tick();
    expect(jobs(), isEmpty);
    expect(driver.hold, 'memory');
    expect(lines, contains('index work is held: the host is short of memory'));
  });

  test('the PDFs of a ZIM whose PDF index is not ready are indexed, once; the core gets the list again when the index is published', () async {
    status['a.zim'] = _st('a.zim', pdf: {'state': 'none'});
    final driver = make(withPdf: true)..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    final before = fake.calls.where((c) => c.startsWith('setSources:')).length;
    driver.tick();
    expect(driver.busy, isTrue);
    expect(driver.running, isTrue);
    await pumpEventQueue();
    expect(pdfCore.calls, ['list:id-a.zim', 'open:id-a.zim', 'add:a.pdf', 'close', 'finish']);
    expect(driver.busy, isFalse);
    expect(driver.failures, isEmpty);
    expect(driver.progress, isEmpty);
    expect(fake.calls.where((c) => c.startsWith('setSources:')).length, before + 1);
    driver.tick();
    await pumpEventQueue();
    expect(pdfCore.calls, hasLength(5), reason: 'tried once for each open or rescan');
  });

  test('Pause while a ZIM\'s PDFs are being listed keeps the PDF run from starting; Resume starts it', () async {
    status['a.zim'] = _st('a.zim', pdf: {'state': 'none'});
    final driver = make(withPdf: true)..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    driver.tick();
    expect(driver.busy, isTrue, reason: 'the list is being made');
    driver.pause();
    await pumpEventQueue();
    expect(pdfCore.calls, ['list:id-a.zim'], reason: 'no PDF is opened, read or added while paused');
    expect(driver.busy, isFalse);
    expect(driver.failures, isEmpty);
    driver.tick();
    await pumpEventQueue();
    expect(pdfCore.calls, ['list:id-a.zim']);
    driver.resume();
    driver.tick();
    await pumpEventQueue();
    expect(pdfCore.calls, ['list:id-a.zim', 'list:id-a.zim', 'open:id-a.zim', 'add:a.pdf', 'close', 'finish']);
  });

  test('with only PDF work left, paused indexing still reports work (index.pause busy), so Resume stays on offer', () async {
    status['a.zim'] = _st('a.zim', pdf: {'state': 'none'});
    final driver = make(withPdf: true)..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    final op = IndexPauseOp(driver);
    driver.tick();
    driver.pause();
    await pumpEventQueue();
    expect(driver.busy, isFalse, reason: 'the PDF run ended as paused');
    expect(driver.hasWork, isTrue);
    expect(op.handle('index.pause', const {}), {'paused': true, 'busy': true});
    driver.resume();
    driver.tick();
    await pumpEventQueue();
    expect(pdfCore.calls, contains('finish'));
    expect(op.handle('index.pause', const {}), {'paused': false, 'busy': false});
  });

  test('a ZIM whose PDF index is ready, or that has no PDFs, is left alone', () async {
    status['ready.zim'] = _st('ready.zim', pdf: {'state': 'ready', 'snapshot': 's'});
    status['none.zim'] = _st('none.zim', pdf: {'state': 'none'});
    final driver = make(withPdf: true)..useSources([_src('ready.zim'), _src('none.zim')]);
    addTearDown(driver.stop);
    driver.tick();
    await pumpEventQueue();
    expect(pdfCore.calls, ['list:id-none.zim']);
    driver.useSources([_src('ready.zim'), _src('none.zim')]);
    driver.tick();
    await pumpEventQueue();
    expect(pdfCore.calls, ['list:id-none.zim'], reason: 'a ZIM with no PDFs is not listed again');
  });

  test('a core with no PDF index calls indexes no PDFs, and the tick can stop', () async {
    pdfCore.has = false;
    status['a.zim'] = _st('a.zim', pdf: {'state': 'none'});
    final driver = make(withPdf: true)..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    driver.tick();
    expect(driver.running, isFalse);
    expect(pdfCore.calls, isEmpty);
  });

  test('_queue names the step of each item (seal, epubs, captions, pdfs) in run order, with the PDFs counted', () {
    status['a.zim'] = _st(
      'a.zim',
      index: {'location': 'old', 'kind': 'zim', 'dir': '/idx/a.zim', 'needs_seal': true},
      epub: {'kind': 'zim-epub', 'needs_build': true, 'source_id': 'sid-a.zim'},
      captions: {'kind': 'zim-captions', 'needs_build': true, 'source_id': 'sid-a.zim'},
      pdf: {'state': 'none'},
    );
    final driver = make(withPdf: true)..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    Map<String, dynamic> q() => ((IndexStateOp(driver).handle('index.state', const {}) as Map)['_queue'] as Map).cast<String, dynamic>();
    List<List<Object?>> rows() => [
          for (final i in (q()['items'] as List)) [(i as Map)['key'], i['state'], i['step']],
        ];
    expect(rows(), [
      ['seal:zim/sid-a.zim', 'queued', 'seal'],
      ['zim-captions/sid-a.zim', 'queued', 'captions'],
      ['zim-epub/sid-a.zim', 'queued', 'epubs'],
      ['zim-pdf/id-a.zim', 'queued', 'pdfs'],
    ]);
    expect(q()['total'], 4);
  });

  test('time the host holds the work (heat) does not count towards a stuck item', () {
    var now = DateTime(2026, 11, 17, 9);
    var temp = 20.0;
    final load = HostLoad(readTempC: () => temp, readMemory: () => null, every: Duration.zero);
    status['a.zim'] = _st('a.zim', index: {'location': 'old', 'kind': 'zim', 'dir': '/i', 'needs_seal': true});
    fake.progressScript
      ..clear()
      ..add('{"state":"running","done":1,"total":4}');
    final driver = IndexDriver(d, every: const Duration(hours: 1), extra: {'indexes_dir': '/indexes'}, load: load, clock: () => now)..useSources([_src('a.zim')]);
    addTearDown(driver.stop);
    void step(Duration by) {
      now = now.add(by);
      driver.tick();
    }

    driver.tick();
    driver.tick();
    step(const Duration(seconds: 30));
    temp = 100;
    // Ten minutes held: not stuck.
    for (var i = 0; i < 20; i++) {
      step(const Duration(seconds: 30));
    }
    expect(driver.hold, 'heat');
    expect(driver.stuck, isEmpty);
    temp = 20;
    for (var i = 0; i < 4; i++) {
      step(const Duration(seconds: 30));
    }
    expect(driver.hold, isNull);
    expect(driver.stuck, isEmpty);
    // Five working minutes without progress after the hold: stuck.
    for (var i = 0; i < 12 && driver.stuck.isEmpty; i++) {
      step(const Duration(seconds: 30));
    }
    expect(driver.stuck.keys, ['seal:zim/sid-a.zim']);
  });
}
