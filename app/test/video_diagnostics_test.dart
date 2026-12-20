import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:cache/settings/app_settings.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/video/token_store.dart';
import 'package:cache/video/video_state.dart';
import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../packages/cache_search/test/component_recording_fixture.dart';
import 'video_fake.dart';

const _option=VideoOption(key:'PRIVATE_CHOICE',label:'PRIVATE_LABEL',isAudio:false);
VideoDetails _details([String uuid='PRIVATE_ID'])=>VideoDetails.fromJson({'instance':'PRIVATE_HOST','uuid':uuid,'title':'PRIVATE_TITLE','channel':{},'options':[]});
class _Store extends MemoryTokenStore {
  final calls=<String>[];Object? readError,writeError,deleteError;Completer<void>? readGate,writeGate;
  @override
  Future<String?> read(String key)async{calls.add('read');await readGate?.future;if(readError case final e?)throw e;return super.read(key);}
  @override
  Future<void> write(String key,String value)async{calls.add('write');await writeGate?.future;if(writeError case final e?)throw e;return super.write(key,value);}
  @override
  Future<void> delete(String key)async{calls.add('delete');if(deleteError case final e?)throw e;return super.delete(key);}
}
class _Job implements VideoJob {
  JobState state=JobState.running;String? code;Object? progressError,cancelError,freeError;
  int polls=0,frees=0,cancels=0;Completer<void>? progressGate,cancelGate;
  @override
  Future<JobProgress> progress()async{polls++;await progressGate?.future;if(progressError case final e?)throw e;
    return JobProgress(state:state,done:7,total:10,errorCode:code,errorMessage:'PRIVATE_MESSAGE');}
  @override
  Future<void> cancel()async{cancels++;await cancelGate?.future;if(cancelError case final e?)throw e;state=JobState.cancelled;}
  @override
  Future<void> free()async{frees++;if(freeError case final e?)throw e;}
}
class _Core implements VideoCore {
  final calls=<String>[];final jobsMade=<_Job>[];bool missingCaptions=false;Object? failure;String? failAt;Completer<void>? startGate,refreshGate;
  void step(String op){calls.add(op);if(op==failAt)throw failure!;}
  @override
  Future<VideoJob> startDownload(String instance,String video,{String choice='lowest',String? token,String? title,String? label})async{
    step('start');await startGate?.future;final job=_Job();jobsMade.add(job);return job;
  }
  @override
  Future<List<VideoInstance>> instances()async{step('instances');return [];}
  @override
  Future<List<DownloadedVideo>> downloads()async{step('downloads');return [];}
  @override
  Future<VideoTokens> login(String instance,String username,String password,{String? otp})async{step('login');return const VideoTokens(accessToken:'PRIVATE_A1',refreshToken:'PRIVATE_R1');}
  @override
  Future<VideoTokens> loginExternal(String instance,String username,String token)async{step('external');return const VideoTokens(accessToken:'PRIVATE_A1',refreshToken:'PRIVATE_R1');}
  @override
  Future<VideoTokens> refresh(String instance,String token)async{step('refresh');await refreshGate?.future;return const VideoTokens(accessToken:'PRIVATE_A2',refreshToken:'PRIVATE_R2');}
  @override
  Future<VideoAuthMethods> authMethods(String instance)async{step('auth');return const VideoAuthMethods(password:true,external:[],returnPrefix:'');}
  @override
  Future<void> delete(String instance,String video)async{step('delete');}
  @override
  Future<VideoTarget> resolve(String video,{String? instance,double? offsetS,String? token})async{step('resolve');return VideoTarget.fromJson({'kind':'stream','url':'https://example.org/PRIVATE_URL','title':'PRIVATE_TITLE','uuid':'PRIVATE_ID','offset_s':offsetS??0});}
  @override
  Future<DownloadedVideo> fetchMissingCaptions(String instance,String video,{String? token})async{
    step('captions');return DownloadedVideo.fromJson(savedManifest(uuid:'PRIVATE_ID',title:'PRIVATE_TITLE',
      missing:missingCaptions?[{'language':'xx','label':'PRIVATE_CAPTION'}]:[]));
  }
  @override
  dynamic noSuchMethod(Invocation invocation)=>throw UnimplementedError('unexpected fake operation');
}
class _State extends VideoState {
  _State(this.fake,{super.tokens,super.diagnostics,super.policy});final _Core fake;
  @override VideoCore get core=>fake;
}
class _RepairRefreshFailure extends VideoState {
  _RepairRefreshFailure({required super.dirOverride,required super.diagnostics}) : super(nativeFactory: _repairDoneNative);
  int refreshes=0;final tailEntered=Completer<void>();Completer<void>? tailGate;
  @override
  Future<void> refresh({DiagnosticRecorderGetter? diagnostics, bool requireReadable = false}) async {
    if(refreshes++>0) {
      tailEntered.complete();await tailGate?.future;
      throw const CacheSearchException('io','PRIVATE_AFTER_REPAIR');
    }
    await super.refresh(diagnostics:diagnostics, requireReadable:requireReadable);
  }
}
class _RepairDoneNative extends VideoFakeNative {
  @override
  String? video(int handle,String op,String requestJson) {
    if(op=='downloads')return jsonEncode({'downloads':[{...savedManifest(uuid:'PRIVATE_REPAIR',title:'PRIVATE_TITLE'),'source':'hls'}]});
    return super.video(handle,op,requestJson);
  }
  @override String? jobProgress(int job)=>'{"state":"done"}';
}
CsNative _repairDoneNative()=>_RepairDoneNative();
class _Mobile implements ConnectionProbe {
  int calls=0;
  @override Future<ConnectionKind> current()async{calls++;return ConnectionKind.mobile;}
  @override Stream<ConnectionKind> get changes=>const Stream.empty();
}
class _OpenFailure extends VideoFakeNative {
  @override int open(String configJson)=>throw const CacheSearchException('busy','PRIVATE_OPEN');
}
class _RepairFailure extends VideoFakeNative {
  @override
  String? video(int handle,String op,String requestJson) {
    if(op=='downloads')return jsonEncode({'downloads':[{...savedManifest(uuid:'PRIVATE_REPAIR',title:'PRIVATE_TITLE'),'source':'hls'}]});
    return super.video(handle,op,requestJson);
  }
  @override
  String? jobProgress(int job)=>'{"state":"failed","error":{"code":"io","message":"PRIVATE_REPAIR_ERROR"}}';
}
CsNative _repairFailure()=>_RepairFailure();
CsNative _openFailure()=>_OpenFailure();
List<DiagnosticRecord> _ends(DiagnosticRecorder r,DiagnosticSuboperation op)=>componentEnds(r).where((e)=>e.suboperation==op).toList();
void _private(DiagnosticRecorder r){final text=componentExport(r);for(final seed in ['PRIVATE','https://example.org','video.mp4','tube.example.org']){expect(text,isNot(contains(seed)));}}
void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  _State state(_Core c,_Store s,{DiagnosticRecorderGetter? diagnostics,DataPolicy? policy}){
    final v=_State(c,tokens:s,diagnostics:diagnostics,policy:policy);addTearDown(v.dispose);return v;
  }
  test('off/enabled/faulting getter keep token writes/retry/result/notifications identical',()async{
    final r=componentRecording();final outputs=<Object>[];
    for(final getter in <DiagnosticRecorderGetter?>[null,()=>r,()=>throw StateError('PRIVATE_OBSERVER')]){
      final c=_Core(),s=_Store();final v=state(c,s,diagnostics:getter);var notifications=0;v.addListener(()=>notifications++);
      await v.login('PRIVATE_HOST','PRIVATE_USER','PRIVATE_PASSWORD');var attempts=0;final tokens=<String?>[];
      final result=await v.withToken('PRIVATE_HOST',(t)async{tokens.add(t);if(attempts++==0)throw const CacheSearchException('auth_failed','PRIVATE_EXPIRED');return 42;});
      await v.logout('PRIVATE_HOST');outputs.add([c.calls,s.calls,tokens,result,notifications,s.values]);
    }
    expect(outputs[1],outputs[0]);expect(outputs[2],outputs[0]);
    expect(_ends(r,DiagnosticSuboperation.videoTokenRefresh).single.outcome,DiagnosticOutcome.completedUnknown);_private(r);
  });
  test('second typed request failure logs out and preserves exact error identity and one retry',()async{
    final r=componentRecording();final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>r);await v.login('PRIVATE_HOST','u','p');
    const error=CacheSearchException('auth_failed','PRIVATE_FINAL');var calls=0;
    await expectLater(v.withToken('PRIVATE_HOST',(t)async{calls++;throw error;}),throwsA(same(error)));
    expect(calls,2);expect(c.calls.where((x)=>x=='refresh'),hasLength(1));expect(s.calls.where((x)=>x=='delete'),hasLength(3));expect(s.values,isEmpty);_private(r);
  });
  test('non-auth typed failure keeps original refresh read and no refresh retry',()async{
    final r=componentRecording();final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>r);
    const error=CacheSearchException('io','PRIVATE_IO');await expectLater(v.withToken('x',(_)async=>throw error),throwsA(same(error)));
    expect(s.calls,['read','read']);expect(c.calls,isEmpty);expect(_ends(r,DiagnosticSuboperation.videoTokenRead).last.reason,DiagnosticReason.coreIo);_private(r);
  });
  for(final code in ['no_space','io','busy','cancelled','unreviewed']){
    test('typed $code before auth/refresh fallback, no seeded message export',()async{
      final r=componentRecording();final c=_Core()..failAt='auth'..failure=CacheSearchException(code,'PRIVATE_ERROR');final s=_Store();final v=state(c,s,diagnostics:()=>r);
      expect((await v.authMethods('PRIVATE_HOST')).password,isTrue);
      expect(_ends(r,DiagnosticSuboperation.videoAuthMethods).single.reason,diagnosticCoreFailureReason(code));
      c.failAt='instances';await v.refresh();expect(_ends(r,DiagnosticSuboperation.videoRefresh).single.reason,diagnosticCoreFailureReason(code));
      expect(c.calls,['auth','instances']);_private(r);
    });
  }
  test('mobile hold records held before row fallback; anyway makes same one native start',()async{
    final r=componentRecording();final settings=AppSettings(),probe=_Mobile();addTearDown(settings.dispose);
    final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>r,policy:DataPolicy(settings:settings,probe:probe));
    final task=await v.download(_details(),_option);expect(task.blockedByMobile,isTrue);expect(task.phase,DownloadPhase.failed);expect(c.calls,isEmpty);
    expect(_ends(r,DiagnosticSuboperation.videoDownloadStart).single.outcome,DiagnosticOutcome.held);
    await v.retry(task,anyway:true);expect(probe.calls,1);expect(c.calls,['start']);expect(task.isActive,isTrue);_private(r);
  });
  test('1000 running polls emit no repeated records; terminal report is not verification/publication',()async{
    final r=componentRecording();final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>r);final task=await v.download(_details(),_option);
    final baseline=r.snapshot().records;for(var n=0;n<1000;n++){await v.pollOnce();}
    expect(c.jobsMade.single.polls,1000);expect(r.snapshot().records,baseline);expect(task.done,7);expect(task.total,10);
    c.jobsMade.single.state=JobState.done;await v.pollOnce();expect(task.phase,DownloadPhase.done);expect(task.job,isNull);expect(c.jobsMade.single.frees,1);
    final end=_ends(r,DiagnosticSuboperation.videoDownloadStart).single;expect(end.outcome,DiagnosticOutcome.succeeded);
    expect(end.flags.containsKey(DiagnosticFlag.verified),isFalse);expect(end.flags.containsKey(DiagnosticFlag.published),isFalse);expect(c.calls,['start','instances','downloads']);_private(r);
  });
  test('mixed A/B task terminals retain source; one independent B refresh has unknown parent',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>current);
    final first=await v.download(_details('PRIVATE_A'),_option);current=b;final second=await v.download(_details('PRIVATE_B'),_option);
    for(final job in c.jobsMade){job.state=JobState.done;}await v.pollOnce();
    expect([first.phase,second.phase],[DownloadPhase.done,DownloadPhase.done]);expect(c.calls,['start','start','instances','downloads']);
    expect(_ends(a,DiagnosticSuboperation.videoDownloadStart),hasLength(1));expect(_ends(b,DiagnosticSuboperation.videoDownloadStart),hasLength(1));
    expect(_ends(a,DiagnosticSuboperation.videoRefresh),isEmpty);expect(_ends(b,DiagnosticSuboperation.videoRefresh).single.parent,isNull);_private(a);_private(b);
  });
  test('old stopped A finishes during independent B poll: B only owns refresh, not old terminal',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>current);
    await v.download(_details(),_option);await a.stop(drainBudget:Duration.zero);current=b;c.jobsMade.single.state=JobState.done;await v.pollOnce();
    expect(_ends(b,DiagnosticSuboperation.videoDownloadStart),isEmpty);expect(_ends(b,DiagnosticSuboperation.videoRefresh).single.parent,isNull);expect(c.calls,['start','instances','downloads']);_private(b);
  });
  test('pending A poll and explicit null poll do not put their late refresh into B',()async{
    for(final initiallyOff in [false,true]){
      final a=componentRecording(),b=componentRecording(generation:2);DiagnosticRecorder? current=initiallyOff?null:a;
      final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>current);await v.download(_details(),_option);
      final gate=Completer<void>();c.jobsMade.single..state=JobState.done..progressGate=gate;
      final pending=v.pollOnce();await a.stop(drainBudget:Duration.zero);current=b;final baseline=b.snapshot().records;gate.complete();await pending;
      expect(b.snapshot().records,baseline);expect(c.calls,['start','instances','downloads']);
    }
  });
  test('capacity one and repeated recording replacement do not adopt old tasks or grow diagnostic tracking',()async{
    final a=componentRecording(maxInFlight:1),b=componentRecording(generation:2,maxInFlight:1);var current=a;
    final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>current);
    for(var n=0;n<100;n++){await v.download(_details('PRIVATE_$n'),_option);}
    expect(a.snapshot().manifest.inFlight,hasLength(1));final baseline=a.snapshot().records;
    await v.pollOnce();expect(a.snapshot().records,baseline);await a.stop(drainBudget:Duration.zero);current=b;
    for(var n=0;n<100;n++){await v.pollOnce();}expect(b.snapshot().manifest.inFlight,isEmpty);
    await v.download(_details('PRIVATE_NEW'),_option);expect(b.snapshot().manifest.inFlight,hasLength(1));
    for(final job in c.jobsMade){job.state=JobState.cancelled;}await v.pollOnce();expect(b.snapshot().manifest.inFlight,isEmpty);
    expect(_ends(b,DiagnosticSuboperation.videoDownloadStart),hasLength(1));expect(c.jobsMade.every((j)=>j.frees==1),isTrue);_private(b);
  });
  test('cancel/pause preserve requested admission, finally row and source across restart',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>current);
    final task=await v.download(_details(),_option);final gate=Completer<void>();c.jobsMade.single.cancelGate=gate;
    final pending=v.pause(task);expect(task.pausing,isTrue);await a.stop(drainBudget:Duration.zero);current=b;final baseline=b.snapshot().records;
    gate.complete();await pending;expect(task.pausing,isFalse);expect(task.phase,DownloadPhase.cancelled);expect(c.jobsMade.single.cancels,1);expect(b.snapshot().records,baseline);
  });
  test('native failed and cancellation terminals retain stable codes and do not add refresh',()async{
    final r=componentRecording();final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>r);
    final task=await v.download(_details(),_option);c.jobsMade.single..state=JobState.failed..code='no_space';await v.pollOnce();
    expect(task.phase,DownloadPhase.failed);expect(task.error,contains('free space'));expect(c.calls,['start']);
    expect(_ends(r,DiagnosticSuboperation.videoDownloadStart).single.reason,DiagnosticReason.coreNoSpace);
    await v.retry(task);c.jobsMade.last.state=JobState.cancelled;await v.pollOnce();expect(_ends(r,DiagnosticSuboperation.videoDownloadStart).last.outcome,DiagnosticOutcome.cancelled);_private(r);
  });
  test('pending initial token read freezes null/A through refreshed storage and logout descendants',()async{
    for(final initiallyOff in [false,true]){
      final a=componentRecording(),b=componentRecording(generation:2);DiagnosticRecorder? current=initiallyOff?null:a;
      final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>current);await v.login('PRIVATE_HOST','u','p');
      final gate=Completer<void>();s.readGate=gate;var n=0;final pending=v.withToken('PRIVATE_HOST',(_)async{if(n++==0)throw const CacheSearchException('auth_failed','PRIVATE');return 7;});
      await a.stop(drainBudget:Duration.zero);current=b;final baseline=b.snapshot().records;gate.complete();expect(await pending,7);
      expect(b.snapshot().records,baseline);expect(c.calls,['login','refresh']);
    }
  });
  test('propagated storage and resolve failures retain identity; swallowed delete is observed',()async{
    final r=componentRecording();final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>r);const error=CacheSearchException('io','PRIVATE_PATH');
    s.writeError=error;await expectLater(v.login('PRIVATE_HOST','u','p'),throwsA(same(error)));expect(_ends(r,DiagnosticSuboperation.videoTokenWrite).last.reason,DiagnosticReason.coreIo);
    s.writeError=null;c..failAt='resolve'..failure=error;await expectLater(v.resolve('PRIVATE_ID'),throwsA(same(error)));expect(_ends(r,DiagnosticSuboperation.videoResolve).single.reason,DiagnosticReason.coreIo);
    c.failAt='delete';final t=DownloadTask(instance:'PRIVATE_HOST',uuid:'PRIVATE_ID',title:'PRIVATE_TITLE',choice:'x',label:'x')..phase=DownloadPhase.failed;v.tasks.add(t);await v.remove(t);
    expect(v.tasks,isEmpty);expect(_ends(r,DiagnosticSuboperation.videoDownloadRemove).single.reason,DiagnosticReason.coreIo);_private(r);
  });
  test('late download admission keeps original A or explicit null after replacement',()async{
    for(final initiallyOff in [false,true]){
      final a=componentRecording(),b=componentRecording(generation:2);DiagnosticRecorder? current=initiallyOff?null:a;
      final c=_Core(),s=_Store();final gate=Completer<void>();c.startGate=gate;final v=state(c,s,diagnostics:()=>current);
      final pending=v.download(_details(),_option);await Future<void>.delayed(Duration.zero);expect(c.calls,['start']);
      await a.stop(drainBudget:Duration.zero);current=b;final baseline=b.snapshot().records;gate.complete();final task=await pending;
      expect(task.isActive,isTrue);expect(c.jobsMade,hasLength(1));expect(b.snapshot().records,baseline);
      c.jobsMade.single.state=JobState.cancelled;await v.pollOnce(diagnostics:()=>null);expect(b.snapshot().records,baseline);
    }
  });
  test('progress exception preserves failed row and retained job without inventing free',()async{
    final r=componentRecording();final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>r);final task=await v.download(_details(),_option);
    const error=CacheSearchException('io','PRIVATE_PROGRESS');c.jobsMade.single.progressError=error;await v.pollOnce();
    expect(task.phase,DownloadPhase.failed);expect(task.job,same(c.jobsMade.single));expect(c.jobsMade.single.frees,0);
    expect(_ends(r,DiagnosticSuboperation.videoDownloadStart).single.reason,DiagnosticReason.coreIo);_private(r);
  });
  test('pause cancellation error retains identity, original finally and no followup poll',()async{
    final r=componentRecording();final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>r);final task=await v.download(_details(),_option);
    const error=CacheSearchException('busy','PRIVATE_CANCEL');c.jobsMade.single.cancelError=error;
    await expectLater(v.pause(task),throwsA(same(error)));expect(task.pausing,isFalse);expect(task.isActive,isTrue);expect(c.jobsMade.single.polls,0);
    expect(_ends(r,DiagnosticSuboperation.videoDownloadPause).single.reason,DiagnosticReason.coreBusy);_private(r);
  });
  test('token read exception identity propagates and resolve success only means returned target',()async{
    final r=componentRecording();final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>r);const error=CacheSearchException('cancelled','PRIVATE_READ');
    s.readError=error;await expectLater(v.withToken('PRIVATE_HOST',(_)async=>42),throwsA(same(error)));expect(c.calls,isEmpty);
    expect(_ends(r,DiagnosticSuboperation.videoTokenRead).every((e)=>e.outcome==DiagnosticOutcome.cancelled),isTrue);
    s.readError=null;final target=await v.resolve('PRIVATE_ID',instance:'PRIVATE_HOST');expect(target.location,'https://example.org/PRIVATE_URL');
    final end=_ends(r,DiagnosticSuboperation.videoResolve).single;expect(end.outcome,DiagnosticOutcome.completedUnknown);expect(end.flags,isEmpty);_private(r);
  });
  test('caption full/partial/error boundaries preserve message and finally cleanup',()async{
    final r=componentRecording();final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>r);
    final saved=DownloadedVideo.fromJson(savedManifest(uuid:'PRIVATE_ID',title:'PRIVATE_TITLE'));
    expect(await v.fetchMissingCaptions(saved),isNull);expect(v.fetchingCaptions,isEmpty);
    expect(_ends(r,DiagnosticSuboperation.videoCaptionsFetch).last.outcome,DiagnosticOutcome.succeeded);
    c.missingCaptions=true;expect(await v.fetchMissingCaptions(saved),contains('PRIVATE_CAPTION'));expect(v.fetchingCaptions,isEmpty);
    expect(_ends(r,DiagnosticSuboperation.videoCaptionsFetch).last.outcome,DiagnosticOutcome.completedUnknown);
    c..failAt='captions'..failure=const CacheSearchException('io','PRIVATE_CAPTION_ERROR');
    expect(await v.fetchMissingCaptions(saved),'PRIVATE_CAPTION_ERROR');expect(v.fetchingCaptions,isEmpty);
    expect(_ends(r,DiagnosticSuboperation.videoCaptionsFetch).last.reason,DiagnosticReason.coreIo);
    expect(c.calls,['captions','instances','downloads','captions','instances','downloads','captions']);_private(r);
  });
  test('late real worker open and inherited refresh do not enter successor recording',()async{
    final dir=Directory.systemTemp.createTempSync('video-diag-late-open-');addTearDown(()=>dir.deleteSync(recursive:true));
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final gate=Completer<Directory?>();
    final v=VideoState(dirOverride:dir,nativeFactory:fakeVideoNative,indexesDir:()=>gate.future,diagnostics:()=>current);addTearDown(v.dispose);
    final pending=v.init();await Future<void>.delayed(Duration.zero);await a.stop(drainBudget:Duration.zero);current=b;
    final baseline=b.snapshot().records;gate.complete(null);await pending;expect(v.ready,isTrue);expect(b.snapshot().records,baseline);
  });
  test('repair native failed terminal is failure even though original refresh still runs',()async{
    final dir=Directory.systemTemp.createTempSync('video-diag-repair-');addTearDown(()=>dir.deleteSync(recursive:true));
    final r=componentRecording();final v=VideoState(dirOverride:dir,nativeFactory:_repairFailure,diagnostics:()=>r)..repairAfter=Duration.zero;addTearDown(v.dispose);
    await v.init();for(var n=0;n<100&&_ends(r,DiagnosticSuboperation.videoRepair).isEmpty;n++){await Future<void>.delayed(const Duration(milliseconds:10));}
    final end=_ends(r,DiagnosticSuboperation.videoRepair).single;expect(end.outcome,DiagnosticOutcome.failed);expect(end.reason,DiagnosticReason.coreIo);
    expect(v.ready,isTrue);expect(v.saved.single.remuxed,isFalse);_private(r);
  });
  test('done then free throws keeps native success and separate invocation failure with original failed row',()async{
    final r=componentRecording();final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>r);final task=await v.download(_details(),_option);
    const error=CacheSearchException('io','PRIVATE_FREE');c.jobsMade.single..state=JobState.done..freeError=error;
    await v.pollOnce();expect(task.phase,DownloadPhase.failed);expect(task.error,'PRIVATE_FREE');expect(task.job,same(c.jobsMade.single));
    expect(c.jobsMade.single.frees,1);expect(c.calls,['start','instances','downloads']);
    expect(_ends(r,DiagnosticSuboperation.videoDownloadStart).single.outcome,DiagnosticOutcome.succeeded);
    final failure=_ends(r,DiagnosticSuboperation.videoDownloadTerminal).single;expect(failure.outcome,DiagnosticOutcome.failed);expect(failure.reason,DiagnosticReason.coreIo);expect(failure.parent,isNull);_private(r);
  });
  test('post-terminal cleanup failure belongs to captured poll source including null across replacement',()async{
    for(final initiallyOff in [false,true]){
      final a=componentRecording(),b=componentRecording(generation:2);DiagnosticRecorder? current=initiallyOff?null:a;
      final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>current);final task=await v.download(_details(),_option);
      final gate=Completer<void>();c.jobsMade.single..state=JobState.done..progressGate=gate..freeError=const CacheSearchException('io','PRIVATE_FREE');
      final pending=v.pollOnce();await a.stop(drainBudget:Duration.zero);current=b;final baseline=b.snapshot().records;gate.complete();await pending;
      expect(task.phase,DownloadPhase.failed);expect(c.jobsMade.single.frees,1);expect(c.calls,['start','instances','downloads']);expect(b.snapshot().records,baseline);
    }
  });
  test('old stopped task cleanup observed by independent B poll is separate with no task parent',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final c=_Core(),s=_Store();final v=state(c,s,diagnostics:()=>current);
    await v.download(_details(),_option);await a.stop(drainBudget:Duration.zero);current=b;c.jobsMade.single..state=JobState.done..freeError=const CacheSearchException('io','PRIVATE_FREE');
    await v.pollOnce();expect(_ends(b,DiagnosticSuboperation.videoDownloadStart),isEmpty);
    final failure=_ends(b,DiagnosticSuboperation.videoDownloadTerminal).single;expect(failure.reason,DiagnosticReason.coreIo);expect(failure.parent,isNull);_private(b);
  });
  test('repair native done plus later caught error exports both facts without changing original refresh call',()async{
    final dir=Directory.systemTemp.createTempSync('video-diag-repair-post-');addTearDown(()=>dir.deleteSync(recursive:true));
    final r=componentRecording();final v=_RepairRefreshFailure(dirOverride:dir,diagnostics:()=>r)..repairAfter=Duration.zero;addTearDown(v.dispose);
    await v.init();for(var n=0;n<100&&_ends(r,DiagnosticSuboperation.videoRepair).length<2;n++){await Future<void>.delayed(const Duration(milliseconds:10));}
    final ends=_ends(r,DiagnosticSuboperation.videoRepair);expect(ends.map((e)=>e.outcome),[DiagnosticOutcome.succeeded,DiagnosticOutcome.failed]);
    expect(ends.last.reason,DiagnosticReason.coreIo);expect(ends.last.parent,isNull);expect(v.refreshes,2);expect(v.ready,isTrue);_private(r);
  });
  test('post-terminal repair catch keeps A/null source through delayed virtual refresh failure',()async{
    for(final initiallyOff in [false,true]){
      final dir=Directory.systemTemp.createTempSync('video-diag-repair-frozen-');addTearDown(()=>dir.deleteSync(recursive:true));
      final a=componentRecording(),b=componentRecording(generation:2);DiagnosticRecorder? current=initiallyOff?null:a;
      final gate=Completer<void>();final v=_RepairRefreshFailure(dirOverride:dir,diagnostics:()=>current)..repairAfter=Duration.zero..tailGate=gate;addTearDown(v.dispose);
      await v.init();await v.tailEntered.future;await a.stop(drainBudget:Duration.zero);current=b;final baseline=b.snapshot().records;
      gate.complete();await Future<void>.delayed(const Duration(milliseconds:20));expect(v.refreshes,2);expect(b.snapshot().records,baseline);
    }
  });
  test('native worker open failure is observed before unavailable fallback',()async{
    final dir=Directory.systemTemp.createTempSync('video-diag-open-');addTearDown(()=>dir.deleteSync(recursive:true));
    final r=componentRecording();final v=VideoState(dirOverride:dir,nativeFactory:_openFailure,diagnostics:()=>r);addTearDown(v.dispose);
    await v.init();expect(v.ready,isFalse);expect(v.unavailable,'PRIVATE_OPEN');expect(_ends(r,DiagnosticSuboperation.videoCoreOpen).single.reason,DiagnosticReason.coreBusy);_private(r);
  });
}
