import 'dart:convert';
import 'dart:io';
import 'package:cache/firstaid/first_aid_guides.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'three supplied guides preserve the exact approved copy and age boundaries',
    () {
      final approved =
          (jsonDecode(
                    File(
                      'test/fixtures/firstaid-approved-20261129.json',
                    ).readAsStringSync(),
                  )
                  as Map)['guides']
              as List;
      expect(firstAidGuides.take(5).map((g) => g.title), [
        'Severe bleeding',
        'Stroke',
        'Heart attack',
        'Heat illness',
        'Poisoning',
      ]);
      expect(firstAidGuides.length, 8);
      for (final raw in approved) {
        final g = firstAidGuides.singleWhere((g) => g.title == raw['title']);
        expect(g.subtitle, raw['subtitle']);
        expect(g.emergency, raw['emergency']);
        expect(g.signs, raw['signs']);
        expect(g.actions, raw['actions']);
        expect(g.source, raw['source']);
        expect(g.url, raw['url']);
        expect(g.isEmergency, raw['emergencyGuide']);
        expect(g.actionsHeading, raw['actionsHeading'] ?? 'What to do');
        expect(g.numberedActions, raw['numberedActions'] ?? true);
      }
      for (final g in firstAidGuides.take(5)) {
        expect(g.isEmergency, isTrue);
        expect(g.numberedActions, isTrue);
        expect(g.actionsHeading, 'What to do');
      }
    },
  );

  testWidgets(
    'kit is static preparation with neutral intro and no emergency action even on a phone',
    (tester) async {
      final kit = firstAidGuides.singleWhere((g) => !g.isEmergency);
      var dials = 0;
      final theme = buildTheme(CacheThemeId.parchment);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: FirstAidGuideScreen(
            guide: kit,
            canCall: true,
            openDialer: () async {
              dials++;
              return true;
            },
          ),
        ),
      );
      expect(find.byKey(const ValueKey('guide-call')), findsNothing);
      final intro = tester.widget<Text>(find.text(kit.emergency));
      expect(intro.style!.color, theme.extension<CacheTokens>()!.text);
      expect(find.text(kit.actionsHeading), findsOneWidget);
      expect(find.text(kit.actions.first), findsOneWidget);
      expect(find.text('•'), findsWidgets);
      final scroll = tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position;
      scroll.jumpTo(scroll.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.text(kit.actions.last), findsOneWidget);
      expect(find.byType(Checkbox), findsNothing);
      expect(find.byType(Switch), findsNothing);
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(dials, 0);
    },
  );

  for (final title in ['Choking: adults and children', 'Choking: infants']) {
    testWidgets(
      '$title retains emergency action and distinct supplied care steps',
      (tester) async {
        final g = firstAidGuides.singleWhere((g) => g.title == title);
        var dials = 0;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(CacheThemeId.parchment),
            home: FirstAidGuideScreen(
              guide: g,
              canCall: true,
              openDialer: () async {
                dials++;
                return true;
              },
            ),
          ),
        );
        expect(find.byKey(const ValueKey('guide-call')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('guide-call')));
        await tester.pump();
        expect(dials, 1);
        expect(find.text(g.signs.first), findsOneWidget);
        final scroll = tester
            .state<ScrollableState>(find.byType(Scrollable).first)
            .position;
        scroll.jumpTo(scroll.maxScrollExtent);
        await tester.pumpAndSettle();
        expect(find.text(g.actions.last), findsOneWidget);
        expect(find.text('${g.actions.length}.'), findsOneWidget, reason: 'the number hangs beside the step');
        expect(find.byKey(const ValueKey('guide-start-cpr')), findsNothing, reason: 'no CPR button unless the screen can open it');
        expect(find.byKey(const ValueKey('guide-source')), findsOneWidget);
      },
    );
  }
}
