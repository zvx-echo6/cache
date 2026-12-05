import 'dart:async';
import 'dart:convert';

import 'package:cache/desktop/linux_updates.dart';
import 'package:cache/update/app_update.dart';
import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../packages/cache_search/test/component_recording_fixture.dart';

const _file = {'format':1,'version':'PRIVATE_VERSION','build':99,'notes':'PRIVATE_NOTES',
  'published':'PRIVATE_DATE','linux':{'build':98,'link':'https://example.org/PRIVATE_LINK'}};
List<DiagnosticRecord> _ends(DiagnosticRecorder r, DiagnosticSuboperation op) =>
  componentEnds(r).where((e)=>e.suboperation==op).toList();
void _private(DiagnosticRecorder r) {
  final text=componentExport(r);
  for(final seed in ['PRIVATE','https://example.org','latest.json','key_secret']) {
    expect(text,isNot(contains(seed)));
  }
}
class _DebugSource implements AppUpdateSource {
  @override
  Future<AppUpdate?> check() async=>null;
}
void main() {
  tearDown(()=>debugLinuxUpdateSource=null);
  test('off/enabled/throwing observers preserve exact fetch and public result',()async{
    final r=componentRecording();final results=<Object>[];
    for(final getter in <DiagnosticRecorderGetter?>[null,()=>r,()=>throw StateError('PRIVATE_OBSERVER')]) {
      final calls=<Uri>[];final url=Uri.parse('https://example.org/PRIVATE_FETCH');
      final source=ReleaseFileSource(installedBuild:97,platform:'linux',url:url,diagnostics:getter,
        fetch:(u)async{calls.add(u);return jsonEncode(_file);});
      final result=(await source.check())!;
      expect(calls,[url]);results.add((result.version,result.build,result.notes,result.link,result.published));
    }
    expect(results[1],results[0]);expect(results[2],results[0]);
    expect(_ends(r,DiagnosticSuboperation.updateReleaseFetch).single.outcome,DiagnosticOutcome.succeeded);
    expect(_ends(r,DiagnosticSuboperation.updateReleaseParse).single.flags[DiagnosticFlag.available],isTrue);
    _private(r);
  });
  for(final build in [98,99,100]) {
    test('current or older build $build is successful parse with no availability',(){
      final r=componentRecording();final source=ReleaseFileSource(installedBuild:build,platform:'linux',diagnostics:()=>r);
      expect(source.parse(jsonEncode(_file)),isNull);
      final end=_ends(r,DiagnosticSuboperation.updateReleaseParse).single;
      expect(end.outcome,DiagnosticOutcome.succeeded);expect(end.flags[DiagnosticFlag.available],isFalse);_private(r);
    });
  }
  test('no published Linux build is a successful check with no availability',(){
    final r=componentRecording();final source=ReleaseFileSource(installedBuild:1,platform:'linux',diagnostics:()=>r);
    final phoneOnly=Map<String,Object>.from(_file)..remove('linux');
    expect(source.parse(jsonEncode(phoneOnly)),isNull);
    final end=_ends(r,DiagnosticSuboperation.updateReleaseParse).single;
    expect(end.outcome,DiagnosticOutcome.succeeded);expect(end.flags[DiagnosticFlag.available],isFalse);_private(r);
  });
  test('unsupported format and malformed schema are distinct branches',(){
    final r=componentRecording();final source=ReleaseFileSource(installedBuild:1,diagnostics:()=>r);
    for(final value in [[],{'format':2},{'format':1,'version':'PRIVATE'}, {'format':1,'version':3,'build':99}]) {
      expect(source.parse(jsonEncode(value)),isNull);
    }
    final ends=_ends(r,DiagnosticSuboperation.updateReleaseParse);
    expect(ends.map((e)=>e.reason),[DiagnosticReason.unsupported,DiagnosticReason.unsupported,DiagnosticReason.decode,DiagnosticReason.decode]);
    expect(ends.take(2).every((e)=>e.outcome==DiagnosticOutcome.skipped),isTrue);_private(r);
  });
  test('direct parse retains throwing contract and check retains null fallback',()async{
    final r=componentRecording();final source=ReleaseFileSource(installedBuild:1,diagnostics:()=>r,fetch:(_)async=>'PRIVATE_BROKEN');
    expect(()=>source.parse('PRIVATE_BROKEN'),throwsFormatException);
    expect(()=>source.parse('{"format":1,"build":"PRIVATE","version":"PRIVATE"}'),throwsA(isA<TypeError>()));
    expect(await source.check(),isNull);
    expect(_ends(r,DiagnosticSuboperation.updateReleaseCheck).single.outcome,DiagnosticOutcome.failed);
    expect(_ends(r,DiagnosticSuboperation.updateReleaseParse).every((e)=>e.reason==DiagnosticReason.decode),isTrue);
    _private(r);
  });
  for(final entry in <(Object,DiagnosticOutcome,DiagnosticReason)>[
    (TimeoutException('PRIVATE'),DiagnosticOutcome.timedOut,DiagnosticReason.timeout),
    (CacheSearchException('no_space','PRIVATE_PATH'),DiagnosticOutcome.failed,DiagnosticReason.coreNoSpace),
    (CacheSearchException('cancelled','PRIVATE_KEY'),DiagnosticOutcome.cancelled,DiagnosticReason.coreCancelled),
    (StateError('PRIVATE'),DiagnosticOutcome.failed,DiagnosticReason.exception),
  ]) {
    test('fetch failure ${entry.$3.name} is observed before null fallback without parse',()async{
      final r=componentRecording();var calls=0;
      final source=ReleaseFileSource(installedBuild:1,diagnostics:()=>r,fetch:(_)async{calls++;throw entry.$1;});
      expect(await source.check(),isNull);expect(calls,1);
      expect(_ends(r,DiagnosticSuboperation.updateReleaseParse),isEmpty);
      for(final op in [DiagnosticSuboperation.updateReleaseCheck,DiagnosticSuboperation.updateReleaseFetch]) {
        final end=_ends(r,op).single;expect(end.outcome,entry.$2);expect(end.reason,entry.$3);
      }
      _private(r);
    });
  }
  for(final initiallyOff in [false,true]) {
    test('pending fetch freezes ${initiallyOff?'null':'A'} before replacement; independent parse uses B',()async{
      final a=componentRecording(),b=componentRecording(generation:2);DiagnosticRecorder? current=initiallyOff?null:a;
      final baseline=b.snapshot().records;final gate=Completer<String>();var calls=0;
      final source=ReleaseFileSource(installedBuild:1,platform:'linux',diagnostics:()=>current,fetch:(_){calls++;return gate.future;});
      final pending=source.check();await a.stop(drainBudget:Duration.zero);current=b;
      gate.complete(jsonEncode(_file));expect((await pending)?.build,98);expect(calls,1);
      expect(b.snapshot().records,baseline);
      expect(source.parse(jsonEncode(_file))?.build,98);
      expect(_ends(b,DiagnosticSuboperation.updateReleaseParse).single.flags[DiagnosticFlag.available],isTrue);_private(b);
    });
  }
  test('explicit null parse overrides live getter while later independent parse captures it',(){
    final r=componentRecording();final source=ReleaseFileSource(installedBuild:1,diagnostics:()=>r);final baseline=r.snapshot().records;
    expect(source.parse(jsonEncode(_file),diagnostics:()=>null)?.build,99);expect(r.snapshot().records,baseline);
    expect(source.parse(jsonEncode(_file))?.build,99);expect(_ends(r,DiagnosticSuboperation.updateReleaseParse),hasLength(1));
  });
  test('Linux factory forwards getter only to default release source and preserves debug override',(){
    final r=componentRecording();DiagnosticRecorder getter()=>r;
    final updates=linuxAppUpdates(openUrl:(_)async{},diagnostics:getter);addTearDown(updates.dispose);
    final source=updates.source as ReleaseFileSource;expect(source.platform,'linux');expect(source.diagnostics,same(getter));
    expect(source.parse(jsonEncode(_file))?.build,98);expect(_ends(r,DiagnosticSuboperation.updateReleaseParse),hasLength(1));
    final debug=_DebugSource();debugLinuxUpdateSource=debug;
    final overridden=linuxAppUpdates(openUrl:(_)async{},diagnostics:getter);addTearDown(overridden.dispose);
    expect(overridden.source,same(debug));_private(r);
  });
}
