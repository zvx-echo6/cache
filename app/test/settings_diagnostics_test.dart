import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:cache/settings/api_keys.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/settings/web_search_setup.dart';
import 'package:cache/video/token_store.dart';
import 'package:cache/weather/live_core.dart';
import 'package:cache/weather/weather_state.dart';
import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../packages/cache_search/test/component_recording_fixture.dart';
import 'support/weather_fakes.dart' show miniDefinition;

class _Store extends MemoryTokenStore {
  final calls=<String>[];Object? readError,writeError,deleteError;Completer<void>? readGate,writeGate;
  @override
  Future<String?> read(String key)async{calls.add('read');await readGate?.future;if(readError case final e?)throw e;return super.read(key);}
  @override
  Future<void> write(String key,String value)async{calls.add('write');await writeGate?.future;if(writeError case final e?)throw e;return super.write(key,value);}
  @override
  Future<void> delete(String key)async{calls.add('delete');if(deleteError case final e?)throw e;return super.delete(key);}
}
class _Probe implements ConnectionProbe {
  int calls=0;final stream=StreamController<ConnectionKind>.broadcast(sync:true);
  @override
  Future<ConnectionKind> current()async{calls++;return ConnectionKind.wifi;}
  @override
  Stream<ConnectionKind> get changes=>stream.stream;
}
class _Core implements LiveCore {
  final calls=<String>[];Object? previewError,setKeyError;Completer<void>? previewGate;
  Map<String,dynamic> previewResult={};
  @override
  Future<Map<String,dynamic>> sources()async{calls.add('sources');return {'sources':[]};}
  @override
  Future<void> setFetchPolicy(Map<String,dynamic>? policy)async{calls.add('policy');}
  @override
  Future<void> setKey(String id,String? key)async{calls.add('key');if(setKeyError case final e?)throw e;}
  @override
  Future<Map<String,dynamic>> preview(Map<String,dynamic> request)async{calls.add('preview');await previewGate?.future;if(previewError case final e?)throw e;return previewResult;}
  @override
  Future<List<SavedPlaceRecord>> savedPlaces()async{calls.add('saved');return [];}
  @override
  dynamic noSuchMethod(Invocation invocation)=>throw UnimplementedError('unexpected fake core operation');
}
class _VirtualWeb extends WebSearchSetup {
  _VirtualWeb({required super.settings,required super.secrets,required super.setWeb,required super.probe,
      required this.callback,super.diagnostics}):super(check:callback);
  final KeyChecker callback;int getters=0;
  @override
  KeyChecker get check{getters++;return callback;}
}
List<DiagnosticRecord> ends(DiagnosticRecorder r,DiagnosticSuboperation op)=>componentEnds(r).where((e)=>e.suboperation==op).toList();
void private(DiagnosticRecorder r){
  final text=componentExport(r);
  for(final seed in ['PRIVATE','HTTP 403','keystore://','https://example.org','42.54','search.kagi.key','preferences.json']){expect(text,isNot(contains(seed)));}
}
void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(()=>dir=Directory.systemTemp.createTempSync('settings-diagnostics-'));
  tearDown(()=>dir.deleteSync(recursive:true));
  Future<WeatherState> weather(AppSettings settings,_Store store,_Core core,_Probe probe,{DiagnosticRecorderGetter? diagnostics,bool start=true})async{
    final w=WeatherState(settings:settings,policy:DataPolicy(settings:settings,probe:probe),core:core,secrets:store,diagnostics:diagnostics,
      catalogueDir:()async=>Directory('${dir.path}/catalogues'),liveDir:()async=>Directory('${dir.path}/live'),
      builtIns:()async=>[miniDefinition('PRIVATE_SOURCE',provider:'PRIVATE_PROVIDER',keyAlias:'PRIVATE_ALIAS')],
      fetch:(_)async=>throw StateError('PRIVATE_OFFLINE'),position:()=>(lat:42.54,lon:-113.79));
    addTearDown(w.dispose);if(start){await w.start(diagnostics:()=>null);await w.startupRefresh;}return w;
  }
  WebSearchSetup web(AppSettings settings,_Store store,_Probe probe,{DiagnosticRecorderGetter? diagnostics,
      KeyChecker? check,SearchProbe? search,List<(String?,String?,bool)>? calls}){
    final w=WebSearchSetup(settings:settings,secrets:store,probe:probe,diagnostics:diagnostics,check:check,
      searchProbe:search,setWeb:(p,k,o)async{calls?.add((p,k,o));});addTearDown(w.dispose);return w;
  }
  test('AppSettings off/enabled/throwing getter preserve original public settings and notifications',()async{
    final outcomes=<Object>[];final r=componentRecording();var index=0;
    for(final getter in <DiagnosticRecorderGetter?>[null,()=>r,()=>throw StateError('observer')]){
      final folder=Directory('${dir.path}/${index++}')..createSync();final s=AppSettings(settingsDirOverride:folder,diagnostics:getter);
      addTearDown(s.dispose);var notes=0;s.addListener(()=>notes++);await s.init();s.setWebSearchOn(true);s.setMobileForDownloads(true);await s.reload();
      outcomes.add([s.webSearchOn,s.mobileForDownloads,notes,jsonDecode(File('${folder.path}/preferences.json').readAsStringSync())]);
    }
    expect(outcomes[1],outcomes[0]);expect(outcomes[2],outcomes[0]);private(r);
  });
  test('settings invalid document/field and write failures recorded before original fallback',()async{
    final r=componentRecording();final file=File('${dir.path}/preferences.json')..writeAsStringSync('PRIVATE_BROKEN');
    final s=AppSettings(settingsDirOverride:dir,diagnostics:()=>r);addTearDown(s.dispose);await s.init();
    expect(File('${dir.path}/preferences.json.unreadable').readAsStringSync(),'PRIVATE_BROKEN');
    expect(ends(r,DiagnosticSuboperation.settingsParse).single.outcome,DiagnosticOutcome.failed);
    file.writeAsStringSync(jsonEncode({'quiet':{'from':'PRIVATE_INVALID'},'webSearchOn':true}));await s.reload();expect(s.webSearchOn,isTrue);
    expect(ends(r,DiagnosticSuboperation.settingsRead).last.measures[DiagnosticMeasure.count],1);
    file.deleteSync();Directory(file.path).createSync();s.setMobileForDownloads(true);
    expect(s.mobileForDownloads,isTrue);expect(ends(r,DiagnosticSuboperation.settingsWrite).last.outcome,DiagnosticOutcome.failed);private(r);
  });
  test('settings save captures before notification reentrancy, later independent save is current',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final baseline=b.snapshot().records;
    final s=AppSettings(settingsDirOverride:dir,diagnostics:()=>current);addTearDown(s.dispose);await s.init();
    var once=true;s.addListener((){if(once){once=false;a.stop(drainBudget:Duration.zero);current=b;}});
    s.setWebSearchOn(true);expect(b.snapshot().records,baseline);expect(jsonDecode(File('${dir.path}/preferences.json').readAsStringSync())['webSearchOn'],isTrue);
    s.setMobileForDownloads(true);expect(ends(b,DiagnosticSuboperation.settingsWrite),hasLength(1));
  });
  for(final disabled in [false,true]){
    test('settings init freezes before mkdir/read disabled=$disabled',()async{
      final a=componentRecording(),b=componentRecording(generation:2);DiagnosticRecorder? current=disabled?null:a;final baseline=b.snapshot().records;
      File('${dir.path}/preferences.json').writeAsStringSync(jsonEncode({'webSearchOn':true}));
      final s=AppSettings(settingsDirOverride:dir,diagnostics:()=>current);addTearDown(s.dispose);final run=s.init();
      if(!disabled)a.stop(drainBudget:Duration.zero);current=b;await run;expect(s.webSearchOn,isTrue);expect(b.snapshot().records,baseline);
    });
  }
  test('web checker public callback identity, virtual getter and result identity preserved',()async{
    final r=componentRecording();final s=AppSettings(),store=_Store(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);
    var calls=0;const result=KeyCheck.failed('PRIVATE_UI',kind:KeyFailure.refused);Future<KeyCheck> check(String key)async{calls++;return result;}
    final w=_VirtualWeb(settings:s,secrets:store,probe:probe,setWeb:(p,k,o)async{},callback:check,diagnostics:()=>r);addTearDown(w.dispose);
    expect(identical(w.check,check),isTrue);w.getters=0;expect(await w.checkKey('PRIVATE_TOKEN'),same(result));expect((calls,w.getters),(1,1));
    final end=ends(r,DiagnosticSuboperation.apiKeyCheck).single;expect((end.outcome,end.reason),(DiagnosticOutcome.failed,DiagnosticReason.unknown));private(r);
  });
  test('existing structured tool codes observed once before UI prose conversion; opaque success unknown',()async{
    final r=componentRecording();final s=AppSettings(),store=_Store(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);
    var text='PRIVATE_OPAQUE';var calls=0;final w=web(s,store,probe,diagnostics:()=>r,search:(_)async{calls++;return text;});
    expect((await w.checkKey('PRIVATE_TOKEN')).ok,isTrue);expect(ends(r,DiagnosticSuboperation.webSearchCheck).last.outcome,DiagnosticOutcome.completedUnknown);
    for(final code in ['key_missing','quota','fetch_failed','cancelled','PRIVATE_UNKNOWN']){
      text=jsonEncode({'ok':false,'error':{'type':code,'detail':'HTTP 403 PRIVATE_DETAIL'}});
      final original=keyCheckFromToolContent(text);final observed=await w.checkKey('PRIVATE_TOKEN');
      expect((observed.ok,observed.message,observed.kind),(original.ok,original.message,original.kind));
      final end=ends(r,DiagnosticSuboperation.webSearchCheck).last;expect(end.reason,diagnosticCoreFailureReason(code));
      expect(end.outcome,code=='cancelled'?DiagnosticOutcome.cancelled:DiagnosticOutcome.failed);
    }
    expect(calls,6);private(r);
    expect(keyCheckFromToolContent('PRIVATE_OPAQUE',observe:(_,reason)=>throw StateError('observer')).ok,isTrue);
  });
  for(final disabled in [false,true]){
    test('default checker context exact identity and explicit null survives await disabled=$disabled',()async{
      final a=componentRecording(),b=componentRecording(generation:2);DiagnosticRecorder? current=disabled?null:a;final baseline=b.snapshot().records;
      final s=AppSettings(),store=_Store(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);final gate=Completer<String>();var calls=0;
      final w=web(s,store,probe,diagnostics:()=>current,search:(_){calls++;return gate.future;});
      final run=w.checkKey('PRIVATE_TOKEN');if(!disabled)a.stop(drainBudget:Duration.zero);current=b;
      gate.complete(jsonEncode({'ok':false,'error':{'type':'quota','detail':'PRIVATE'}}));expect((await run).ok,isFalse);expect(calls,1);expect(b.snapshot().records,baseline);
      await w.checkKey('PRIVATE_TOKEN');expect(ends(b,DiagnosticSuboperation.webSearchCheck),hasLength(1));
    });
  }
  test('foreign checker in same private context uses own recorder, not caller source',()async{
    final a=componentRecording(),b=componentRecording(generation:2);final s=AppSettings(),store=_Store(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);
    final other=web(s,store,probe,diagnostics:()=>b,search:(_)async=>'PRIVATE_OPAQUE');
    final first=web(s,store,probe,diagnostics:()=>a,check:(_)=>other.check('PRIVATE_OTHER'));
    await first.checkKey('PRIVATE_TOKEN');expect(ends(b,DiagnosticSuboperation.webSearchCheck),hasLength(1));
    expect(ends(a,DiagnosticSuboperation.apiKeyCheck),hasLength(1));
  });
  test('web keep failure/soft remove failure and original followups remain distinct',()async{
    final r=componentRecording();final s=AppSettings(),store=_Store(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);final calls=<(String?,String?,bool)>[];
    final w=web(s,store,probe,diagnostics:()=>r,calls:calls);final error=const CacheSearchException('io','PRIVATE_STORAGE');store.writeError=error;
    await expectLater(w.keepKey('PRIVATE_TOKEN'),throwsA(same(error)));expect(ends(r,DiagnosticSuboperation.apiKeySave).any((e)=>e.reason==DiagnosticReason.coreIo),isTrue);
    store.writeError=null;await w.keepKey('PRIVATE_TOKEN');store.deleteError=const CacheSearchException('busy','PRIVATE_DELETE');
    await w.removeKey();expect(w.hasKey,isFalse);expect(calls.last,(null,null,false));
    expect(ends(r,DiagnosticSuboperation.apiKeyRemove).any((e)=>e.reason==DiagnosticReason.coreBusy),isTrue);private(r);
  });
  test('web notification changes recording but owned apply does not adopt it',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final baseline=b.snapshot().records;
    final s=AppSettings(),store=_Store(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);final calls=<(String?,String?,bool)>[];
    final w=web(s,store,probe,diagnostics:()=>current,calls:calls);w.addListener((){a.stop(drainBudget:Duration.zero);current=b;});
    await w.keepKey('PRIVATE_TOKEN');expect(store.calls,['write']);expect(calls,[(null,null,false)]);expect(b.snapshot().records,baseline);
    await w.apply();expect(ends(b,DiagnosticSuboperation.webSearchApply),hasLength(1));
  });
  test('independent settings callback remains current; original automatic plus explicit apply both run',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final s=AppSettings(),store=_Store(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);
    final calls=<(String?,String?,bool)>[];final w=web(s,store,probe,diagnostics:()=>current,calls:calls);
    s.addListener((){a.stop(drainBudget:Duration.zero);current=b;});await w.init();calls.clear();
    // Explicit invocation keeps A while the independent settings listener captures B.
    await w.setEnabled(true,diagnostics:()=>a);await pumpEventQueue();expect(calls,[(null,null,false),(null,null,false)]);
    expect(ends(b,DiagnosticSuboperation.webSearchApply),hasLength(1));
    expect(ends(b,DiagnosticSuboperation.webSearchApply).single.parent,isNull);
    expect(ends(b,DiagnosticSuboperation.webSearchApply).single.links,isEmpty);
    expect(componentEnds(b).where((e)=>e.suboperation!=DiagnosticSuboperation.webSearchApply&&e.suboperation!=DiagnosticSuboperation.apiKeyRead),isEmpty);
  });
  for(final code in ['no_space','io','busy','cancelled','PRIVATE_UNKNOWN']){
    test('weather typed preview $code retained before UI fallback, one original provider call',()async{
      final r=componentRecording();final s=AppSettings(settingsDirOverride:dir),store=_Store(),core=_Core(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);await s.init();
      final w=await weather(s,store,core,probe,diagnostics:()=>r);core.calls.clear();core.previewError=CacheSearchException(code,'HTTP 403 PRIVATE_ERROR');
      final result=await w.checkKey(w.sourceById('PRIVATE_SOURCE')!,'PRIVATE_TOKEN');expect(result.ok,isFalse);expect(core.calls,['preview']);
      final end=ends(r,DiagnosticSuboperation.weatherKeyCheck).last;expect(end.reason,diagnosticCoreFailureReason(code));
      expect(end.outcome,code=='cancelled'?DiagnosticOutcome.cancelled:DiagnosticOutcome.failed);private(r);
    });
  }
  test('weather key read/delete/apply failure before soft fallback preserves original calls',()async{
    final r=componentRecording();final s=AppSettings(settingsDirOverride:dir),store=_Store(),core=_Core(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);await s.init();
    final w=await weather(s,store,core,probe,diagnostics:()=>r);await w.keepKey('PRIVATE_ALIAS','PRIVATE_TOKEN');core.calls.clear();store.calls.clear();
    store.readError=const CacheSearchException('io','PRIVATE_READ');core.setKeyError=const CacheSearchException('busy','PRIVATE_APPLY');await w.pushKeys();
    expect(store.calls,['read']);expect(core.calls,['key']);expect(ends(r,DiagnosticSuboperation.apiKeyRead).any((e)=>e.reason==DiagnosticReason.coreIo),isTrue);
    expect(ends(r,DiagnosticSuboperation.weatherKeyApply).any((e)=>e.reason==DiagnosticReason.coreBusy),isTrue);
    store.deleteError=const CacheSearchException('no_space','PRIVATE_DELETE');await w.removeKey('PRIVATE_ALIAS');expect(w.hasKey('PRIVATE_ALIAS'),isFalse);
    expect(ends(r,DiagnosticSuboperation.apiKeyRemove).any((e)=>e.reason==DiagnosticReason.coreNoSpace),isTrue);private(r);
  });
  for(final disabled in [false,true]){
    test('ApiKeys old check-to-keep tails frozen across restart disabled=$disabled',()async{
      final a=componentRecording(),b=componentRecording(generation:2);DiagnosticRecorder? current=disabled?null:a;final baseline=b.snapshot().records;
      final s=AppSettings(settingsDirOverride:dir),store=_Store(),core=_Core(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);await s.init();
      final w=await weather(s,store,core,probe,diagnostics:()=>current);final gate=Completer<String>();var queries=0;
      final ws=web(s,store,probe,diagnostics:()=>current,search:(_){queries++;return gate.future;});
      final api=ApiKeys(weather:w,webSearch:ws,settings:s,diagnostics:()=>current);addTearDown(api.dispose);store.calls.clear();
      final run=api.save(api.providerById('kagi')!,'PRIVATE_TOKEN');if(!disabled)a.stop(drainBudget:Duration.zero);current=b;gate.complete('PRIVATE_OPAQUE');
      expect((await run).ok,isTrue);expect(queries,1);expect(store.calls,['write']);expect(b.snapshot().records,baseline);
      await api.rescan();expect(ends(b,DiagnosticSuboperation.apiKeyRescan),isNotEmpty);private(b);
    });
  }
  test('ApiKeys keystore reference invokes no provider check and remains unknown',()async{
    final r=componentRecording();final s=AppSettings(settingsDirOverride:dir),store=_Store(),core=_Core(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);await s.init();
    final w=await weather(s,store,core,probe);var queries=0;final ws=web(s,store,probe,search:(_)async{queries++;return 'PRIVATE_OPAQUE';});
    final api=ApiKeys(weather:w,webSearch:ws,settings:s,diagnostics:()=>r);addTearDown(api.dispose);store.values[WebSearchSetup.keyName]='keystore://PRIVATE_REFERENCE';
    expect((await api.test(api.providerById('kagi')!)).ok,isTrue);expect(queries,0);expect(ends(r,DiagnosticSuboperation.apiKeyTest).single.outcome,DiagnosticOutcome.completedUnknown);private(r);
  });
  test('ApiKeys whole web-key flow off/enabled/throwing getter preserves public results and exact calls',()async{
    final r=componentRecording();final outputs=<Object>[];
    for(final getter in <DiagnosticRecorderGetter?>[null,()=>r,()=>throw StateError('observer')]){
      final s=AppSettings(),store=_Store(),core=_Core(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);
      final w=await weather(s,store,core,probe,diagnostics:getter,start:false);final calls=<(String?,String?,bool)>[];var queries=0;
      final ws=web(s,store,probe,diagnostics:getter,calls:calls,search:(_)async{queries++;return 'PRIVATE_OPAQUE';});
      final api=ApiKeys(weather:w,webSearch:ws,settings:s,diagnostics:getter);addTearDown(api.dispose);var notes=0;api.addListener(()=>notes++);
      final provider=api.providerById('kagi')!;final saved=await api.save(provider,'PRIVATE_TOKEN');final tested=await api.test(provider);await api.remove(provider);
      outputs.add([saved.ok,tested.ok,queries,store.calls,calls,notes,store.values,ws.hasKey]);
    }
    expect(outputs[1],outputs[0]);expect(outputs[2],outputs[0]);private(r);
  });
  test('typed checker cancellation visible before original ApiKeys failure-as-KeyCheck fallback',()async{
    final r=componentRecording();final s=AppSettings(),store=_Store(),core=_Core(),probe=_Probe();addTearDown(probe.stream.close);addTearDown(s.dispose);
    final w=await weather(s,store,core,probe,start:false);final error=const CacheSearchException('cancelled','HTTP 403 PRIVATE_ERROR');var calls=0;
    final ws=web(s,store,probe,diagnostics:()=>r,search:(_)async{calls++;throw error;});
    final api=ApiKeys(weather:w,webSearch:ws,settings:s,diagnostics:()=>r);addTearDown(api.dispose);
    final result=await api.save(api.providerById('kagi')!,'PRIVATE_TOKEN');expect(result.ok,isFalse);expect(result.message,"Couldn't check the key. Try again.");
    expect(calls,1);expect(store.calls,isEmpty);
    expect(ends(r,DiagnosticSuboperation.webSearchCheck).single.outcome,DiagnosticOutcome.cancelled);
    expect(ends(r,DiagnosticSuboperation.apiKeyCheck).any((e)=>e.reason==DiagnosticReason.coreCancelled),isTrue);private(r);
  });

}
