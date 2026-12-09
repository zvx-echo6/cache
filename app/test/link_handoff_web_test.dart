@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';

import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/settings/app_settings.dart';
import 'package:cache/settings/data_policy.dart';
import 'package:cache/sharing/link_inbox.dart';
import 'package:cache/sharing/link_url.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web/web.dart' as web;

import 'support/sharing_host_fake.dart';

@JS('cacheLinkHandoff')
external _Handoff get _handoff;

extension type _Handoff._(JSObject _) implements JSObject {
  external JSString? take();
  external bool restoreForReload();
}

const _code = 'CACHE-7KQF-M2XD-P4WN-R7TA-H3JC-V6YB-Q5LE-W2FS-ZQ';
const _link = 'cachelink://link/$_code';
String _fragment(String link) => '#cachelink=${Uri.encodeComponent(link)}';
String get _cleanAddress => '${web.window.location.pathname}${web.window.location.search}';

/// The Flutter test server serves test/, so the workflow stages the exact
/// production file here. No copied implementation or fake bridge is evaluated.
Future<void> _loadProductionBootstrap() async {
  final loaded = Completer<void>();
  final script = web.HTMLScriptElement()..src = '/support/cache_link_handoff.generated.js';
  script.addEventListener('load', ((web.Event _) => loaded.complete()).toJS);
  script.addEventListener('error', ((web.Event _) {
    loaded.completeError(StateError('Stage the production script first: cp web/cache_link_handoff.js test/support/cache_link_handoff.generated.js'));
  }).toJS);
  web.document.head!.appendChild(script);
  try {
    await loaded.future.timeout(const Duration(seconds: 15));
  } finally {
    script.remove();
  }
}

/// Dispatch the browser's event pair against its real History/EventTarget API.
/// The dedicated warm-navigation case below also uses location.hash itself.
void _deliver(String fragment) {
  final old = web.window.location.href;
  web.window.history.replaceState(web.window.history.state, '', '$_cleanAddress$fragment');
  final next = web.window.location.href;
  web.window.dispatchEvent(web.PopStateEvent('popstate'));
  web.window.dispatchEvent(web.HashChangeEvent('hashchange', web.HashChangeEventInit(oldURL: old, newURL: next)));
}

void main() {
  late String originalAddress;
  JSAny? originalState;
  setUpAll(() async {
    originalAddress = web.window.location.href;
    originalState = web.window.history.state;
    await _loadProductionBootstrap();
  });
  tearDown(() {
    _handoff.take();
    web.window.history.replaceState(originalState, '', originalAddress);
  });

  test('production bootstrap queues before Dart inbox startup and clears the address', () async {
    const mixed = 'CaChElInK://LiNk/CACHE1-AbCd234%2DXYZ';
    _deliver(_fragment(mixed));
    expect(web.window.location.hash, isEmpty);
    final inbox = LinkInbox();
    addTearDown(inbox.dispose);
    await inbox.start();
    expect(inbox.take(), mixed);
    expect(inbox.take(), isNull);
    expect(_handoff.take(), isNull);
    expect(_handoff.restoreForReload(), isFalse);
  });

  test('actual warm hash navigation reaches Dart once and is isolated from route listeners', () async {
    final inbox = LinkInbox();
    addTearDown(inbox.dispose);
    await inbox.start();
    var routeEvents = 0;
    final listener = ((web.Event _) => routeEvents++).toJS;
    web.window.addEventListener('popstate', listener);
    web.window.addEventListener('hashchange', listener);
    addTearDown(() {
      web.window.removeEventListener('popstate', listener);
      web.window.removeEventListener('hashchange', listener);
    });
    final arrived = Completer<void>();
    inbox.addListener(() {
      expect(web.window.location.hash, isEmpty);
      if (!arrived.isCompleted) arrived.complete();
    });
    web.window.location.hash = _fragment(_link);
    await arrived.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(Duration.zero);
    expect(inbox.take(), _link);
    expect(inbox.take(), isNull);
    expect(routeEvents, 0, reason: 'the intent is not an application route');
  });

  test('ordinary fragments and router state survive untouched', () async {
    final inbox = LinkInbox();
    addTearDown(inbox.dispose);
    await inbox.start();
    final state = <String, Object?>{'route': 'library', 'index': 7}.jsify();
    web.window.history.replaceState(state, '', '$_cleanAddress#/library');
    var events = 0;
    final listener = ((web.Event _) => events++).toJS;
    web.window.addEventListener('hashchange', listener);
    addTearDown(() => web.window.removeEventListener('hashchange', listener));
    web.window.dispatchEvent(web.HashChangeEvent('hashchange'));
    expect(events, 1);
    expect(web.window.location.hash, '#/library');
    expect(web.window.history.state.dartify(), {'route': 'library', 'index': 7});
    expect(inbox.pending, isNull);
    _deliver(_fragment(_link));
    expect(web.window.history.state.dartify(), {'route': 'library', 'index': 7});
    expect(inbox.take(), _link);
    expect(events, 1, reason: 'the later reserved hashchange is suppressed');
  });

  test('the existing inbox keeps one pending link and suppresses immediate repeats', () async {
    final inbox = LinkInbox();
    addTearDown(inbox.dispose);
    await inbox.start();
    await inbox.start();
    _deliver(_fragment(_link));
    _deliver(_fragment('cachelink:CACHE1-SECOND'));
    expect(inbox.take(), _link);
    expect(inbox.take(), isNull);
    _deliver(_fragment(_link));
    expect(inbox.pending, isNull);
    _deliver(_fragment('cachelink:CACHE1-NEXT'));
    expect(inbox.take(), 'cachelink:CACHE1-NEXT');
  });

  test('disposing the browser adapter leaves later links for the next inbox', () async {
    final old = LinkInbox();
    await old.start();
    old.dispose();
    _deliver(_fragment(_link));
    expect(old.pending, isNull);
    final next = LinkInbox();
    addTearDown(next.dispose);
    await next.start();
    expect(next.take(), _link);
  });

  for (final fragment in [
    '#cachelink=%ZZ',
    _fragment('javascript:alert(1)'),
    _fragment('cachelink:CACHE1-X\nY'),
    _fragment('cachelink://link/${'A' * 2049}'),
  ]) {
    test('invalid envelope ${fragment.length} is cleared and gives the existing bounded error', () async {
      final inbox = LinkInbox();
      addTearDown(inbox.dispose);
      await inbox.start();
      _deliver(fragment);
      expect(web.window.location.hash, isEmpty);
      final value = inbox.take();
      expect(value, 'cachelink:');
      expect(() => linkCodeFrom(value!), throwsA(isA<BadLinkCode>().having((e) => e.message, 'message', kNotACode)));
    });
  }

  testWidgets('external handoff waits for setup and confirmation; Cancel does not pair', (tester) async {
    tester.view.physicalSize = const Size(1080, 5400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final host = FakeSharingHost(table: const {})..linkingReads = 0;
    final settings = AppSettings();
    final sharing = SharingState(
      policy: DataPolicy(settings: settings),
      supportDir: () async => throw StateError('the browser must not open local files'),
      kinds: const [],
      remote: host,
    );
    final inbox = LinkInbox();
    var disposed = false;
    Future<void> disposeOwners() async {
      if (disposed) return;
      disposed = true;
      try {
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        sharing.dispose();
        inbox.dispose();
        settings.dispose();
      }
    }
    addTearDown(disposeOwners);
    await inbox.start();
    await sharing.init();
    _deliver(_fragment(_link));
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.dark),
      home: SharingPage(sharing: sharing, inbox: inbox),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Set up sharing'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(inbox.pending, _link);
    expect(host.ops, isNot(contains('sharing.setup')));
    expect(host.ops, isNot(contains('sharing.link_start')));

    await tester.tap(find.text('Set up sharing'));
    await tester.pumpAndSettle();
    expect(host.count('sharing.setup'), 1);
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, _code);
    expect(host.ops, isNot(contains('sharing.link_start')));
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(host.ops, isNot(contains('sharing.link_start')));

    const nextCode = 'CACHE-7KQF-M2XD-P4WN-R7TA-H3JC-V6YB-Q5LE-W2FS-AA';
    _deliver(_fragment('cachelink://link/$nextCode'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Link'));
    // The dialog can settle before the web driver's first 500 ms progress
    // poll. Advance that existing interval before checking its completion.
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(host.count('sharing.link_start'), 1, reason: 'only the explicit Link action starts pairing');
    final at = host.ops.indexOf('sharing.link_start');
    expect(host.opArgs[at]['code'], nextCode);
    expect(host.sync.argsOf['link'], hasLength(1), reason: 'the controlled host completes linking on its first progress poll');
    expect(host.sync.argsOf['link']!.single['code'], nextCode);
    // The binding checks timer ownership before package teardown callbacks.
    await disposeOwners();
  });
}
