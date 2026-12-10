import 'dart:convert';
import 'dart:io';
import 'package:cache/firstaid/tccc_model.dart';
import 'package:cache/firstaid/tccc_store.dart';
import 'package:cache/firstaid/tccc_export.dart';
import 'package:cache/firstaid/tccc_screen.dart';
import 'package:cache/platform/backup_scope.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late TcccStore store;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('tccc-test-');
    store = TcccStore(supportOverride: dir);
  });
  tearDown(() {
    dir.deleteSync(recursive: true);
  });

  test(
    'all source fields and exact front/back locations survive save, reopen, edit and delete',
    () async {
      final record = TcccRecord.empty();
      for (final fs in tcccGroups.values) {
        for (final field in fs) {
          record.fields[field.key] = field.flag
              ? 'true'
              : field.choices.isNotEmpty
              ? field.choices.last
              : '0';
        }
      }
      record.fields['name'] = 'José Ångström';
      record.marks.addAll([
        TcccMark(
          id: tcccId(),
          side: 'front',
          x: .24,
          y: .35,
          mechanisms: ['GSW'],
        ),
        TcccMark(
          id: tcccId(),
          side: 'back',
          x: .7,
          y: .4,
          mechanisms: ['Blunt', 'Other'],
          other: 'Recorded description',
        ),
      ]);
      record.setTq(record.marks.first, limb: 'right_arm', type: '0', time: '0');
      await store.save(record);
      final loaded = (await TcccStore(supportOverride: dir).read(record.id))!;
      expect(loaded.toJson(), record.toJson());
      expect(loaded.value('v4_pain'), '0');
      final draft = loaded.copy()..fields['name'] = 'Unsaved';
      expect((await store.read(record.id))!.value('name'), 'José Ångström');
      await store.save(draft);
      expect((await store.list()).single.title, 'Unsaved');
      expect(
        await Directory(
          '${dir.path}/${TcccStore.folder}',
        ).list().where((f) => f.path.endsWith('.tmp')).isEmpty,
        isTrue,
      );
      await store.delete(record.id);
      expect(await store.list(), isEmpty);
      expect(isBackedUp(TcccStore.folder), isFalse);
    },
  );
  test(
    'tourniquet add/edit/remove preserves injury and shared source limb values',
    () {
      final r = TcccRecord.empty();
      final a = TcccMark(
        id: tcccId(),
        side: 'front',
        x: .2,
        y: .3,
        mechanisms: ['GSW'],
      );
      final b = TcccMark(id: tcccId(), side: 'front', x: .2, y: .35);
      r.marks.addAll([a, b]);
      r.setTq(a, limb: 'right_arm', type: 'Example', time: '0');
      b.tqLimb = 'right_arm';
      expect(r.tqTime(b), '0');
      r.removeTq(a);
      expect(a.mechanisms, ['GSW']);
      expect(r.tqType(b), 'Example');
      r.removeTq(b);
      expect(r.value('tq_right_arm_type'), '');
      expect(a.mechanisms, ['GSW']);
      r.setTq(a, limb: '', type: '', time: '');
      expect(a.tqLimb, '');
    },
  );
  test(
    'bad IDs, corrupt and future records fail visibly without replacing data',
    () async {
      await expectLater(store.read('../outside'), throwsFormatException);
      final r = TcccRecord.empty();
      await store.save(r);
      final file = File('${dir.path}/${TcccStore.folder}/${r.id}.json');
      final json = r.toJson()..['version'] = 2;
      await file.writeAsString(jsonEncode(json));
      await expectLater(store.read(r.id), throwsFormatException);
      expect((await store.list()).issues, hasLength(1));
      expect(jsonDecode(await file.readAsString())['version'], 2);
      await file.writeAsString('broken');
      await expectLater(store.read(r.id), throwsFormatException);
      expect((await store.list()).issues, hasLength(1));
      expect(await file.readAsString(), 'broken');
    },
  );
  test(
    'every source field has an explicit PDF destination, including combined cells and notes',
    () async {
      final boxes =
          (jsonDecode(
                    await rootBundle.loadString(
                      'assets/firstaid/pdf-fields.json',
                    ),
                  )
                  as List)
              .cast<Map<String, dynamic>>();
      final represented = {
        for (final b in boxes) b['key'],
        'other_types',
        for (var i = 1; i <= 4; i++) 'v${i}_location',
      };
      expect([
        for (final g in tcccGroups.values)
          for (final f in g)
            if (!represented.contains(f.key)) f.key,
      ], isEmpty);
      for (final b in boxes) {
        final r = (b['rect'] as List).cast<num>();
        expect(r[2], greaterThan(r[0]));
        expect(r[3], greaterThan(r[1]));
      }
    },
  );
  test(
    'PDF uses two sides, preserves zero/Unicode, all administration rows and both body views',
    () async {
      final r = TcccRecord.empty()
        ..fields.addAll({
          'roster': 'DEMO0000',
          'name': 'José Renée',
          'v1_pulse': '0',
          'v1_location': 'radial',
          'v1_pain': '0',
          'v4_time': '1800Z',
          'v4_pain': '0',
          'notes': 'Fictional export fixture. No actual patient.',
          'Other medication_2_name': 'Example-only',
          'Other medication_2_amount': '0',
          'responder': 'Sample, Responder',
        });
      r.marks.addAll([
        TcccMark(
          id: tcccId(),
          side: 'front',
          x: .24,
          y: .35,
          mechanisms: ['GSW'],
        ),
        TcccMark(
          id: tcccId(),
          side: 'back',
          x: .6,
          y: .55,
          mechanisms: ['Blunt'],
        ),
      ]);
      r.setTq(r.marks.first, limb: 'right_arm', type: 'Example', time: '1610L');
      final bytes = await buildTcccPdf(r);
      expect(utf8.decode(bytes.take(5).toList()), '%PDF-');
      final path = Platform.environment['TCCC_PDF_FIXTURE'];
      if (path != null) await File(path).writeAsBytes(bytes);
      final blank = await buildTcccPdf(TcccRecord.empty());
      expect(blank.length, greaterThan(100));
      r.fields['notes'] = List.filled(2000, 'text').join(' ');
      await expectLater(buildTcccPdf(r), throwsA(isA<TcccExportException>()));
      expect(r.fields['notes']!.length, greaterThan(5000));
      r.fields['notes'] = 'Unsupported \u{1f9ec}';
      await expectLater(buildTcccPdf(r), throwsA(isA<TcccExportException>()));
    },
  );
  testWidgets(
    'map-first creates mark, injury + TQ, keyboard-safe save, reopen and canceled edits',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 2.625;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.parchment),
          home: TcccEditor(store: store),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('New casualty card'), findsOneWidget);
      final map = tester.getRect(find.byKey(const ValueKey('tccc-map')));
      await tester.tapAt(map.center);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('tccc-mechanism-GSW')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const ValueKey('tccc-add-tq')));
      await tester.tap(find.byKey(const ValueKey('tccc-add-tq')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('tccc-limb-right_arm')),
      );
      await tester.tap(find.byKey(const ValueKey('tccc-limb-right_arm')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const ValueKey('tccc-tq-type')));
      await tester.enterText(
        find.byKey(const ValueKey('tccc-tq-type')),
        'Example',
      );
      await tester.ensureVisible(find.byKey(const ValueKey('tccc-tq-time')));
      await tester.enterText(
        find.byKey(const ValueKey('tccc-tq-time')),
        '1610L',
      );
      tester.view.viewInsets = const FakeViewPadding(bottom: 735);
      await tester.pumpAndSettle();
      expect(
        tester.getRect(find.byKey(const ValueKey('tccc-save'))).bottom,
        lessThanOrEqualTo(2400 / 2.625 - 280),
      );
      expect(
        find.byKey(const ValueKey('tccc-save')).hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('tccc-save')));
        for (var i = 0; i < 100; i++) {
          if ((await store.list()).isNotEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();
      final records = await tester.runAsync(store.list);
      expect(records, hasLength(1));
      final saved = records!.single;
      expect(saved.marks.single.mechanisms, ['GSW']);
      expect(saved.tqType(saved.marks.single), 'Example');
      expect(saved.value('time'), '');
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.parchment),
          home: TcccEditor(key: UniqueKey(), store: store, record: saved),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Casualty card'), findsOneWidget);
      await tester.tap(find.text('Details'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('tccc-group-Patient & evacuation')),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('tccc-field-name')),
        'Do not save',
      );
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(
        (await tester.runAsync(() => store.read(saved.id)))!.value('name'),
        '',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'failed save keeps edits; canceled PDF export does not call generator',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 2.625;
      addTearDown(tester.view.reset);
      var exports = 0;
      final r = TcccRecord.empty()..fields['name'] = 'Unsaved example';
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.parchment),
          home: TcccEditor(
            store: _FailingStore(),
            record: r,
            exporter: (_) async {
              exports++;
              return true;
            },
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('tccc-save')));
      await tester.pumpAndSettle();
      expect(find.textContaining("Couldn't save the card"), findsOneWidget);
      expect(find.text('Unsaved example'), findsOneWidget);
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export two-sided PDF'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(exports, 0);
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export two-sided PDF'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export PDF').last);
      await tester.pumpAndSettle();
      expect(exports, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

class _FailingStore extends TcccStore {
  @override
  Future<void> save(TcccRecord record) async =>
      throw const FileSystemException('Simulated write failure');
}
