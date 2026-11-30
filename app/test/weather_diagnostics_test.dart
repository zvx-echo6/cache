import 'dart:async';
import 'dart:io';

import 'package:cache/background/background_tasks.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache/weather/alert_notifier.dart';
import 'package:cache/weather/alert_watch.dart';
import 'package:cache/weather/background.dart';
import 'package:cache/weather/foreground_updates.dart';
import 'package:cache/weather/weather_files.dart';
import 'package:cache/weather/weather_state.dart';
import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../packages/cache_search/test/component_recording_fixture.dart';
import 'background/background_test.dart' show FakeBackgroundScheduler;
import 'support/weather_fakes.dart';
import 'weather_state_test.dart' show Harness;

class _Core extends FakeLiveCore {
  _Core(super.liveDir);
  Completer<void>? savedGate;
  Map<String, dynamic>? fetchResult;
  @override
  Future<List<SavedPlaceRecord>> savedPlaces() async { await savedGate?.future; return super.savedPlaces(); }
  @override
  Future<Map<String, dynamic>> fetch(Map<String, dynamic> request) async {
    if (fetchResult case final result?) { fetches.add(request); return result; }
    return super.fetch(request);
  }
}
class _Files extends IoFiles {
  _Files(super.root);
  Completer<void>? gate;
  @override
  Future<void> reload(String rel) async { await gate?.future; }
}
class _Notifier implements AlertNotifier {
  bool accept = true;
  Object? failure;
  Completer<void>? gate;
  int calls = 0;
  @override
  Future<bool> show(NewAlert alert, AlertDelivery delivery) async {
    calls++; await gate?.future;
    if (failure case final error?) throw error;
    return accept;
  }
}
class _BadScheduler extends FakeBackgroundScheduler {
  @override
  Future<void> cancel(String task) async => throw StateError('PRIVATE SCHEDULE ERROR');
}
List<DiagnosticRecord> ends(DiagnosticRecorder r, DiagnosticSuboperation sub) =>
    componentEnds(r).where((e) => e.suboperation == sub).toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Harness h;
  late _Core core;
  _Files? files;
  late String sourceId;
  Future<void> setup({DiagnosticRecorderGetter? diagnostics, bool browser = false,
      bool keyed = false, _Notifier? notifier}) async {
    h = await Harness.create(start: false, serve: !keyed);
    addTearDown(h.dispose);
    h.weather.dispose(); core = _Core(h.liveDir); h.core = core;
    if (keyed) await h.secrets.write(WeatherState.secretName('PRIVATE_ALIAS'), 'PRIVATE_TOKEN');
    files = browser ? _Files(Directory('${h.dir.path}/live-catalogues')..createSync(recursive: true)) : null;
    h.weather = WeatherState(settings: h.settings, policy: h.policy, core: core, secrets: h.secrets,
      diagnostics: diagnostics, catalogueDir: () async => Directory('${h.dir.path}/live-catalogues'),
      catalogueFiles: browser ? () async => files! : null, liveDir: () async => h.liveDir,
      builtIns: () async => keyed ? [miniDefinition('weather', keyAlias: 'PRIVATE_ALIAS')] : builtInDefinitions(),
      fetch: h.web.fetch, ownFetch: h.web.tryFetch, position: () => h.here, regions: () => h.regions,
      clock: () => h.clock, notifier: notifier,
      told: notifier == null ? null : ToldStore(File('${h.dir.path}/told.json')));
    await h.weather.start(); await h.weather.startupRefresh;
    sourceId = keyed ? 'weather' : 'openmeteo-forecast';
    await h.only([sourceId]);
    await pumpEventQueue();
  }
  String getId() => sourceId;
  Map<String, dynamic> stored() => {'age': 'PRIVATE AGE', 'expired': false, 'items': [
    {'address': 'PRIVATE_ADDRESS', 'label': 'PRIVATE BODY', 'fields': {'Temperature': 'PRIVATE VALUE'}}]};
  Future<void> fire() async {
    await h.only(['wfigs-incidents-near']); h.settings.setPopUpFor(PopUpFor.all);
    core.stored['wfigs-incidents-near'] = {'age':'5 minutes old','expired':false,'items':[
      {'address':'live:wfigs-incidents-near/private/1','label':'PRIVATE BODY','fields':{'Distance':'10 mi N'}}]};
  }

  test('disabled and throwing getter preserve downloads, cache counts and policy calls', () async {
    for (final getter in <DiagnosticRecorderGetter?>[null, () => throw StateError('observer')]) {
      await setup(diagnostics: getter);
      final policyCalls = core.policies.length;
      final first = await h.weather.updateNow(); core.fetchedNew = false;
      final next = await h.weather.updateNow();
      expect((first.fetched, next.upToDate, core.fetches.length), (1,1,2));
      expect(core.policies.length, policyCalls, reason:'unchanged fetch policy is not sent again');
      h.dispose();
    }
  });
  test('literal fetched true and false have distinct cached flags', () async {
    final r=componentRecording(); await setup(diagnostics:()=>r);
    await h.weather.updateNow(); core.fetchedNew=false; await h.weather.updateNow();
    final fetches=ends(r,DiagnosticSuboperation.weatherFetch);
    expect(fetches.map((e)=>e.flags[DiagnosticFlag.cached]),[false,true]);
    expect(fetches.every((e)=>e.outcome==DiagnosticOutcome.succeeded),isTrue);
  });
  test('opaque fetched response remains unknown despite original UI fresh fallback', () async {
    final r=componentRecording(); await setup(diagnostics:()=>r); core.fetchResult={};
    final report=await h.weather.updateNow(); expect(report.upToDate,1);
    final fetch=ends(r,DiagnosticSuboperation.weatherFetch).single;
    expect(fetch.outcome,DiagnosticOutcome.completedUnknown); expect(fetch.flags.containsKey(DiagnosticFlag.cached),isFalse);
    expect(ends(r,DiagnosticSuboperation.weatherUpdate).last.outcome,DiagnosticOutcome.completedUnknown);
  });
  test('machine error observed before UI fallback without message or provider classification', () async {
    final r=componentRecording(); await setup(diagnostics:()=>r);
    core.fetchErrors[getId()]=const CacheSearchException('fetch_failed','HTTP 403 PRIVATE ERROR /secret/private-key');
    final report=await h.weather.updateNow(); expect(report.failures,hasLength(1));
    expect(ends(r,DiagnosticSuboperation.weatherFetch).single.reason,DiagnosticReason.coreFetchFailed);
    final export=componentExport(r);
    for(final secret in ['HTTP 403','PRIVATE ERROR','/secret/private-key','openmeteo','42.54','PRIVATE_TOKEN']){
      expect(export,isNot(contains(secret)));
    }
  });
  test('quiet key-missing fallback cannot turn its diagnostic fetch into success', () async {
    final r=componentRecording(); await setup(diagnostics:()=>r,keyed:true);
    final gate=core.savedGate=Completer<void>();
    final run=h.weather.updateNow(); await pumpEventQueue();
    await h.secrets.delete(WeatherState.secretName('PRIVATE_ALIAS')); await h.weather.rescanKeys();
    core.fetchErrors[getId()]=const CacheSearchException('key_missing','PRIVATE_TOKEN');
    gate.complete(); final report=await run;
    expect(report.failures,isEmpty); expect(report.upToDate,1);
    expect(ends(r,DiagnosticSuboperation.weatherFetch).single.reason,DiagnosticReason.coreKeyMissing);
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });
  test('update frozen before watched places await never starts successor child hooks', () async {
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;
    await setup(diagnostics:()=>current);
    await h.weather.watchedPlaces(); await pumpEventQueue();
    final gate=core.savedGate=Completer<void>();final run=h.weather.updateNow();await pumpEventQueue();
    a.stop(drainBudget:Duration.zero);current=b;gate.complete();
    expect((await run).fetched,1);
    expect(b.snapshot().records.where((e)=>e.kind==DiagnosticRecordKind.spanStart).map((e)=>e.suboperation.name),isEmpty);
    await h.weather.updateNow();expect(ends(b,DiagnosticSuboperation.weatherFetch),hasLength(1));
  });
  test('first saved-place notification starts only independent current policy observation', () async {
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;
    await setup(diagnostics:()=>current);
    final settings=h.settings;var notifications=0;
    void changed(){notifications++;}
    settings.addListener(changed);addTearDown(()=>settings.removeListener(changed));
    final beforePolicies=core.policies.length;
    final gate=core.savedGate=Completer<void>();final run=h.weather.updateNow();await pumpEventQueue();
    a.stop(drainBudget:Duration.zero);current=b;gate.complete();
    expect((await run).fetched,1);await pumpEventQueue();
    expect(notifications,1);expect(core.fetches,hasLength(1));
    expect(core.policies.length,beforePolicies,reason:'unchanged policy is not sent again');
    final starts=b.snapshot().records.where((e)=>e.kind==DiagnosticRecordKind.spanStart).toList();
    expect(starts.map((e)=>e.suboperation),[DiagnosticSuboperation.weatherPushPolicy]);
    expect(starts.single.parent,isNull);expect(starts.single.links,isEmpty);
    expect(ends(b,DiagnosticSuboperation.weatherPushPolicy).single.outcome,DiagnosticOutcome.skipped);
    expect(ends(b,DiagnosticSuboperation.weatherUpdate),isEmpty);
    expect(ends(b,DiagnosticSuboperation.weatherFetch),isEmpty);
    expect(ends(b,DiagnosticSuboperation.weatherAlertsCheck),isEmpty);
  });

  test('due reload await forwards old recorder through later update and independent next check works', () async {
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;
    await setup(diagnostics:()=>current,browser:true);
    await h.weather.watchedPlaces(); await pumpEventQueue();
    final gate=files!.gate=Completer<void>(); final run=h.weather.updateIfDue(const Duration(minutes:30));
    await pumpEventQueue();a.stop(drainBudget:Duration.zero);current=b;gate.complete();
    expect((await run)!.fetched,1);
    expect(b.snapshot().records.where((e)=>e.kind==DiagnosticRecordKind.spanStart).map((e)=>e.suboperation.name),isEmpty);
    expect(await h.weather.updateIfDue(const Duration(minutes:30)),isNull);
    expect(ends(b,DiagnosticSuboperation.weatherDueCheck).single.outcome,DiagnosticOutcome.skipped);
  });
  test('current-key miss and borrowed cache are separate outcomes with same returned data', () async {
    final r=componentRecording();await setup(diagnostics:()=>r);
    final id=getId();core.storedAt['$id at:42.54,-113.79']=stored();
    final old=(await h.weather.watchedPlaces()).single;await h.weather.viewFor(old);
    h.here=(lat:42.55,lon:-113.79);
    final next=(await h.weather.watchedPlaces()).single;
    final views=await h.weather.viewFor(next);expect(views.single.missing,isFalse);
    expect(ends(r,DiagnosticSuboperation.weatherCacheBorrow).single.flags[DiagnosticFlag.cached],isTrue);
    expect(ends(r,DiagnosticSuboperation.weatherRead).any((e)=>e.reason==DiagnosticReason.coreNotFound),isTrue);
    final export=componentExport(r);expect(export,isNot(contains('PRIVATE BODY')));expect(export,isNot(contains('42.55')));
  });
  test('missing cache is failed read before missing-view fallback', () async {
    final r=componentRecording();await setup(diagnostics:()=>r);
    final p=(await h.weather.watchedPlaces()).single;expect((await h.weather.viewFor(p)).single.missing,isTrue);
    expect(ends(r,DiagnosticSuboperation.weatherRead).any((e)=>e.outcome==DiagnosticOutcome.failed&&e.reason==DiagnosticReason.coreNotFound),isTrue);
  });
  test('serialized alert checks capture before queue and preserve one API delivery', () async {
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;
    final n=_Notifier();await setup(diagnostics:()=>current,notifier:n);await fire();
    final gate=n.gate=Completer<void>();final first=h.weather.checkAlerts();await pumpEventQueue();
    final second=h.weather.checkAlerts();a.stop(drainBudget:Duration.zero);current=b;gate.complete();
    expect(await first,1);expect(await second,0);expect(n.calls,1);
    expect(b.snapshot().records.where((e)=>e.kind==DiagnosticRecordKind.spanStart).map((e)=>e.suboperation.name),isEmpty);
    expect(await h.weather.checkAlerts(),0);expect(ends(b,DiagnosticSuboperation.weatherAlertsCheck),hasLength(1));
  });
  test('notification false is unknown admission while thrown failure keeps caller error', () async {
    final r=componentRecording();final n=_Notifier()..accept=false;
    await setup(diagnostics:()=>r,notifier:n);await fire();
    expect(await h.weather.checkAlerts(),0);
    expect(ends(r,DiagnosticSuboperation.weatherAlertDelivery).single.outcome,DiagnosticOutcome.completedUnknown);
    core.stored['wfigs-incidents-near']={'age':'now','expired':false,'items':[
      {'address':'live:wfigs-incidents-near/private/2','label':'PRIVATE SECOND','fields':{'Distance':'10 mi N'}}]};
    final error=n.failure=StateError('PRIVATE NOTIFIER ERROR');
    await expectLater(h.weather.checkAlerts(),throwsA(same(error)));
    expect(ends(r,DiagnosticSuboperation.weatherAlertDelivery).last.outcome,DiagnosticOutcome.failed);
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });
  testWidgets('foreground ticks preserve one running update and old completion cannot enter successor',(tester)async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;var runs=0,checks=0;
    final gate=Completer<void>();
    final f=ForegroundUpdates(every:const Duration(seconds:1),diagnostics:()=>current,
      on:(){checks++;return true;},update:(){runs++;return runs==1?gate.future:Future.value();});
    f.front();await tester.pump(const Duration(seconds:1));await tester.pump(const Duration(seconds:1));
    expect((runs,checks),(1,1));a.stop(drainBudget:Duration.zero);current=b;gate.complete();await tester.pump();
    expect(b.snapshot().records.where((e)=>e.kind==DiagnosticRecordKind.spanStart).map((e)=>e.suboperation.name),isEmpty);
    await tester.pump(const Duration(seconds:1));expect(runs,2);
    expect(ends(b,DiagnosticSuboperation.weatherForegroundTick).last.outcome,DiagnosticOutcome.completedUnknown);f.dispose();
  });
  testWidgets('foreground callback failure is recorded before original swallow',(tester)async{
    final r=componentRecording();var runs=0;
    final f=ForegroundUpdates(every:const Duration(seconds:1),diagnostics:()=>r,on:()=>true,
      update:()async{runs++;throw StateError('PRIVATE CALLBACK ERROR');});
    f.front();await tester.pump(const Duration(seconds:1));await tester.pump(const Duration(seconds:1));
    expect(runs,2);expect(ends(r,DiagnosticSuboperation.weatherForegroundTick).every((e)=>e.outcome==DiagnosticOutcome.failed),isTrue);f.dispose();
  });
  test('schedule future records admission and failure without changing original return',()async{
    final r=componentRecording();final old=backgroundScheduler;final ready=backgroundReady;
    addTearDown((){backgroundScheduler=old;backgroundReady=ready;});
    final scheduler=FakeBackgroundScheduler();backgroundScheduler=scheduler;
    expect(await scheduleBackgroundUpdates(anythingOn:true,mobile:true,diagnostics:()=>r),isTrue);
    expect(scheduler.calls,hasLength(1));expect(ends(r,DiagnosticSuboperation.weatherBackgroundSchedule).last.outcome,DiagnosticOutcome.completedUnknown);
    backgroundScheduler=_BadScheduler();expect(await scheduleBackgroundUpdates(anythingOn:false,mobile:true,diagnostics:()=>r),isFalse);
    expect(ends(r,DiagnosticSuboperation.weatherBackgroundSchedule).last.outcome,DiagnosticOutcome.failed);
  });
  test('schedule pending ready keeps origin recorder after stop and replacement',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;
    final old=backgroundScheduler;final ready=backgroundReady;addTearDown((){backgroundScheduler=old;backgroundReady=ready;});
    final scheduler=FakeBackgroundScheduler();backgroundScheduler=scheduler;
    final gate=Completer<void>();backgroundReady=gate.future;
    final run=scheduleBackgroundUpdates(anythingOn:true,mobile:true,diagnostics:()=>current);
    a.stop(drainBudget:Duration.zero);current=b;gate.complete();expect(await run,isTrue);
    expect(scheduler.calls,hasLength(1));expect(b.snapshot().records.where((e)=>e.kind==DiagnosticRecordKind.spanStart).map((e)=>e.suboperation.name),isEmpty);
  });
  test('background path failure preserves exception and records no private plugin text',()async{
    final r=componentRecording();const channel=MethodChannel('plugins.flutter.io/path_provider');
    final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel,(_)async=>throw PlatformException(code:'PRIVATE',message:'PRIVATE PATH'));
    addTearDown(()=>messenger.setMockMethodCallHandler(channel,null));
    await expectLater(runBackgroundUpdate(diagnostics:()=>r),throwsA(isA<PlatformException>()));
    expect(ends(r,DiagnosticSuboperation.weatherBackgroundRun).single.outcome,DiagnosticOutcome.failed);
    expect(componentExport(r),isNot(contains('PRIVATE')));
  });
}
