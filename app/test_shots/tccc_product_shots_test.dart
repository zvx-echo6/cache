import 'dart:io';
import 'package:cache/firstaid/tccc_model.dart';
import 'package:cache/firstaid/tccc_screen.dart';
import 'package:cache/firstaid/tccc_store.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'shot_kit.dart';

void main() {
  setUpAll(loadShotFonts);
  testWidgets('TCCC actual product renders', (tester) async {
    final dir = Directory.systemTemp.createTempSync('tccc-shots-');
    final store = TcccStore(supportOverride: dir);
    Future<void> shot(String name) async {
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(tester.takeException(), isNull);
      await snap(tester, 'tccc-product', name);
    }

    phone(tester, size: const Size(1080 / 2.625, 2400 / 2.625), ratio: 2.625);
    await tester.pumpWidget(
      shotApp(TcccEditor(store: store), theme: CacheThemeId.parchment),
    );
    await shot('01-new-card');
    final r = TcccRecord.empty();
    r.marks.add(
      TcccMark(
        id: tcccId(),
        side: 'front',
        x: .24,
        y: .35,
        mechanisms: ['GSW'],
      ),
    );
    r.setTq(
      r.marks.first,
      limb: 'right_arm',
      type: 'Example TQ',
      time: '1610L',
    );
    await tester.pumpWidget(
      shotApp(
        TcccEditor(key: UniqueKey(), store: store, record: r),
        theme: CacheThemeId.parchment,
      ),
    );
    await shot('02-saved-card');
    await tester.tap(find.byType(ActionChip).first);
    await tester.pumpAndSettle();
    await shot('03-injury-and-tourniquet');
    await tester.ensureVisible(find.byKey(const ValueKey('tccc-tq-time')));
    await tester.pumpAndSettle();
    await shot('04-tourniquet-scrolled');
    await tester.pumpWidget(const SizedBox.shrink());
    dir.deleteSync(recursive: true);
  });
}
