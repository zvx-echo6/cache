import 'dart:convert';
import 'dart:io';
import 'package:cache/firstaid/tccc_model.dart';
import 'package:cache/firstaid/tccc_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:cache/firstaid/tccc_screen.dart';
import 'package:cache/firstaid/tccc_details.dart';
import 'package:cache/theme.dart';

TcccMark mark() =>
    TcccMark(id: tcccId(), side: 'front', x: .2, y: .35, mechanisms: ['GSW']);
void main() {
  test('moving a mark-owned tourniquet clears the unreferenced old limb', () {
    final r = TcccRecord.empty();
    final m = mark();
    r.marks.add(m);
    r.setTq(m, limb: 'right_arm', type: 'Recorded type', time: '0');
    r.setTq(m, limb: 'left_arm', type: 'Recorded type', time: '0');
    expect(r.value('tq_right_arm_type'), '');
    expect(r.value('tq_right_arm_time'), '');
    expect(r.value('tq_left_arm_type'), 'Recorded type');
    expect(r.value('tq_left_arm_time'), '0');
    expect(m.mechanisms, ['GSW']);
  });
  test(
    'a second mark cannot silently overwrite distinct details on the same limb',
    () {
      final r = TcccRecord.empty();
      final a = mark(), b = mark();
      r.marks.addAll([a, b]);
      r.setTq(a, limb: 'right_arm', type: 'First recorded type', time: '1600L');
      final before = jsonEncode(r.toJson());
      expect(
        () => r.setTq(
          b,
          limb: 'right_arm',
          type: 'Distinct recorded type',
          time: '1700L',
        ),
        throwsA(isA<Exception>()),
      );
      expect(jsonEncode(r.toJson()), before);
    },
  );
  test(
    'mixed valid corrupt future cards retain readable cards and untouched unreadable files',
    () async {
      final dir = Directory.systemTemp.createTempSync('tccc-review-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = TcccStore(supportOverride: dir);
      final valid = TcccRecord.empty()..fields['name'] = 'Readable sample';
      await store.save(valid);
      final bad = TcccRecord.empty(), future = TcccRecord.empty();
      final badFile = File('${dir.path}/${TcccStore.folder}/${bad.id}.json'),
          futureFile = File(
            '${dir.path}/${TcccStore.folder}/${future.id}.json',
          );
      await badFile.writeAsString('broken');
      final futureText = jsonEncode(future.toJson()..['version'] = 999);
      await futureFile.writeAsString(futureText);
      final cards = await store.list();
      expect(cards.map((r) => r.id), [valid.id]);
      expect(cards.issues.map((i) => i.id).toSet(), {bad.id, future.id});
      expect(await badFile.readAsString(), 'broken');
      expect(await futureFile.readAsString(), futureText);
    },
  );
  test(
    'move and removal preserve other references and manual or legacy source TQs',
    () {
      final r = TcccRecord.empty();
      final a = mark(), b = mark();
      r.marks.addAll([a, b]);
      r.setTq(a, limb: 'right_arm', type: 'Original', time: '0');
      r.setTq(b, limb: 'right_arm', type: 'Original', time: '0');
      r.setTq(a, limb: 'left_arm', type: 'Original', time: '0');
      expect(r.tqType(b), 'Original');
      expect(r.value('tq_right_arm_time'), '0');
      r.setTq(b, limb: 'left_arm', type: 'Original', time: '0');
      expect(r.value('tq_right_arm_type'), '');
      r.canonicalTqEdited(
        'tq_left_arm_type',
      ); // deliberate manual same-value edit relinquishes ownership
      final warning = r.setTq(
        a,
        limb: 'right_arm',
        type: 'Original',
        time: '0',
      );
      expect(warning, isNull); // b still references left
      r.removeTq(b);
      expect(r.value('tq_left_arm_type'), 'Original');
      expect(r.tqReviewLimbs, contains('left_arm'));
      final legacy = r.toJson()
        ..remove('tq_origins')
        ..remove('tq_review_limbs');
      final reopened = TcccRecord.fromJson(legacy);
      final m = reopened.marks.first;
      expect(
        reopened.setTq(m, limb: 'right_leg', type: 'Original', time: '0'),
        isNotNull,
      );
      expect(reopened.value('tq_right_arm_type'), 'Original');
      expect(reopened.tqReviewLimbs, contains('right_arm'));
    },
  );
  test(
    'ownership survives reopening and conflicting shared edits mutate nothing',
    () {
      final r = TcccRecord.empty();
      final a = mark(), b = mark();
      r.marks.addAll([a, b]);
      r.setTq(a, limb: 'right_arm', type: 'Original', time: '0');
      r.setTq(b, limb: 'right_arm', type: 'Original', time: '0');
      final reopened = r.copy();
      final before = jsonEncode(reopened.toJson());
      expect(
        () => reopened.setTq(
          reopened.marks.first,
          limb: 'right_arm',
          type: 'Changed',
          time: '0',
        ),
        throwsA(isA<TcccTqConflict>()),
      );
      expect(jsonEncode(reopened.toJson()), before);
      reopened.setTq(
        reopened.marks.first,
        limb: 'left_arm',
        type: 'Original',
        time: '0',
      );
      reopened.setTq(
        reopened.marks.last,
        limb: 'left_arm',
        type: 'Original',
        time: '0',
      );
      expect(reopened.value('tq_right_arm_type'), '');
    },
  );
  testWidgets(
    'explicit same-value canonical edit invalidates ownership on apply',
    (tester) async {
      final r = TcccRecord.empty();
      final m = mark();
      r.marks.add(m);
      r.setTq(m, limb: 'right_arm', type: 'Original', time: '0');
      TcccRecord? applied;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.parchment),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                applied = await Navigator.of(context).push<TcccRecord>(
                  MaterialPageRoute(
                    builder: (_) =>
                        TcccDetailsScreen(record: r, openGroup: 'Tourniquets'),
                  ),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('tccc-field-tq_right_arm_type'));
      await tester.ensureVisible(input);
      await tester.tap(input);
      await tester.enterText(input, 'Original');
      await tester.tap(find.byKey(const ValueKey('tccc-apply-details')));
      await tester.pumpAndSettle();
      expect(applied!.tqOrigins.containsKey('right_arm'), isFalse);
      expect(r.tqOrigins.containsKey('right_arm'), isTrue);
      expect(
        applied!.setTq(
          applied!.marks.single,
          limb: 'left_arm',
          type: 'Original',
          time: '0',
        ),
        isNotNull,
      );
      expect(applied!.value('tq_right_arm_type'), 'Original');
    },
  );
  testWidgets(
    'mixed unreadable cards show warning while valid card stays openable',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('tccc-list-ui-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = TcccStore(supportOverride: dir);
      final r = TcccRecord.empty()..fields['name'] = 'Readable sample';
      await tester.runAsync(() => store.save(r));
      final bad = TcccRecord.empty(), future = TcccRecord.empty();
      await tester.runAsync(() async {
        await File(
          '${dir.path}/${TcccStore.folder}/${bad.id}.json',
        ).writeAsString('broken');
        await File(
          '${dir.path}/${TcccStore.folder}/${future.id}.json',
        ).writeAsString(jsonEncode(future.toJson()..['version'] = 999));
      });
      final listing = await tester.runAsync(store.list);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.parchment),
          home: TcccCardsScreen(store: _ListingStore(listing!)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('tccc-read-warning')), findsOneWidget);
      expect(find.textContaining('2 cards'), findsOneWidget);
      expect(find.text('Readable sample'), findsOneWidget);
      expect(find.textContaining('No cards yet'), findsNothing);
      await tester.tap(find.text('Readable sample'));
      await tester.pumpAndSettle();
      expect(find.text('Casualty card'), findsOneWidget);
      expect(
        await tester.runAsync(
          () => File(
            '${dir.path}/${TcccStore.folder}/${bad.id}.json',
          ).readAsString(),
        ),
        'broken',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'conflicting typed details remain visible and cannot silently save',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('tccc-conflict-ui-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = TcccStore(supportOverride: dir);
      final r = TcccRecord.empty();
      final a = mark(), b = mark();
      r.marks.addAll([a, b]);
      r.setTq(a, limb: 'right_arm', type: 'Original', time: '0');
      r.setTq(b, limb: 'right_arm', type: 'Original', time: '0');
      await tester.runAsync(() => store.save(r));
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 2.625;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.parchment),
          home: TcccEditor(store: store, record: r),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ActionChip).last);
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('tccc-tq-type'));
      await tester.ensureVisible(input);
      await tester.enterText(input, 'Distinct typed detail');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('tccc-tq-conflict')), findsOneWidget);
      expect(
        (tester.widget<TextField>(input).controller!).text,
        'Distinct typed detail',
      );
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('tccc-save')).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('tccc-save')));
      await tester.pumpAndSettle();
      expect(
        (await tester.runAsync(
          () => store.read(r.id),
        ))!.value('tq_right_arm_type'),
        'Original',
      );
      expect(
        (tester.widget<TextField>(input).controller!).text,
        'Distinct typed detail',
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('tccc-use-recorded-tq')),
      );
      await tester.tap(find.byKey(const ValueKey('tccc-use-recorded-tq')));
      await tester.pumpAndSettle();
      expect((tester.widget<TextField>(input).controller!).text, 'Original');
      expect(find.byKey(const ValueKey('tccc-tq-conflict')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

class _ListingStore extends TcccStore {
  _ListingStore(this.listing);
  final TcccListing listing;
  @override
  Future<TcccListing> list() async => listing;
}
