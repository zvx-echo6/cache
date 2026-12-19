import 'dart:io';

import 'package:test/test.dart';

import '../bin/sharing_host.dart';

/// The parity guard. The app reaches the sharing engine through `sharing.call`; in a browser (the Linux server's web layout) the
/// host refuses every method that is not in [SharingHost.browserMethods]. That list is kept by hand, so a method added for the
/// phones (Groups was the first big case) silently did not work on Linux. This test reads the app's own call sites and fails
/// unless every engine method the app calls is allowed for a browser, scoped to the host or phone, or awaiting E9's routing.
///
/// A new method that fails this test needs a deliberate decision: allow it in `browserMethods` (the device's own say), or add it to
/// [serverOnly] with the reason a browser cannot or must not use it.
const Map<String, String> serverOnly = {
  // Served by the host from its cached state, before the allow-list is looked at.
  'status': 'the host answers it from its cache for everyone',
  // Called only when the app is not talking to a server (SharingState.onFront returns early when onServer).
  'network_changed': 'a phone nudge after the app comes to the front; the server app never sends it (onServer returns first)',
  'share_file_versions': 'notebook sync reads local version metadata through the native engine or the trusted Linux helper',
  // The phone's technical recording writes through the sync engine; the server records through its own recording.* ops.
  'diagnostics': 'phone technical recording only (main.dart: not built in a browser or on a server)',
  // Internal acceptance build only; its page is hidden on a server and in a browser (sharing_page.dart).
  'internal_fault': 'internal acceptance builds on a phone only; hidden in a browser',
  // Keys: the host handles these itself and never gives a browser the values.
  'set_secrets': 'keys are handled on the server only (SharingHost.secretMethods)',
  'take_secrets': 'keys are handled on the server only (SharingHost.secretMethods)',
  // A browser's position is the browser's, not this server's, so a browser never sends one. The server gives its own fixed place (static-location:
  // device_location_set, allowed below) to the engine itself, through the trusted path, for a device without GPS.
  'group_report_position': 'a browser sends no position; the host reports the server\'s fixed place (device_location_set) itself, trusted',
};

/// A2 wires the EP client before E9 wires the browser allowlist and derives
/// owner_checked from the server's consumed token. Keep these paths closed
/// until the E9 authorization lands with its own tests.
const pendingE9 = {'group_share_state', 'group_share_preview', 'group_share_commit', 'group_share_narrow'};

/// The engine method names the app's sharing code asks for: `_call('x'`, `_driver.call('x'` / `callQuiet('x'` / `callFresh('x'` and any
/// `callQuiet('x'` anywhere in the app. Calls on the native engine (`c.call`, `core.call`) are phone-side and not read.
Map<String, Set<String>> appCalls(Directory lib) {
  final out = <String, Set<String>>{};
  // `_call` is the sharing code's own name for it (sharing/ only: other files have unrelated `_call`s of their own).
  final sharingRe = RegExp(r"""(?:\b_call|_driver\.call(?:Quiet|Fresh)?)\(\s*'([a-z][a-z_0-9]*)'""");
  final anywhereRe = RegExp(r"""\bcallQuiet\(\s*'([a-z][a-z_0-9]*)'""");
  for (final f in lib.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
    final text = f.readAsStringSync();
    final rel = f.path.substring(lib.path.length + 1);
    for (final m in [...anywhereRe.allMatches(text), if (rel.startsWith('sharing/')) ...sharingRe.allMatches(text)]) {
      (out[m.group(1)!] ??= {}).add(rel);
    }
  }
  return out;
}

void main() {
  final lib = Directory('../../app/lib');

  test('the guard finds the app call sites it is meant to guard', () {
    final calls = appCalls(lib);
    expect(calls.keys, containsAll(['link_code', 'group_create', 'group_members', 'group_positions', 'entry_point_set']));
    expect(calls.length, greaterThan(25), reason: 'if the call-site pattern stopped matching, the guard would pass on nothing');
  });

  test('every engine method the app calls through sharing is allowed for a browser or named server-only with a reason', () {
    final calls = appCalls(lib);
    final gap = [for (final e in calls.entries) if (!SharingHost.browserMethods.contains(e.key) && !serverOnly.containsKey(e.key) && !pendingE9.contains(e.key)) '${e.key} (${e.value.join(', ')})']..sort();
    expect(gap, isEmpty, reason: 'These methods are called by the app but a browser is refused them ("Not available from a browser"), so the feature fails on Linux. Allow them in SharingHost.browserMethods or add them to serverOnly with a reason:\n${gap.join('\n')}');
  });

  test('the app stages EP choices ahead of E9 and the current helper refuses those browser calls', () {
    expect(appCalls(lib).keys, containsAll(pendingE9));
    expect(SharingHost.browserMethods.intersection(pendingE9), isEmpty);
  });

  test('the fixed-location methods are allowed for a browser on purpose, and the app calls each of them', () {
    final calls = appCalls(lib);
    expect(SharingHost.deviceLocationMethods, {'device_location', 'device_location_set', 'device_location_clear'});
    for (final m in SharingHost.deviceLocationMethods) {
      expect(SharingHost.browserMethods, contains(m));
      expect(calls.keys, contains(m), reason: '$m is called by the app (sharing_state.dart)');
    }
  });

  test('server-only methods are never also allowed for a browser, and each has a reason', () {
    for (final m in serverOnly.keys.where((m) => m != 'status')) {
      expect(SharingHost.browserMethods, isNot(contains(m)), reason: '$m is listed server-only');
    }
    expect(SharingHost.browserMethods.intersection(SharingHost.secretMethods), isEmpty);
    expect(serverOnly.keys, containsAll(SharingHost.secretMethods));
    for (final r in serverOnly.values) {
      expect(r.trim(), isNotEmpty);
    }
  });
}
