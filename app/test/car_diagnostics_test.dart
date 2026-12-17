import 'dart:async';
import 'dart:io';

import 'package:cache/car/car_bridge.dart';
import 'package:cache/car/car_drive.dart';
import 'package:cache/car/car_pins.dart';
import 'package:cache/car/car_places.dart';
import 'package:cache/car/car_support.dart';
import 'package:cache/location/location_service.dart';
import 'package:cache/location/position_source.dart';
import 'package:cache/maps/maps_state.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/units.dart';
import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../packages/cache_search/test/component_recording_fixture.dart';
import 'location_service_test.dart' show FakeSource;
import 'nav_fakes.dart';
import 'support/test_layer_engine.dart';

const _place=MapPlace(id:'PRIVATE_ID',name:'PRIVATE_DEST',type:'place',kind:'',address:'PRIVATE_ADDRESS',lat:42.125678,lon:-113.987654);
final _routeJson=fakeRouteJson(id:'PRIVATE_ROUTE',name:'PRIVATE_DEST');
class _Gps extends FakeNavPosition {
  Completer<void>? stopGate;Object? stopError;Stream<Fix>? lastStartStream;
  @override Stream<Fix> start({required String title,required String text}) {
    final stream=super.start(title:title,text:text);lastStartStream=stream;return stream;
  }
  @override Future<void> stop()async{stops++;await stopGate?.future;if(stopError case final e?)throw e;}
}
class _StopSpeaker extends FakeSpeaker {
  _StopSpeaker(this.order);final List<String> order;final gate=Completer<void>();
  @override Future<void> stop()async{stops++;order.add('inner-start');await gate.future;order.add('inner-end');}
}
class _Pins implements CarPins {
  late Future<void> Function(String,Object?) send;
  @override void bind({required ValueListenable<bool> connected,required Future<void> Function(String,Object?) send}){this.send=send;}
  @override void dispose(){}
  @override dynamic noSuchMethod(Invocation invocation)=>null;
}
class _Places implements CarPlaces {
  Completer<void>? gate;Object? error;int reads=0,searches=0,closed=0;
  @override Future<List<SavedPlaceRecord>> savedPlaces()async{reads++;await gate?.future;if(error case final e?)throw e;return [];}
  @override Future<MapSearchResponse> search(String query,{GeoPoint? near,int limit=10})async{searches++;await gate?.future;if(error case final e?)throw e;return MapSearchResponse(query:query,kind:'text',meaning:'off',results:[]);}
  @override Future<void> close()async{closed++;}
}
List<DiagnosticRecord> _ends(DiagnosticRecorder r,DiagnosticSuboperation op)=>componentEnds(r).where((e)=>e.suboperation==op).toList();
void _private(DiagnosticRecorder r){final text=componentExport(r);for(final x in ['PRIVATE','42.125678','-113.987654','https://example.org','/secret/']){expect(text,isNot(contains(x)));}}
class _Rig {
  _Rig(this.dir,this.source,this.location,this.backend,this.gps,this.speaker,this.nav,this.drive,this.maps,this.bridge,this.pins,this.channel);
  final Directory dir;final FakeSource source;final LocationService location;final FakeBackend backend;final _Gps gps;final FakeSpeaker speaker;final NavState nav;final CarDriveSource drive;final MapsState maps;final CarBridge bridge;final _Pins pins;final MethodChannel channel;
  Future<Object?> call(String method,[Object? args])async{
    final result=Completer<Object?>();await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(channel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method,args)),(data){try{result.complete(data==null?null:const StandardMethodCodec().decodeEnvelope(data));}catch(e,st){result.completeError(e,st);}});
    return result.future;
  }
  Future<void> close()async{
    if(gps.stopGate case final g?){if(!g.isCompleted)g.complete();}
    bridge.dispose();await nav.end(diagnostics:()=>null);nav.dispose();location.dispose();maps.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel,null);dir.deleteSync(recursive:true);
  }
}
void main(){
  TestWidgetsFlutterBinding.ensureInitialized();final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;var next=0;
  Future<_Rig> rig({DiagnosticRecorderGetter? diagnostics,Future<void> Function()? ready,CarPlaces? places,
      Future<Object?> Function(MethodCall)? channelHandler})async{
    final dir=Directory.systemTemp.createTempSync('car-diag-');final source=FakeSource()..state=LocationPermissionState.granted..next=fixAt(42.125678,-113.987654);
    final location=LocationService(source:source,settingsDirOverride:dir,diagnostics:diagnostics);await location.init();location.publish(source.next);
    final backend=FakeBackend();
    backend.onRoute=(_,mode,from)async=>MapRoute.fromJson(_routeJson);
    backend.onProgress=(r,lat,lon)async=>MapProgress.fromJson(fakeProgressJson(_routeJson,0.1));
    final gps=_Gps(),speaker=FakeSpeaker();late NavState nav;final drive=CarDriveSource(gps,route:()=>nav.route);
    nav=NavState(backend:backend,location:location,speaker:speaker,positionSource:drive,fmt:const Fmt(UnitSystem.metric),diagnostics:diagnostics);
    final maps=MapsState(engine:TestLayerEngine(),settingsDirOverride:dir);final pins=_Pins();final channel=MethodChannel('cache/test-car-diag-${next++}');
    messenger.setMockMethodCallHandler(channel,channelHandler??(call)async=>call.method=='hello'?{'connected':false}:null);
    final bridge=CarBridge(nav:nav,maps:maps,drive:drive,channel:channel,pins:pins,ready:ready,places:places,diagnostics:diagnostics);
    final result=_Rig(dir,source,location,backend,gps,speaker,nav,drive,maps,bridge,pins,channel);addTearDown(result.close);await bridge.start();return result;
  }
  tearDown(()=>messenger.setMockMethodCallHandler(kBuildChannel,null));
  test('disabled enabled and throwing getter keep original channel backend and public output equivalence',()async{
    final r=componentRecording();final results=<Object>[];
    for(final getter in <DiagnosticRecorderGetter?>[null,()=>r,()=>throw StateError('PRIVATE_OBSERVER')]){
      final calls=<String>[];final x=await rig(diagnostics:getter,channelHandler:(c)async{calls.add(c.method);return c.method=='hello'?{'connected':false}:null;});
      final out=await x.call('navigateTo',{'lat':42.125678,'lon':-113.987654,'start':false});
      final found=await x.bridge.search('PRIVATE_QUERY');results.add([out,found.length,x.backend.calls,calls,x.nav.phase]);
    }
    expect(results[1],results[0]);expect(results[2],results[0]);_private(r);
  });
  test('support flags false/true/opaque and unsupported platform retain original answers and call count',()async{
    final r=componentRecording();var calls=0;Object? answer;
    messenger.setMockMethodCallHandler(kBuildChannel,(c)async{calls++;return answer;});
    for(final value in [false,true,'PRIVATE_FLAG']){answer={'carPlay':value};expect(await readCarScreenSupport(ios:true,android:false,diagnostics:()=>r),value==true);}
    expect(await readCarScreenSupport(ios:false,android:false,diagnostics:()=>r),isFalse);expect(calls,3);
    final ends=_ends(r,DiagnosticSuboperation.carSupportCheck);expect(ends.map((x)=>x.outcome),[DiagnosticOutcome.succeeded,DiagnosticOutcome.succeeded,DiagnosticOutcome.completedUnknown,DiagnosticOutcome.skipped]);
    expect(ends.take(3).map((x)=>x.flags[DiagnosticFlag.available]),[false,true,false]);_private(r);
  });
  test('support platform error observed before false fallback',()async{
    final r=componentRecording();messenger.setMockMethodCallHandler(kBuildChannel,(c)async=>throw PlatformException(code:'PRIVATE',message:'PRIVATE_SECRET'));
    expect(await readCarScreenSupport(android:true,ios:false,diagnostics:()=>r),isFalse);expect(_ends(r,DiagnosticSuboperation.carSupportCheck).single.outcome,DiagnosticOutcome.failed);_private(r);
  });
  test('1000 successful direct sends produce no diagnostic records; repeated failures one per connection recording',()async{
    final r=componentRecording();var failing=false,calls=0;
    final x=await rig(diagnostics:()=>r,channelHandler:(c)async{if(c.method=='hello')return {'connected':false};calls++;if(failing)throw PlatformException(code:'PRIVATE');return null;});
    final baseline=r.snapshot().records;for(var n=0;n<1000;n++){await x.pins.send('trip',{'name':'PRIVATE_PAYLOAD'});}expect(r.snapshot().records,baseline);expect(calls,1000);
    failing=true;for(var n=0;n<100;n++){await x.pins.send('trip',null);}expect(_ends(r,DiagnosticSuboperation.carSendFailure),hasLength(1));expect(calls,1100);_private(r);
  });
  test('repeated missing-plugin sends while disconnected have one failure and no no-change connection records',()async{
    final r=componentRecording();var calls=0;
    final x=await rig(diagnostics:()=>r,channelHandler:(c)async{if(c.method=='hello')return {'connected':false};calls++;throw MissingPluginException('PRIVATE_PLUGIN');});
    final before=_ends(r,DiagnosticSuboperation.carConnection).length;
    for(var n=0;n<1000;n++){await x.pins.send('trip',null);}
    expect(calls,1000);expect(x.bridge.connected.value,isFalse);
    expect(_ends(r,DiagnosticSuboperation.carConnection),hasLength(before));expect(_ends(r,DiagnosticSuboperation.carSendFailure),hasLength(1));_private(r);
  });
  test('pending old recording send failure cannot consume new recording gate',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final gate=Completer<void>();var sent=0,failing=false;
    final x=await rig(diagnostics:()=>current,channelHandler:(c)async{if(c.method=='hello')return {'connected':false};if(sent++==0){await gate.future;throw PlatformException(code:'PRIVATE_OLD');}if(failing)throw PlatformException(code:'PRIVATE_NEW');return null;});
    final old=x.pins.send('trip',null);await Future<void>.delayed(Duration.zero);current=b;await x.pins.send('trip',null);gate.complete();await old;
    expect(_ends(a,DiagnosticSuboperation.carSendFailure),hasLength(1));expect(_ends(b,DiagnosticSuboperation.carSendFailure),isEmpty);
    failing=true;await x.pins.send('trip',null);await x.pins.send('trip',null);expect(_ends(b,DiagnosticSuboperation.carSendFailure),hasLength(1));_private(a);_private(b);
  });
  test('old same-recording completion cannot consume replacement connection gate',()async{
    final r=componentRecording();final gate=Completer<void>();var first=true,failing=false;
    final x=await rig(diagnostics:()=>r,channelHandler:(c)async{if(c.method=='hello')return {'connected':false};if(first){first=false;await gate.future;throw PlatformException(code:'PRIVATE_OLD');}if(failing)throw PlatformException(code:'PRIVATE_NEW');return null;});
    final old=x.pins.send('trip',null);await Future<void>.delayed(Duration.zero);await x.call('connected',{'on':true});await pumpEventQueue();await x.pins.send('trip',null);
    gate.complete();await old;expect(_ends(r,DiagnosticSuboperation.carSendFailure),hasLength(1));failing=true;await x.pins.send('trip',null);expect(_ends(r,DiagnosticSuboperation.carSendFailure),hasLength(2));_private(r);
  });
  test('choice payload stays out of diagnostics and an old host can ignore the comparison', () async {
    final recorder = componentRecording();
    final x = await rig(diagnostics: () => recorder, channelHandler: (c) async {
      if (c.method == 'hello') return {'connected': true};
      if (c.method == 'routeComparison') throw MissingPluginException('PRIVATE_COMPARISON');
      return null;
    });
    final active = choiceRoute();
    final candidate = choiceRoute(id: 'private-route', road: 'PRIVATE_ROAD', detour: true, durationS: 650);
    x.backend.onRoute = (_, _, _) async => x.backend.driveChoices.last ? candidate : active;
    x.backend.onProgress = (r, lat, lon) async => choiceProgress(r, GeoPoint(lat, lon));
    x.location.publish(Fix(lat: 0, lon: 0, time: DateTime.now(), accuracyM: 8, heading: 90));
    final end = active.points.last;
    await x.nav.openDirections(MapPlace.pin(end.lat, end.lon, name: 'PRIVATE_DEST'));
    await x.nav.start(quietOpening: true);
    await pumpEventQueue();
    await x.call('requestRouteChoice', {'open': true});
    final choice = x.nav.routeChoice!;
    expect(x.bridge.connected.value, isTrue);
    expect(await x.call('acceptRouteChoice', {'token': choice.token, 'revision': -1}), {'status': 'stale'});
    expect(_ends(recorder, DiagnosticSuboperation.carSendFailure), isEmpty);
    final text = componentExport(recorder);
    expect(text, isNot(contains(choice.token)));
    _private(recorder);
  });
  for(final initiallyOff in [false,true]){
    test('request ${initiallyOff?'null':'A'} remains frozen across ready before Nav invocation',()async{
      final a=componentRecording(),b=componentRecording(generation:2);DiagnosticRecorder? current=initiallyOff?null:a;final gate=Completer<void>();var readyCalls=0;
      final x=await rig(diagnostics:()=>current,ready:(){readyCalls++;return gate.future;});final pending=x.call('navigateTo',{'lat':42.125678,'lon':-113.987654,'start':false});
      await pumpEventQueue();await a.stop(drainBudget:Duration.zero);current=b;final baseline=b.snapshot().records;gate.complete();final result=await pending as Map;
      expect(result['started'],isFalse);expect(readyCalls,1);expect(x.backend.calls.where((s)=>s.startsWith('route:')),hasLength(1));expect(b.snapshot().records,baseline);
      await x.nav.openDirections(_place);expect(_ends(b,DiagnosticSuboperation.navRoutePreview),hasLength(1));_private(b);
    });
    test('navigate ${initiallyOff?'null':'A'} remains frozen across own saved-search await',()async{
      final a=componentRecording(),b=componentRecording(generation:2);DiagnosticRecorder? current=initiallyOff?null:a;final gate=Completer<void>();final places=_Places()..gate=gate;
      final x=await rig(diagnostics:()=>current,places:places);final pending=x.bridge.navigateTo(query:'PRIVATE_QUERY',start:false);await pumpEventQueue();await a.stop(drainBudget:Duration.zero);current=b;final baseline=b.snapshot().records;
      gate.complete();expect((await pending)['places'],isEmpty);expect(places.reads,2);expect(places.searches,1);expect(b.snapshot().records,baseline);_private(b);
    });
  }
  test('openDirections frozen override survives awaited end before preview and addStop reentrant notification',()async{
    final a=componentRecording(),b=componentRecording(generation:2);var current=a;final x=await rig(diagnostics:()=>current);
    await x.nav.openDirections(_place);await x.nav.start();await pumpEventQueue();final gate=Completer<void>();x.gps.stopGate=gate;
    final pending=x.nav.openDirections(_place,diagnostics:()=>a);await pumpEventQueue();await a.stop(drainBudget:Duration.zero);current=b;final baseline=b.snapshot().records;gate.complete();await pending;
    expect(x.nav.phase,NavPhase.previewing);expect(b.snapshot().records,baseline);expect(x.gps.stops,1);
    final c=componentRecording(generation:3);var changed=false;x.nav.addListener((){if(!changed){changed=true;current=c;}});
    final bBefore=_ends(b,DiagnosticSuboperation.navRoutePreview).length;expect(await x.nav.addStop(_place,diagnostics:()=>b),isTrue);
    expect(_ends(b,DiagnosticSuboperation.navRoutePreview),hasLength(bBefore+1));expect(_ends(c,DiagnosticSuboperation.navRoutePreview),isEmpty);_private(c);
  });
  test('still-active A owned push tail cannot replace B gate with reused numeric generation',()async{
    final a=componentRecording(generation:7),b=componentRecording(generation:7);var current=a;
    final gate=Completer<void>();var first=true;
    final x=await rig(diagnostics:()=>current,channelHandler:(c)async{
      if(c.method=='hello')return {'connected':false};
      if(first){first=false;await gate.future;}
      throw PlatformException(code:'PRIVATE_SEND');
    });
    x.bridge.connected.value=true;final old=x.bridge.push();await pumpEventQueue();current=b;
    await x.pins.send('trip',null);expect(_ends(b,DiagnosticSuboperation.carSendFailure),hasLength(1));
    gate.complete();await old;await x.pins.send('trip',null);
    expect(_ends(a,DiagnosticSuboperation.carSendFailure),hasLength(1));expect(_ends(b,DiagnosticSuboperation.carSendFailure),hasLength(1));_private(a);_private(b);
  });
  test('old connection-owned ready tail cannot reset new connection gate while A stays active',()async{
    final a=componentRecording(generation:3),b=componentRecording(generation:3);var current=a;
    final gate=Completer<void>();var firstReady=true,failing=false;
    final x=await rig(diagnostics:()=>current,ready:(){if(firstReady){firstReady=false;return gate.future;}return Future.value();},
      channelHandler:(c)async{if(c.method=='hello')return {'connected':false};if(failing)throw PlatformException(code:'PRIVATE_SEND');return null;});
    await x.call('connected',{'on':true});await pumpEventQueue();current=b;
    await x.call('connected',{'on':false});await x.call('connected',{'on':true});await pumpEventQueue();
    failing=true;await x.pins.send('trip',null);expect(_ends(b,DiagnosticSuboperation.carSendFailure),hasLength(1));
    gate.complete();await pumpEventQueue();await x.pins.send('trip',null);
    expect(_ends(a,DiagnosticSuboperation.carSendFailure),hasLength(1));expect(_ends(b,DiagnosticSuboperation.carSendFailure),hasLength(1));_private(a);_private(b);
  });
  for(final initiallyOff in [false,true]){
    test('speaker late accessor preserves exact order once and frozen ${initiallyOff?'null':'active A'} control fallback',()async{
      final a=componentRecording(generation:4),b=componentRecording(generation:4);DiagnosticRecorder? current=initiallyOff?null:a;final order=<String>[];
      final x=await rig(diagnostics:()=>current,channelHandler:(c)async{if(c.method=='hello')return {'connected':false};order.add('channel');throw PlatformException(code:'PRIVATE_SEND');});
      x.bridge.connected.value=true;final inner=_StopSpeaker(order);var getters=0;
      final speaker=CarAwareSpeaker(inner,car:(){getters++;order.add('car');return x.bridge;},diagnostics:()=>current);
      final pending=speaker.stop();expect(order,['inner-start']);current=b;final baseline=b.snapshot().records;inner.gate.complete();await pending;
      expect(order,['inner-start','inner-end','car','channel']);expect(getters,1);expect(inner.stops,1);expect(b.snapshot().records,baseline);
      expect(_ends(a,DiagnosticSuboperation.carPromptStop).where((e)=>e.outcome==DiagnosticOutcome.failed),hasLength(initiallyOff?0:1));
      expect(_ends(a,DiagnosticSuboperation.carSendFailure),isEmpty);await x.pins.send('trip',null);expect(_ends(b,DiagnosticSuboperation.carSendFailure),hasLength(1));_private(a);_private(b);
    });
  }
  test('ready failure observed before original fallback with same one callback and returned route',()async{
    final r=componentRecording();var calls=0;final x=await rig(diagnostics:()=>r,ready:()async{calls++;throw TimeoutException('PRIVATE');});
    final result=await x.call('navigateTo',{'lat':42.125678,'lon':-113.987654,'start':false}) as Map;
    expect(result['started'],isFalse);expect(calls,1);expect(_ends(r,DiagnosticSuboperation.carReadyWait).last.reason,DiagnosticReason.timeout);_private(r);
  });
  test('own places failure retained before main fallback without a second provider attempt',()async{
    final r=componentRecording();final own=_Places()..error=const CacheSearchException('io','PRIVATE_OWN');final x=await rig(diagnostics:()=>r,places:own);
    expect(await x.bridge.search('PRIVATE_QUERY'),isEmpty);expect((own.reads,own.searches),(1,1));expect(x.backend.calls,['search:PRIVATE_QUERY:k']);
    expect(_ends(r,DiagnosticSuboperation.carSavedPlaces).any((e)=>e.reason==DiagnosticReason.coreIo),isTrue);expect(_ends(r,DiagnosticSuboperation.carSearch).any((e)=>e.reason==DiagnosticReason.coreIo),isTrue);_private(r);
  });
  test('unknown machine request gets finite classification before original missing-plugin null response',()async{
    final r=componentRecording();final x=await rig(diagnostics:()=>r);expect(await x.call('PRIVATE_METHOD'),isNull);
    expect(_ends(r,DiagnosticSuboperation.carRequestUnknown).single.reason,DiagnosticReason.unsupported);_private(r);
  });
  test('drive independently observed start keeps stream identity and stop error identity, no fix records',()async{
    final r=componentRecording();final gps=_Gps();final drive=CarDriveSource(gps,route:()=>null,diagnostics:()=>r);
    final stream=drive.start(title:'PRIVATE_TITLE',text:'PRIVATE_TEXT');expect(stream,same(gps.lastStartStream));final baseline=r.snapshot().records;
    for(var n=0;n<1000;n++){gps.controller.add(fixAt(42.125678,-113.987654));}await pumpEventQueue();expect(r.snapshot().records,baseline);
    await drive.stop();expect((gps.starts,gps.stops),(1,1));const error=CacheSearchException('io','PRIVATE_STOP');gps.stopError=error;await expectLater(drive.stop(),throwsA(same(error)));expect(_ends(r,DiagnosticSuboperation.carDriveStop).last.reason,DiagnosticReason.coreIo);expect(_ends(r,DiagnosticSuboperation.carDriveStart).single.outcome,DiagnosticOutcome.completedUnknown);_private(r);
  });
  test('prompt style preserves silent/speak order and acknowledges without heard-speech claims',()async{
    final r=componentRecording();final order=<String>[];Object? how='short';final x=await rig(diagnostics:()=>r,channelHandler:(c)async{order.add(c.method);return c.method=='hello'?{'connected':false}:c.method=='prompt'?how:null;});
    await x.call('connected',{'on':true});await pumpEventQueue();order.clear();final speaker=CarAwareSpeaker(x.speaker,car:()=>x.bridge,diagnostics:()=>r);
    await speaker.speak('PRIVATE_SPEECH');expect(x.speaker.said,isEmpty);expect(order,['prompt']);how='normal';await speaker.speak('PRIVATE_SPEECH');expect(x.speaker.said,['PRIVATE_SPEECH']);
    await speaker.stop();expect(x.speaker.stops,1);expect(order,['prompt','prompt','promptStop']);expect(_ends(r,DiagnosticSuboperation.carSpeak).every((e)=>e.outcome==DiagnosticOutcome.completedUnknown),isTrue);_private(r);
  });
}
