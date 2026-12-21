import 'dart:async';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../maps/ui/format.dart';
import '../../platform.dart' as plat;
import '../../platform/app_log.dart' show logError;
import '../../settings/data_kinds.dart';
import '../../groups/groups_env.dart';
import '../../groups/groups_pages.dart';
import '../../sharing/link_inbox.dart';
import '../../sharing/link_scan.dart';
import '../../sharing/link_url.dart';
import '../../sharing/settings_sync.dart';
import '../../sharing/sharing_state.dart';
import '../../theme.dart';
import 'link_code_page.dart';
import 'ways_to_connect_page.dart';
import 'link_scan_screen.dart';
import 'settings_link_pages.dart';
import 'storage_page.dart' show openRecentlyDeleted;
import 'widgets.dart';
import 'internal_acceptance_page.dart';
import '../../update/update_ui.dart' show updateCacheAction, updateCacheSnackAction;
import '../../platform/device_lock.dart';
import '../../platform/fresh_auth.dart';
import '../../platform/owner_check.dart';

/// The longest the page waits for a link to the other device (the engine's own steps add up to about a minute).
const kSharingPageLinkWait = Duration(seconds: 75);

/// Settings > Sharing and sync: this device's identity, linked devices, what it shares, and transfers.
class SharingPage extends StatefulWidget {
  const SharingPage({super.key, required this.sharing, this.settingsSync, this.inbox, this.share, this.onAndroid, this.onIos, this.onOpenItem, this.scanner, this.groups, this.confirmLock, this.serverPassword, this.linkTimeout = kSharingPageLinkWait});

  /// The owner check before linking or unlinking. Null uses the groups' own, else the phone's screen lock or, in a browser,
  /// the server's sign-in password. Tests give theirs.
  final Future<DeviceLockResult> Function(String title, String description)? confirmLock;
  final Future<FreshAuthAnswer> Function(String password)? serverPassword;

  /// How long a typed, pasted or scanned code is waited on before the page says the other device did not answer.
  final Duration linkTimeout;

  /// The groups this device is in (the Groups section and their screens); null where the app has none (tests).
  final GroupsEnv? groups;

  /// What an item's row opens (see [ShareItemOpener]); null: rows only toggle sharing.
  final ShareItemOpener? onOpenItem;

  /// The platform as the page's background-sync note sees it; null: the real one (tests give theirs).
  final bool? onAndroid, onIos;

  final SharingState sharing;

  /// Settings between linked devices (each device's page); null where the app has none (tests).
  final SettingsSync? settingsSync;

  /// Where a `cachelink:` link from outside waits; the app's own inbox unless a test gives one.
  final LinkInbox? inbox;

  /// Sends text through the phone's share sheet; the real one unless a test gives one.
  final Future<void> Function(String text)? share;

  /// Reads a link code from the camera ("Scan a code"); null selects the platform's own phone or browser scanner.
  final LinkScanner? scanner;

  @override
  State<SharingPage> createState() => _SharingPageState();
}

/// The QR of a device's link (see link_url.dart): what a system camera reads and opens in Cache.
///
/// Made to scan: error correction Q, every module [kQrModulePx] logical pixels wide (a whole number of device pixels on a phone) and a
/// quiet zone of [kQrQuietModules] modules, all inside the white square, black on white in light and dark. A link too long for that
/// width (an old, long code) is drawn smaller, never refused.
const kQrModulePx = 6.0;
const kQrQuietModules = 4;

class LinkQr extends StatelessWidget {
  const LinkQr({super.key, required this.link});

  final String link;

  /// The modules along one side, for [link] at error correction Q.
  static int modulesFor(String link) =>
      QrValidator.validate(data: link, errorCorrectionLevel: QrErrorCorrectLevel.Q).qrCode?.moduleCount ?? 21;

  @override
  Widget build(BuildContext context) {
    final modules = modulesFor(link);
    final whole = modules + 2 * kQrQuietModules;
    return LayoutBuilder(
      builder: (context, box) {
        final px = box.maxWidth.isFinite && box.maxWidth < whole * kQrModulePx ? box.maxWidth / whole : kQrModulePx;
        return QrImageView(
          data: link,
          size: whole * px,
          padding: EdgeInsets.all(kQrQuietModules * px),
          backgroundColor: Colors.white,
          errorCorrectionLevel: QrErrorCorrectLevel.Q,
        );
      },
    );
  }
}

String _ago(int? ms) {
  if (ms == null) return 'never';
  final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
  if (d.inSeconds < 60) return 'just now';
  if (d.inMinutes < 60) return '${d.inMinutes} min ago';
  if (d.inHours < 24) return '${d.inHours} h ago';
  return '${d.inDays} d ago';
}

class _SharingPageState extends State<SharingPage> {
  SharingState get s => widget.sharing;
  LinkInbox get _inbox => widget.inbox ?? linkInbox;
  bool _busy = false;
  bool _syncing = false;
  bool _incomingOpen = false;

  /// A code is being linked now (the page shows "Linking…" and Cancel), and why the last link failed (shown until dismissed).
  bool _linking = false;
  String? _linkError;
  bool _linkNewer = false;
  String? _linkCode;
  int? _activeLinkAttempt;

  /// Gives each link a unique id; [_activeLinkAttempt] tells whether a newer link is running.
  int _linkAttempt = 0;

  /// The new-device message was on screen: it is told once, so leaving the page marks it shown.
  bool _sawNewDevice = false;

  @override
  void initState() {
    super.initState();
    _inbox.pageOpen = true;
    _inbox.addListener(_incomingSoon);
    s.addListener(_incomingSoon);
    _incomingSoon();
  }

  @override
  void dispose() {
    _linkAttempt++;
    _inbox.pageOpen = false;
    _inbox.take(); // a link still waiting (sharing never started) is dropped, not shown later out of the blue
    _inbox.removeListener(_incomingSoon);
    s.removeListener(_incomingSoon);
    if (_sawNewDevice) s.dismissNewDevice();
    super.dispose();
  }

  void _incomingSoon() {
    WidgetsBinding.instance.addPostFrameCallback((_) => _incoming());
    WidgetsBinding.instance.scheduleFrame();
  }

  /// A `cachelink:` link that came from outside (a camera, another app): once sharing runs, the code goes into the same
  /// "Enter a link code" box with the code filled in, and nothing is linked until the person taps Link. A link that cannot be
  /// read, or whose device is this one or already linked, is said and changes nothing.
  Future<void> _incoming() async {
    if (!mounted || _incomingOpen || _busy || !s.running || _inbox.pending == null) return;
    final link = _inbox.take()!;
    _incomingOpen = true;
    try {
      final String code;
      try {
        code = _checked(linkCodeFrom(link), strict: true);
      } on BadLinkCode catch (e) {
        if (mounted) say(context, e.message, action: e.newer ? updateCacheSnackAction(context) : null);
        return;
      }
      if (!mounted) return;
      // A group invite's QR and link are made the same way as a device link code; its code goes to the group invite, not to linking.
      if (isGroupInviteCode(code) && await _openGroupJoin(code, groupName: linkGroupNameFrom(link), anchor: linkAnchorFrom(link))) return;
      await _enterCode(initial: code);
    } finally {
      _incomingOpen = false;
    }
  }

  /// Opens "Join a group" with [code] filled in, when this app has groups. False when it has none (the code is then left to linking).
  Future<bool> _openGroupJoin(String code, {String? groupName, String? anchor}) async {
    final env = widget.groups;
    if (env == null) return false;
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => JoinGroupPage(env: env, initialCode: code, groupName: groupName, initialAnchor: anchor)));
    return true;
  }

  /// [code] when it can be linked; throws [BadLinkCode] for this device's own code or one already linked, and, when [strict] (a
  /// link from outside), for a code that cannot be read. A typed or pasted code that cannot be read here is left to the sync
  /// engine, which gives the same messages; a code from a newer Cache is said here either way.
  String _checked(String code, {bool strict = false}) {
    final LinkCodeInfo info;
    // A short code carries no device in it to read here; the engine says whose it is, and its own messages.
    if (isShortLinkCode(code)) return code;
    try {
      info = decodeLinkCode(code);
    } on BadLinkCode catch (e) {
      if (strict || e.newer) rethrow;
      return code;
    }
    if (info.id.toLowerCase() == s.myId?.toLowerCase()) throw const BadLinkCode("that is this device's own code");
    final linked = s.peers.where((p) => (p['id'] as String?)?.toLowerCase() == info.id.toLowerCase()).firstOrNull;
    if (linked != null) throw BadLinkCode('Already linked with ${linked['name'] ?? info.name}');
    return code;
  }

  Future<void> _run(Future<void> Function() f) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await f();
    } catch (e) {
      // The engine names a code from a newer Cache by its kind, never by its text.
      final newer = e is CacheSearchException && e.code == kNewerCodeKind;
      // "Update Cache here" goes to the update, as the update banner does
      if (mounted) say(context, newer ? kNewerCode : '$e', action: newer ? updateCacheSnackAction(context) : null);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _incomingSoon();
      }
    }
  }

  Future<void> _syncAll() async {
    if (_syncing) return;
    setState(() => _syncing = true);
    try {
      final reply = await s.syncNowResult();
      if (mounted) say(context, s.syncResult(reply: reply, working: 'Sync requested'));
    } catch (e) {
      if (mounted) say(context, '$e');
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  /// Right after a new link: asks how settings go between the two ([askSettingsLink]).
  Future<void> _ask(String peer) async {
    final sync = widget.settingsSync;
    if (sync == null || !mounted || s.peerOf(peer) == null) return;
    await sync.markNew(peer);
    if (!mounted) return;
    await askSettingsLink(
      context,
      sync,
      peer,
      s.peerOf(peer)?['name'] as String? ?? 'the other device',
      openDevice: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => SharingDevicePage(sharing: s, peer: peer, settingsSync: widget.settingsSync, groups: widget.groups, confirmLock: widget.confirmLock ?? widget.groups?.confirmLock, serverPassword: widget.serverPassword ?? widget.groups?.serverPassword))),
    );
  }

  /// Opens the "Show my link code" page, which stays until the other device links with the code or a Nearby link is made (the
  /// question about settings then follows) or it is closed.
  Future<void> _showCode() async {
    String? linked;
    await _run(() async {
      final proof = await _checkLinkOwner();
      if (proof == null || !mounted) return;
      final flow = await s.openLinkCode(proof: proof);
      if (!mounted) return;
      linked = await Navigator.of(context).push<String>(MaterialPageRoute<String>(builder: (_) => LinkCodePage(
        sharing: s,
        code: flow.code,
        nearbyCall: flow.nearby,
        singleNearbyLink: flow.singleLink,
        share: widget.share,
      )));
    });
    if (linked != null) {
      if (mounted) say(context, 'Linked with ${s.peerOf(linked!)?['name'] ?? 'the other device'}');
      await _ask(linked!);
    }
  }

  Future<OwnerProof?> _checkLinkOwner() => checkDeviceLinkOwner(
    context, s,
    lock: widget.confirmLock ?? widget.groups?.confirmLock,
    serverPassword: widget.serverPassword ?? widget.groups?.serverPassword,
  );

  /// "Enter a link code". [initial] fills the box (a code that came in as a link). The clipboard is read only when Paste is tapped.
  Future<void> _enterCode({String? initial}) async {
    final ctl = TextEditingController(text: initial ?? '');
    final scanner = widget.scanner ?? defaultLinkScanner();
    // A scanned group invite's name and anchor (the scanner hands back the code alone): kept for the join, as from a link.
    String? scanned, scannedName, scannedAnchor;
    final code = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Enter a link code'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: ctl,
              autofocus: true,
              minLines: 3,
              maxLines: 6,
              decoration: const InputDecoration(hintText: 'CACHE-…', border: OutlineInputBorder()),
            ),
            if (scanner != null) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                key: const ValueKey('scan-code'),
                icon: const Icon(Icons.qr_code_scanner),
                label: const Text('Scan a code'),
                // A code read is linked as if typed and Link tapped.
                onPressed: () async {
                  final read = await Navigator.of(ctx).push<String>(MaterialPageRoute(builder: (_) => LinkScanScreen(scanner: scanner, onGroupName: (n) => scannedName = n, onAnchor: (a) => scannedAnchor = a)));
                  if (read != null && ctx.mounted) {
                    scanned = read;
                    ctl.text = read;
                    Navigator.pop(ctx, read);
                  }
                },
              ),
              const SizedBox(height: 4),
              const Text('Cache uses the camera only to read the link code.', style: TextStyle(fontSize: 12)),
            ],
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          TextButton(
            onPressed: () async {
              final clip = await Clipboard.getData('text/plain');
              if (clip?.text != null) ctl.text = clip!.text!;
            },
            child: const Text('Paste'),
          ),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctl.text.trim()), child: const Text('Link')),
        ],
      ),
    );
    if (code == null || code.isEmpty) return;
    // A group invite code typed, pasted or scanned here goes to the group invite too.
    try {
      final c = linkCodeFrom(code);
      final fromScan = scanned != null && code == scanned;
      if (isGroupInviteCode(c) &&
          await _openGroupJoin(
            c,
            groupName: linkGroupNameFrom(code) ?? (fromScan ? scannedName : null),
            anchor: linkAnchorFrom(code) ?? (fromScan ? scannedAnchor : null),
          )) {
        return;
      }
    } on BadLinkCode {
      // said below, with the same messages as before
    }
    await _link(code);
  }

  /// Links [code] with a visible wait: "Linking…" and Cancel while it goes, the reason on the page if it fails. The engine's link
  /// cannot be stopped. A late success is accepted while this page is mounted unless another link attempt is running.
  Future<void> _link(String code) async {
    if (_busy) return;
    final attempt = ++_linkAttempt;
    final peersBefore = {for (final p in s.peers) if (p['id'] is String) p['id'] as String};
    _activeLinkAttempt = attempt;
    setState(() {
      _busy = true;
      _linking = !s.groupExchange;
      _linkError = null;
      _linkNewer = false;
      _linkCode = code;
    });
    var waitExpired = false;
    var successHandled = false;
    Future<void> acceptSuccess(({String peer, String name}) result) async {
      if (successHandled || !mounted || (_activeLinkAttempt != null && _activeLinkAttempt != attempt)) return;
      successHandled = true;
      final ownsBusy = _activeLinkAttempt == attempt;
      setState(() {
        if (ownsBusy) {
          _activeLinkAttempt = null;
          _busy = false;
          _linking = false;
        }
        _linkError = null;
        _linkNewer = false;
      });
      say(context, 'Linked with ${result.name}');
      _incomingSoon();
      if (result.peer.isNotEmpty) await _ask(result.peer);
    }
    Map<String, dynamic>? appearedPeer() {
      final appeared = s.peers.where((p) => p['id'] is String && !peersBefore.contains(p['id'])).toList();
      if (appeared.isEmpty) return null;
      final String body;
      try {
        body = linkCodeFrom(code);
      } on BadLinkCode {
        return null;
      }
      try {
        final id = decodeLinkCode(body).id;
        if (id.isNotEmpty) return appeared.where((p) => (p['id'] as String).toLowerCase() == id.toLowerCase()).firstOrNull;
      } on BadLinkCode {
        return null;
      }
      final destination = shortLinkDestination(body);
      if (destination == null) return null;
      // Keep the single-peer fallback for older engines whose peer status reports no destination.
      if (appeared.length == 1 && !appeared.single.containsKey('rns_dest')) return appeared.single;
      return appeared.where((p) {
        final peerDestination = p['rns_dest'];
        return peerDestination is String && peerDestination.toLowerCase() == destination;
      }).firstOrNull;
    }
    Future<void> acceptAppearedPeer() async {
      final peer = appearedPeer();
      final id = peer?['id'];
      if (peer == null || id is! String) return;
      await acceptSuccess((peer: id, name: peer['name'] as String? ?? 'the other device'));
    }
    void showFailure(String message, {bool newer = false}) {
      if (!mounted || _activeLinkAttempt != attempt) return;
      setState(() {
        _activeLinkAttempt = null;
        _busy = false;
        _linking = false;
        _linkError = message;
        _linkNewer = newer;
      });
      _incomingSoon();
    }
    try {
      // A pasted or typed link works as well as a code; a code that is not one, or is already linked, is said before connecting.
      final checked = _checked(linkCodeFrom(code));
      if (!mounted) return;
      final proof = await _checkLinkOwner();
      if (!mounted || _activeLinkAttempt != attempt) return;
      if (proof == null) {
        _cancelLink();
        return;
      }
      if (!_linking) setState(() => _linking = true);
      final linkFuture = s.link(checked, proof: proof);
      // Observe the source future too: Future.timeout stops waiting but cannot cancel the engine's link.
      linkFuture.then<void>(
        (result) {
          if (waitExpired) unawaited(acceptSuccess(result));
        },
        onError: (Object error, StackTrace stack) {
          if (waitExpired) logError('Sharing: device link failed after the page stopped waiting', error: error, stack: stack);
        },
      );
      await acceptSuccess(await linkFuture.timeout(widget.linkTimeout));
    } on TimeoutException {
      waitExpired = true;
      await acceptAppearedPeer();
      if (_activeLinkAttempt == attempt) {
        showFailure("The other device didn't answer. Check that it's on and connected, then try again.");
      }
    } catch (error, stack) {
      logError('Sharing: device link failed', error: error, stack: stack);
      await acceptAppearedPeer();
      if (_activeLinkAttempt == attempt) {
        final newer = error is CacheSearchException && error.code == kNewerCodeKind || error is BadLinkCode && error.newer;
        showFailure(_linkFailureMessage(error), newer: newer);
      }
    }
  }

  String _linkFailureMessage(Object error) {
    if (error is BadLinkCode) {
      final message = error.message.trim();
      return message.isEmpty ? "Couldn't link. Check the code on the other device and try again." : '${message[0].toUpperCase()}${message.substring(1)}';
    }
    if (error is CacheSearchException) {
      switch (error.code) {
        case 'link_no_reach':
          return "Couldn't reach the other device. Check both are on and on the same network, then try again.";
        case 'link_no_reticulum':
          return 'Linking needs Reticulum running on both devices. Turn on a Reticulum entry point under Settings → Sharing and sync → Ways to connect on both devices, then try again.';
        case 'link_code_used':
          return "That link code isn't valid any more. Ask for a new one.";
        case 'link_code_wrong':
          return "That link code isn't right. Check it and try again.";
        case 'link_code_not_a_code':
          return "That isn't a Cache link code; check the code and try again.";
        case 'link_code_older':
          return 'This link code is from an older Cache; ask for a new one.';
        case kNewerCodeKind:
          return kNewerCode;
      }
    }
    return "Couldn't link. Check the code on the other device and try again.";
  }

  /// Cancel while linking: stops waiting and puts the page back to normal.
  void _cancelLink() {
    _activeLinkAttempt = null;
    setState(() {
      _busy = false;
      _linking = false;
      _linkError = null;
      _linkNewer = false;
    });
    _incomingSoon();
  }

  Widget _linkStatus() {
    if (_linking) {
      return Row(
        key: const ValueKey('linking'),
        children: [
          const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 12),
          const Expanded(child: Text('Linking…')),
          TextButton(key: const ValueKey('link-cancel'), onPressed: _cancelLink, child: const Text('Cancel')),
        ],
      );
    }
    final code = _linkCode;
    final update = _linkNewer ? updateCacheAction(context) : null;
    return Column(
      key: const ValueKey('link-error'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(_linkError ?? ''),
        Wrap(
          children: [
            if (update != null) TextButton(key: const ValueKey('link-update'), onPressed: update, child: const Text('Update Cache')),
            if (code != null && !_linkNewer)
              TextButton(key: const ValueKey('link-retry'), onPressed: _busy ? null : () => _enterCode(initial: code), child: const Text('Try again')),
            TextButton(
              key: const ValueKey('link-dismiss'),
              onPressed: () => setState(() {
                _linkError = null;
                _linkNewer = false;
              }),
              child: const Text('Dismiss'),
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _rename() async {
    final ctl = TextEditingController(text: s.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Device name'),
        content: TextField(controller: ctl, autofocus: true),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctl.text.trim()), child: const Text('Save')),
        ],
      ),
    );
    if (name != null && name.isNotEmpty) await _run(() => s.rename(name));
  }

  Future<void> _peer(Map<String, dynamic> p) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => SharingDevicePage(sharing: s, peer: p['id'] as String, settingsSync: widget.settingsSync, groups: widget.groups, confirmLock: widget.confirmLock ?? widget.groups?.confirmLock, serverPassword: widget.serverPassword ?? widget.groups?.serverPassword)));

  Future<void> _kind(DataKind k) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => SharingKindPage(
    sharing: s, kind: k, onOpenItem: widget.onOpenItem, serverPassword: widget.serverPassword ?? widget.groups?.serverPassword,
  )));

  Future<void> _toggle(DataKind k, bool on) =>
      toggleKind(context, s, k, on, _run, serverPassword: widget.serverPassword ?? widget.groups?.serverPassword);

  ({int done, int? size})? _internalProgress() {
    final transfer = s.transfer;
    if (transfer == null) return null;
    final done = transfer['done'], size = transfer['size'];
    if (done is! int || done < 0 || done > 9007199254740991) return null;
    return (done: done, size: size is int && size >= done && size <= 9007199254740991 ? size : null);
  }

  List<InternalAppRoute> _internalRoutes() {
    final routes = <InternalAppRoute>{};
    for (final p in s.peers) {
      final state = p['connection_state'];
      if (state == 'unreachable' || state == null && p['error'] != null) {
        routes.add(InternalAppRoute.unreachable);
      } else if (state == 'connected' && (p['last_seen'] == null || p['live'] == false)) {
        routes.add(InternalAppRoute.checking);
      } else if (state == 'idle' || p['live'] == false) {
        routes.add(InternalAppRoute.idle);
      } else if (state != null && state != 'connected' || p['last_seen'] == null) {
        routes.add(InternalAppRoute.checking);
      } else {
        routes.add(switch (p['via']) {
          'bluetooth' => InternalAppRoute.bluetooth,
          'wifi' => InternalAppRoute.wifi,
          final String via when SharingState.entryIdOfVia(via)?.isNotEmpty == true => InternalAppRoute.entry,
          _ => InternalAppRoute.attachmentUnknown,
        });
      }
    }
    return routes.toList();
  }

  @override
  Widget build(BuildContext context) {
    final page = ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        if (!s.enabled) {
          return SettingsPage(
            title: 'Sharing and sync',
            children: [
              NoteText(
                'Link your Cache devices and keep their library, maps, models and videos the same, over Wi-Fi nearby or the internet. '
                'Devices talk to each other directly; nothing goes through a Cache server. '
                '${s.onServer ? 'Setting up gives Cache on this computer its own identity for linking with your devices.' : 'Setting up creates this device\'s identity.'}',
              ),
              FilledButton(onPressed: _busy ? null : () => _run(s.setUp), child: const Text('Set up sharing')),
            ],
          );
        }
        if (!s.running) {
          return SettingsPage(
            title: 'Sharing and sync',
            children: [
              if (s.starting) const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator())),
              if (s.error != null) NoteText(s.error!),
              if (!s.starting) FilledButton(onPressed: () => _run(s.init), child: const Text('Try again')),
            ],
          );
        }
        if (s.newDevice) _sawNewDevice = true;
        final st = s.status;
        final online = st['network'] == true;
        final t = s.transfer;
        return SettingsPage(
          title: 'Sharing and sync',
          children: [
            if (_linking || _linkError != null) _linkStatus(),
            if (s.newDevice) const NoteText('This is a new device: link it to your other devices again'),
            SettingsGroup(
              label: 'This device',
              rows: [
                SettingsRow(
                  icon: s.onServer ? Icons.dns : Icons.smartphone,
                  title: s.name,
                  status: [
                    online ? Part(s.onServer ? thisServerWays(s.entriesOn, bluetooth: s.bluetoothWanted && s.bluetoothStatus.active) : thisDeviceWays(s.entriesOn, bluetooth: s.bluetoothWanted && s.bluetoothStatus.enabled, ipAllowed: s.status['ip_network'] != false), s.onServer ? (s.entriesOn == 0 ? Tone.warn : Tone.normal) : Tone.normal) : const Part('Paused: no network it may use', Tone.warn),
                    if (st['free_bytes'] is int) Part(' · ${formatBytes(st['free_bytes'] as int)} free'),
                  ],
                  statusLines: 2,
                  onTap: _rename,
                ),
              ],
            ),
            SettingsGroup(
              label: 'Linked devices',
              rows: [
                for (final p in s.peers)
                  SettingsRow(
                    key: ValueKey('peer-${p['id']}'),
                    icon: Icons.devices_other,
                    title: p['name'] as String? ?? '',
                    status: peerStatus(p, entryHost: s.entryHostOf),
                    statusLines: 2,
                    onTap: () => _peer(p),
                  ),
                SettingsRow(key: const ValueKey('show-code'), icon: Icons.qr_code_2, title: 'Show my link code', onTap: _busy ? null : _showCode),
                SettingsRow(key: const ValueKey('enter-code'), icon: Icons.keyboard_outlined, title: 'Enter a link code', onTap: _busy ? null : _enterCode),
              ],
            ),
            SettingsGroup(
              label: 'Ways to connect',
              rows: [
                SettingsRow(
                  key: const ValueKey('ways-to-connect'),
                  title: 'Ways to connect',
                  status: [Part(s.onServer ? thisServerWays(s.entriesOn, bluetooth: s.bluetoothWanted && s.bluetoothStatus.active) : waysSummary(s.entriesOn, bluetooth: s.bluetoothWanted && s.bluetoothStatus.enabled))],
                  statusLines: 2,
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => WaysToConnectPage(sharing: s))),
                ),
              ],
            ),
            SettingsGroup(
              label: 'Shared with linked devices',
              rows: [
                for (final k in s.shareKinds)
                  SettingsRow(
                    key: ValueKey('share-${k.id}'),
                    title: k.sharingLabel,
                    status: kindSummary(s, k),
                    chevron: false,
                    // The row opens the kind; the switch turns the whole kind on or off.
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.chevron_right, color: context.t.secondary.withValues(alpha: 0.8)),
                        const SizedBox(width: 10),
                        Switch(value: s.kindOn(k), onChanged: _busy ? null : (v) => _toggle(k, v)),
                      ],
                    ),
                    onTap: () => _kind(k),
                  ),
              ],
            ),
            if (s.groupChoicesEnabled && widget.groups != null)
              SharedGroupsSection(env: widget.groups!),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton.icon(
                  key: const ValueKey('sync-all'),
                  icon: const Icon(Icons.sync),
                  label: const Text('Sync all now'),
                  onPressed: _busy || _syncing ? null : _syncAll,
                ),
              ],
            ),
            if (internalAcceptanceEnabled && !s.onServer && !plat.isWeb)
              SettingsGroup(
                label: 'Internal acceptance',
                rows: [SettingsRow(
                  key: const ValueKey('internal-connection-acceptance'),
                  title: 'Connection acceptance',
                  status: const [Part('Internal build · bounded connector fault')],
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => InternalAcceptancePage(
                    call: (args) => s.callQuiet('internal_fault', args),
                    sharingChanges: s, reportedRoutes: _internalRoutes, reportedProgress: _internalProgress,
                  ))),
                )],
              ),
            if (t != null)
              SettingsGroup(
                label: 'Transfer',
                rows: [
                  SettingsRow(
                    title: '${t['share']}: ${t['path']}',
                    statusWidget: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        LinearProgressIndicator(value: (t['size'] as int) == 0 ? null : (t['done'] as int) / (t['size'] as int)),
                        const SizedBox(height: 4),
                        Text('${formatBytes(t['done'] as int)} of ${formatBytes(t['size'] as int)} from ${(t['from'] as List).join(', ')}'),
                      ],
                    ),
                  ),
                ],
              ),
            if (s.paused != null) NoteText(s.paused!),
            const NoteText(
              'Tap a kind to choose what of it is shared. Switching a kind or an item off stops sharing it; the files stay, here and on '
              'the other devices. Files and folders whose names start with a dot are never shared.',
            ),
            if (syncBackgroundNote(android: widget.onAndroid, ios: widget.onIos) case final note?) NoteText(note),
            _Log(entries: s.activity),
          ],
        );
      },
    );
    // A Nearby group invite is shown by GroupInviteGate around the whole app (main.dart), not only here.
    return page;
  }
}

/// How a linked device is reached now, from the engine's `via` and `speed` (step 3's class of the link).
enum RouteKind { wifi, bluetooth, entry, slow, direct }

/// The way [p] is reached, and, through an entry point, the host it comes in through ([entryHost] gives it for an id; null or an
/// unknown id says "the internet"). Only what the engine knows: Wi-Fi, an entry point, or a link it judges slow (a slow link that is
/// not Wi-Fi and not through an entry point, and live now). Through an entry point or on Wi-Fi the route is named as it is, however
/// fast it measures.
({RouteKind kind, String? host}) peerRoute(Map<String, dynamic> p, {String? Function(String id)? entryHost}) {
  final via = p['via'];
  final entryId = SharingState.entryIdOfVia(via);
  if (entryId != null) return (kind: RouteKind.entry, host: entryHost?.call(entryId));
  if (via == 'wifi') return (kind: RouteKind.wifi, host: null);
  if (via == 'bluetooth') return (kind: RouteKind.bluetooth, host: null);
  if (p['speed'] == 'slow' && p['live'] != false) return (kind: RouteKind.slow, host: null);
  return (kind: RouteKind.direct, host: null);
}

/// "Same Wi-Fi · Last seen just now", "Through rt.example.net · Last seen just now", "Connected, slow link: small items only · Last seen
/// 5 min ago", "Connected directly · Last seen 2 min ago", "Not reachable · Last seen 3 h ago", "Not reachable · Never connected since
/// linking". The time is kept across restarts, so before the first check of a session it is told as a fact of the past ("Last seen 3 h
/// ago via Wi-Fi"), not as a connection.
List<Part> peerStatus(Map<String, dynamic> p, {String? Function(String id)? entryHost}) {
  final err = p['error'] as String?;
  final seen = p['last_seen'] as int?;
  final r = peerRoute(p, entryHost: entryHost);
  final through = r.host ?? 'the internet';
  final lastSeen = seen == null ? 'Never connected since linking' : 'Last seen ${_ago(seen)}';
  // New cores report aggregate authenticated reachability separately from sync-work errors.
  // Older cores retain their existing error/live contract.
  final connection = p['connection_state'];
  if (connection != null &&
      connection != 'connected' &&
      connection != 'unreachable' &&
      connection != 'idle') {
    return [const Part('Reconnecting…'), Part(' · $lastSeen')];
  }
  if (connection == 'connected' && (seen == null || p['live'] == false)) {
    return [const Part('Checking connection…'), Part(' · $lastSeen')];
  }
  if (connection == 'unreachable' || (connection == null && err != null)) {
    return [const Part('Not reachable', Tone.warn), Part(' · $lastSeen')];
  }
  if (seen == null) return const [Part('Checking…')];
  final knownVia = p['via'] == 'wifi' || p['via'] == 'bluetooth' ||
      SharingState.entryIdOfVia(p['via'])?.isNotEmpty == true;
  if (connection == 'idle' || p['live'] == false) {
    if (connection != null && !knownVia) return [Part(lastSeen)];
    final how = switch (r.kind) {
      RouteKind.wifi => 'Wi-Fi',
      RouteKind.bluetooth => 'Bluetooth',
      RouteKind.entry => 'relay $through',
      RouteKind.slow || RouteKind.direct => 'direct',
    };
    return [Part('$lastSeen via $how')];
  }
  final now = connection == 'connected' && !knownVia ? 'Connected' : switch (r.kind) {
    RouteKind.wifi => 'Same Wi-Fi',
    RouteKind.bluetooth => 'Bluetooth',
    RouteKind.entry => 'Relay through $through',
    RouteKind.slow => 'Connected, slow link: small items only',
    RouteKind.direct => 'Connected directly',
  };
  return [Part(now, Tone.ok), Part(' · $lastSeen')];
}

/// Asks before a linked device is unlinked. True when the person said Unlink.
Future<bool> confirmUnlink(BuildContext context, String name) async => await showDialog<bool>(
  context: context,
  builder: (ctx) => AlertDialog(
    title: Text('Unlink $name?'),
    content: const Text('It can no longer connect to this device. Files already here stay.'),
    actions: [
      TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
      TextButton(key: const ValueKey('confirm-unlink'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Unlink')),
    ],
  ),
) == true;

/// How long a linked device may go without once answering before Unlink is offered by itself.
const Duration kNeverReachedAfter = Duration(days: 7);

/// A device that has not answered once since it was linked, more than a week ago (the person may well want it gone).
bool neverReached(Map<String, dynamic> p, [DateTime? now]) {
  if (p['last_seen'] != null) return false;
  final linked = p['linked'] as int?;
  if (linked == null) return false;
  return (now ?? DateTime.now()).difference(DateTime.fromMillisecondsSinceEpoch(linked)) > kNeverReachedAfter;
}

/// A kind's line: "4 of 6 shared · 11.3 GB", "Not shared".
List<Part> kindSummary(SharingState s, DataKind k) {
  if (!s.kindOn(k)) {
    final offers = s.offersOfKind(k);
    if (offers.isEmpty) return const [Part('Not shared', Tone.quiet)];
    final bytes = offers.fold<int>(0, (n, o) => n + ((o['bytes'] as num?)?.toInt() ?? 0));
    final who = {for (final o in offers) if (o['peer_name'] is String) o['peer_name'] as String}.join(', ');
    return [const Part('Not shared', Tone.quiet), Part(' · $who has ${formatBytes(bytes)}')];
  }
  final items = s.itemsOf(k);
  final on = [for (final i in items) if (s.itemOn(k, i.item)) i];
  final parts = [
    Part(items.isEmpty ? 'Shared · nothing yet' : '${on.length} of ${items.length} shared · ${formatBytes(on.fold<int>(0, (n, i) => n + i.bytes))}'),
  ];
  final shares = s.sharesOfKind(k);
  int sum(String f) => shares.fold(0, (n, sh) => n + ((sh[f] as num?)?.toInt() ?? 0));
  if (sum('pending_files') > 0) parts.add(Part(' · ${formatBytes(sum('pending_bytes'))} to get', Tone.warn));
  return parts;
}

/// Turns a whole kind on or off; switching it on says first when what the other devices hold of it is more than fits.
Future<void> toggleKind(BuildContext context, SharingState s, DataKind k, bool on, Future<void> Function(Future<void> Function()) run, {
  Future<FreshAuthAnswer> Function(String)? serverPassword,
}) async {
  if (on) {
    final offered = s.offersOfKind(k).fold<int>(0, (n, o) => n + ((o['bytes'] as num?)?.toInt() ?? 0));
    final free = s.status['free_bytes'] as int?;
    final reserve = s.status['reserve_bytes'] as int? ?? 0;
    if (offered > 0 && free != null && offered > free - reserve) {
      say(context, '${k.sharingLabel} from the other device is ${formatBytes(offered)}; ${formatBytes(free)} is free. It will fetch what fits and pause.');
    }
  }
  await run(() => _changeLinkedSharing(context, s, on, k.sharingLabel, (fresh) => s.setShared(k, on, fresh: fresh), serverPassword));
}

Future<void> _changeLinkedSharing(BuildContext context, SharingState sharing, bool on, String name,
    Future<void> Function(String? fresh) change, Future<FreshAuthAnswer> Function(String)? serverPassword) async {
  if (!on || !sharing.onServer || !sharing.groupExchange) return change(null);
  final proof = await confirmSharingOwner(
    context, browser: true, title: 'Share $name', action: 'share $name with linked devices', serverPassword: serverPassword,
  );
  if (context.mounted && proof?.fresh != null) await change(proof!.fresh);
}

/// Settings > Sharing and sync > a kind (Library, Maps, ...): the kind's switch, Sync all, and every item with its own switch
/// and Sync now. New items follow the kind's switch; a private notebook starts off.
class SharingKindPage extends StatefulWidget {
  const SharingKindPage({super.key, required this.sharing, required this.kind, this.onOpenItem, this.serverPassword});

  final ShareItemOpener? onOpenItem;
  final Future<FreshAuthAnswer> Function(String)? serverPassword;

  final SharingState sharing;
  final DataKind kind;

  @override
  State<SharingKindPage> createState() => _SharingKindPageState();
}

/// "New libraries and ZIMs you add follow the Share Library switch."
String _newItemsNote(DataKind k) {
  const keep = 'Turning one off keeps your copy and theirs.';
  return switch (k.id) {
    'library' => 'New libraries and ZIMs you add follow the Share ${k.sharingLabel} switch. $keep',
    'regions' => 'New map layers follow the Share ${k.sharingLabel} switch. Directions, places and off-road are shared together, for every region. $keep',
    'models' => 'New models you add follow the Share ${k.sharingLabel} switch. $keep',
    'notebooks' => 'New notebooks you add follow the Share ${k.sharingLabel} switch. Private notebooks start off. $keep',
    'videos' => 'New videos you save follow the Share ${k.sharingLabel} switch. $keep',
    _ => 'New items follow the Share ${k.sharingLabel} switch. $keep',
  };
}

/// "1.4 GB · on Desk · Private".
List<Part>? _itemDetail(SharedItem i) {
  final parts = joinParts([
    if (i.bytes > 0) [Part(formatBytes(i.bytes))],
    if (!i.here && i.peers.isNotEmpty) [Part('on ${i.peers.join(', ')}')],
    if (i.item.private) [const Part('Private')],
  ]);
  return parts.isEmpty ? null : parts;
}

class _SharingKindPageState extends State<SharingKindPage> {
  SharingState get s => widget.sharing;
  DataKind get k => widget.kind;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    s.refreshItems();
  }

  Future<void> _run(Future<void> Function() f) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await f();
    } catch (e) {
      if (mounted) say(context, '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _sync(Future<Map<String, dynamic>> Function() f, Iterable<String> shares) => _run(() async {
    final reply = await f();
    if (mounted) say(context, s.syncResult(reply: reply, shareIds: shares, working: 'Sync requested'));
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final on = s.kindOn(k);
        final items = s.itemsOf(k)..sort((a, b) => a.item.name.toLowerCase().compareTo(b.item.name.toLowerCase()));
        return SettingsPage(
          title: k.sharingLabel,
          children: [
            SettingsGroup(
              rows: [
                SettingsRow(
                  key: const ValueKey('kind-switch'),
                  title: 'Share ${k.sharingLabel}',
                  status: kindSummary(s, k),
                  trailing: Switch(value: on, onChanged: _busy || !s.running ? null : (v) => toggleKind(context, s, k, v, _run, serverPassword: widget.serverPassword)),
                  onTap: _busy || !s.running ? null : () => toggleKind(context, s, k, !on, _run, serverPassword: widget.serverPassword),
                ),
              ],
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    const Expanded(child: GroupLabel('Items')),
                    TextButton.icon(
                      key: const ValueKey('kind-sync'),
                      icon: const Icon(Icons.sync, size: 20),
                      label: const Text('Sync all'),
                      onPressed: _busy || !on ? null : () => _sync(() => s.syncKind(k), k.shared().keys),
                    ),
                  ],
                ),
                if (items.isEmpty)
                  NoteText('Nothing of ${k.sharingLabel} on this device or the linked devices yet.')
                else
                  SettingsGroup(
                    rows: [
                      for (final i in items)
                        _ItemRow(
                          key: ValueKey('item-${i.item.key}'),
                          item: i,
                          on: s.itemOn(k, i.item),
                          busy: _busy,
                          onChanged: (v) => _run(() => _changeLinkedSharing(context, s, v, i.item.name,
                            (fresh) => s.setItem(k, i.item, v, fresh: fresh), widget.serverPassword)),
                          onSync: () => _sync(() => s.syncItem(i.item), [i.item.share]),
                          onOpen: widget.onOpenItem?.call(context, k, i.item),
                        ),
                    ],
                  ),
              ],
            ),
            NoteText(_newItemsNote(k)),
          ],
        );
      },
    );
  }
}

class _ItemRow extends StatelessWidget {
  const _ItemRow({super.key, required this.item, required this.on, required this.busy, required this.onChanged, required this.onSync, this.onOpen});

  /// The row opens the item; null: the row toggles sharing (the Switch always does).

  final SharedItem item;
  final bool on;
  final bool busy;
  final ValueChanged<bool> onChanged;
  final VoidCallback onSync;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final name = item.item.name;
    return SettingsRow(
      title: name,
      status: _itemDetail(item),
      onTap: onOpen ?? (busy ? null : () => onChanged(!on)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Sync $name now',
            icon: const Icon(Icons.sync, size: 20),
            color: context.t.secondary,
            onPressed: busy || !on ? null : onSync,
          ),
          const SizedBox(width: 4),
          Switch(value: on, onChanged: busy ? null : onChanged),
        ],
      ),
    );
  }
}

/// Settings > Sharing and sync > a linked device: how it is connected and when it was last seen, its free space when it says,
/// how settings go between the two (Settings), Sync now with it alone, Rename (what
/// this device calls it) and Unlink.
class SharingDevicePage extends StatefulWidget {
  const SharingDevicePage({super.key, required this.sharing, required this.peer, this.settingsSync, this.groups, this.confirmLock, this.serverPassword});

  final SharingState sharing;

  /// Settings between linked devices; null where the app has none (tests).
  final SettingsSync? settingsSync;
  final GroupsEnv? groups;

  /// The device's key.
  final String peer;

  /// The screen lock before Unlink; the phone's own when null (tests give their own).
  final Future<DeviceLockResult> Function(String title, String description)? confirmLock;

  /// Cache on Linux (a browser): checks the sign-in password typed again before Unlink; when null, a browser uses the server's own
  /// check ([confirmServerPassword]) and a phone asks its screen lock.
  final Future<FreshAuthAnswer> Function(String password)? serverPassword;

  @override
  State<SharingDevicePage> createState() => _SharingDevicePageState();
}

class _SharingDevicePageState extends State<SharingDevicePage> {
  SharingState get s => widget.sharing;
  bool _busy = false;

  Future<void> _run(Future<void> Function() f) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await f();
    } catch (e) {
      if (mounted) say(context, '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _rename(String now) async {
    final ctl = TextEditingController(text: now);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Device name'),
        content: TextField(key: const ValueKey('peer-name'), controller: ctl, autofocus: true),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctl.text.trim()), child: const Text('Save')),
        ],
      ),
    );
    if (name != null && name.isNotEmpty && name != now) await _run(() => s.renamePeer(widget.peer, name));
  }

  /// Both Unlink controls (the row and the button for a device never reached) ask once first, then for proof that it is the owner: the
  /// phone's screen lock must say yes (with none set it does not unlink and says why), and a browser asks for Cache Server's sign-in
  /// password again (the same rule as removing a member from a group).
  Future<void> _unlink(String name) async {
    if (!await confirmUnlink(context, name)) return;
    if (!mounted) return;
    final browser = s.onServer;
    final proof = await confirmOwner(
      context,
      title: 'Unlink $name?',
      description: browser ? 'Type the Cache Server password to unlink $name.' : "Confirm it's you to unlink $name.",
      noLock: 'Set up a screen lock before unlinking a device.',
      noPassword: 'Set a sign-in password for Cache Server before unlinking a device.',
      lock: widget.confirmLock,
      serverPassword: widget.serverPassword ?? (browser ? (p) => confirmServerPassword(p) : null),
      onCancelled: () => ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Not unlinked'))),
    );
    if (proof == null || !mounted) return;
    await _run(() async {
      await s.unlink(widget.peer, fresh: proof.fresh);
      if (mounted) Navigator.of(context).pop();
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final p = s.peerOf(widget.peer);
        if (p == null) return const SettingsPage(title: 'Linked device', children: [NoteText('This device is no longer linked.')]);
        final name = p['name'] as String? ?? '';
        final free = p['free_bytes'];
        final k = context.t;
        final status = peerStatus(p, entryHost: s.entryHostOf);
        return SettingsPage(
          title: name,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const GroupLabel('Status'),
                Material(
                  key: const ValueKey('device-status'),
                  color: k.surface,
                  borderRadius: BorderRadius.circular(16),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // The row's line, with its first part as the heading.
                        Text(status.first.text, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: k.text)),
                        // While it is connected the heading is all (it is here now); otherwise when it was last seen.
                        if (status.length > 1 && status.first.tone != Tone.ok) ...[
                          const SizedBox(height: 2),
                          statusText(context, [Part(status.skip(1).map((x) => x.text).join().replaceFirst(' · ', ''))], size: 14, maxLines: null),
                        ],
                        if (free is int) ...[const SizedBox(height: 2), statusText(context, [Part('${formatBytes(free)} free')], size: 14)],
                        if (neverReached(p)) ...[
                          const SizedBox(height: 10),
                          Text("This device hasn't connected since it was linked.", key: const ValueKey('device-never'), style: TextStyle(fontSize: 14, color: k.text)),
                          const SizedBox(height: 8),
                          OutlinedButton.icon(
                            key: const ValueKey('device-unlink-never'),
                            icon: Icon(Icons.link_off, size: 18, color: k.emergency),
                            label: Text('Unlink', style: TextStyle(color: k.emergency)),
                            onPressed: _busy ? null : () => _unlink(name),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
            if (s.waitingFor(widget.peer).isNotEmpty) _Waiting(items: s.waitingFor(widget.peer)),
            if (widget.settingsSync != null)
              DeviceSettingsSection(
                key: const ValueKey('device-settings'),
                sync: widget.settingsSync!,
                peer: widget.peer,
                name: name,
                // Known once it has answered: an older version never says it keeps links.
                known: p['link_known'] == true || p['last_seen'] == null,
                busy: _busy,
                label: 'This link',
              ),
            if (s.groupChoicesEnabled && widget.groups != null)
              SharedGroupsSection(key: ValueKey(widget.peer), env: widget.groups!, peer: widget.peer),
            SettingsGroup(
              rows: [
                SettingsRow(
                  key: const ValueKey('device-activity'),
                  title: 'Activity',
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => _ActivityPage(sharing: s))),
                ),
                SettingsRow(key: const ValueKey('device-rename'), title: 'Rename', onTap: _busy ? null : () => _rename(name)),
              ],
            ),
            FilledButton(
              key: const ValueKey('device-sync'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: _busy
                  ? null
                  : () => _run(() async {
                      final reply = await s.syncPeer(widget.peer);
                      if (context.mounted) say(context, s.syncResult(reply: reply, peer: widget.peer, working: 'Sync requested'));
                    }),
              child: const Text('Sync now', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            ),
            OutlinedButton(
              key: const ValueKey('device-unlink'),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(52),
                foregroundColor: k.emergency,
                side: BorderSide(color: k.emergency.withValues(alpha: 0.7), width: 1.5),
              ),
              onPressed: _busy ? null : () => _unlink(name),
              child: const Text('Unlink', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            ),
          ],
        );
      },
    );
  }
}

/// A device's Activity: the engine's log and this app's own lines, newest first (the same list as the Activity on Sharing and sync).
class _ActivityPage extends StatelessWidget {
  const _ActivityPage({required this.sharing});

  final SharingState sharing;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: sharing,
    builder: (context, _) {
      final entries = sharing.activity;
      return SettingsPage(
        title: 'Activity',
        children: [
          if (entries.isEmpty) const NoteText('Nothing yet.'),
          for (final e in entries.take(30))
            _ActivityRow(entry: e, padding: const EdgeInsets.symmetric(horizontal: 6)),
        ],
      );
    },
  );
}

/// What waits for a faster connection, grouped by kind the way mockup 5 names it: "Region map" for the map files (any number) and "N
/// photos" for a notebook's photos. Any other kind is named by its share's name (a library, models, videos...), and a folder's whole
/// list by its share's name too; each row adds up the sizes of its files.
List<({String label, int bytes})> waitingGroups(List<Map<String, dynamic>> items) {
  const maps = {'maps', 'regions'};
  const photoExt = {'jpg', 'jpeg', 'png', 'heic', 'heif', 'webp', 'gif'};
  final order = <String>[];
  final bytes = <String, int>{};
  final photos = <String, int>{};
  final names = <String, String>{};
  for (final w in items) {
    final share = (w['share_id'] as String?) ?? '';
    final path = (w['path'] as String?) ?? '';
    final ext = path.contains('.') ? path.split('.').last.toLowerCase() : '';
    final String key;
    if (maps.contains(share)) {
      key = 'maps';
      names[key] = 'Region map';
    } else if (share == 'notebooks' && w['what'] == 'file' && photoExt.contains(ext)) {
      key = 'photos';
      photos[key] = (photos[key] ?? 0) + 1;
    } else {
      key = 'share:$share';
      names[key] = (w['share'] as String?) ?? share;
    }
    if (!order.contains(key)) order.add(key);
    bytes[key] = (bytes[key] ?? 0) + ((w['size'] as num?)?.toInt() ?? 0);
  }
  return [
    for (final key in order)
      (
        label: key == 'photos' ? (photos[key] == 1 ? '1 photo' : '${photos[key]} photos') : names[key]!,
        bytes: bytes[key]!,
      ),
  ];
}

/// "Waiting for Wi-Fi or a hotspot": what the engine holds back from a device until a faster link, one row per kind with its size.
class _Waiting extends StatelessWidget {
  const _Waiting({required this.items});

  final List<Map<String, dynamic>> items;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Column(
      key: const ValueKey('device-waiting'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const GroupLabel('Waiting for Wi-Fi or a hotspot'),
        SettingsGroup(
          rows: [
            for (final g in waitingGroups(items))
              SettingsRow(
                title: g.label,
                chevron: false,
                trailing: g.bytes > 0 ? Text(formatBytes(g.bytes), style: TextStyle(fontSize: 15, color: k.secondary)) : null,
              ),
          ],
        ),
        const SizedBox(height: 10),
        const NoteText('These go the next time the devices are on the same Wi-Fi, or both use an entry point that allows files this big.'),
      ],
    );
  }
}

class _Log extends StatelessWidget {
  const _Log({required this.entries});

  final List<Map<String, dynamic>> entries;

  @override
  Widget build(BuildContext context) {
    if (entries.isEmpty) return const SizedBox.shrink();
    return ExpansionTile(
      title: const Text('Activity'),
      tilePadding: const EdgeInsets.symmetric(horizontal: 6),
      children: [
        for (final e in entries.take(30))
          _ActivityRow(entry: e),
      ],
    );
  }
}

class _ActivityRow extends StatelessWidget {
  const _ActivityRow({required this.entry, this.padding});

  final Map<String, dynamic> entry;
  final EdgeInsets? padding;

  @override
  Widget build(BuildContext context) {
    final key = entry['recently_deleted_key'] as String?;
    final open = openRecentlyDeleted;
    return ListTile(
      dense: true,
      contentPadding: padding,
      title: Text('${entry['text'] as String? ?? ''}${entry['restored_locally'] == true ? ' · Restored on this device only' : ''}'),
      trailing: Text(_ago(entry['at'] as int?), style: TextStyle(color: context.t.secondary, fontSize: 12)),
      onTap: key == null || open == null ? null : () => open(context, key),
    );
  }
}

/// What the Sharing page says about syncing with Cache closed: on Android about once an hour, on iPhone only when iOS allows it
/// (iOS decides if and when it runs Cache in the background, and gives it seconds); nothing elsewhere.
String? syncBackgroundNote({bool? android, bool? ios}) {
  if (android ?? plat.isAndroid) {
    return 'When Cache is closed, this phone syncs about once an hour if a linked device is in reach.';
  }
  if (ios ?? plat.isIOS) {
    return 'On iPhone, background sync runs only when iOS allows it, so it can be late. Open Cache to sync now.';
  }
  return null;
}

/// "2 linked devices", "1 linked device", "No linked devices": Settings' line for Sharing and sync.
String linkedDevicesLine(int n) => n == 0 ? 'No linked devices' : '$n linked ${n == 1 ? 'device' : 'devices'}';
