import 'dart:io';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:cache/layout/layout_state.dart';
import 'package:cache/layout/modules.dart';
import 'package:cache/screens/settings/more_modules_page.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late LayoutState layout;

  Future<LayoutState> open() async {
    final l = LayoutState(settingsDirOverride: dir);
    await l.init();
    return l;
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('module-switches');
    layout = await open();
  });
  tearDown(() {
    layout.dispose();
    dir.deleteSync(recursive: true);
  });

  test('an unreadable layout holds sharing and preserves the Groups choice', () async {
    layout.seedModules({OptionalModule.groups});
    final file = File('${dir.path}/layout.json');
    final saved = file.readAsStringSync();
    // Parsing fails after the module list would have been read.
    const broken = '{"modulesOn":["ask"],"shortcuts":true}';
    file.writeAsStringSync(broken);
    await layout.reload();
    expect(layout.optionalOn(OptionalModule.groups), isTrue);
    expect(layout.groupsOffAtStart, isTrue);
    final reopened = await open();
    expect(reopened.groupsOffAtStart, isTrue);
    reopened.seedModules({OptionalModule.ask});
    expect(reopened.modulesSeeded, isFalse);
    expect(reopened.optionalOn(OptionalModule.groups), isTrue);
    expect(file.readAsStringSync(), broken);
    file.writeAsStringSync(saved);
    await reopened.reload();
    expect(reopened.groupsOffAtStart, isNull);
    expect(reopened.modulesSeeded, isTrue);
    expect(reopened.optionalOn(OptionalModule.groups), isTrue);
    reopened.dispose();
  });

  test('engine startup distinguishes an absent layout from a path it cannot read', () async {
    expect(layout.groupsOffAtStart, isNull);
    Directory('${dir.path}/layout.json').createSync();
    final reopened = await open();
    expect(reopened.groupsOffAtStart, isTrue);
    reopened.dispose();

    final path = '${dir.path}/unavailable';
    File(path).createSync();
    final unavailable = LayoutState(settingsDirOverride: Directory(path));
    expect(unavailable.groupsOffAtStart, isTrue);
    await expectLater(unavailable.init(), throwsA(isA<FileSystemException>()));
    expect(unavailable.groupsOffAtStart, isTrue);
    File(path).deleteSync();
    await unavailable.reload();
    expect(unavailable.groupsOffAtStart, isNull);
    unavailable.dispose();
  });

  test('before the first decision every module is on and nothing is hidden', () {
    expect(layout.modulesSeeded, isFalse);
    expect(layout.activeModules, ModuleId.values);
    expect(layout.pinned, [ModuleId.ask, ModuleId.maps, ModuleId.library]);
  });

  test('a fresh install starts Ask, Groups and Videos off; Ask leaves the bar', () {
    layout.seedModules(modulesInUse(modelOnDevice: false, anyGroup: false, videosInUse: false));
    expect(layout.modulesSeeded, isTrue);
    expect(layout.optionalOnCount, 0);
    expect(layout.moduleOn(ModuleId.ask), isFalse);
    expect(layout.moduleOn(ModuleId.videos), isFalse);
    expect(layout.moduleOn(ModuleId.maps), isTrue);
    expect(layout.moduleOn(ModuleId.settings), isTrue);
    expect(layout.activeModules, isNot(contains(ModuleId.ask)));
    expect(layout.pinned, [ModuleId.maps, ModuleId.library]);
    expect(layout.barFull, isFalse);
  });

  test('an existing install keeps on what has data or is in use', () {
    layout.seedModules(modulesInUse(modelOnDevice: true, anyGroup: true, videosInUse: false));
    expect(layout.optionalOn(OptionalModule.ask), isTrue);
    expect(layout.optionalOn(OptionalModule.groups), isTrue);
    expect(layout.optionalOn(OptionalModule.videos), isFalse);
    expect(layout.pinned, [ModuleId.ask, ModuleId.maps, ModuleId.library]);
  });

  test('seeding happens once', () {
    layout.seedModules({});
    layout.seedModules({OptionalModule.ask});
    expect(layout.optionalOn(OptionalModule.ask), isFalse);
  });

  test('turning a module on takes the free bar spot; with none free it is only in the Modules list', () {
    layout.seedModules({});
    layout.setOptionalOn(OptionalModule.ask, true);
    expect(layout.pinned, contains(ModuleId.ask));
    expect(layout.barFull, isTrue);
    layout.setOptionalOn(OptionalModule.videos, true);
    expect(layout.activeModules, contains(ModuleId.videos));
    expect(layout.pinned, isNot(contains(ModuleId.videos)));
  });

  test('turning a module off hides it from the list and the bar', () {
    layout.seedModules({OptionalModule.ask, OptionalModule.videos});
    layout.setOptionalOn(OptionalModule.ask, false);
    expect(layout.activeModules, isNot(contains(ModuleId.ask)));
    expect(layout.pinned, isNot(contains(ModuleId.ask)));
  });

  test('Groups has its own tile in Modules and takes the free bar spot when it is turned on; off hides both', () {
    layout.seedModules({});
    expect(layout.activeModules.contains(ModuleId.groups), isFalse);
    layout.setOptionalOn(OptionalModule.groups, true);
    expect(layout.optionalOn(OptionalModule.groups), isTrue);
    expect(layout.activeModules.contains(ModuleId.groups), isTrue);
    expect(layout.pinned, [ModuleId.maps, ModuleId.library, ModuleId.groups]);
    layout.setOptionalOn(OptionalModule.groups, false);
    expect(layout.activeModules.contains(ModuleId.groups), isFalse);
    expect(layout.pinned, [ModuleId.maps, ModuleId.library]);
  });

  test('the switches are kept across a restart', () async {
    layout.seedModules({OptionalModule.groups});
    final again = await open();
    expect(again.modulesSeeded, isTrue);
    expect(again.optionalOn(OptionalModule.groups), isTrue);
    expect(again.optionalOn(OptionalModule.ask), isFalse);
    again.dispose();
  });

  testWidgets('More modules: three switches, the note, and a switch turns a module on', (tester) async {
    layout.seedModules({});
    final asked = <OptionalModule>[];
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark),
      home: MoreModulesPage(layout: layout, beforeOn: (c, o) async { asked.add(o); return true; }),
    ));
    for (final o in OptionalModule.values) {
      expect(find.byKey(ValueKey('module-switch-${o.name}')), findsOneWidget);
    }
    expect(find.text(kCoreModulesNote), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('module-switch-videos')));
    await tester.pump();
    expect(asked, [OptionalModule.videos]);
    expect(layout.optionalOn(OptionalModule.videos), isTrue);
  });

  testWidgets('More modules: a refused confirm leaves the module off', (tester) async {
    layout.seedModules({OptionalModule.groups});
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: MoreModulesPage(layout: layout, beforeOff: (c, o) async => false)));
    await tester.tap(find.byKey(const ValueKey('module-switch-groups')));
    await tester.pump();
    expect(layout.optionalOn(OptionalModule.groups), isTrue);
  });

  testWidgets('Groups off: the sheet says exactly what it does, and stops sharing only after Turn off', (tester) async {
    layout.seedModules({OptionalModule.groups});
    var stopped = 0;
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: buildMoreModulesPage(layout: layout, stopSharing: () async => stopped++)));
    await tester.tap(find.byKey(const ValueKey('module-switch-groups')));
    await tester.pumpAndSettle();
    expect(find.text(kGroupsOffConfirm), findsOneWidget);
    expect(kGroupsOffConfirm, contains('You stay in your groups'));
    await tester.tap(find.byKey(const ValueKey('groups-off-cancel')));
    await tester.pumpAndSettle();
    expect(stopped, 0);
    expect(layout.optionalOn(OptionalModule.groups), isTrue);
    await tester.tap(find.byKey(const ValueKey('module-switch-groups')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('groups-off-go')));
    await tester.pumpAndSettle();
    expect(stopped, 1);
    expect(layout.optionalOn(OptionalModule.groups), isFalse);
  });

  testWidgets('Groups on sets up sharing', (tester) async {
    layout.seedModules({});
    var setUp = 0;
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: buildMoreModulesPage(layout: layout, setUpSharing: () async => setUp++)));
    await tester.tap(find.byKey(const ValueKey('module-switch-groups')));
    await tester.pump();
    expect(setUp, 1);
    expect(layout.optionalOn(OptionalModule.groups), isTrue);
  });

  testWidgets('Groups off that the engine refuses says why, and the switch stays on', (tester) async {
    layout.seedModules({OptionalModule.groups});
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: buildMoreModulesPage(layout: layout, stopSharing: () async => throw const CacheSearchException('refused', 'the disk is full'))));
    await tester.tap(find.byKey(const ValueKey('module-switch-groups')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('groups-off-go')));
    await tester.pumpAndSettle();
    expect(find.text('Groups could not be turned off: the disk is full. Try again.'), findsOneWidget);
    expect(layout.optionalOn(OptionalModule.groups), isTrue);
  });

  testWidgets('Groups on that the engine refuses says why, and the switch stays off; the switch moves only after the engine took it', (tester) async {
    layout.seedModules({});
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: buildMoreModulesPage(layout: layout, setUpSharing: () async => throw const CacheSearchException('refused', 'Reticulum is not running'))));
    await tester.tap(find.byKey(const ValueKey('module-switch-groups')));
    await tester.pumpAndSettle();
    expect(find.text('Groups could not be turned on: Reticulum is not running. Try again.'), findsOneWidget);
    expect(layout.optionalOn(OptionalModule.groups), isFalse);
    var onWhenAsked = true;
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.dark), home: buildMoreModulesPage(layout: layout, setUpSharing: () async => onWhenAsked = layout.optionalOn(OptionalModule.groups))));
    await tester.tap(find.byKey(const ValueKey('module-switch-groups')));
    await tester.pumpAndSettle();
    expect(onWhenAsked, isFalse, reason: 'the engine is told before the switch moves');
    expect(layout.optionalOn(OptionalModule.groups), isTrue);
  });
}
