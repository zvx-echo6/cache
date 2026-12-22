import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/background/background_dispatcher.dart';
import 'package:cache/background/background_lock.dart';
import 'package:cache/background/background_tasks.dart';
import 'package:cache/background/sync_background.dart';
import 'package:cache/platform/battery.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/sharing/sharing_state.dart' show SyncCoreLike;
import 'package:cache/weather/background.dart' show backgroundReady;
import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../packages/cache_search/test/component_recording_fixture.dart';
import 'sync_background_test.dart' show RoundCore, FakeTime, FakeScheduler;

class _Core extends RoundCore {
  _Core() : super(roundsAfter: 2);
  int closes=0;
  Object? closeError, policyError, statusError;
  Completer<void>? closeGate;
  @override
  Future<Map<String,dynamic>> call(String method,[Map<String,Object?> args=const {}]) {
    final error=method=='set_policy'?policyError:method=='status'?statusError:null;
    if(error!=null){calls.add(method);return Future.error(error);}
    return super.call(method,args);
  }
  @override
  Future<void> close() {
    closes++;closed=true;
    if(closeError case final error?)return Future.error(error);
    return closeGate?.future??Future.value();
  }
}
class _Scheduler extends FakeScheduler {
  @override
  Future<void> cancel(String task) async {await super.cancel(task);throw StateError('PRIVATE_SCHEDULER');}
}
class _Lock extends BackgroundLock {
  _Lock(super.dir);
  final trace=<String>[];
  bool reject=false;
  @override
  bool get appOpen {trace.add('app');return super.appOpen;}
  @override
  bool engineRuns(String work){trace.add('engine:$work');return super.engineRuns(work);}
  @override
  bool runs(String work){trace.add('runs:$work');return super.runs(work);}
  @override
  bool hold(String work,{bool bump=true}){trace.add('hold:$work:$bump');return reject?false:super.hold(work,bump:bump);}
  @override
  void release(String work){trace.add('release:$work');super.release(work);}
}
List<DiagnosticRecord> ends(DiagnosticRecorder r,DiagnosticSuboperation sub)=>
    componentEnds(r).where((e)=>e.suboperation==sub).toList();

void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp((){dir=Directory.systemTemp.createTempSync('background-diagnostics');backgroundSyncAvailable=true;});
  tearDown((){backgroundSyncAvailable=false;dir.deleteSync(recursive:true);});
  void configured(){
    File('${dir.path}/sharing.json').writeAsStringSync(jsonEncode({'enabled':true}));
    final folder=Directory('${dir.path}/shared')..createSync();
    Directory('${dir.path}/sync').createSync();
    File('${dir.path}/sync/sync.json').writeAsStringSync(jsonEncode({'peers':[{'id':'PRIVATE_PEER'}],
      'shares':[{'path':folder.path,'id':'PRIVATE_SHARE'}]}));
    final config=syncConfigFile(dir.path);config.parent.createSync(recursive:true);
    config.writeAsStringSync(jsonEncode({'name':'PRIVATE_NAME','dir':'/PRIVATE_PATH','reticulum':true,'groups_off':true}));
  }
  Future<String> job(_Core core,{DiagnosticRecorderGetter? diagnostics,_Lock? lock,
      Future<SyncCoreLike> Function(Map<String,Object?>)? opener,Duration openLimit=const Duration(seconds:60),
      Future<BatteryReading?> Function()? battery,Future<ConnectionKind> Function()? connection}){
    final time=FakeTime();
    return syncBackgroundJob(support:dir.path,diagnostics:diagnostics,lock:lock,
      opener:opener??(_)async=>core,battery:battery??()async=>null,connection:connection??()async=>ConnectionKind.wifi,
      mobileData:false,clock:time.clock,sleep:time.sleep,drainLog:(){},openLimit:openLimit);
  }

  test('all ordered skip branches preserve exact words and observer exceptions cannot change them',(){
    final facts=<SyncFacts>[
      const SyncFacts(configured:false,linked:false),const SyncFacts(linked:false,readable:false),
      const SyncFacts(readable:false,appOpen:true),const SyncFacts(appOpen:true,engineRuns:true),
      const SyncFacts(engineRuns:true,addRuns:true),const SyncFacts(addRuns:true,syncRuns:true),
      const SyncFacts(syncRuns:true,held:'PRIVATE_HELD'),const SyncFacts(held:'PRIVATE_HELD',connection:ConnectionKind.none),
      const SyncFacts(connection:ConnectionKind.none),
    ];
    final expected=<String>['skipped: sharing is not set up','skipped: no linked devices',
      'skipped: the shared folders cannot be read yet (the phone has not been unlocked since it started)',
      'skipped: Cache is open',"skipped: the app's own sync is running",'skipped: Add PDF is running',
      'skipped: another background sync is running','held: PRIVATE_HELD','skipped: no network'];
    for(var i=0;i<facts.length;i++){
      var called=0;
      (DiagnosticOutcome,DiagnosticReason)? observed;
      final outcomes=[DiagnosticOutcome.skipped,DiagnosticOutcome.skipped,DiagnosticOutcome.skipped,DiagnosticOutcome.skipped,
        DiagnosticOutcome.held,DiagnosticOutcome.held,DiagnosticOutcome.held,DiagnosticOutcome.held,DiagnosticOutcome.skipped];
      final reasons=[DiagnosticReason.unavailable,DiagnosticReason.unavailable,DiagnosticReason.io,DiagnosticReason.lifecycle,
        DiagnosticReason.policyHeld,DiagnosticReason.policyHeld,DiagnosticReason.policyHeld,DiagnosticReason.policyHeld,DiagnosticReason.offline];
      expect(syncSkipReason(facts[i],onDiagnosticSkip:(outcome,reason){
        called++;observed=(outcome,reason);throw StateError('observer');}),expected[i]);
      expect(called,1);expect(observed,(outcomes[i],reasons[i]));
    }
    expect(syncSkipReason(const SyncFacts(),onDiagnosticSkip:(_,reason)=>fail('not a skip')),isNull);
  });
  test('job failure and unknown task remain true scheduler acknowledgement with privacy',()async{
    final r=componentRecording();var batteryReads=0;
    final tasks=BackgroundTasks(diagnostics:()=>r,battery:()async{batteryReads++;return null;},
      jobs:{kSyncTask:(_)async=>throw StateError('PRIVATE_ERROR /key')});
    expect(await tasks.run(kSyncTask,{'PRIVATE_INPUT':'PRIVATE_CONTENT'}),isTrue);
    expect(await tasks.run('PRIVATE_UNKNOWN_TASK',null),isTrue);expect(batteryReads,2);
    expect(ends(r,DiagnosticSuboperation.backgroundTaskRun).map((e)=>e.outcome),
      [DiagnosticOutcome.failed,DiagnosticOutcome.skipped]);
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });
  test('opaque string result is completedUnknown and battery fallback preserves invocation',()async{
    final r=componentRecording();var calls=0;
    final tasks=BackgroundTasks(diagnostics:()=>r,battery:()async=>throw StateError('PRIVATE_BATTERY'),
      jobs:{kWeatherTask:(_)async{calls++;return 'PRIVATE_RESULT';}});
    expect(await tasks.run(kWeatherTask,null),isTrue);expect(calls,1);
    expect(ends(r,DiagnosticSuboperation.backgroundTaskRun).single.outcome,DiagnosticOutcome.completedUnknown);
    expect(r.snapshot().records.any((e)=>e.phase==DiagnosticPhase.ignored&&e.reason==DiagnosticReason.exception),isTrue);
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });
  test('default-off and throwing getter preserve original job calls and results',()async{
    for(final getter in <DiagnosticRecorderGetter?>[null,()=>throw StateError('observer')]){
      var calls=0;final tasks=BackgroundTasks(diagnostics:getter,battery:()async=>null,
        jobs:{kSyncTask:(_)async{calls++;return 'done';}});
      expect(await tasks.run(kSyncTask,null),isTrue);expect(calls,1);
    }
  });
  test('Linked job with Groups off preserves probe order, native config, status and lock calls',()async{
    configured();final traces=<List<String>>[];
    for(final recorder in <DiagnosticRecorder?>[null,componentRecording()]){
      final lock=_Lock(Directory(syncBackgroundDir(dir.path)));final core=_Core();var batteries=0,connections=0;
      Map<String,Object?>? config;
      await job(core,lock:lock,diagnostics:()=>recorder,opener:(c)async{config=c;return core;},
        battery:()async{batteries++;return null;},connection:()async{connections++;return ConnectionKind.wifi;});
      expect((batteries,connections,core.closes),(1,1,1));expect(core.calls,['set_policy','status','status']);
      expect(config!['reticulum'],'entries');expect(config!['make_identity'],isFalse);
      expect(config!['interval_secs'],3600);expect(lock.runs(kSyncWork),isFalse);traces.add(List.of(lock.trace));
      if(recorder!=null){
        expect(ends(recorder,DiagnosticSuboperation.syncBackgroundOpen).single.outcome,DiagnosticOutcome.succeeded);
        expect(ends(recorder,DiagnosticSuboperation.syncBackgroundClose).single.outcome,DiagnosticOutcome.succeeded);
        expect(componentExport(recorder),isNot(contains('PRIVATE')));
      }
    }
    expect(traces[1],traces[0]);
  });
  test('battery and connection fallback failures remain soft with no extra probes',()async{
    configured();final r=componentRecording();var battery=0,connection=0;
    final core=_Core();await job(core,diagnostics:()=>r,
      battery:()async{battery++;throw StateError('PRIVATE_BATTERY');},
      connection:()async{connection++;throw StateError('PRIVATE_CONNECTION');});
    expect((battery,connection,core.closes),(1,1,1));
    expect(r.snapshot().records.where((e)=>e.suboperation==DiagnosticSuboperation.syncBackgroundAdmission
      &&e.phase==DiagnosticPhase.ignored&&e.reason==DiagnosticReason.exception).length,2);
  });
  test('lock admission race never opens core and records held result',()async{
    configured();final r=componentRecording();final lock=_Lock(Directory(syncBackgroundDir(dir.path)))..reject=true;
    var opened=0;await job(_Core(),diagnostics:()=>r,lock:lock,opener:(_)async{opened++;return _Core();});
    expect(opened,0);expect(ends(r,DiagnosticSuboperation.syncBackgroundRun).single.outcome,DiagnosticOutcome.held);
  });
  test('round done, alone, time, asked, held and paused come only from machine outcomes',()async{
    final r=componentRecording();
    Future<RoundResult> round(RoundCore core,{bool Function()? stop,Future<String?> Function()? held}){
      final time=FakeTime();return runBoundedRound(core:core,budget:const Duration(seconds:2),clock:time.clock,sleep:time.sleep,
        heldEvery:Duration.zero,stopAsked:stop,held:held,diagnostics:()=>r);
    }
    expect((await round(RoundCore(roundsAfter:2,arriving:3))).arrived,3);
    expect((await round(RoundCore(live:0))).why,'alone');
    expect((await round(RoundCore(roundsAfter:null))).why,'time');
    expect((await round(RoundCore(),stop:()=>true)).why,'asked');
    expect((await round(RoundCore(),held:()async=>'PRIVATE_HELD')).why,'held');
    expect((await round(RoundCore(pending:2,paused:'PRIVATE_PAUSED'))).why,'paused');
    expect(ends(r,DiagnosticSuboperation.syncBackgroundRound).map((e)=>e.outcome),[
      DiagnosticOutcome.succeeded,DiagnosticOutcome.completedUnknown,DiagnosticOutcome.timedOut,
      DiagnosticOutcome.cancelled,DiagnosticOutcome.held,DiagnosticOutcome.held]);
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });
  test('actual open timeout closes late core once without successor records',()async{
    configured();final a=componentRecording(),b=componentRecording(generation:2);var current=a;
    final opening=Completer<SyncCoreLike>();final late=_Core();
    final out=await job(_Core(),diagnostics:()=>current,opener:(_)=>opening.future,openLimit:const Duration(milliseconds:10));
    expect(out,'skipped: the engine did not open in time');
    expect(ends(a,DiagnosticSuboperation.syncBackgroundOpen).single.outcome,DiagnosticOutcome.timedOut);
    a.stop(drainBudget:Duration.zero);current=b;opening.complete(late);await pumpEventQueue();
    expect(late.closes,1);expect(late.calls,isEmpty);
    expect(b.snapshot().records.where((e)=>e.kind==DiagnosticRecordKind.spanStart),isEmpty);
  });
  test('late close keeps original unawaited asynchronous error propagation',()async{
    configured();final r=componentRecording();final observed=Completer<Object>();final error=StateError('original late close error');
    runZonedGuarded(()async{
      final closing=Completer<void>();final late=_Core()..closeGate=closing;
      final opening=Completer<SyncCoreLike>();
      await job(_Core(),diagnostics:()=>r,opener:(_)=>opening.future,openLimit:const Duration(milliseconds:10));
      opening.complete(late);await pumpEventQueue();closing.completeError(error);
    },(e,stack)=>observed.complete(e));
    expect(await observed.future,same(error));
    expect(ends(r,DiagnosticSuboperation.syncBackgroundLateClose).single.outcome,DiagnosticOutcome.completedUnknown);
  });
  test('pending normal close and final job record remain with source recording',()async{
    configured();final a=componentRecording(),b=componentRecording(generation:2);var current=a;
    final closing=Completer<void>();final core=_Core()..closeGate=closing;
    final run=job(core,diagnostics:()=>current);await pumpEventQueue();expect(core.closes,1);
    a.stop(drainBudget:Duration.zero);current=b;closing.complete();await run;
    expect(b.snapshot().records.where((e)=>e.kind==DiagnosticRecordKind.spanStart),isEmpty);
    expect(BackgroundLock(Directory(syncBackgroundDir(dir.path))).runs(kSyncWork),isFalse);
  });
  test('normal close error is recorded before original swallow and lock still releases',()async{
    configured();final r=componentRecording();final core=_Core()..closeError=StateError('PRIVATE_CLOSE');
    final result=await job(core,diagnostics:()=>r);expect(result,contains('synced with'));
    expect(core.closes,1);expect(ends(r,DiagnosticSuboperation.syncBackgroundClose).single.outcome,DiagnosticOutcome.failed);
    expect(BackgroundLock(Directory(syncBackgroundDir(dir.path))).runs(kSyncWork),isFalse);
  });
  test('actual ten-second close timeout is observed without extending original limit',()async{
    configured();final r=componentRecording();final close=Completer<void>();final core=_Core()..closeGate=close;
    await job(core,diagnostics:()=>r);
    expect(ends(r,DiagnosticSuboperation.syncBackgroundClose).single.outcome,DiagnosticOutcome.timedOut);
    expect(BackgroundLock(Directory(syncBackgroundDir(dir.path))).runs(kSyncWork),isFalse);close.complete();
  },timeout:const Timeout(Duration(seconds:20)));
  test('sync failure still runs weather finally and preserves original caller exception',()async{
    final r=componentRecording();final order=<String>[];final error=StateError('PRIVATE_SYNC');
    await expectLater(syncRefreshRun(ios:true,diagnostics:()=>r,
      sync:()async{order.add('sync');throw error;},weather:()async{order.add('weather');throw StateError('PRIVATE_WEATHER');}),throwsA(same(error)));
    expect(order,['sync','weather']);expect(ends(r,DiagnosticSuboperation.weatherBackgroundRun).single.outcome,DiagnosticOutcome.failed);
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });
  test('weather finally after pending sync stays in old session and cannot change sync result',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final sync=Completer<String>();var weather=0;
    final run=syncRefreshRun(ios:true,diagnostics:()=>current,sync:()=>sync.future,weather:()async{weather++;});
    a.stop(drainBudget:Duration.zero);current=b;sync.complete('PRIVATE_RESULT');
    expect(await run,'PRIVATE_RESULT');expect(weather,1);
    expect(b.snapshot().records.where((e)=>e.kind==DiagnosticRecordKind.spanStart),isEmpty);
  });
  test('config and shared-file malformed fallback stays unchanged without contents in export',()async{
    final r=componentRecording();expect(readSyncConfig(dir.path,diagnostics:()=>r),isNull);
    final config=syncConfigFile(dir.path);config.parent.createSync(recursive:true);config.writeAsStringSync('PRIVATE_NOT_JSON');
    expect(readSyncConfig(dir.path,diagnostics:()=>r),isNull);
    Directory('${dir.path}/sync').createSync();File('${dir.path}/sync/sync.json').writeAsStringSync('PRIVATE_NOT_JSON');
    expect(readSyncFiles(dir.path,diagnostics:()=>r),(linked:true,readable:true));
    expect(ends(r,DiagnosticSuboperation.syncBackgroundConfigRead).last.reason,DiagnosticReason.decode);
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });
  test('processing job freezes before support path and its finally reschedule',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;
    final old=backgroundScheduler;final ready=backgroundReady;final scheduler=FakeScheduler();backgroundScheduler=scheduler;
    addTearDown((){backgroundScheduler=old;backgroundReady=ready;});
    const channel=MethodChannel('plugins.flutter.io/path_provider');final gate=Completer<String>();
    final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel,(_)=>gate.future);addTearDown(()=>messenger.setMockMethodCallHandler(channel,null));
    final run=backgroundJobs(diagnostics:()=>current)[kSyncProcessingTask]!(null);
    a.stop(drainBudget:Duration.zero);current=b;gate.complete(dir.path);
    expect(await run,'skipped: sharing is not set up');
    expect(scheduler.calls.single.$1,'processing');
    expect(b.snapshot().records.where((e)=>e.kind==DiagnosticRecordKind.spanStart),isEmpty);
  });
  test('open error and policy error remain separate before the original fallback',()async{
    configured();
    final r=componentRecording();var opens=0;
    final unopened=await job(_Core(),diagnostics:()=>r,opener:(_)async{opens++;throw StateError('PRIVATE_OPEN');});
    expect(unopened,'skipped: the engine could not be opened');expect(opens,1);
    expect(ends(r,DiagnosticSuboperation.syncBackgroundOpen).single.outcome,DiagnosticOutcome.failed);
    expect(ends(r,DiagnosticSuboperation.syncBackgroundClose).single.outcome,DiagnosticOutcome.skipped);
    final policy=componentRecording();final core=_Core()..policyError=StateError('PRIVATE_POLICY');
    expect(await job(core,diagnostics:()=>policy),'skipped: the engine could not be opened');
    expect(core.calls,['set_policy']);expect(core.closes,1);
    expect(ends(policy,DiagnosticSuboperation.syncBackgroundOpen).single.outcome,DiagnosticOutcome.succeeded);
    expect(ends(policy,DiagnosticSuboperation.syncBackgroundAdmission).last.outcome,DiagnosticOutcome.failed);
    expect(componentExport(r)+componentExport(policy),isNot(contains('PRIVATE')));
  });
  test('round status error keeps original caller error and still closes and releases',()async{
    configured();final r=componentRecording();final error=StateError('PRIVATE_STATUS');final core=_Core()..statusError=error;
    await expectLater(job(core,diagnostics:()=>r),throwsA(same(error)));
    expect(core.calls,['set_policy','status']);expect(core.closes,1);
    expect(ends(r,DiagnosticSuboperation.syncBackgroundRound).single.outcome,DiagnosticOutcome.failed);
    expect(ends(r,DiagnosticSuboperation.syncBackgroundRun).single.outcome,DiagnosticOutcome.failed);
    expect(BackgroundLock(Directory(syncBackgroundDir(dir.path))).runs(kSyncWork),isFalse);
  });
  test('regular opening completion after restart runs original policy round and close only',()async{
    configured();final a=componentRecording(),b=componentRecording(generation:2);var current=a;
    final opening=Completer<SyncCoreLike>();final core=_Core();
    final run=job(core,diagnostics:()=>current,opener:(_)=>opening.future);await pumpEventQueue();
    a.stop(drainBudget:Duration.zero);current=b;opening.complete(core);
    expect(await run,contains('synced with'));expect(core.calls,['set_policy','status','status']);expect(core.closes,1);
    expect(b.snapshot().records.where((e)=>e.kind==DiagnosticRecordKind.spanStart),isEmpty);
  });
  test('config write success and filesystem failure preserve swallowed failure contract',()async{
    final r=componentRecording();await writeSyncConfig(dir.path,{'PRIVATE_CONFIG':'PRIVATE_VALUE'},diagnostics:()=>r);
    expect(readSyncConfig(dir.path),{'PRIVATE_CONFIG':'PRIVATE_VALUE'});
    final file=File('${dir.path}/PRIVATE_BLOCKING_FILE')..writeAsStringSync('PRIVATE');
    await writeSyncConfig(file.path,{'PRIVATE_CONFIG':true},diagnostics:()=>r);
    expect(ends(r,DiagnosticSuboperation.syncBackgroundConfigWrite).map((e)=>e.outcome),
      [DiagnosticOutcome.succeeded,DiagnosticOutcome.failed]);
    expect(ends(r,DiagnosticSuboperation.syncBackgroundConfigWrite).last.reason,DiagnosticReason.io);
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });
  test('scheduler records admission and swallowed failure without claiming OS execution',()async{
    final r=componentRecording();final old=backgroundScheduler;final ready=backgroundReady;
    addTearDown((){backgroundScheduler=old;backgroundReady=ready;});backgroundReady=Future.value();
    final ok=FakeScheduler();backgroundScheduler=ok;
    await scheduleBackgroundSync(enabled:true,mobileData:false,android:true,ios:true,diagnostics:()=>r);
    expect(ok.calls.map((e)=>e.$1),['periodic','periodic','processing']);
    final failed=_Scheduler();backgroundScheduler=failed;
    await scheduleBackgroundSync(enabled:false,mobileData:false,android:true,ios:false,diagnostics:()=>r);
    expect(failed.calls.map((e)=>e.$1),['cancel']);
    expect(ends(r,DiagnosticSuboperation.syncBackgroundSchedule).map((e)=>e.outcome),
      [DiagnosticOutcome.completedUnknown,DiagnosticOutcome.failed]);
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });
  test('scheduler readiness await stays frozen while original admission still occurs',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;
    final old=backgroundScheduler;final ready=backgroundReady;final scheduler=FakeScheduler();backgroundScheduler=scheduler;
    addTearDown((){backgroundScheduler=old;backgroundReady=ready;});final gate=Completer<void>();backgroundReady=gate.future;
    final run=scheduleBackgroundSync(enabled:true,mobileData:false,android:true,ios:false,diagnostics:()=>current);
    a.stop(drainBudget:Duration.zero);current=b;gate.complete();await run;
    expect(scheduler.calls.single.$1,'periodic');
    expect(b.snapshot().records.where((e)=>e.kind==DiagnosticRecordKind.spanStart),isEmpty);
  });

  const typedCases=<String,DiagnosticReason>{
    'no_space':DiagnosticReason.coreNoSpace,'io':DiagnosticReason.coreIo,'busy':DiagnosticReason.coreBusy,
    'cancelled':DiagnosticReason.coreCancelled,'PRIVATE_UNKNOWN_CODE':DiagnosticReason.unknown,
  };
  for(final entry in typedCases.entries){
    final expected=entry.key=='cancelled'?DiagnosticOutcome.cancelled:DiagnosticOutcome.failed;
    test('typed job ${entry.key} retained before bool-true fallback',()async{
      final r=componentRecording();final error=CacheSearchException(entry.key,'PRIVATE_MESSAGE /PRIVATE_PATH');
      final tasks=BackgroundTasks(diagnostics:()=>r,battery:()async=>null,jobs:{kSyncTask:(_)async=>throw error});
      expect(await tasks.run(kSyncTask,null),isTrue);expect(tasks.lastLine,contains('outcome failed: ${error.message}'));
      final end=ends(r,DiagnosticSuboperation.backgroundTaskRun).single;
      expect((end.outcome,end.reason),(expected,entry.value));
      final child=ends(r,DiagnosticSuboperation.syncBackgroundRun).single;
      expect((child.outcome,child.reason),(expected,entry.value));
      expect(componentExport(r),isNot(contains('PRIVATE')));
    });
    for(final stage in ['open','policy','status']){
      test('typed sync $stage ${entry.key} preserves source error and cleanup',()async{
        configured();final r=componentRecording();final error=CacheSearchException(entry.key,'PRIVATE_MESSAGE /PRIVATE_PATH');
        final core=_Core();if(stage=='policy')core.policyError=error;if(stage=='status')core.statusError=error;
        final future=job(core,diagnostics:()=>r,opener:stage=='open'?(_)async=>throw error:null);
        final retryOpen = stage == 'open' && entry.key == 'busy';
        if(stage=='status'){
          await expectLater(future,throwsA(same(error)));expect(core.calls,['set_policy','status']);
        }else if(retryOpen){
          await expectLater(future,throwsA(isA<BackgroundRetry>()));
          expect(core.calls,isEmpty);
        }else{
          expect(await future,'skipped: the engine could not be opened');
          expect(core.calls,stage=='open'?<String>[]:['set_policy']);
        }
        final op=stage=='open'?DiagnosticSuboperation.syncBackgroundOpen:
          stage=='policy'?DiagnosticSuboperation.syncBackgroundAdmission:DiagnosticSuboperation.syncBackgroundRound;
        final end=ends(r,op).last;expect((end.outcome,end.reason),(retryOpen?DiagnosticOutcome.held:expected,entry.value));
        final run=ends(r,DiagnosticSuboperation.syncBackgroundRun).single;
        expect((run.outcome,run.reason),(retryOpen?DiagnosticOutcome.held:expected,entry.value));
        expect(core.closes,stage=='open'?0:1);
        expect(BackgroundLock(Directory(syncBackgroundDir(dir.path))).runs(kSyncWork),isFalse);
        expect(componentExport(r),isNot(contains('PRIVATE')));
      });
    }
  }

}
