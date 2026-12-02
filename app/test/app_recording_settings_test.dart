@TestOn('vm')
library;

import 'dart:io';
import 'dart:convert';
import 'dart:ui' as ui;
import 'package:cache/platform/app_recording_base.dart';
import 'package:cache/screens/settings/storage_page.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache/theme.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class UiRecording extends AppRecording {
  int starts = 0, stops = 0, shares = 0, saves = 0, prepares = 0;
  AppRecordingPhase phase = AppRecordingPhase.off;
  bool loss = false;
  @override
  DiagnosticRecorder? get currentRecorder => null;
  @override
  AppRecordingStatus get status => AppRecordingStatus(
    phase: phase,
    failure: AppRecordingFailure.none,
    sessions: starts,
    hasLoss: loss,
  );
  @override
  bool get canStart => phase == AppRecordingPhase.off;
  @override
  bool get canStop => phase == AppRecordingPhase.recording;
  @override
  bool get canShare => starts > 0;
  @override
  Future<void> prepare() async {
    prepares++;
  }

  @override
  Future<void> start() async {
    starts++;
    phase = AppRecordingPhase.recording;
    notifyListeners();
  }

  @override
  Future<void> stop() async {
    stops++;
    phase = AppRecordingPhase.stillStopping;
    loss = true;
    notifyListeners();
  }

  @override
  Future<DiagnosticExportBundle?> export() async => null;
  @override
  Future<void> share(BuildContext context) async {
    expect(context.mounted, isTrue);
    shares++;
  }

  @override
  Future<void> save() async { saves++; }

  @override
  void onSharingSignal(Object? status) {}
}

final _surface = GlobalKey();
Future<void> _picture(WidgetTester tester, String name) async {
  const output = String.fromEnvironment('RECORDING_PICTURES');
  if (output.isEmpty) return;
  await tester.pumpAndSettle();
  final surface =
      _surface.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await surface.toImage();
    try {
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      await File('$output/$name.png').writeAsBytes(bytes.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

void main() {
  setUpAll(() async {
    const font = String.fromEnvironment('RECORDING_FONT');
    if (font.isEmpty) return;
    final loader = FontLoader('Roboto')
      ..addFont(
        Future.value(ByteData.sublistView(File(font).readAsBytesSync())),
      );
    await loader.load();
    final material = File(
      '${File(font).parent.path}/MaterialIcons-Regular.otf',
    );
    if (await material.exists()) {
      final icons = FontLoader('MaterialIcons')
        ..addFont(
          Future.value(ByteData.sublistView(await material.readAsBytes())),
        );
      await icons.load();
    }
    final config =
        jsonDecode(File('.dart_tool/package_config.json').readAsStringSync())
            as Map;
    final pkg = (config['packages'] as List).cast<Map>().firstWhere(
      (p) => p['name'] == 'material_symbols_icons',
    );
    final root = File(
      '.dart_tool/package_config.json',
    ).absolute.uri.resolve("${pkg['rootUri']}/");
    final bytes = File.fromUri(
      root.resolve('lib/fonts/MaterialSymbolsOutlined.ttf'),
    ).readAsBytesSync();
    final symbols = FontLoader(
      'packages/material_symbols_icons/MaterialSymbolsOutlined',
    )..addFont(Future.value(ByteData.sublistView(bytes)));
    await symbols.load();
  });
  testWidgets(
    'Advanced has separate technical actions and honest still-stopping/loss status',
    (tester) async {
      tester.view.physicalSize = const Size(1000, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final recording = UiRecording();
      final settings = AppSettings();
      await tester.pumpWidget(
        RepaintBoundary(
          key: _surface,
          child: MaterialApp(
            theme: buildTheme(CacheThemeId.light).copyWith(
              textTheme: buildTheme(
                CacheThemeId.light,
              ).textTheme.apply(fontFamily: 'Roboto'),
              primaryTextTheme: buildTheme(
                CacheThemeId.light,
              ).primaryTextTheme.apply(fontFamily: 'Roboto'),
            ),
            home: IndexingSpeedPage(settings: settings, recording: recording),
          ),
        ),
      );
      await tester.pump();
      expect(recording.prepares, 1);
      await _picture(tester, "off");
      expect(find.byKey(const ValueKey('log-share')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('technical-recording-start')));
      await tester.pump();
      expect(recording.starts, 1);
      await _picture(tester, "recording");
      expect(find.textContaining('Native details unavailable'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('technical-recording-stop')));
      await tester.pump();
      expect(recording.stops, 1);
      await _picture(tester, "still-stopping");
      expect(find.textContaining('Still stopping'), findsOneWidget);
      expect(
        find.textContaining('Some events omitted or not saved'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('technical-recording-save')));
      await tester.pump();
      expect(recording.saves, 1);
      await tester.tap(find.byKey(const ValueKey('technical-recording-share')));
      await tester.pump();
      expect(recording.shares, 1);
      await tester.pumpWidget(const SizedBox());
      recording.dispose();
      settings.dispose();
    },
  );
  testWidgets(
    'unsupported facade has no actionable technical recording controls',
    (tester) async {
      tester.view.physicalSize = const Size(1000, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final recording = UiRecording()..phase = AppRecordingPhase.unsupported;
      final settings = AppSettings();
      await tester.pumpWidget(
        RepaintBoundary(
          key: _surface,
          child: MaterialApp(
            theme: buildTheme(CacheThemeId.light).copyWith(
              textTheme: buildTheme(
                CacheThemeId.light,
              ).textTheme.apply(fontFamily: 'Roboto'),
              primaryTextTheme: buildTheme(
                CacheThemeId.light,
              ).primaryTextTheme.apply(fontFamily: 'Roboto'),
            ),
            home: IndexingSpeedPage(settings: settings, recording: recording),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Not available in this browser'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('technical-recording-start')));
      await tester.pump();
      expect(recording.starts, 0);
      await tester.pumpWidget(const SizedBox());
      recording.dispose();
      settings.dispose();
    },
  );
}
