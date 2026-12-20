import 'dart:async';
import 'dart:io';

import 'package:cache/notebook/notebook_state.dart';
import 'package:cache/platform/device_lock.dart';
import 'package:cache/platform/fresh_auth.dart';
import 'package:cache/platform/owner_check.dart';
import 'package:cache/screens/notebooks/notebook_editor.dart';
import 'package:cache/screens/notebooks/icon_picker.dart' show MapIconSetup;
import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/sharing/group_share_choices.dart';
import 'package:cache/sharing/groups_models.dart';
import 'package:cache/sharing/link_inbox.dart';
import 'package:cache/sharing/link_scan.dart';
import 'package:cache/sharing/link_url.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache/theme.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'browse/fakes.dart' show testPolicy;
import 'support/file_recovery_fake.dart';
import 'support/notebook_fake.dart';
import 'support/sharing_host_fake.dart';
import 'support/sync_fake.dart';

const _family = 'family';
const _portable = 'portable-journal';
const _code = 'CACHE-AAAA-BBBB-CCCC-DDDD-EEEE-FFFF-GGGG-HHHH-II';

class _ChoicesEngine extends FakeSync {
  bool widening = true;
  bool stale = false;
  int previews = 0;
  bool notebookKindOn = true;
  bool excludeNotebook = false;
  bool noGroups = false;
  bool refuseChoices = false;
  String? refuseWrite;
  final modelChoices = <String, bool>{};
  final writes = <(String, Map<String, Object?>)>[];

  Map<String, dynamic> state(String group) => {
    'group': group,
    'roster_version': 4,
    'kinds': [
      for (final kind in ['models', 'notebooks'])
        {
          'kind': kind,
          'enabled': kind == 'notebooks' && notebookKindOn,
          'selection_generation': 'generation',
          'inventory_available': true,
          'items': <Object?>[],
          'item_choices': <String, bool>{
            if (kind == 'models') ...modelChoices,
            if (kind == 'notebooks' && excludeNotebook) _portable: false,
          },
          'include_private': <String>[],
          'settings_mode': 'Off',
          'settings': <String>[],
          'key_names': <String>[],
        },
    ],
  };

  @override
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, Object?> args = const {},
  ]) async {
    switch (method) {
      case 'group_snapshot':
      case 'group_changes_since':
        return {'enabled': true, 'state': 'unavailable'};
      case 'groups':
        return {
          'groups': [
            if (!noGroups) {'group': _family, 'name': 'Family'},
          ],
        };
      case 'group_share_state':
        if (refuseChoices) {
          throw const CacheSearchException('forbidden', 'Choices unavailable');
        }
        return state(args['group'] as String);
      case 'group_share_preview':
        return {
          'group': args['group'],
          'kind': args['kind'],
          'enabled': (args['draft'] as Map)['enabled'],
          'roster_version': 4,
          'selection_generation': 'generation',
          'items': <Object?>[],
          'total_bytes': 0,
          'new_items_included': true,
          'places_warning': false,
          'widening': widening,
          'preview': 'preview-${++previews}',
        };
      case 'group_share_commit':
      case 'group_share_narrow':
        writes.add((method, Map.of(args)));
        if (refuseWrite case final code?) {
          throw CacheSearchException(code, 'Try again');
        }
        if (stale) {
          stale = false;
          throw const CacheSearchException('stale', 'Preview again');
        }
        return state(args['group'] as String);
      default:
        return super.call(method, args);
    }
  }
}

class _OneUseHost extends FakeSharingHost {
  _OneUseHost() : super(table: const {});

  final engine = _ChoicesEngine();
  final fresh = {'server-proof'};
  int consumed = 0;
  bool stopped = false;
  bool starting = false;

  void takeProof(Object? token) {
    if (!fresh.remove(token)) {
      throw const CacheSearchException(
        'proof_required',
        'Supply a fresh password proof',
      );
    }
    consumed++;
  }

  @override
  Future<dynamic> call(String op, Map<String, dynamic> args) async {
    if (op == 'sharing.state') {
      return {
        ...((await super.call(op, args)) as Map),
        'group_exchange': true,
        'sharing_configured': true,
        if (stopped || starting) 'running': false,
        if (starting) 'starting': true,
      };
    }
    if (op == 'sharing.notebook_identity') return {'sync_id': _portable};
    if (op == 'sharing.group_presence') return {'has_groups': !engine.noGroups};
    final method = args['method'];
    if (op == 'sharing.link_start' ||
        (op == 'sharing.call' && method == 'link_code')) {
      takeProof(args['fresh']);
    }
    if (op == 'sharing.call' &&
        method is String &&
        (method == 'groups' || method.startsWith('group_'))) {
      final body = (args['args'] as Map).cast<String, Object?>();
      if (method == 'group_share_commit') {
        expect(body, isNot(contains('owner_checked')));
        expect(args, isNot(contains('fresh_ok')));
        takeProof(args['fresh']);
        return engine.call(method, {...body, 'owner_checked': true});
      }
      if (method == 'group_recovery_restore' && args['fresh'] != null) {
        expect(body['reshare'], isTrue);
        takeProof(args['fresh']);
      }
      return engine.call(method, body);
    }
    return super.call(op, args);
  }
}

class _NotebookBackend extends FakeNotebookBackend {
  _NotebookBackend({this.requireFresh});

  final void Function(Object?)? requireFresh;

  @override
  Future<Map<String, dynamic>> call(
    String op, [
    Map<String, dynamic> args = const {},
  ]) {
    if (op == 'group_sync_identities') {
      return Future.value({
        'identities': [
          for (final book in notebooks)
            {'local_id': book['id'], 'sync_id': _portable},
        ],
      });
    }
    if (op == 'notebook_save' && args['private'] == false) {
      requireFresh?.call(args['fresh']);
    }
    return super.call(op, args);
  }
}

class _Scanner implements LinkScanner {
  late void Function(String) read;

  @override
  Widget view({
    required void Function(String) onText,
    required void Function(ScanProblem) onProblem,
  }) {
    read = onText;
    return const SizedBox.expand();
  }

  @override
  Future<void> openSettings() async {}
}

Future<SharingState> _phone(
  _ChoicesEngine engine, {
  bool flag = true,
  bool groupsOff = false,
  bool stoppedWithGroup = false,
}) async {
  final dir = Directory.systemTemp.createTempSync('a2-phone');
  if (stoppedWithGroup) {
    final store = Directory('${dir.path}/sync')..createSync();
    File('${store.path}/groups.json').writeAsStringSync('{"groups":[{}]}');
  }
  final sharing = SharingState(
    policy: testPolicy(),
    supportDir: () async => dir,
    kinds: const [],
    opener: (_) async => engine,
    groupExchange: flag,
    groupsOffAtStart: () => groupsOff,
    reticulum: false,
    log: (_) {},
  );
  addTearDown(() {
    sharing.dispose();
    dir.deleteSync(recursive: true);
  });
  if (!stoppedWithGroup) await sharing.setUp();
  return sharing;
}

Future<GroupShareKindChoices> _models(SharingState sharing) async =>
    (await sharing.groupShareChoices(_family)).kinds[GroupSyncKind.models]!;

Future<SharingState> _phoneWidget(
  WidgetTester tester,
  _ChoicesEngine engine, {
  bool flag = true,
}) async => (await tester.runAsync(() => _phone(engine, flag: flag)))!;

Future<void> _settleLink(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 300));
  }
}

void main() {
  testWidgets('browser restore sends one-use proof only for re-sharing files', (tester) async {
    final engine = FileRecoveryFake(DateTime.now)
      ..hold('linked:local', 'Linked file', 'Deleted by Tablet')
      ..hold('group:local', 'Local group copy', 'Deleted by Jo · Family', reshares: false)
      ..hold('group:reshare', 'Shared group copy', 'Deleted by Jo · Family', reshares: true);
    final host = _OneUseHost()..enabled = true;
    host.engine.fileRecovery = engine.call;
    final sharing = SharingState(
      policy: testPolicy(), supportDir: () async => Directory.systemTemp, kinds: const [], remote: host,
    );
    addTearDown(sharing.dispose);
    await tester.runAsync(sharing.init);

    Future<OwnerProof?> unexpectedProof() async => fail('a local restore does not use owner proof');
    expect((await sharing.restoreFileHold('linked:local', reshares: false, askOwner: unexpectedProof))?['ok'], isTrue);
    expect((await sharing.restoreFileHold('group:local', reshares: false, askOwner: unexpectedProof))?['ok'], isTrue);
    expect(host.consumed, 0);
    expect(await sharing.restoreFileHold('group:reshare', reshares: true, askOwner: () async => const OwnerProof()), isNull);
    expect(engine.rows.single['key'], 'group:reshare');
    final result = await sharing.restoreFileHold(
      'group:reshare', reshares: true, askOwner: () async => const OwnerProof(fresh: 'server-proof'),
    );
    expect(result?['ok'], isTrue);
    expect(host.consumed, 1);
    expect(engine.rows, isEmpty);
  });

  test('one owner check and one exact commit for repeated Add taps', () async {
    final engine = _ChoicesEngine();
    final sharing = await _phone(engine);
    final items = {'removed': false};
    final preview = await sharing.previewGroupShare(
      _family,
      GroupSyncKind.models,
      GroupShareDraft(enabled: true, items: items),
      basis: await _models(sharing),
    );
    final check = Completer<OwnerProof?>();
    var prompts = 0;
    Future<OwnerProof?> ask() {
      prompts++;
      return check.future;
    }

    final first = sharing.commitGroupShare(preview, askOwner: ask);
    final repeated = sharing.commitGroupShare(preview, askOwner: ask);
    expect(identical(first, repeated), isTrue);
    await Future<void>.value();
    expect(prompts, 1);
    expect(engine.writes, isEmpty);
    // The displayed draft owns its choices through the owner prompt.
    items['removed'] = true;
    check.complete(const OwnerProof());
    expect((await first).outcome, GroupShareOutcome.applied);
    expect((await repeated).outcome, GroupShareOutcome.applied);
    expect(
      (await sharing.commitGroupShare(
        preview,
        askOwner: () async => fail('a completed preview cannot prompt again'),
      )).outcome,
      GroupShareOutcome.applied,
    );
    final (method, args) = engine.writes.single;
    expect(method, 'group_share_commit');
    expect(args['owner_checked'], true);
    expect(args['preview'], preview.token);
    expect((args['draft'] as Map)['items'], {'removed': false});
  });

  for (final absent in [false, true]) {
    test(
      'a ${absent ? 'missing screen lock' : 'cancelled check'} commits nothing',
      () async {
        final engine = _ChoicesEngine();
        final sharing = await _phone(engine);
        final preview = await sharing.previewGroupShare(
          _family,
          GroupSyncKind.models,
          GroupShareDraft(enabled: true),
          basis: await _models(sharing),
        );
        final result = await sharing.commitGroupShare(
          preview,
          askOwner: () async {
            if (absent) sharing.groupWideningScreenLockAbsent();
            return null;
          },
        );
        expect(result.outcome, GroupShareOutcome.noProof);
        expect(engine.writes, isEmpty);
        expect(
          sharing.groupWideningBlockedReason,
          absent ? kSharingScreenLockRequired : null,
        );
      },
    );
  }

  test('fix round: a stale preview reapplies only the edited choice', () async {
    final engine = _ChoicesEngine()
      ..stale = true
      ..modelChoices['x'] = true;
    final sharing = await _phone(engine);
    final preview = await sharing.previewGroupShare(
      _family,
      GroupSyncKind.models,
      GroupShareDraft(enabled: false, items: {'x': true, 'y': true}),
      basis: await _models(sharing),
    );
    var prompts = 0;
    final result = await sharing.commitGroupShare(
      preview,
      askOwner: () async {
        prompts++;
        engine.modelChoices['x'] = false;
        return const OwnerProof();
      },
    );
    expect(result.outcome, GroupShareOutcome.stale);
    expect(result.preview!.token, isNot(preview.token));
    expect(result.preview!.draft.items, {'x': false, 'y': true});
    expect(engine.previews, 2);
    expect(engine.writes, hasLength(1));
    expect(prompts, 1);
  });

  for (final refusal in ['proof_required', 'fresh_auth_required']) {
    test(
      '$refusal returns a fresh preview without retrying the write',
      () async {
        final engine = _ChoicesEngine()..refuseWrite = refusal;
        final sharing = await _phone(engine);
        final preview = await sharing.previewGroupShare(
          _family,
          GroupSyncKind.models,
          GroupShareDraft(enabled: true),
          basis: await _models(sharing),
        );
        final result = await sharing.commitGroupShare(
          preview,
          askOwner: () async => const OwnerProof(),
        );
        expect(result.outcome, GroupShareOutcome.noProof);
        expect(result.preview!.token, isNot(preview.token));
        expect(engine.previews, 2);
        expect(engine.writes, hasLength(1));
      },
    );
  }

  test('a refused basis lookup during narrowing becomes an outcome', () async {
    final engine = _ChoicesEngine();
    final sharing = await _phone(engine);
    final basis = await _models(sharing);
    engine.refuseChoices = true;
    final result = await sharing.narrowGroupShare(
      _family,
      GroupSyncKind.models,
      GroupShareDraft(enabled: true, items: {'item': false}),
      basis: basis,
    );
    expect(result.outcome, GroupShareOutcome.unavailable);
    expect(engine.writes, isEmpty);
  });

  test('Off and narrowing call the narrow API without a proof', () async {
    final engine = _ChoicesEngine()..widening = false;
    final sharing = await _phone(engine);
    final state = await sharing.groupShareChoices(_family);
    expect(state.kinds[GroupSyncKind.notebooks]!.draft.enabled, isTrue);
    final preview = await sharing.previewGroupShare(
      _family,
      GroupSyncKind.models,
      GroupShareDraft(enabled: true, items: {'item': false}),
      basis: state.kinds[GroupSyncKind.models]!,
    );
    expect(
      (await sharing.commitGroupShare(
        preview,
        askOwner: () async => fail('narrowing cannot prompt'),
      )).outcome,
      GroupShareOutcome.applied,
    );
    expect(
      (await sharing.narrowGroupShare(
        _family,
        GroupSyncKind.models,
        GroupShareDraft(enabled: false),
        basis: preview.basis,
      )).outcome,
      GroupShareOutcome.applied,
    );
    expect(engine.writes.map((write) => write.$1), [
      'group_share_narrow',
      'group_share_narrow',
    ]);
    expect(
      engine.writes.every((write) => !write.$2.containsKey('owner_checked')),
      isTrue,
    );
    expect(engine.previews, 1);
  });

  test(
    'browser sends the fresh proof on the commit and a fake server consumes it once',
    () async {
      final host = _OneUseHost()..enabled = true;
      final sharing = SharingState(
        policy: testPolicy(),
        supportDir: () async => Directory.systemTemp,
        kinds: const [],
        remote: host,
        log: (_) {},
      );
      addTearDown(sharing.dispose);
      await sharing.init();
      final draft = GroupShareDraft(enabled: true);
      final preview = await sharing.previewGroupShare(
        _family,
        GroupSyncKind.models,
        draft,
        basis: await _models(sharing),
      );
      expect(
        (await sharing.commitGroupShare(
          preview,
          askOwner: () async => const OwnerProof(),
        )).outcome,
        GroupShareOutcome.noProof,
      );
      Future<OwnerProof> ask() async => const OwnerProof(fresh: 'server-proof');
      expect(
        (await sharing.commitGroupShare(preview, askOwner: ask)).outcome,
        GroupShareOutcome.applied,
      );
      final next = await sharing.previewGroupShare(
        _family,
        GroupSyncKind.models,
        draft,
        basis: await _models(sharing),
      );
      final refused = await sharing.commitGroupShare(next, askOwner: ask);
      expect(refused.outcome, GroupShareOutcome.noProof);
      expect(refused.preview!.token, isNot(next.token));
      expect(host.consumed, 1);
      expect(host.engine.writes, hasLength(1));
    },
  );

  testWidgets(
    'browser link code and link start each send a one-use password proof',
    (tester) async {
      final host = _OneUseHost()..enabled = true;
      final sharing = SharingState(
        policy: testPolicy(),
        supportDir: () async => Directory.systemTemp,
        kinds: const [],
        remote: host,
        log: (_) {},
      );
      addTearDown(sharing.dispose);
      await tester.runAsync(sharing.init);
      const first = OwnerProof(fresh: 'server-proof');
      expect(await sharing.linkCode(proof: first), isNotEmpty);
      await expectLater(
        sharing.link(_code, proof: first),
        throwsA(
          isA<CacheSearchException>().having(
            (e) => e.code,
            'code',
            'proof_required',
          ),
        ),
      );
      host.fresh.add('next-proof');
      final linked = sharing.link(
        _code,
        proof: const OwnerProof(fresh: 'next-proof'),
      );
      await _settleLink(tester);
      expect((await linked).peer, 'peer1');
      expect(host.consumed, 2);
    },
  );

  testWidgets(
    'browser notebook Private off carries a fresh proof on the metadata write',
    (tester) async {
      final host = _OneUseHost()..enabled = true;
      final sharing = SharingState(
        policy: testPolicy(),
        supportDir: () async => Directory.systemTemp,
        kinds: const [],
        remote: host,
        log: (_) {},
      );
      addTearDown(sharing.dispose);
      await tester.runAsync(sharing.init);
      final backend = _NotebookBackend(requireFresh: host.takeProof);
      final notebook = NotebookState(
        backend: backend,
        mediaDir: () async => Directory.systemTemp,
      );
      addTearDown(notebook.dispose);
      await notebook.start();
      final before = notebook.notebooks.single;
      final book = await notebook.saveNotebook(
        id: before.id,
        def: before.def,
        private: true,
      );
      backend.calls.clear();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.dark),
          home: NotebookEditor(
            notebook: notebook,
            existing: book,
            sharing: sharing,
            serverPassword: (_) async =>
                const FreshAuthAnswer(FreshAuthOutcome.ok, 'server-proof'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Shared with Family when not private.'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('notebook-private')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('notebook-save')));
      await tester.pumpAndSettle();
      expect(backend.calls, isNot(contains('notebook_save')));
      await tester.enterText(
        find.byKey(const ValueKey('owner-password')),
        'test-password',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('owner-confirm')));
      await tester.pumpAndSettle();
      expect(notebook.notebooks.single.private, isFalse);
      expect(host.consumed, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'cancelled owner proof prevents code generation and Nearby discovery',
    (tester) async {
      final engine = _ChoicesEngine();
      final sharing = await _phoneWidget(tester, engine);
      var prompts = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.dark),
          home: SharingPage(
            sharing: sharing,
            confirmLock: (_, _) async {
              prompts++;
              return DeviceLockResult.cancelled;
            },
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('show-code')));
      await _settleLink(tester);
      expect(prompts, 1);
      expect(
        engine.calls,
        isNot(anyOf(contains('link_code'), contains('pairing_open'))),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final path in ['paste', 'scan', 'deep link']) {
    testWidgets('$path asks once before a link can start', (tester) async {
      final engine = _ChoicesEngine();
      final sharing = await _phoneWidget(tester, engine);
      final inbox = LinkInbox();
      final scanner = _Scanner();
      final proof = Completer<DeviceLockResult>();
      var prompts = 0;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        return call.method == 'Clipboard.getData' ? {'text': _code} : null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.dark),
          home: SharingPage(
            sharing: sharing,
            inbox: inbox,
            scanner: scanner,
            confirmLock: (_, _) {
              prompts++;
              return proof.future;
            },
          ),
        ),
      );
      if (path == 'deep link') {
        inbox.offer(buildLinkUrl(_code));
      } else {
        await tester.tap(find.text('Enter a link code'));
      }
      await tester.pumpAndSettle();
      if (path == 'scan') {
        await tester.tap(find.byKey(const ValueKey('scan-code')));
        await tester.pumpAndSettle();
        scanner.read(buildLinkUrl(_code));
      } else {
        if (path == 'paste') {
          await tester.tap(find.text('Paste'));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.widgetWithText(FilledButton, 'Link'));
      }
      await _settleLink(tester);
      expect(prompts, 1);
      expect(engine.calls, isNot(contains('link')));
      proof.complete(
        path == 'deep link' ? DeviceLockResult.cancelled : DeviceLockResult.ok,
      );
      await _settleLink(tester);
      if (path == 'deep link') {
        expect(engine.calls, isNot(contains('link')));
      } else {
        expect(engine.argsOf['link']!.single['code'], _code);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      inbox.dispose();
    });
  }

  testWidgets(
    'fix round: one owner check covers the code page and one Nearby link',
    (tester) async {
      tester.view.physicalSize = const Size(900, 2200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final engine = _ChoicesEngine()
        ..nearbyDevices.add({'id': 'neighbor', 'name': 'Desk'});
      final sharing = await _phoneWidget(tester, engine);
      var prompts = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.dark),
          home: SharingPage(
            sharing: sharing,
            confirmLock: (_, _) async {
              prompts++;
              return DeviceLockResult.ok;
            },
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('show-code')));
      await _settleLink(tester);
      expect(
        engine.calls.where((method) => method == 'link_code'),
        hasLength(1),
      );
      final link = find.byKey(const ValueKey('nearby-link-neighbor'));
      await tester.tap(link);
      await _settleLink(tester);
      expect(engine.argsOf['nearby_link'], hasLength(1));
      engine.nearbyState = {
        'state': 'words',
        'name': 'Desk',
        'words': ['maple', 'river', 'seven'],
      };
      await _settleLink(tester);
      final confirm = find.byKey(const ValueKey('nearby-confirm'));
      await tester.tap(confirm);
      await _settleLink(tester);
      expect(engine.argsOf['nearby_answer']!.single, {'ok': true});
      expect(prompts, 1);
      engine.nearbyState = {'state': 'dropped', 'reason': 'timeout'};
      await _settleLink(tester);
      expect(link.hitTestable(), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final scenario in [
    'groups off',
    'refused choices',
    'stopped host',
    'stopped phone',
    'starting host',
    'unloaded host',
    'unloaded empty host',
    'cancel',
    'no groups',
  ]) {
    testWidgets('fix round: Private off with $scenario', (tester) async {
      final browser = [
        'refused choices',
        'stopped host',
        'starting host',
        'unloaded host',
        'unloaded empty host',
      ].contains(scenario);
      final empty =
          scenario == 'no groups' || scenario == 'unloaded empty host';
      final host = _OneUseHost()
        ..stopped = scenario == 'stopped host'
        ..starting = scenario == 'starting host';
      host.engine.refuseChoices = scenario == 'refused choices';
      host.engine.noGroups = empty;
      final engine = _ChoicesEngine()
        ..noGroups = scenario == 'no groups'
        ..refuseChoices = scenario == 'refused choices';
      final sharing = browser
          ? SharingState(
              policy: testPolicy(),
              supportDir: () async => Directory.systemTemp,
              kinds: const [],
              remote: host,
            )
          : (await tester.runAsync(
              () => _phone(
                engine,
                stoppedWithGroup: scenario == 'stopped phone',
                groupsOff:
                    scenario == 'groups off' ||
                    scenario == 'cancel' ||
                    scenario == 'no groups',
              ),
            ))!;
      if (browser) {
        addTearDown(sharing.dispose);
        if (!scenario.startsWith('unloaded')) {
          await tester.runAsync(sharing.init);
        }
      }
      final backend = _NotebookBackend(
        requireFresh: browser && !empty ? host.takeProof : null,
      );
      final notebook = NotebookState(
        backend: backend,
        mediaDir: () async => Directory.systemTemp,
      );
      addTearDown(notebook.dispose);
      await notebook.start();
      final before = notebook.notebooks.single;
      final book = await notebook.saveNotebook(
        id: before.id,
        def: before.def,
        private: true,
      );
      backend.calls.clear();
      var prompts = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.dark),
          home: NotebookEditor(
            notebook: notebook,
            existing: book,
            sharing: sharing,
            confirmLock: (_, _) async {
              prompts++;
              return scenario == 'cancel'
                  ? DeviceLockResult.cancelled
                  : DeviceLockResult.ok;
            },
            serverPassword: (_) async {
              prompts++;
              return const FreshAuthAnswer(FreshAuthOutcome.ok, 'server-proof');
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (scenario == 'stopped phone') {
        expect(sharing.running, isFalse);
        final recipients = await tester.runAsync(
          () => sharing.publicNotebookRecipients(
            savedPlaces: false,
            origin: null,
            portableId: () async =>
                fail('A stopped engine uses stored group presence'),
          ),
        );
        expect(recipients, isNull);
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
      }
      final subtitle = find.textContaining(
        'may be shared with your groups when Groups is on',
      );
      final warnedBeforeSave = subtitle.evaluate().isNotEmpty;
      await tester.tap(find.byKey(const ValueKey('notebook-private')));
      await tester.pump();
      final save = find.byKey(const ValueKey('notebook-save'));
      if (scenario == 'stopped phone') {
        await tester.runAsync(() async {
          tester.widget<TextButton>(save).onPressed!();
          await Future<void>.delayed(const Duration(milliseconds: 40));
        });
      } else {
        await tester.tap(save);
      }
      await tester.pumpAndSettle();
      if (browser && !empty) {
        expect(find.byKey(const ValueKey('owner-password')), findsOneWidget);
        await tester.enterText(
          find.byKey(const ValueKey('owner-password')),
          'test-password',
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('owner-confirm')));
        await tester.pumpAndSettle();
      }
      expect(prompts, empty ? 0 : 1);
      expect(warnedBeforeSave, !empty);
      expect(notebook.notebooks.single.private, scenario == 'cancel');
      if (scenario != 'cancel') {
        expect(
          tester
              .widget<TextButton>(find.byKey(const ValueKey('notebook-save')))
              .onPressed,
          isNull,
        );
      }
      expect(
        backend.calls.where((op) => op == 'notebook_save'),
        hasLength(scenario == 'cancel' ? 0 : 1),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('fix round: Save is enabled again if the color question throws', (
    tester,
  ) async {
    final notebook = NotebookState(
      backend: _NotebookBackend(),
      mediaDir: () async => Directory.systemTemp,
    );
    addTearDown(notebook.dispose);
    await notebook.start();
    final before = notebook.notebooks.single;
    final book = await notebook.saveNotebook(
      id: before.id,
      def: before.def.copyWith(color: 'blue'),
    );
    await notebook.saveEntry(
      notebookId: book.id,
      occurredAt: '2026-12-19',
      title: 'Colored place',
      props: {'color': 'green'},
    );
    // The editor can be built above the navigator, where asking a dialog fails.
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(CacheThemeId.dark),
        builder: (_, _) => Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (_) => NotebookEditor(
                notebook: notebook,
                existing: book,
                icons: MapIconSetup.fixed(),
              ),
            ),
          ],
        ),
      ),
    );
    final color = find.byKey(const ValueKey('nb-color-purple'));
    await tester.ensureVisible(color);
    await tester.tap(color);
    await tester.pumpAndSettle();
    final save = find.byKey(const ValueKey('notebook-save'));
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(tester.widget<TextButton>(save).onPressed, isNotNull);
    expect(tester.takeException(), isNull);
    expect(notebook.notebooks.single.def.color, 'blue');
  });

  test('flag off leaves linking alone and blocks group choice calls', () async {
    final engine = _ChoicesEngine();
    final sharing = await _phone(engine, flag: false);
    expect(
      await sharing.checkLinkOwner(() async => fail('flag off cannot prompt')),
      isNotNull,
    );
    expect(await sharing.linkCode(), isNotEmpty);
    expect((await sharing.link(_code)).peer, 'peer1');
    expect(
      (await sharing.narrowGroupShare(
        _family,
        GroupSyncKind.models,
        GroupShareDraft(enabled: false),
        basis: GroupShareChoices.fromJson(
          engine.state(_family),
        ).kinds[GroupSyncKind.models]!,
      )).outcome,
      GroupShareOutcome.unavailable,
    );
    expect(engine.writes, isEmpty);
  });

  for (final scenario in [
    'cancel Private off',
    'approve Private off',
    'missing lock',
    'Private off with an exclusion',
    'Private on',
  ]) {
    testWidgets(scenario, (tester) async {
      final turnOn = scenario == 'Private on';
      final noLock = scenario == 'missing lock';
      final cancel = noLock || scenario.startsWith('cancel');
      final excluded = scenario.endsWith('exclusion');
      final engine = _ChoicesEngine()..excludeNotebook = excluded;
      final sharing = await _phoneWidget(tester, engine);
      final backend = _NotebookBackend();
      final notebook = NotebookState(
        backend: backend,
        mediaDir: () async => Directory.systemTemp,
      );
      addTearDown(notebook.dispose);
      await notebook.start();
      final before = notebook.notebooks.single;
      final book = await notebook.saveNotebook(
        id: before.id,
        def: before.def,
        private: !turnOn,
      );
      backend.calls.clear();
      var prompts = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.dark),
          home: NotebookEditor(
            notebook: notebook,
            existing: book,
            sharing: sharing,
            confirmLock: (_, text) async {
              prompts++;
              expect(text, contains('Family'));
              expect(backend.calls, isNot(contains('notebook_save')));
              if (noLock) return DeviceLockResult.none;
              return cancel ? DeviceLockResult.cancelled : DeviceLockResult.ok;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Shared with Family when not private.'),
        excluded ? findsNothing : findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('notebook-private')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('notebook-save')));
      await tester.pumpAndSettle();
      expect(prompts, turnOn || excluded ? 0 : 1);
      expect(
        backend.calls.where((op) => op == 'notebook_save'),
        hasLength(cancel ? 0 : 1),
      );
      expect(notebook.notebooks.single.private, cancel || turnOn);
      if (cancel) {
        expect(
          tester
              .widget<SwitchListTile>(
                find.byKey(const ValueKey('notebook-private')),
              )
              .value,
          isTrue,
        );
      }
      if (noLock) {
        expect(find.textContaining(kSharingScreenLockRequired), findsOneWidget);
        expect(
          tester
              .widget<SwitchListTile>(
                find.byKey(const ValueKey('notebook-private')),
              )
              .onChanged,
          isNull,
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'editing a name preserves privacy set while the editor was open',
    (tester) async {
      final sharing = await _phoneWidget(tester, _ChoicesEngine());
      final notebook = NotebookState(
        backend: _NotebookBackend(),
        mediaDir: () async => Directory.systemTemp,
      );
      addTearDown(notebook.dispose);
      await notebook.start();
      final book = notebook.notebooks.single;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(CacheThemeId.dark),
          home: NotebookEditor(
            notebook: notebook,
            existing: book,
            sharing: sharing,
            confirmLock: (_, _) async =>
                fail('no privacy change was requested'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await notebook.saveNotebook(id: book.id, def: book.def, private: true);
      await tester.enterText(
        find.byKey(const ValueKey('notebook-name')),
        'Updated journal',
      );
      await tester.tap(find.byKey(const ValueKey('notebook-save')));
      await tester.pumpAndSettle();
      expect(notebook.notebooks.single.private, isTrue);
      expect(notebook.notebooks.single.name, 'Updated journal');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
