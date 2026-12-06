@TestOn('browser')
library;

import 'package:cache/platform/app_recording.dart';
import 'package:cache/platform/app_recording_web.dart' show debugWebRecordingTransport;
import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/src/core_transport.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _HostTransport implements CoreTransport {
  final calls = <String>[];
  bool recording = false;
  @override
  Future<dynamic> call(String op, Map<String, dynamic> args) async {
    calls.add(op);
    if (op == 'recording.start') recording = true;
    if (op == 'recording.stop') recording = false;
    return {'schema': 1, 'phase': recording ? 'recording' : 'off', 'failure': 'none',
      'sessions': 0, 'has_loss': false, 'native_available': false,
      'can_start': !recording, 'can_stop': recording, 'can_share': false};
  }
  @override
  Future<void> close() async {}
}

void main() {
  testWidgets(
    'browser facade controls the host without touching IO native or writer factories',
    (tester) async {
      var calls = 0;
      final host = _HostTransport();
      debugWebRecordingTransport = host;
      addTearDown(() => debugWebRecordingTransport = null);
      final recording = createAppRecording(
        policy: AppRecordingPolicy.candidate(),
        build: 65,
        platform: DiagnosticPlatform.browser,
        supportPath: () async {
          calls++;
          throw StateError('not local');
        },
        tempPath: () async {
          calls++;
          throw StateError('no temp');
        },
        nativeEndpoint: () {
          calls++;
          throw StateError('no native');
        },
        writerFactory: (p, l) {
          calls++;
          throw StateError('no writer');
        },
      );
      late BuildContext context;
      await tester.pumpWidget(
        Builder(
          builder: (c) {
            context = c;
            return const SizedBox();
          },
        ),
      );
      await recording.prepare();
      await recording.start();
      await recording.stop();
      expect(await recording.export(), isNull);
      await recording.share(context);
      await recording.save();
      recording.onSharingSignal(<String, dynamic>{});
      expect(recording.currentRecorder, isNull);
      expect(recording.status.phase, AppRecordingPhase.off);
      expect(recording.canStart, isTrue);
      expect(recording.canStop || recording.canShare, isFalse);
      expect(host.calls, containsAll(['recording.prepare', 'recording.start', 'recording.stop', 'recording.export']));
      expect(calls, 0);
      recording.dispose();
    },
  );
}
