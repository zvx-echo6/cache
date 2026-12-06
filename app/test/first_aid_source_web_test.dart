@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:cache/firstaid/first_aid_guides.dart';
import 'package:cache/net/web_link.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web/web.dart' as web;

class _Connection implements ConnectionProbe {
  _Connection(this.kind);
  final ConnectionKind kind;
  @override
  Future<ConnectionKind> current() async => kind;
  @override
  Stream<ConnectionKind> get changes => const Stream.empty();
}

void main() {
  final originalReporter = reportTestException;
  setUpAll(() {
    reportTestException = (details, description) {
      printOnFailure('${details.exceptionAsString()}\n${details.stack}');
      originalReporter(details, description);
    };
  });
  tearDownAll(() => reportTestException = originalReporter);
  late JSAny? originalOpen;
  late ConnectionProbe originalProbe;
  late List<String> opened;

  setUp(() {
    originalOpen = web.window.getProperty<JSAny?>('open'.toJS);
    originalProbe = WebLinks.probe;
    opened = [];
    web.window.setProperty(
      'open'.toJS,
      ((JSString url, JSString target, JSString features) {
        opened.add(url.toDart);
        return null;
      }).toJS,
    );
  });
  tearDown(() {
    web.window.setProperty('open'.toJS, originalOpen);
    WebLinks.probe = originalProbe;
  });

  testWidgets(
    'a guide source uses the default browser opener, not the native plugin',
    (tester) async {
      WebLinks.probe = _Connection(ConnectionKind.wifi);
      final guide = firstAidGuides.first;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.dark),
          home: FirstAidGuideScreen(guide: guide, canCall: false),
        ),
      );
      final source = find.byKey(const ValueKey('guide-source'));
      await tester.ensureVisible(source);
      await tester.tap(source);
      await tester.pumpAndSettle();
      expect(opened, [guide.url]);
    },
  );

  testWidgets(
    'an offline guide source stays in Cache and offers its copy action',
    (tester) async {
      WebLinks.probe = _Connection(ConnectionKind.none);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.dark),
          home: FirstAidGuideScreen(
            guide: firstAidGuides.first,
            canCall: false,
          ),
        ),
      );
      final source = find.byKey(const ValueKey('guide-source'));
      await tester.ensureVisible(source);
      await tester.tap(source);
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      expect(find.text("You're offline"), findsOneWidget);
      expect(find.text('Copy link'), findsOneWidget);
    },
  );
}
