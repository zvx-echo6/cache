import 'dart:convert';
import 'package:cache/firstaid/tccc_details.dart';
import 'package:cache/firstaid/tccc_export.dart';
import 'package:cache/firstaid/tccc_model.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _removedKeys = [
  'roster',
  'last4',
  'responder_last4',
  'service',
  'unit',
  'mechanism_Artillery',
  'mechanism_Grenade',
  'mechanism_IED',
  'mechanism_Landmine',
  'mechanism_RPG',
  'other_Combat pill pack',
];

TcccRecord _oldCard() => TcccRecord.empty()
  ..fields.addAll({
    'name': 'Sample, Older',
    'roster': 'OLD-ROSTER-1',
    'last4': '1234',
    'responder_last4': '5678',
    'service': 'Example service',
    'unit': 'Example unit',
    'mechanism_IED': 'true',
    'other_Combat pill pack': 'true',
  })
  ..marks.add(
    TcccMark(
      id: tcccId(),
      side: 'front',
      x: .3,
      y: .4,
      mechanisms: ['IED', 'GSW'],
    ),
  );

Future<void> _openDetails(WidgetTester tester, TcccRecord r) async {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 2.625;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(CacheThemeId.parchment),
      home: TcccDetailsScreen(record: r),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('removed fields and causes are absent from the editor definitions', () {
    final keys = {
      for (final g in tcccGroups.values)
        for (final f in g) f.key,
    };
    for (final k in _removedKeys) {
      expect(keys.contains(k), isFalse, reason: k);
    }
    expect(tcccMechanisms, ['Blunt', 'Burn', 'Fall', 'GSW', 'MVC', 'Other']);
    expect(keys.contains('name'), isTrue);
    expect(keys.contains('responder'), isTrue);
  });

  testWidgets('editor shows no removed field and no Older card details on a new card', (
    tester,
  ) async {
    await _openDetails(tester, TcccRecord.empty());
    expect(find.text('Older card details'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('tccc-group-Patient & evacuation')));
    await tester.pumpAndSettle();
    for (final label in ['Battle roster number', 'Last 4', 'Service', 'Unit']) {
      expect(find.text(label), findsNothing, reason: label);
    }
    expect(find.text('Known drug allergies'), findsOneWidget);
  });

  testWidgets('old card keeps roster/IED values and shows them under Older card details', (
    tester,
  ) async {
    final r = _oldCard();
    final reloaded = TcccRecord.fromJson(
      jsonDecode(jsonEncode(r.toJson())) as Map<String, dynamic>,
    );
    expect(reloaded.value('roster'), 'OLD-ROSTER-1');
    expect(reloaded.marks.single.mechanisms, ['IED', 'GSW']);
    await _openDetails(tester, reloaded);
    final tile = find.byKey(const ValueKey('tccc-older-details'));
    await tester.scrollUntilVisible(tile, 300);
    expect(find.text('Older card details'), findsOneWidget);
    expect(find.text('OLD-ROSTER-1'), findsNothing); // collapsed
    await tester.tap(find.text('Older card details'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('OLD-ROSTER-1'), 200);
    expect(find.text('Battle roster number'), findsOneWidget);
    expect(find.text('OLD-ROSTER-1'), findsOneWidget);
    expect(find.text('IED'), findsOneWidget);
  });

  testWidgets('applying details keeps the stored old values', (tester) async {
    final r = _oldCard();
    TcccRecord? applied;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => applied = await Navigator.of(context)
                .push<TcccRecord>(
                  MaterialPageRoute(
                    builder: (_) => TcccDetailsScreen(record: r),
                  ),
                ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tccc-apply-details')));
    await tester.pumpAndSettle();
    expect(applied!.value('roster'), 'OLD-ROSTER-1');
    expect(applied!.value('unit'), 'Example unit');
    expect(applied!.value('mechanism_IED'), 'true');
  });

  test('PDF export leaves removed boxes blank even with old data', () async {
    final r = _oldCard();
    // Anything written would be checked: too long or unprintable text would throw.
    r.fields['roster'] = List.filled(2000, 'text').join(' ');
    r.fields['unit'] = 'Unsupported \u{1f9ec}';
    r.fields['service'] = List.filled(2000, 'text').join(' ');
    final bytes = await buildTcccPdf(r);
    expect(utf8.decode(bytes.take(5).toList()), '%PDF-');
    // Same notes limit still applies to fields that remain on the form.
    r.fields['notes'] = List.filled(2000, 'text').join(' ');
    await expectLater(buildTcccPdf(r), throwsA(isA<TcccExportException>()));
  });
}
