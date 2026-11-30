import 'dart:async';

import 'package:cache/firstaid/cpr_feedback.dart';
import 'package:cache/firstaid/cpr_metronome.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show FlutterError;
import 'package:flutter_test/flutter_test.dart';

import '../../packages/cache_search/test/component_recording_fixture.dart';
import 'support/cpr_fakes.dart';

class _Failing extends FakeFeedback {
  _Failing(super.clock);
  final error = StateError('PRIVATE_PATIENT /PRIVATE_PATH');
  Completer<void>? tickGate;
  @override
  Future<void> begin() async {begins++;throw error;}
  @override
  Future<void> end() async {ends++;throw error;}
  @override
  Future<void> tick() {ticks++;return tickGate?.future??Future.error(error);}
  @override
  Future<void> buzz() async {buzzes++;throw error;}
  @override
  Future<void> breathsCue({required bool sound,required bool vibration}) async {
    cues.add((sound:sound,vibration:vibration));throw error;
  }
}
class _Synchronous extends FakeFeedback {
  _Synchronous(super.clock,{required this.at});
  String at;
  final error=StateError('PRIVATE_SYNC');
  @override
  Future<void> begin(){begins++;if(at=='begin')throw error;return Future.value();}
  @override
  Future<void> tick(){ticks++;if(at=='tick')throw error;return Future.value();}
  @override
  Future<void> end(){ends++;if(at=='end')throw error;return Future.value();}
}
class _NotifyThrowing extends CprMetronome {
  _NotifyThrowing({required super.feedback,super.diagnostics,super.now,super.timer});
  Object? notifyError;
  @override
  void notifyListeners(){if(notifyError case final error?)throw error;super.notifyListeners();}
}
class _Virtual extends ChannelCprFeedback {
  _Virtual({super.diagnostics,required this.now}) : super(available:true);
  final Duration Function() now;
  final calls=<(String,Duration)>[];
  Object? secondTickError;
  @override
  Future<void> tick(){
    calls.add(('tick',now()));
    if(calls.where((e)=>e.$1=='tick').length==2&&secondTickError!=null)throw secondTickError!;
    return super.tick();
  }
  @override
  Future<void> buzz(){calls.add(('buzz',now()));return super.buzz();}
}
List<DiagnosticRecord> cprEnds(DiagnosticRecorder r,DiagnosticSuboperation op)=>
  componentEnds(r).where((e)=>e.suboperation==op).toList();

void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(()=>messenger.setMockMethodCallHandler(kCprChannel,null));

  test('enabled/off/throwing getter have exact same fake-clock calls, times, logs and awake order',()async{
    final outputs=<Object>[];
    final r=componentRecording();
    for(final getter in <DiagnosticRecorderGetter?>[null,()=>r,()=>throw StateError('observer')]){
      final clock=FakeClock(),feedback=FakeFeedback(clock),awake=AwakeLog();final logs=<String>[];var notifications=0;
      final m=CprMetronome(feedback:feedback,diagnostics:getter,mode:CprMode.withBreaths,
        now:()=>clock.now,timer:clock.timer,keepAwake:awake.call,log:logs.add)..addListener(()=>notifications++);
      await m.start();clock.advance(const Duration(minutes:2));await m.stop();m.dispose();
      outputs.add([feedback.begins,feedback.ends,feedback.ticks,feedback.buzzes,feedback.tickTimes,feedback.cues,awake.calls,logs,notifications]);
    }
    expect(outputs[1],outputs[0]);expect(outputs[2],outputs[0]);
    expect(componentEnds(r).every((e)=>e.measures.isEmpty),isTrue);
    expect(cprEnds(r,DiagnosticSuboperation.cprSessionStart).single.outcome,DiagnosticOutcome.completedUnknown);
    expect(cprEnds(r,DiagnosticSuboperation.cprFeedbackFailure),isEmpty);
  });
  test('thousands of successful beats produce control records only',()async{
    final r=componentRecording();final clock=FakeClock(),feedback=FakeFeedback(clock);
    final m=CprMetronome(feedback:feedback,diagnostics:()=>r,now:()=>clock.now,timer:clock.timer);
    await m.start();final initial=r.snapshot().records.length;clock.advance(const Duration(minutes:20));await pumpEventQueue();
    expect(feedback.ticks,greaterThan(2000));expect(r.snapshot().records.length,initial);
    await m.stop();m.dispose();expect(componentEnds(r).length,4);
  });
  test('custom feedback failures bounded per operation and reset at next start',()async{
    final r=componentRecording();final clock=FakeClock(),feedback=_Failing(clock);
    final m=CprMetronome(feedback:feedback,diagnostics:()=>r,mode:CprMode.withBreaths,now:()=>clock.now,timer:clock.timer);
    await m.start();clock.advance(const Duration(minutes:2));await pumpEventQueue();await m.stop();await pumpEventQueue();
    expect(feedback.ticks,greaterThan(100));expect(cprEnds(r,DiagnosticSuboperation.cprFeedbackFailure),hasLength(5));
    await m.start();clock.advance(const Duration(seconds:20));await pumpEventQueue();await m.stop();await pumpEventQueue();
    expect(cprEnds(r,DiagnosticSuboperation.cprFeedbackFailure),hasLength(10));m.dispose();
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });
  for(final sameRecording in [false,true]){
    test('old metronome Future failure cannot consume new session gate same=$sameRecording',()async{
      final a=componentRecording(),b=sameRecording?a:componentRecording(generation:2);var current=a;
      final clock=FakeClock(),feedback=_Failing(clock);final old=Completer<void>();feedback.tickGate=old;
      final m=CprMetronome(feedback:feedback,diagnostics:()=>current,now:()=>clock.now,timer:clock.timer,vibration:false);
      await m.start();await m.stop();await pumpEventQueue();
      final before=cprEnds(b,DiagnosticSuboperation.cprFeedbackFailure).length;
      if(!sameRecording)a.stop(drainBudget:Duration.zero);current=b;
      final fresh=Completer<void>();feedback.tickGate=fresh;await m.start();await pumpEventQueue();
      final afterStart=cprEnds(b,DiagnosticSuboperation.cprFeedbackFailure).length;
      expect(afterStart,sameRecording?before+1:1); // new begin failure only
      old.completeError(feedback.error);await pumpEventQueue();
      expect(cprEnds(b,DiagnosticSuboperation.cprFeedbackFailure).length,afterStart);
      fresh.completeError(feedback.error);await pumpEventQueue();
      expect(cprEnds(b,DiagnosticSuboperation.cprFeedbackFailure).length,afterStart+1);
      await m.stop();m.dispose();await pumpEventQueue();
    });
  }
  for(final at in ['begin','tick']){
    test('original synchronous $at throw is not swallowed by new observation',()async{
      final r=componentRecording();final clock=FakeClock(),feedback=_Synchronous(clock,at:at);
      final m=CprMetronome(feedback:feedback,diagnostics:()=>r,now:()=>clock.now,timer:clock.timer);
      await expectLater(m.start(),throwsA(same(feedback.error)));
      expect(cprEnds(r,DiagnosticSuboperation.cprFeedbackFailure),isEmpty);
      final control=cprEnds(r,DiagnosticSuboperation.cprSessionStart).single;
      expect((control.outcome,control.reason),(DiagnosticOutcome.failed,DiagnosticReason.exception));
      expect(r.snapshot().manifest.inFlight,isEmpty);
      expect(feedback.ticks,at=='begin'?0:1);m.dispose();await pumpEventQueue();
    });
  }
  test('keepAwake original unawaited error remains observable in caller error zone',()async{
    final observed=Completer<Object>();final error=StateError('PRIVATE_AWAKE');final r=componentRecording();
    runZonedGuarded(()async{
      final clock=FakeClock(),feedback=FakeFeedback(clock);
      final m=CprMetronome(feedback:feedback,diagnostics:()=>r,now:()=>clock.now,timer:clock.timer,
        keepAwake:(on)=>on?Future.error(error):Future.value());
      await m.start();await m.stop();m.dispose();
    },(e,stack)=>observed.complete(e));
    expect(await observed.future,same(error));await pumpEventQueue();
    expect(cprEnds(r,DiagnosticSuboperation.cprSessionStart).single.outcome,DiagnosticOutcome.completedUnknown);
    expect(cprEnds(r,DiagnosticSuboperation.cprSessionStop).single.outcome,DiagnosticOutcome.completedUnknown);
    expect(r.snapshot().manifest.inFlight,isEmpty);
  });
  test('native request arguments unchanged and acknowledgements are not audible-output success',()async{
    final r=componentRecording();final calls=<MethodCall>[];
    messenger.setMockMethodCallHandler(kCprChannel,(call)async{calls.add(call);return null;});
    final f=ChannelCprFeedback(available:true,diagnostics:()=>r);
    await f.begin();await f.tick();await f.buzz();await f.end();
    expect(calls.map((c)=>c.method),['begin','tick','buzz','end']);
    expect((calls.first.arguments as Map)['wav'],cprTickWav());expect(calls[2].arguments,{'ms':40});
    expect(componentEnds(r).map((e)=>e.outcome),[DiagnosticOutcome.completedUnknown,DiagnosticOutcome.completedUnknown]);
    expect(componentEnds(r).every((e)=>e.measures.isEmpty),isTrue);
  });
  test('unavailable platform makes no native calls and records one control skip',()async{
    final r=componentRecording();var calls=0;
    messenger.setMockMethodCallHandler(kCprChannel,(_)async{calls++;return null;});
    final f=ChannelCprFeedback(available:false,diagnostics:()=>r);
    await f.begin();await f.tick();await f.buzz();await f.end();expect(calls,0);
    expect(componentEnds(r).map((e)=>e.outcome),[DiagnosticOutcome.skipped,DiagnosticOutcome.skipped]);
  });
  test('native missing and refused errors recorded before swallow, repeated failures bounded',()async{
    final r=componentRecording();final f=ChannelCprFeedback(available:true,diagnostics:()=>r);await f.begin();
    await f.tick(); // MissingPlugin
    messenger.setMockMethodCallHandler(kCprChannel,(_)async=>throw PlatformException(code:'PRIVATE_CODE',message:'PRIVATE_PATIENT'));
    for(var i=0;i<500;i++){await f.tick();await f.buzz();}
    expect(cprEnds(r,DiagnosticSuboperation.cprTickFailure),hasLength(1));expect(cprEnds(r,DiagnosticSuboperation.cprBuzzFailure),hasLength(1));
    expect(cprEnds(r,DiagnosticSuboperation.cprTickFailure).single.reason,DiagnosticReason.unsupported);
    expect(cprEnds(r,DiagnosticSuboperation.cprBuzzFailure).single.outcome,DiagnosticOutcome.failed);
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });

  for(final sameRecording in [false,true]){
    testWidgets('cue preserves virtual order and170ms while old tail cannot consume new gate same=$sameRecording',(tester)async{
      final started=tester.binding.clock.now();
      final a=componentRecording(),b=sameRecording?a:componentRecording(generation:2);var current=a;
      messenger.setMockMethodCallHandler(kCprChannel,(call)async{
        if(call.method=='tick'||call.method=='buzz')throw PlatformException(code:'PRIVATE_CODE');return null;
      });
      final f=_Virtual(diagnostics:()=>current,now:()=>tester.binding.clock.now().difference(started));
      await f.begin();final cue=f.breathsCue(sound:true,vibration:true);await tester.pump();
      expect(f.calls,[('tick',Duration.zero),('buzz',Duration.zero)]);
      final count=cprEnds(b,DiagnosticSuboperation.cprTickFailure).length;
      if(!sameRecording)a.stop(drainBudget:Duration.zero);current=b;await f.begin();
      await tester.pump(const Duration(milliseconds:169));expect(f.calls,hasLength(2));
      await tester.pump(const Duration(milliseconds:1));await cue;
      expect(f.calls,[('tick',Duration.zero),('buzz',Duration.zero),('tick',kCprCueGap),('buzz',kCprCueGap)]);
      expect(cprEnds(b,DiagnosticSuboperation.cprTickFailure).length,count);
      await f.tick();expect(cprEnds(b,DiagnosticSuboperation.cprTickFailure).length,count+1);
    });
  }
  testWidgets('cue started without session retains explicit null across later begin',(tester)async{
    final started=tester.binding.clock.now();final r=componentRecording();
    messenger.setMockMethodCallHandler(kCprChannel,(call)async{
      if(call.method=='tick')throw PlatformException(code:'PRIVATE_CODE');return null;});
    final f=_Virtual(diagnostics:()=>r,now:()=>tester.binding.clock.now().difference(started));
    final cue=f.breathsCue(sound:true,vibration:false);await tester.pump();await f.begin();
    await tester.pump(kCprCueGap);await cue;expect(cprEnds(r,DiagnosticSuboperation.cprTickFailure),isEmpty);
    await f.tick();expect(cprEnds(r,DiagnosticSuboperation.cprTickFailure),hasLength(1));
  });
  testWidgets('virtual synchronous cue error keeps identity and original error zone',(tester)async{
    final started=tester.binding.clock.now();final r=componentRecording(),error=StateError('PRIVATE_CUE');Object? caught;
    messenger.setMockMethodCallHandler(kCprChannel,(_)async=>null);
    final f=_Virtual(diagnostics:()=>r,now:()=>tester.binding.clock.now().difference(started))..secondTickError=error;
    await f.begin();
    final cue=f.breathsCue(sound:true,vibration:true).then<void>((_)=>fail('must fail'),onError:(Object e,StackTrace st){caught=e;});
    await tester.pump();await tester.pump(kCprCueGap);await cue;
    expect(caught,same(error));expect(f.calls.map((e)=>e.$1),['tick','buzz','tick']);
    expect(cprEnds(r,DiagnosticSuboperation.cprCueFailure).single.outcome,DiagnosticOutcome.failed);
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });
  test('capacity denial cannot cause perbeat diagnostic retries',()async{
    final r=componentRecording(maxInFlight:1);
    final held=r.begin(DiagnosticOperation.lifecycle);final f=ChannelCprFeedback(available:true,diagnostics:()=>r);
    messenger.setMockMethodCallHandler(kCprChannel,(call)async{
      if(call.method=='tick')throw PlatformException(code:'PRIVATE_CODE');return null;});
    await f.begin();await f.tick();final loss=r.snapshot().manifest.loss;
    for(var i=0;i<500;i++){await f.tick();}
    expect(r.snapshot().manifest.loss,loss);held.end(DiagnosticOutcome.succeeded);
    await f.tick();expect(cprEnds(r,DiagnosticSuboperation.cprTickFailure),isEmpty);
  });
  test('synchronous awake start error fails control with original stack and early exit',()async{
    final r=componentRecording();final clock=FakeClock(),feedback=FakeFeedback(clock);final awake=<bool>[];
    final error=StateError('PRIVATE_AWAKE_SYNC');final trace=StackTrace.fromString('ORIGINAL_CPR_STACK');
    final m=CprMetronome(feedback:feedback,diagnostics:()=>r,now:()=>clock.now,timer:clock.timer,
      keepAwake:(on){awake.add(on);if(on)Error.throwWithStackTrace(error,trace);return Future.value();});
    Object? caught;StackTrace? stack;try{await m.start();}catch(e,st){caught=e;stack=st;}
    expect(caught,same(error));expect(stack.toString(),contains('ORIGINAL_CPR_STACK'));
    expect(feedback.begins,0);expect(feedback.ticks,0);expect(awake,[true]);
    expect(cprEnds(r,DiagnosticSuboperation.cprSessionStart).single.outcome,DiagnosticOutcome.failed);
    expect(r.snapshot().manifest.inFlight,isEmpty);m.dispose();expect(awake,[true,false]);
  });
  for(final atStop in [false,true]){
    test('original log throw fails ${atStop?'stop':'start'} without moving cleanup',()async{
      final r=componentRecording();final clock=FakeClock(),feedback=FakeFeedback(clock);final awake=AwakeLog();
      final error=StateError('PRIVATE_LOG');var throwLog=!atStop;
      final m=CprMetronome(feedback:feedback,diagnostics:()=>r,now:()=>clock.now,timer:clock.timer,keepAwake:awake.call,
        log:(_){if(throwLog)throw error;});
      if(atStop){await m.start();throwLog=true;await expectLater(m.stop(),throwsA(same(error)));}
      else{await expectLater(m.start(),throwsA(same(error)));}
      final op=atStop?DiagnosticSuboperation.cprSessionStop:DiagnosticSuboperation.cprSessionStart;
      expect(cprEnds(r,op).single.outcome,DiagnosticOutcome.failed);expect(r.snapshot().manifest.inFlight,isEmpty);
      expect(feedback.begins,1);expect(feedback.ends,0);expect(feedback.ticks,atStop?1:0);
      expect(m.running,isTrue);expect(awake.calls,[true]);
      m.dispose();expect(feedback.ends,1);expect(awake.calls,[true,false]);
    });
  }
  test('synchronous release end error fails both release and stop, keeps original early state',()async{
    final r=componentRecording();final clock=FakeClock(),feedback=_Synchronous(clock,at:'end');final awake=AwakeLog();
    final m=CprMetronome(feedback:feedback,diagnostics:()=>r,now:()=>clock.now,timer:clock.timer,keepAwake:awake.call);
    await m.start();await expectLater(m.stop(),throwsA(same(feedback.error)));
    expect(m.running,isFalse);expect(awake.calls,[true,false]);expect(feedback.ends,1);
    expect(cprEnds(r,DiagnosticSuboperation.cprSessionStop).single.outcome,DiagnosticOutcome.failed);
    expect(cprEnds(r,DiagnosticSuboperation.cprSessionRelease).single.outcome,DiagnosticOutcome.failed);
    expect(cprEnds(r,DiagnosticSuboperation.cprFeedbackFailure),isEmpty);expect(r.snapshot().manifest.inFlight,isEmpty);
    m.dispose();expect(feedback.ends,1);
  });
  for(final fromDispose in [false,true]){
    test('synchronous awake release error preserves ${fromDispose?'dispose':'stop'} early exit',()async{
      final r=componentRecording();final clock=FakeClock(),feedback=FakeFeedback(clock);final awake=<bool>[];
      final error=StateError('PRIVATE_RELEASE');
      final m=CprMetronome(feedback:feedback,diagnostics:()=>r,now:()=>clock.now,timer:clock.timer,
        keepAwake:(on){awake.add(on);if(!on)throw error;return Future.value();});
      await m.start();
      if(fromDispose){expect(()=>m.dispose(),throwsA(same(error)));m.addListener((){});}
      else{await expectLater(m.stop(),throwsA(same(error)));}
      expect(feedback.ends,0);expect(awake,[true,false]);
      final failed=cprEnds(r,DiagnosticSuboperation.cprSessionRelease).single;
      expect((failed.outcome,failed.reason),(DiagnosticOutcome.failed,DiagnosticReason.exception));
      if(!fromDispose)expect(cprEnds(r,DiagnosticSuboperation.cprSessionStop).single.outcome,DiagnosticOutcome.failed);
      expect(r.snapshot().manifest.inFlight,isEmpty);
      m.dispose();expect(feedback.ends,fromDispose?1:0);expect(awake,[true,false]);
    });
  }
  test('dispose synchronous end error does not move super.dispose into finally',()async{
    final r=componentRecording();final clock=FakeClock(),feedback=_Synchronous(clock,at:'end');
    final m=CprMetronome(feedback:feedback,diagnostics:()=>r,now:()=>clock.now,timer:clock.timer);
    await m.start();expect(()=>m.dispose(),throwsA(same(feedback.error)));
    // ChangeNotifier still accepts listeners: original super.dispose was not reached.
    m.addListener((){});expect(feedback.ends,1);
    expect(cprEnds(r,DiagnosticSuboperation.cprSessionRelease).single.outcome,DiagnosticOutcome.failed);
    expect(r.snapshot().manifest.inFlight,isEmpty);feedback.at='none';m.dispose();
  });

  for(final atStop in [false,true]){
    test('propagating notify override error terminates ${atStop?'stop':'start'} control',()async{
      final r=componentRecording();final clock=FakeClock(),feedback=FakeFeedback(clock);final error=StateError('PRIVATE_NOTIFY');
      final m=_NotifyThrowing(feedback:feedback,diagnostics:()=>r,now:()=>clock.now,timer:clock.timer);
      if(atStop){await m.start();m.notifyError=error;await expectLater(m.stop(),throwsA(same(error)));}
      else{m.notifyError=error;await expectLater(m.start(),throwsA(same(error)));}
      final op=atStop?DiagnosticSuboperation.cprSessionStop:DiagnosticSuboperation.cprSessionStart;
      expect(cprEnds(r,op).single.outcome,DiagnosticOutcome.failed);expect(r.snapshot().manifest.inFlight,isEmpty);
      expect(feedback.ticks,atStop?1:0);expect(feedback.ends,atStop?1:0);
      m.notifyError=null;m.dispose();
    });
  }
  test('ChangeNotifier internally reported listener error keeps original reporting and control acknowledgement',()async{
    final r=componentRecording();final clock=FakeClock(),feedback=FakeFeedback(clock);final error=StateError('PRIVATE_LISTENER');
    final old=FlutterError.onError;final errors=<Object>[];FlutterError.onError=(details)=>errors.add(details.exception);
    addTearDown(()=>FlutterError.onError=old);
    final m=CprMetronome(feedback:feedback,diagnostics:()=>r,now:()=>clock.now,timer:clock.timer)..addListener(()=>throw error);
    try {
      await m.start();expect(errors,[same(error),same(error)]);
      expect(cprEnds(r,DiagnosticSuboperation.cprSessionStart).single.outcome,DiagnosticOutcome.completedUnknown);
      await m.stop();expect(errors,[same(error),same(error),same(error)]);
      expect(r.snapshot().manifest.inFlight,isEmpty);
    } finally {
      m.dispose();
    }
  });

}
