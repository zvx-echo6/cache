@TestOn('browser')
library;

import 'package:cache/platform/app_recording.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'browser facade is unsupported without touching IO native or writer factories',
    (tester) async {
      var calls = 0;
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
      expect(recording.status.phase, AppRecordingPhase.unsupported);
      expect(
        recording.canStart || recording.canStop || recording.canShare,
        isFalse,
      );
      expect(calls, 0);
      recording.dispose();
    },
  );
}
