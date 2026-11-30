@TestOn('browser')
library;
import 'dart:convert';
import 'package:cache/firstaid/tccc_model.dart';
import 'package:cache/firstaid/tccc_store.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web/web.dart' as web;

void main(){
  test('actual localStorage repeated save/corrupt/list/delete keeps no data in diagnostics',()async{
    final r=componentRecording();final store=TcccStore(diagnostics:()=>r);final record=TcccRecord.empty();
    final key='cache.tccc.v1.${record.id}';addTearDown(()=>web.window.localStorage.removeItem(key));
    for(final value in ['PRIVATE_FIRST','PRIVATE_SECOND','PRIVATE_THIRD']){
      record.fields['name']=value;await store.save(record);expect((await TcccStore().read(record.id))!.toJson(),record.toJson());
    }
    final future=jsonEncode(record.toJson()..['version']=999);web.window.localStorage.setItem(key,future);
    await expectLater(store.read(record.id),throwsFormatException);expect((await store.list()).issues.map((e)=>e.id),contains(record.id));
    expect(web.window.localStorage.getItem(key),future);await store.delete(record.id);expect(await store.read(record.id),isNull);
    final out=componentExport(r);expect(out,isNot(contains('PRIVATE')));expect(out,isNot(contains(record.id)));
    expect(r.snapshot().records.every((e)=>e.measures.isEmpty),isTrue);
  });
  test('actual browser store pending list keeps explicit disabled source across activation',()async{
    final record=TcccRecord.empty();final key='cache.tccc.v1.${record.id}';addTearDown(()=>web.window.localStorage.removeItem(key));
    await TcccStore().save(record);final b=componentRecording(generation:2);DiagnosticRecorder? current;final initialB=b.snapshot().records;
    final store=TcccStore(diagnostics:()=>current);final future=store.list();current=b;
    expect((await future).map((e)=>e.id),contains(record.id));expect(b.snapshot().records,initialB);
    await store.read(record.id);expect(componentEnds(b).single.outcome,DiagnosticOutcome.succeeded);
  });
}

// Browser harness serves app tests only; same in-memory fixture as the VM cases.

class ComponentWriter implements DiagnosticRecordWriter {
  @override
  Future<DiagnosticWriteReceipt> append(DiagnosticBatch batch) async => DiagnosticWriteReceipt(
        persistence: DiagnosticPersistence.flushed,
        flushedThroughSequence: batch.records.last.sequence,
      );
  @override
  Future<DiagnosticSnapshot?> recover() async => null;
  @override
  Future<void> close() async {}
}

DiagnosticRecorder componentRecording({int generation = 1, int maxInFlight = 100}) => DiagnosticRecorder(
      resource: DiagnosticResource(build: 65, platform: DiagnosticPlatform.linux,
          stream: DiagnosticStream.application, generation: generation),
      limits: DiagnosticLimits(maxRecords: 1000, maxRetainedBytes: 2000000,
          maxRecordBytes: 8000, maxInFlight: maxInFlight, maxQueuedBytes: 2000000,
          maxBatchBytes: 64000, maxSegmentBytes: 100000, maxSegments: 4,
          writeTimeout: const Duration(seconds: 1)),
      writer: ComponentWriter(),
    )..start(coverage: const {});

List<DiagnosticRecord> componentEnds(DiagnosticRecorder recorder) => recorder.snapshot().records
    .where((r) => r.kind == DiagnosticRecordKind.spanEnd).toList();

String componentExport(DiagnosticRecorder recorder) {
  final bundle = DiagnosticExportBundle.fromSnapshots([recorder.snapshot()]);
  return bundle.recordsJsonl + bundle.manifestJson + bundle.summaryText;
}
