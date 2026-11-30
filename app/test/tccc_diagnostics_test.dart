import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/app_fs.dart';
import 'package:cache/firstaid/tccc_export.dart';
import 'package:cache/firstaid/tccc_model.dart';
import 'package:cache/firstaid/tccc_store.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../packages/cache_search/test/component_recording_fixture.dart';

class _Fs implements AppFs {
  final files=<String,String>{};final calls=<String>[];
  Object? readError,writeError,readyError,listError,deleteError;
  Completer<void>? readyGate,writeGate;
  @override
  Future<void> mkdir(AppRoot root,String path)async{calls.add('mkdir');await readyGate?.future;if(readyError case final e?)throw e;}
  @override
  Future<String?> readString(AppRoot root,String path)async{calls.add('read');if(readError case final e?)throw e;return files[path];}
  @override
  Future<void> writeStringAtomic(AppRoot root,String path,String text)async{
    calls.add('write');await writeGate?.future;if(writeError case final e?)throw e;files[path]=text;
  }
  @override
  Future<List<AppFsEntry>> list(AppRoot root,String path)async{
    calls.add('list');if(listError case final e?)throw e;
    return [for(final p in files.keys)AppFsEntry(name:p.split('/').last,isDir:false,size:0,mtime:DateTime(2026))];
  }
  @override
  Future<void> delete(AppRoot root,String path,{bool recursive=false})async{
    calls.add('delete');if(deleteError case final e?)throw e;files.remove(path);
  }
  @override
  dynamic noSuchMethod(Invocation invocation)=>throw UnimplementedError('unused fake operation');
}
class _Picker extends FilePickerPlatform {
  int calls=0;Uri? response;Object? error;
  Completer<Uri?>? gate;final entered=Completer<void>();
  String? name,mime;Uint8List? data;
  @override
  Future<Uri?> saveFile({required String fileName,required Uint8List bytes,required String mimeType,
      String? dialogTitle,String? initialDirectory,Function(FilePickerStatus)? onFileSaving,
      WindowsOptions windowsOptions=const WindowsOptions(),LinuxOptions linuxOptions=const LinuxOptions(),
      WebOptions webOptions=const WebOptions()}){
    calls++;name=fileName;mime=mimeType;data=bytes;if(!entered.isCompleted)entered.complete();
    if(error case final e?)throw e;
    return gate?.future??Future.value(response);
  }
}
class _Assets extends CachingAssetBundle {
  final gate=Completer<void>();final entered=Completer<void>();Object? error;
  @override
  Future<ByteData> load(String key)async{
    if(!entered.isCompleted){entered.complete();await gate.future;if(error case final e?)throw e;}
    return rootBundle.load(key);
  }
}
List<DiagnosticRecord> ends(DiagnosticRecorder r,DiagnosticSuboperation op)=>componentEnds(r).where((e)=>e.suboperation==op).toList();
void private(DiagnosticRecorder r,TcccRecord record){
  final export=componentExport(r);expect(export,isNot(contains('PRIVATE')));expect(export,isNot(contains(record.id)));
  expect(r.snapshot().records.every((e)=>e.measures.isEmpty),isTrue);
}
void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  test('enabled/off/throwing getter keep exact store calls, contents and returns',()async{
    final results=<Object>[];final r=componentRecording();
    for(final getter in <DiagnosticRecorderGetter?>[null,()=>r,()=>throw StateError('observer')]){
      final fs=_Fs(),record=TcccRecord.empty()..fields['name']='PRIVATE';
      final store=TcccStore(fs:fs,diagnostics:getter);await store.save(record);
      expect((await store.read(record.id))!.toJson(),record.toJson());expect((await store.list()).single.id,record.id);
      await store.delete(record.id);expect(await store.read(record.id),isNull);results.add(fs.calls);
      if(getter!=null)private(r,record);
    }
    expect(results[1],results[0]);expect(results[2],results[0]);
  });
  test('actual native temporary store repeats save without leftover temporary files',()async{
    final dir=Directory.systemTemp.createTempSync('tccc-diagnostics-');addTearDown(()=>dir.deleteSync(recursive:true));
    final r=componentRecording();final record=TcccRecord.empty()..fields['name']='PRIVATE_FIRST';
    final store=TcccStore(supportOverride:dir,diagnostics:()=>r);await store.save(record);
    for(final value in ['PRIVATE_SECOND','PRIVATE_THIRD']){
      record.fields['name']=value;await store.save(record);
      expect((await TcccStore(supportOverride:dir).read(record.id))!.value('name'),value);
    }
    expect(Directory('${dir.path}/${TcccStore.folder}').listSync().where((e)=>e.path.endsWith('.tmp')),isEmpty);
    expect(ends(r,DiagnosticSuboperation.tcccPublish).map((e)=>e.outcome),List.filled(3,DiagnosticOutcome.succeeded));private(r,record);
  });
  test('failed atomic save preserves old data, unsaved object and updated timing',()async{
    final r=componentRecording(),fs=_Fs();final store=TcccStore(fs:fs,diagnostics:()=>r);
    final record=TcccRecord.empty()..fields['name']='PRIVATE_OLD';await store.save(record);final original=Map.of(fs.files);
    final draft=record.copy()..fields['name']='PRIVATE_UNSAVED';final before=draft.updated;
    final gate=Completer<void>();fs.writeGate=gate;final error=FileSystemException('PRIVATE_ERROR','/PRIVATE_PATH');fs.writeError=error;
    final run=store.save(draft);await pumpEventQueue();expect(draft.updated,before);expect(fs.files,original);
    final observed=expectLater(run,throwsA(same(error)));gate.complete();await observed;
    expect(draft.updated,before);expect(draft.value('name'),'PRIVATE_UNSAVED');expect(fs.files,original);
    expect(ends(r,DiagnosticSuboperation.tcccPublish).last.outcome,DiagnosticOutcome.failed);
    expect(ends(r,DiagnosticSuboperation.tcccSave).last.reason,DiagnosticReason.io);private(r,draft);
  });
  test('pending successful save updates caller only after publication and stays old recording',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final initialB=b.snapshot().records;final fs=_Fs();
    final record=TcccRecord.empty()..updated='2026-01-01T00:00:00.000Z';final gate=Completer<void>();fs.writeGate=gate;
    final run=TcccStore(fs:fs,diagnostics:()=>current).save(record);await pumpEventQueue();expect(record.updated,'2026-01-01T00:00:00.000Z');
    a.stop(drainBudget:Duration.zero);current=b;gate.complete();await run;
    expect(record.updated,isNot('2026-01-01T00:00:00.000Z'));expect(fs.files,isNotEmpty);expect(b.snapshot().records,initialB);
  });
  for(final initiallyDisabled in [false,true]){
    test('list freezes nested virtual read after ready await disabled=$initiallyDisabled',()async{
      final a=componentRecording(),b=componentRecording(generation:2);DiagnosticRecorder? current=initiallyDisabled?null:a;final initialB=b.snapshot().records;
      final record=TcccRecord.empty();final fs=_Fs()..files['${TcccStore.folder}/${record.id}.json']=jsonEncode(record.toJson());
      final gate=Completer<void>();fs.readyGate=gate;final store=TcccStore(fs:fs,diagnostics:()=>current);
      final run=store.list();if(!initiallyDisabled)a.stop(drainBudget:Duration.zero);current=b;gate.complete();
      expect((await run).single.id,record.id);expect(b.snapshot().records,initialB);
      await store.read(record.id);expect(ends(b,DiagnosticSuboperation.tcccRead).single.outcome,DiagnosticOutcome.succeeded);
    });
  }
  test('malformed and future data retain original bytes and issue fallback, no diagnostic values',()async{
    final r=componentRecording(),fs=_Fs();final valid=TcccRecord.empty(),bad=TcccRecord.empty(),future=TcccRecord.empty();
    fs.files.addAll({'${TcccStore.folder}/${valid.id}.json':jsonEncode(valid.toJson()),
      '${TcccStore.folder}/${bad.id}.json':'PRIVATE_BAD_JSON',
      '${TcccStore.folder}/${future.id}.json':jsonEncode(future.toJson()..['version']=999)});
    final before=Map.of(fs.files);final store=TcccStore(fs:fs,diagnostics:()=>r);final list=await store.list();
    expect(list.single.id,valid.id);expect(list.issues.map((e)=>e.id).toSet(),{bad.id,future.id});expect(fs.files,before);
    expect(ends(r,DiagnosticSuboperation.tcccList).single.outcome,DiagnosticOutcome.completedUnknown);
    expect(ends(r,DiagnosticSuboperation.tcccRead).where((e)=>e.outcome==DiagnosticOutcome.failed),hasLength(2));
    private(r,bad);private(r,future);
    await expectLater(store.read('../PRIVATE_OUTSIDE'),throwsFormatException);private(r,valid);
  });
  for(final stage in ['ready','list','read','delete']){
    test('original $stage failure identity propagates with terminal outcome',()async{
      final r=componentRecording(),fs=_Fs();final error=FileSystemException('PRIVATE_ERROR','/PRIVATE_PATH');final record=TcccRecord.empty();
      switch(stage){case 'ready':fs.readyError=error;case 'list':fs.listError=error;case 'read':fs.readError=error;case 'delete':fs.deleteError=error;}
      final store=TcccStore(fs:fs,diagnostics:()=>r);
      await expectLater(stage=='read'?store.read(record.id):stage=='delete'?store.delete(record.id):store.list(),throwsA(same(error)));
      expect(componentEnds(r).last.reason,DiagnosticReason.io);expect(r.snapshot().manifest.inFlight,isEmpty);private(r,record);
    });
  }
  test('typed machine failure maps cancellation without copying message or unknown code',()async{
    for(final code in ['no_space','io','busy','cancelled','PRIVATE_UNKNOWN']){
      final r=componentRecording(),fs=_Fs();final error=CacheSearchException(code,'PRIVATE_PATIENT /PRIVATE_PATH');fs.readError=error;
      final record=TcccRecord.empty();await expectLater(TcccStore(fs:fs,diagnostics:()=>r).read(record.id),throwsA(same(error)));
      final end=ends(r,DiagnosticSuboperation.tcccRead).single;
      expect(end.reason,diagnosticCoreFailureReason(code));expect(end.outcome,code=='cancelled'?DiagnosticOutcome.cancelled:DiagnosticOutcome.failed);private(r,record);
    }
  });
  test('actual PDF generation success and layout error are distinct without payload measures',()async{
    final r=componentRecording();final record=TcccRecord.empty()..fields['name']='PRIVATE';
    final bytes=await buildTcccPdf(record,diagnostics:()=>r);expect(utf8.decode(bytes.take(5).toList()),'%PDF-');
    record.fields['notes']='PRIVATE_UNSUPPORTED \u{1f9ec}';await expectLater(buildTcccPdf(record,diagnostics:()=>r),throwsA(isA<TcccExportException>()));
    expect(ends(r,DiagnosticSuboperation.tcccPdfBuild).map((e)=>e.outcome),[DiagnosticOutcome.succeeded,DiagnosticOutcome.failed]);
    expect(ends(r,DiagnosticSuboperation.tcccPdfBuild).last.reason,DiagnosticReason.unknown);private(r,record);
  });
  test('delayed asset error keeps original identity and frozen build owner',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final initialB=b.snapshot().records;final assets=_Assets();
    final error=StateError('PRIVATE_ASSET');assets.error=error;final record=TcccRecord.empty();
    final future=buildTcccPdf(record,assets:assets,diagnostics:()=>current);await assets.entered.future;
    a.stop(drainBudget:Duration.zero);current=b;final observed=expectLater(future,throwsA(same(error)));assets.gate.complete();await observed;
    expect(b.snapshot().records,initialB);
  });
  for(final response in <Uri?>[null,Uri.file('/PRIVATE_DESTINATION')]){
    test('picker ${response==null?'cancel':'ack'} is separate from successful PDF generation',()async{
      final old=FilePickerPlatform.instance;final picker=_Picker()..response=response;FilePickerPlatform.instance=picker;addTearDown(()=>FilePickerPlatform.instance=old);
      final r=componentRecording();final record=TcccRecord.empty();final before=record.toJson();
      expect(await exportTcccPdf(record,diagnostics:()=>r),response!=null);expect(record.toJson(),before);
      expect(picker.calls,1);expect(picker.name,'TCCC-card.pdf');expect(picker.mime,'application/pdf');expect(utf8.decode(picker.data!.take(5).toList()),'%PDF-');
      expect(ends(r,DiagnosticSuboperation.tcccPdfBuild).single.outcome,DiagnosticOutcome.succeeded);
      expect(ends(r,DiagnosticSuboperation.tcccPdfExport).single.outcome,response==null?DiagnosticOutcome.cancelled:DiagnosticOutcome.completedUnknown);private(r,record);
    });
  }
  test('picker error stays exact caller error and build failure never invokes picker',()async{
    final old=FilePickerPlatform.instance;final error=StateError('PRIVATE_PICKER');final picker=_Picker()..error=error;
    FilePickerPlatform.instance=picker;addTearDown(()=>FilePickerPlatform.instance=old);
    final r=componentRecording();final record=TcccRecord.empty();await expectLater(exportTcccPdf(record,diagnostics:()=>r),throwsA(same(error)));
    expect(picker.calls,1);expect(ends(r,DiagnosticSuboperation.tcccPdfBuild).single.outcome,DiagnosticOutcome.succeeded);
    expect(ends(r,DiagnosticSuboperation.tcccPdfExport).single.outcome,DiagnosticOutcome.failed);
    record.fields['notes']='PRIVATE_UNSUPPORTED \u{1f9ec}';await expectLater(exportTcccPdf(record,diagnostics:()=>r),throwsA(isA<TcccExportException>()));
    expect(picker.calls,1);private(r,record);
  });
  test('pending picker completion keeps old export ownership and exact boolean',()async{
    final old=FilePickerPlatform.instance;final gate=Completer<Uri?>();final picker=_Picker()..gate=gate;FilePickerPlatform.instance=picker;
    addTearDown(()=>FilePickerPlatform.instance=old);final a=componentRecording(),b=componentRecording(generation:2);var current=a;final initialB=b.snapshot().records;
    final record=TcccRecord.empty();final future=exportTcccPdf(record,diagnostics:()=>current);await picker.entered.future;
    a.stop(drainBudget:Duration.zero);current=b;gate.complete(Uri.file('/PRIVATE_DESTINATION'));expect(await future,isTrue);
    expect(b.snapshot().records,initialB);await buildTcccPdf(record,diagnostics:()=>current);
    expect(ends(b,DiagnosticSuboperation.tcccPdfBuild).single.outcome,DiagnosticOutcome.succeeded);private(b,record);
  });
}
