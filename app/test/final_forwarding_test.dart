@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';
import 'package:cache/firstaid/cpr_metronome.dart';
import 'package:cache/firstaid/cpr_feedback.dart' show kCprChannel;
import 'package:cache/firstaid/cpr_prefs.dart';
import 'package:cache/firstaid/first_aid_screen.dart';
import 'package:cache/firstaid/tccc_model.dart';
import 'package:cache/firstaid/tccc_screen.dart';
import 'package:cache/settings/hub.dart';
import 'package:cache/theme.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../packages/cache_search/test/component_recording_fixture.dart';
import 'support/settings_rig.dart';
import 'support/cpr_fakes.dart';

class _Picker extends FilePickerPlatform {
  int calls = 0;
  int bytes = 0;
  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    Function(FilePickerStatus)? onFileSaving,
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    calls++;
    this.bytes = bytes.length;
    expect(fileName, 'TCCC-card.pdf');
    return null;
  }
}

List<DiagnosticRecord> _ends(DiagnosticRecorder r, DiagnosticSuboperation op) =>
    componentEnds(r).where((e) => e.suboperation == op).toList();
Future<void> _show(WidgetTester tester, Widget child) async {
  tester.view.physicalSize = const Size(1000, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(theme: buildTheme(CacheThemeId.light), home: child),
  );
}

Future<void> _stop(WidgetTester tester, DiagnosticRecorder recorder) async {
  await tester.pump();
  await tester.runAsync(
    () => recorder.stop(drainBudget: const Duration(seconds: 1)),
  );
}

void main() {
  testWidgets('lazy hub registry uses the current recorder across restart', (
    tester,
  ) async {
    final rig = await SettingsRig.create(tester);
    DiagnosticRecorder? current;
    final hub = SettingsHub(
      settings: rig.settings,
      policy: rig.policy,
      webSearch: rig.webSearch,
      storage: rig.storage,
      weather: rig.weather,
      diagnostics: () => current,
    );
    final registry = hub.apiKeys;
    addTearDown(registry.dispose);
    final a = componentRecording();
    current = a;
    await tester.runAsync(registry.rescan);
    expect(_ends(a, DiagnosticSuboperation.apiKeyRescan), isNotEmpty);
    await _stop(tester, a);
    final b = componentRecording(generation: 2);
    current = b;
    await tester.runAsync(registry.rescan);
    expect(identical(hub.apiKeys, registry), isTrue);
    expect(_ends(b, DiagnosticSuboperation.apiKeyRescan), isNotEmpty);
    await _stop(tester, b);
  });
  testWidgets('FirstAid route reaches both default CPR diagnostic owners', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('forwarding-cpr-');
    final prefs = CprPrefs(settingsDirOverride: dir);
    final r = componentRecording();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      kCprChannel,
      (_) async => null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        kCprChannel,
        null,
      ),
    );
    try {
      await _show(
        tester,
        FirstAidScreen(prefs: prefs, diagnostics: () => r, canCall: false),
      );
      await tester.tap(find.byKey(const ValueKey('first-aid-cpr')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cpr-start')));
      await tester.pump();
      expect(_ends(r, DiagnosticSuboperation.cprSessionStart), hasLength(1));
      expect(_ends(r, DiagnosticSuboperation.cprFeedbackBegin), hasLength(1));
      await tester.tap(find.byKey(const ValueKey('cpr-stop')));
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await _stop(tester, r);
    } finally {
      await tester.pumpWidget(const SizedBox());
      prefs.dispose();
      await tester.runAsync(() => dir.delete(recursive: true));
    }
  });
  testWidgets(
    'injected CPR metronome and feedback keep their own session source',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync(
        'forwarding-cpr-injected-',
      );
      final prefs = CprPrefs(settingsDirOverride: dir), clock = FakeClock();
      final feedback = FakeFeedback(clock);
      final own = componentRecording(),
          ignored = componentRecording(generation: 2);
      final metronome = CprMetronome(
        feedback: feedback,
        now: () => clock.now,
        timer: clock.timer,
        diagnostics: () => own,
      );
      try {
        await _show(
          tester,
          CprScreen(
            prefs: prefs,
            feedback: feedback,
            metronome: metronome,
            diagnostics: () => ignored,
            canCall: false,
          ),
        );
        await tester.tap(find.byKey(const ValueKey('cpr-start')));
        await tester.pump();
        expect(feedback.begins, 1);
        expect(
          _ends(own, DiagnosticSuboperation.cprSessionStart),
          hasLength(1),
        );
        expect(_ends(ignored, DiagnosticSuboperation.cprSessionStart), isEmpty);
        await tester.pumpWidget(const SizedBox());
        await _stop(tester, own);
        await _stop(tester, ignored);
      } finally {
        await tester.pumpWidget(const SizedBox());
        prefs.dispose();
        await tester.runAsync(() => dir.delete(recursive: true));
      }
    },
  );
  testWidgets(
    'FirstAid TCCC factory forwards store and default exporter with frozen receiver',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('forwarding-tccc-');
      final prefs = CprPrefs(settingsDirOverride: dir);
      final a = componentRecording(), b = componentRecording(generation: 2);
      DiagnosticRecorder? current = a;
      var switchOnRead = false;
      DiagnosticRecorder? get() {
        final r = current;
        if (switchOnRead) {
          current = b;
        }
        return r;
      }

      final old = FilePickerPlatform.instance;
      final picker = _Picker();
      FilePickerPlatform.instance = picker;
      try {
        await _show(tester, FirstAidScreen(prefs: prefs, diagnostics: get));
        await tester.tap(find.byKey(const ValueKey('tccc-cards')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump();
        final cards = tester.widget<TcccCardsScreen>(
          find.byType(TcccCardsScreen),
        );
        await tester.runAsync(cards.store.list);
        await tester.pump();
        expect(_ends(a, DiagnosticSuboperation.tcccList), isNotEmpty);
        await tester.tap(find.byKey(const ValueKey('tccc-new')));
        await tester.pumpAndSettle();
        final editor = tester.widget<TcccEditor>(find.byType(TcccEditor));
        switchOnRead = true;
        current = a;
        final result = await tester.runAsync(
          () => editor.exporter(TcccRecord.empty()),
        );
        expect(result, isFalse);
        expect(picker.calls, 1);
        expect(picker.bytes, greaterThan(100));
        expect(_ends(a, DiagnosticSuboperation.tcccPdfBuild), hasLength(1));
        expect(
          _ends(a, DiagnosticSuboperation.tcccPdfExport).single.outcome,
          DiagnosticOutcome.cancelled,
        );
        expect(_ends(b, DiagnosticSuboperation.tcccPdfBuild), isEmpty);
        await tester.pumpWidget(const SizedBox());
        await _stop(tester, a);
        await _stop(tester, b);
      } finally {
        FilePickerPlatform.instance = old;
        await tester.pumpWidget(const SizedBox());
        prefs.dispose();
        await tester.runAsync(() => dir.delete(recursive: true));
      }
    },
  );
}
