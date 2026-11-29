import 'dart:io';
import 'dart:convert';
import 'package:cache/firstaid/tccc_model.dart';
import 'package:cache/firstaid/tccc_store.dart';
import 'package:cache/firstaid/tccc_screen.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'shot_kit.dart';

class _Loaded extends TcccStore {
  _Loaded(this.loaded);
  final TcccListing loaded;
  @override
  Future<TcccListing> list() async => loaded;
}

void main() {
  setUpAll(loadShotFonts);
  testWidgets('TCCC review repair renders', (tester) async {
    final dir = Directory.systemTemp.createTempSync('tccc-review-shots-');
    final store = TcccStore(supportOverride: dir);
    final good = TcccRecord.empty()..fields['name'] = 'Readable sample';
    final bad = TcccRecord.empty(), future = TcccRecord.empty();
    final listing = await tester.runAsync(() async {
      await store.save(good);
      await File(
        '${dir.path}/${TcccStore.folder}/${bad.id}.json',
      ).writeAsString('broken');
      await File(
        '${dir.path}/${TcccStore.folder}/${future.id}.json',
      ).writeAsString(jsonEncode(future.toJson()..['version'] = 999));
      return store.list();
    });
    Future<void> shot(String name) async {
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(tester.takeException(), isNull);
      await snap(tester, 'tccc-review', name);
    }

    phone(tester, size: const Size(1080 / 2.625, 2400 / 2.625), ratio: 2.625);
    await tester.pumpWidget(
      shotApp(
        TcccCardsScreen(store: _Loaded(listing!)),
        theme: CacheThemeId.parchment,
      ),
    );
    await tester.pumpAndSettle();
    await shot('01-readable-cards-with-warning');
    final r = TcccRecord.empty();
    final a = TcccMark(
      id: tcccId(),
      side: 'front',
      x: .24,
      y: .35,
      mechanisms: ['GSW'],
    );
    final b = TcccMark(
      id: tcccId(),
      side: 'front',
      x: .26,
      y: .38,
      mechanisms: ['Blunt'],
    );
    r.marks.addAll([a, b]);
    r.setTq(a, limb: 'right_arm', type: 'Recorded type', time: '0');
    r.setTq(b, limb: 'right_arm', type: 'Recorded type', time: '0');
    await tester.pumpWidget(
      shotApp(
        TcccEditor(key: UniqueKey(), store: store, record: r),
        theme: CacheThemeId.parchment,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ActionChip).last);
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('tccc-tq-type'));
    await tester.ensureVisible(input);
    await tester.enterText(input, 'Distinct typed detail');
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('tccc-tq-conflict')));
    await tester.pumpAndSettle();
    await shot('02-conflict-visible');
    await tester.ensureVisible(input);
    await tester.pumpAndSettle();
    await shot('03-conflicting-text-retained');
    final legacy = r.toJson()..remove('tq_origins');
    final l = TcccRecord.fromJson(legacy);
    l.removeTq(l.marks.last);
    l.setTq(l.marks.first, limb: 'left_arm', type: 'Recorded type', time: '0');
    await tester.pumpWidget(
      shotApp(
        TcccEditor(key: UniqueKey(), store: store, record: l),
        theme: CacheThemeId.parchment,
      ),
    );
    await shot('04-retained-values-review');
    await tester.pumpWidget(const SizedBox.shrink());
    dir.deleteSync(recursive: true);
  });
}
