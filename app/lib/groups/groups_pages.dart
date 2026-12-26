import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:math' show Random;

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../app_fs.dart' show appTempPath;
import '../location/position_source.dart' show LocationPermissionState;
import '../platform.dart' as plat;
import '../platform/owner_check.dart';
import '../platform/share_or_copy.dart' show shareOrCopy, systemShareAvailable;
import '../screens/settings/link_scan_screen.dart';
import '../screens/settings/sharing_page.dart' show LinkQr, peerStatus;
import '../screens/settings/widgets.dart';
import '../settings/location_access.dart';
import '../sharing/groups_models.dart';
import '../sharing/link_scan.dart';
import '../sharing/link_url.dart';
import '../sharing/nearby.dart';
import '../sharing/sharing_state.dart';
import '../theme.dart';
import '../weather/alert_notifier.dart' show GroupRequestTap;
import 'device_location_page.dart';
import 'group_place_notices.dart' show ArrivalNoticesRow;
import 'groups_controller.dart';
import 'group_requests.dart';
import 'group_sync_rows.dart';
import 'groups_env.dart';
import 'groups_sheets.dart';
import 'groups_text.dart';
import 'invite_share.dart';

String _why(Object e) => e is CacheSearchException ? e.message : 'That did not work. Try again.';

/// The Groups screen: what Groups is for while there are none, the requests and this device's own waiting joins, each group with what
/// this device's location is doing there, then "Join a group" and "Create a group".
class GroupsSection extends StatefulWidget {
  const GroupsSection({super.key, required this.env, this.openJoin});

  final GroupsEnv env;
  final Future<void> Function(BuildContext)? openJoin;

  @override
  State<GroupsSection> createState() => _GroupsSectionState();
}

class _GroupsSectionState extends State<GroupsSection> {
  GroupsEnv get env => widget.env;
  late final AnsweredCards _shown = AnsweredCards(env.groups);
  StreamSubscription<Group>? _joined;

  @override
  void initState() {
    super.initState();
    // A request to join that was said yes to while this screen shows (the person came back here to wait): notifications are offered
    // now, as right after any join. A page over this one (the join page, the group page) offers them itself.
    _joined = env.groups.joinedGroups.listen((_) {
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
      unawaited(offerGroupNotifications(context, env, force: true));
    });
  }

  @override
  void dispose() {
    unawaited(_joined?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final g = env.groups;
    return ListenableBuilder(
      listenable: Listenable.merge([g, g.sharing]),
      builder: (context, _) {
        final now = g.now;
        final none = g.groups.isEmpty;
        final opening = !g.loaded && (g.sharing.starting || g.sharing.enabled || g.sharing.error != null);
        if (opening) return NoteText(g.error ?? g.sharing.error ?? 'Loading…');
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (none && !g.loaded)
              Padding(padding: const EdgeInsets.only(bottom: 12), child: NoteText(g.error ?? 'Loading…')),
            if (none && g.loaded && g.joining.isEmpty) const Padding(padding: EdgeInsets.only(bottom: 12), child: NoteText(kGroupsIntro, key: ValueKey('groups-intro'))),
            for (final p in g.joining) Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: JoinWaitingCard(key: ValueKey('joining-${p.request}'), env: env, request: p.request, groupName: p.groupName, initial: p.state, expires: p.expires, onJoined: (_) => g.refresh(), onBack: () => g.dismissJoining(p.request)),
            ),
            for (final r in g.requests)
              if (_shown.shows(r)) Padding(padding: const EdgeInsets.only(bottom: 12), child: JoinRequestCard(key: ValueKey('card-${r.id}'), request: r, groups: g, showGroup: true)),
            SettingsGroup(
              label: none ? null : 'Your groups',
              rows: [
                for (final x in g.groups)
                  SettingsRow(
                    key: ValueKey('group-${x.id}'),
                    icon: Icons.group_outlined,
                    title: x.name,
                    status: [
                      Part('${membersText(x.memberCount)} · '),
                      Part(yourSharingText(x.sharing, now), x.sharing.isSharing ? Tone.ok : (x.sharing.isPaused ? Tone.warn : Tone.normal)),
                    ],
                    statusLines: 2,
                    onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => GroupPage(env: env, groupId: x.id))),
                  ),
                SettingsRow(
                  key: const ValueKey('join-group'),
                  icon: Icons.group_add_outlined,
                  title: 'Join a group',
                  onTap: () {
                    final open = widget.openJoin;
                    unawaited(open != null
                        ? open(context)
                        : Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => JoinGroupPage(env: env))));
                  },
                ),
                SettingsRow(
                  key: const ValueKey('create-group'),
                  icon: Icons.add,
                  title: 'Create a group',
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => CreateGroupPage(env: env))),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

/// "Find a phone nearby", for someone joining: this phone can be seen nearby while the page is open, and the invite shows over it (the
/// three words) once a member taps Invite on theirs. It never offers to link the two phones: that is Sharing and sync's.
class JoinNearbyPage extends StatefulWidget {
  const JoinNearbyPage({super.key, required this.env});

  final GroupsEnv env;

  @override
  State<JoinNearbyPage> createState() => _JoinNearbyPageState();
}

class _JoinNearbyPageState extends State<JoinNearbyPage> {
  late final NearbyController _nearby = widget.env.nearby?.call() ?? NearbyController(widget.env.groups.sharing.groupNearby);

  @override
  void initState() {
    super.initState();
    _nearby.addListener(_rebuild);
    _nearby.open();
  }

  @override
  void dispose() {
    _nearby.removeListener(_rebuild);
    _nearby.close();
    if (widget.env.nearby == null) _nearby.dispose();
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return SettingsPage(
      title: 'Find a phone nearby',
      children: [
        if (!_nearby.available)
          const NoteText("Finding phones nearby doesn't work on this device. Ask someone in the group for a code instead.", key: ValueKey('join-nearby-off'))
        else ...[
          Container(
            key: const ValueKey('join-nearby-waiting'),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(20)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Keep this page open', style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 6),
                Text(kJoinNearbyHint, style: TextStyle(color: k.secondary)),
                const SizedBox(height: 14),
                Row(
                  children: [
                    const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2.5)),
                    const SizedBox(width: 12),
                    Text('Looking…', style: TextStyle(color: k.secondary)),
                  ],
                ),
              ],
            ),
          ),
          const NoteText('When the invite shows, check that both phones show the same three words.'),
        ],
      ],
    );
  }
}

/// "Create a group": a name, then the group page.
class CreateGroupPage extends StatefulWidget {
  const CreateGroupPage({super.key, required this.env});

  final GroupsEnv env;

  @override
  State<CreateGroupPage> createState() => _CreateGroupPageState();
}

class _CreateGroupPageState extends State<CreateGroupPage> {
  final _name = TextEditingController();
  late final _me = TextEditingController(text: widget.env.groups.hasOwnName ? widget.env.groups.myName : '');
  bool _busy = false;

  @override
  void dispose() {
    _name.dispose();
    _me.dispose();
    super.dispose();
  }

  bool get _ready => nameOk(_name.text) && nameOk(_me.text);

  Future<void> _create() async {
    final name = _name.text.trim();
    if (!_ready || _busy) return;
    setState(() => _busy = true);
    try {
      // The name goes first: the group keeps the name its members had when they joined (or made it).
      await widget.env.groups.setMyName(_me.text);
      final id = await widget.env.groups.create(name);
      if (!mounted) return;
      await Navigator.of(context).pushReplacement(MaterialPageRoute<void>(builder: (_) => GroupPage(env: widget.env, groupId: id, justCreated: true)));
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        say(context, _why(e));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingsPage(
      title: 'Create a group',
      children: [
        TextField(
          key: const ValueKey('group-name'),
          controller: _name,
          autofocus: true,
          textCapitalization: TextCapitalization.sentences,
          textInputAction: TextInputAction.done,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(hintText: 'Group name', border: const OutlineInputBorder(), errorText: nameProblem(_name.text)),
        ),
        YourGroupNameField(controller: _me, enabled: !_busy, onChanged: (_) => setState(() {}), onSubmitted: (_) => _create()),
        const NoteText(kCreateNote),
        FilledButton(key: const ValueKey('group-create'), onPressed: _busy || !_ready ? null : _create, child: _busy ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.5)) : const Text('Create')),
      ],
    );
  }
}

/// "Join a group": scan a member's QR code or type the code; then a confirm, the wait while the engine finds a member, and the group
/// page after a member approves.
class JoinGroupPage extends StatefulWidget {
  const JoinGroupPage({super.key, required this.env, this.invite, this.initialCode, this.groupName, this.initialAnchor, this.beforeJoin, this.turnsOnGroups});

  final GroupsEnv env;
  final GroupInviteLink? invite;
  final String? initialCode;
  final Future<void> Function()? beforeJoin;
  final bool Function()? turnsOnGroups;

  /// What the group is called, when the invite said (the code alone does not): the confirm names it. Null: "this group".
  final String? groupName;

  /// The anchor the link that opened the page carried with [initialCode] (see link_url.dart kLinkAnchorKey); null: none.
  final String? initialAnchor;

  @override
  State<JoinGroupPage> createState() => _JoinGroupPageState();
}

class _JoinGroupPageState extends State<JoinGroupPage> {
  late final _code = TextEditingController(text: widget.initialCode ?? '');
  late final _me = TextEditingController(text: widget.env.groups.hasOwnName
      ? widget.env.groups.myName
      : widget.invite != null ? _suggestName() : '');
  late GroupInviteLink? _candidate = widget.invite ?? _initialCandidate();
  late bool _inviteOnly = widget.invite != null;
  bool _busy = false;
  /// The request waiting for a member's answer (null: none yet), what the group is called, how it stands, and the poll that asks.
  String? _request;
  String _asked = '';
  DateTime? _expires;
  String? _problem;

  /// The problem is one a fresh invite solves: "Ask for a fresh invite" shows under it.
  bool _askFresh = false;

  LinkScanner? get _scanner => widget.env.scanner ?? defaultLinkScanner();

  @override
  void dispose() {
    _code.dispose();
    _me.dispose();
    super.dispose();
  }

  GroupInviteLink? _initialCandidate() {
    final code = widget.initialCode;
    if (code == null || !isGroupInviteCode(code)) return null;
    return GroupInviteLink(code: code, name: widget.groupName, anchor: widget.initialAnchor);
  }

  static String _suggestName() {
    const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final random = Random.secure();
    return 'Member ${List.generate(4, (_) => alphabet[random.nextInt(alphabet.length)]).join()}';
  }

  String get _knownName => _candidate?.name ?? '';

  String get _confirmTitle {
    final n = _knownName;
    return n.isEmpty ? 'Join this group?' : 'Join $n?';
  }

  Future<void> _scan() async {
    final scanner = _scanner;
    if (scanner == null) return;
    final read = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => LinkScanScreen(scanner: scanner)));
    if (read != null && mounted) _readCode(read, scanned: true);
  }

  void _readCode(String text, {bool scanned = false}) {
    setState(() {
      _askFresh = false;
      _problem = null;
      _candidate = null;
      _inviteOnly = false;
      try {
        final invite = groupInviteFrom(text);
        if (invite == null) {
          if (scanned || isLinkUrl(text) || isShortLinkCode(text) && linkCodeFrom(text).replaceAll('-', '').length == 39) {
            _problem = 'This is a device link code. Use Sharing and sync to link devices.';
          }
          return;
        }
        _candidate = invite;
        _inviteOnly = scanned || isLinkUrl(text) || text.trim().startsWith(groupInvitePrefix);
        if (_inviteOnly && _me.text.trim().isEmpty) {
          _me.text = widget.env.groups.hasOwnName ? widget.env.groups.myName : _suggestName();
        }
      } on BadLinkCode catch (e) {
        _problem = e.message;
      }
    });
  }

  Future<void> _nearby() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.env.groups.joinNearbyFromInvite(() async {
        await widget.beforeJoin?.call();
        if (!mounted) return;
        await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => JoinNearbyPage(env: widget.env)));
      });
    } catch (e) {
      if (mounted) setState(() => _problem = _why(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _join() async {
    final candidate = _candidate;
    if (_busy || candidate == null || !nameOk(_me.text)) return;
    setState(() {
      _busy = true;
      _problem = null;
      _askFresh = false;
    });
    try {
      final r = await widget.env.groups.joinWithName(
        candidate.code,
        _me.text,
        anchor: candidate.anchor,
        beforeJoin: widget.beforeJoin,
        onNameSaveFailed: () {
          if (mounted) say(context, 'Your device name could not be saved.');
        },
      );
      if (!mounted) return;
      if (r.pending) {
        setState(() {
          _busy = false;
          _request = r.request;
          _asked = r.groupName;
          _expires = r.expires;
        });
        return;
      }
      await _open(r.group!);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          final p = e is BadLinkCode ? (text: e.message, askFresh: false) : joinProblemText(_why(e));
          _problem = p.text;
          _askFresh = p.askFresh;
        });
      }
    }
  }

  /// The members said yes: the group page.
  Future<void> _open(String id) async {
    await widget.env.groups.refresh();
    if (!mounted) return;
    await Navigator.of(context).pushReplacement(MaterialPageRoute<void>(builder: (_) => GroupPage(env: widget.env, groupId: id, justJoined: true)));
  }

  /// "Back" on the rejected and expired screens, or Cancel before joining.
  void _again() => setState(() {
    _request = null;
    _candidate = null;
    _inviteOnly = false;
    _problem = null;
    _askFresh = false;
    _code.clear();
  });

  void _cancel() {
    if (widget.invite != null && _inviteOnly) {
      Navigator.of(context).pop();
    } else {
      _again();
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final scanner = _scanner;
    final enabling = widget.turnsOnGroups?.call() == true;
    final children = _request != null
      ? <Widget>[JoinWaitingCard(env: widget.env, request: _request!, groupName: _asked, expires: _expires, onJoined: _open, onBack: _again)]
      : <Widget>[
        if (!_inviteOnly) ...[
          NoteText(scanner != null
              ? "Scan the QR code on a member's phone, or type the invite code."
              : 'Type the invite code a member shows you.'),
          if (scanner != null) FilledButton.icon(
            key: const ValueKey('join-scan'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: _busy ? null : _scan,
            icon: const Icon(Icons.qr_code_scanner),
            label: const Text('Scan a code'),
          ),
          TextField(
            key: const ValueKey('join-code'),
            controller: _code,
            autofocus: widget.initialCode == null,
            enabled: !_busy,
            autocorrect: false,
            textCapitalization: TextCapitalization.none,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 18),
            onChanged: _readCode,
            decoration: const InputDecoration(hintText: 'Invite link or CACHE-…', border: OutlineInputBorder()),
          ),
          if (widget.initialCode == null && _candidate == null) TextButton.icon(
            key: const ValueKey('join-nearby'),
            onPressed: _busy ? null : _nearby,
            icon: const Icon(Icons.wifi_tethering),
            label: const Text('Find a phone nearby'),
          ),
        ],
        if (_problem != null) Text(_problem!, key: const ValueKey('join-problem'), style: TextStyle(color: k.emergency)),
        if (_problem != null && _askFresh)
          OutlinedButton.icon(
            key: const ValueKey('join-ask-fresh'),
            onPressed: () => shareOrCopy(context, freshInviteAsk(_knownName), share: widget.env.share ?? _InviteCodePageState._systemShare, copied: 'Message copied'),
            icon: const Icon(Icons.send_outlined),
            label: const Text('Ask for a fresh invite'),
          ),
        if (_candidate != null)
          Container(
            key: const ValueKey('join-confirm'),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(20)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_confirmTitle, key: const ValueKey('join-confirm-title'), style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 6),
                Text(_busy ? kLookingForGroup : enabling
                    ? 'Joining turns on Groups. Your location stays off for this group.'
                    : 'Your location stays off until you turn it on.', style: TextStyle(color: k.secondary)),
                if (enabling) ...[
                  const SizedBox(height: 6),
                  Text('Sync resumes for existing groups. Any location sharing stays paused until you resume it.', style: TextStyle(color: k.secondary)),
                ],
                const SizedBox(height: 14),
                YourGroupNameField(controller: _me, enabled: !_busy, onChanged: (_) => setState(() {})),
                if (_inviteOnly) ...[
                  const SizedBox(height: 6),
                  Text('This name is also used in Sharing and sync.', style: TextStyle(color: k.secondary)),
                ],
                const SizedBox(height: 14),
                if (_busy)
                  const LinearProgressIndicator()
                else
                  Row(
                    children: [
                      Expanded(child: OutlinedButton(key: const ValueKey('join-cancel'), onPressed: _cancel, child: const Text('Cancel'))),
                      const SizedBox(width: 12),
                      Expanded(child: FilledButton(key: const ValueKey('join-go'), onPressed: !nameOk(_me.text) ? null : _join, child: const Text('Join'))),
                    ],
                  ),
              ],
            ),
          ),
      ];
    return PopScope(
      canPop: !_busy,
      child: SettingsPage(title: 'Join a group', children: children),
    );
  }
}

/// A group: this device's location with it, then the members, invite, and leave.
class GroupPage extends StatefulWidget {
  const GroupPage({super.key, required this.env, required this.groupId, this.justJoined = false, this.justCreated = false});

  final GroupsEnv env;
  final String groupId;

  /// Offer notifications after admission. Location sharing stays off.
  final bool justJoined;

  /// Just made: the notifications question opens over the page (no share prompt: the switch is on the page).
  final bool justCreated;

  @override
  State<GroupPage> createState() => _GroupPageState();
}

class _GroupPageState extends State<GroupPage> {
  GroupsController get _g => widget.env.groups;
  SharingState get _s => _g.sharing;
  late final AnsweredCards _shown = AnsweredCards(_g);

  List<GroupMember> _members = const [];
  Map<String, GroupPosition> _positions = const {};
  StreamSubscription<List<GroupPosition>>? _sub;
  int _membersFor = -1;
  bool _busy = false;

  /// Cache on Linux: the place the server was told it is in (null: none, or not read yet: [_placeRead]).
  FixedLocation? _place;
  bool _placeRead = false;

  /// Whether the phone lets Cache have the location all the time (read again after the location questions).
  bool _always = true;

  Future<void> _readAlways() async {
    if (widget.env.location == null) return;
    try {
      final level = await (widget.env.access ?? GeolocatorAccessProbe()).read();
      if (mounted) setState(() => _always = level == LocationAccess.always);
    } catch (_) {}
  }

  Future<void> _loadPlace() async {
    try {
      final p = await _s.deviceLocation();
      if (mounted) setState(() => _place = p);
    } catch (_) {}
    if (mounted) setState(() => _placeRead = true);
  }

  Future<void> _setPlace() async {
    final saved = await Navigator.of(context).push<bool>(MaterialPageRoute(builder: (_) => DeviceLocationPage(env: widget.env, current: _place)));
    if (saved == true) await _loadPlace();
  }

  @override
  void initState() {
    super.initState();
    _g.addListener(_changed);
    if (widget.env.fixedLocation) _loadPlace();
    unawaited(_readAlways());
    _sub =_s.positions(widget.groupId).listen((rows) {
      if (mounted) setState(() => _positions = {for (final p in rows) p.dev: p});
    }, onError: (Object _) {});
    _loadMembers();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      // Requests to join, leaving and renames are told in notifications whether or not this device shares its location: asked right
      // after a create or a join, and otherwise the first time a group is opened in this run.
      await offerGroupNotifications(context, widget.env, force: widget.justJoined || widget.justCreated);
    });
  }

  @override
  void dispose() {
    _g.removeListener(_changed);
    unawaited(_sub?.cancel());
    super.dispose();
  }

  void _changed() {
    final v = _g.byId(widget.groupId)?.version ?? -1;
    if (v != _membersFor) _loadMembers();
    if (mounted) setState(() {});
  }

  Future<void> _loadMembers() async {
    _membersFor = _g.byId(widget.groupId)?.version ?? -1;
    try {
      final m = await _g.members(widget.groupId);
      if (mounted) setState(() => _members = m);
    } catch (_) {}
  }

  Future<T?> _run<T>(Future<T> Function() f) async {
    if (_busy) return null;
    setState(() => _busy = true);
    try {
      return await f();
    } catch (e) {
      if (mounted) say(context, _why(e));
      return null;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _turnOn() async {
    final env = widget.env;
    await _run(() async {
      await env.askNotifications?.call();
      if (!mounted) return;
      final background = await _askBackground();
      if (background == null || !mounted) return;
      await _g.start(widget.groupId, GroupPrecision.approx, background: background);
      env.background?.apply();
    });
  }

  Future<bool> _allowLocation() async {
    final loc = widget.env.location!;
    final got = await loc.request(explain: () async => true);
    if (got || loc.permission == LocationPermissionState.granted) return true;
    if (mounted) say(context, "Cache cannot see where you are yet. Turn location on for Cache in the phone's settings, then try again.");
    return false;
  }

  /// The explainer and the permission for keeping sharing while Cache is closed: true "Yes, keep sharing", false "Only while Cache is
  /// open", null when the person backed out or Cache may not see where they are. A device without GPS (a browser) has nothing to ask:
  /// false.
  Future<bool?> _askBackground() async {
    final env = widget.env;
    final loc = env.location;
    if (loc == null) return false;
    final name = _g.byId(widget.groupId)?.name ?? 'the group';
    final probe = env.access ?? GeolocatorAccessProbe();
    final level = await probe.read();
    if (!mounted) return null;
    final choice = await showLocationExplainer(context, groupName: name, ios: env.ios ?? plat.isIOS, needsPermission: level != LocationAccess.always);
    if (choice == null || !mounted) return null;
    final wantsAlways = choice == ExplainerChoice.continueOn;
    if (!await _allowLocation()) return null;
    // "All the time" is a second step, after "while using" (Android 11 and later and iPhone both work that way): Yes goes on to it.
    if (!mounted) return null;
    if (wantsAlways && await probe.read() == LocationAccess.whileUsing && mounted) await probe.upgrade();
    final always = await probe.read() == LocationAccess.always;
    if (mounted) setState(() => _always = always);
    // Said once, in plain words; the question is not asked again by itself.
    if (wantsAlways && !always && mounted) say(context, kAlwaysDeclined);
    return wantsAlways && always;
  }

  /// "Keep sharing when Cache is closed" for this group alone.
  Future<void> _setBackground(bool on) async {
    if (on) {
      final b = await _askBackground();
      if (b != true || !mounted) return;
    }
    await _run(() => _g.setBackground(widget.groupId, on));
    widget.env.background?.apply();
  }

  Future<void> _pause(Duration d) => _run(() => _g.pause(widget.groupId, _g.now.add(d)));

  Future<void> _invitePeople() => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => InvitePeoplePage(env: widget.env, groupId: widget.groupId)));

  Future<void> _memberTapped(GroupMember m, Group g, String label) async {
    final act = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(padding: const EdgeInsets.fromLTRB(24, 0, 24, 8), child: Text(label, style: Theme.of(c).textTheme.titleLarge)),
            ListTile(key: const ValueKey('member-remove'), minTileHeight: 56, leading: Icon(Icons.person_remove_outlined, color: c.t.emergency), title: Text('Remove from ${g.name}', style: TextStyle(color: c.t.emergency)), onTap: () => Navigator.pop(c, 'remove')),
          ],
        ),
      ),
    );
    if (!mounted || act == null) return;
    if (act == 'remove') {
      final browser = widget.env.serverPassword != null;
      if (!await confirmRemoveSheet(context, deviceName: label, groupName: g.name, needsApproval: g.memberCount > 2, onlyTwo: g.memberCount == 2, browser: browser) || !mounted) return;
      // Only a positive answer counts: a phone with no screen lock, or a server whose sign-in has no password, cannot remove.
      final proof = await confirmOwner(
        context,
        title: 'Remove $label?',
        description: browser ? 'Type the Cache Server password to remove $label from ${g.name}.' : 'Confirm with your screen lock to remove $label from ${g.name}.',
        noLock: kNoLockToRemove,
        noPassword: kNoPasswordToRemove,
        lock: widget.env.confirmLock,
        serverPassword: widget.env.serverPassword,
      );
      if (proof == null || !mounted) return;
      final ch = await _run(() => _g.remove(widget.groupId, m.dev, fresh: proof.fresh));
      if (ch != null && ch.pending && mounted) say(context, 'Asked the other members to approve removing $label.');
      await _loadMembers();
    }
  }

  /// "Rename group": the name field; alone it is done at once, else the other members are asked.
  Future<void> _rename(Group g) async {
    final field = TextEditingController(text: g.name);
    final name = await showDialog<String>(
      context: context,
      builder: (d) => StatefulBuilder(
        builder: (d, set) {
          final text = field.text.trim();
          final tooLong = utf8.encode(text).length > 64;
          return AlertDialog(
            title: const Text('Rename group'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  key: const ValueKey('rename-field'),
                  controller: field,
                  autofocus: true,
                  textCapitalization: TextCapitalization.sentences,
                  onChanged: (_) => set(() {}),
                  decoration: InputDecoration(border: const OutlineInputBorder(), errorText: tooLong ? 'That name is too long.' : null),
                ),
                if (g.memberCount > 1) const Padding(padding: EdgeInsets.only(top: 8), child: Text('Another member has to approve the new name.', key: ValueKey('rename-note'))),
              ],
            ),
            actions: [
              TextButton(key: const ValueKey('rename-cancel'), onPressed: () => Navigator.pop(d), child: const Text('Cancel')),
              FilledButton(key: const ValueKey('rename-save'), onPressed: text.isEmpty || tooLong || text == g.name ? null : () => Navigator.pop(d, text), child: const Text('Rename')),
            ],
          );
        },
      ),
    );
    if (name == null || !mounted) return;
    final ch = await _run(() => _g.rename(widget.groupId, name));
    if (ch != null && ch.pending && mounted) say(context, 'Asked the other members to approve renaming the group.');
  }

  Future<void> _leave(Group g) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Leave ${g.name}?'),
        content: const Text('You stop seeing the group\'s members and they stop seeing you.'),
        actions: [
          TextButton(key: const ValueKey('leave-cancel'), onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(key: const ValueKey('leave-confirm'), onPressed: () => Navigator.pop(c, true), child: const Text('Leave')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final left = await _run(() async {
      await _g.leave(widget.groupId);
      return true;
    });
    if (left == true && mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final g = _g.byId(widget.groupId);
    if (g == null) return _gone();
    _lastName = g.name;
    final now = _g.now;
    final labels = _labels;
    return SettingsPage(
      title: g.name,
      children: [
        _YourLocation(
          group: g,
          busy: _busy,
          now: now,
          onSwitch: (on) => on ? _turnOn() : _stop(),
          onPrecision: (p) => _run(() => _g.setPrecision(widget.groupId, p)),
          onPause: _pause,
          onTomorrow: () => _run(() => _g.pause(widget.groupId, GroupsController.tomorrowMorning(now))),
          onStop: _stop,
          onResume: () async {
            final shares = await _run(() => _g.resume(widget.groupId));
            if (shares == false && context.mounted) say(context, kStillHeldByAll);
          },
          heldByAll: _g.heldByAll(widget.groupId),
          allUntil: _g.allPaused?.until,
          onResumeAll: () => _run(_g.resumeAll),
          onBackground: widget.env.location == null ? null : _setBackground,
          always: _always,
          fixedLocation: widget.env.fixedLocation,
          place: _place,
          placeRead: _placeRead,
          onPlace: _setPlace,
        ),
        for (final r in _g.requests.where((r) => r.group == widget.groupId && _shown.shows(r)))
          JoinRequestCard(key: ValueKey('card-${r.id}'), request: r, groups: _g),
        FilledButton.icon(
          key: const ValueKey('invite-people'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
          onPressed: _invitePeople,
          icon: const Icon(Icons.person_add_alt_1),
          label: const Text('Invite people'),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const GroupLabel('Members'),
            SettingsGroup(rows: [for (final m in _members) _memberRow(m, g, now, labels)]),
          ],
        ),
        SettingsGroup(rows: [SettingsRow(key: const ValueKey('group-activity'), icon: Icons.history, title: 'Activity', onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ActivityPage(groups: _g, groupId: widget.groupId, groupName: g.name, openPlace: widget.env.openPlace))))]),
        ArrivalNoticesRow(key: const ValueKey('arrival-notices-row'), sharing: _s, group: widget.groupId),
        if (_s.groupChoicesEnabled)
          GroupSyncRows(key: ValueKey('group-choices-${g.id}'), env: widget.env, group: g)
        else
          const NoteText('Notebooks, places, library and more are coming.'),
        SettingsGroup(
          rows: [
            SettingsRow(key: const ValueKey('rename-group'), icon: Icons.edit_outlined, title: 'Rename group', onTap: _busy ? null : () => _rename(g)),
            SettingsRow(key: const ValueKey('leave-group'), icon: Icons.logout, title: 'Leave group', danger: true, chevron: false, onTap: _busy ? null : () => _leave(g)),
          ],
        ),
      ],
    );
  }

  /// "Stop": off until turned on again. Members who were offline may still have the last place it sent, and the snack says so.
  Future<void> _stop() async {
    final done = await _run(() async {
      await _g.stop(widget.groupId);
      return true;
    });
    if (done == true && mounted) say(context, kStoppedNote);
  }

  /// The group's name while this device was in it (the page that says it was removed names it).
  String? _lastName;

  /// Who removed this device, from the group's activity (null: not known, or it left).
  String? _removedBy;
  bool _removedRead = false;

  Future<void> _readRemoval() async {
    _removedRead = true;
    try {
      final rows = await _g.activity(widget.groupId);
      final e = rows.where((e) => e.kind == 'you_removed').firstOrNull;
      if (mounted) setState(() => _removedBy = e?.text('by_name'));
    } catch (_) {}
  }

  /// The group is gone from this device's list: it was removed (or left on another screen). The page names the group, says what that
  /// means, and leads back to Groups.
  Widget _gone() {
    if (!_g.loaded) return SettingsPage(title: 'Group', children: [NoteText(_g.error ?? 'Loading…')]);
    final name = _lastName ?? _g.byIdEver(widget.groupId) ?? 'this group';
    if (!_removedRead) unawaited(_readRemoval());
    return SettingsPage(
      title: _lastName ?? _g.byIdEver(widget.groupId) ?? 'Group',
      children: [
        NoteText(removedText(name, by: _removedBy, left: _g.leftGroups.contains(widget.groupId)), key: const ValueKey('group-gone')),
        FilledButton(key: const ValueKey('back-to-groups'), onPressed: () => Navigator.of(context).maybePop(), child: const Text('Back to Groups')),
      ],
    );
  }
  /// What each member is called here (duplicates numbered: see [memberLabels]).
  Map<String, String> get _labels => memberLabels([for (final m in _members) (dev: m.dev, name: m.name, me: m.thisDevice)]);

  SettingsRow _memberRow(GroupMember m, Group g, DateTime now, Map<String, String> labels) {
    final p = _positions[m.dev];
    final String line;
    Tone tone = Tone.normal;
    final label = labels[m.dev] ?? memberName(m.name);
    if (m.thisDevice) {
      line = ownStatusText(g.sharing, p, now, placeSet: widget.env.fixedLocation && _place != null);
      tone = g.sharing.isSharing ? Tone.ok : Tone.normal;
    } else {
      line = memberStatusText(p, now);
      tone = switch (p?.state) {
        GroupPositionState.live => Tone.ok,
        GroupPositionState.lastKnown => Tone.warn,
        _ => Tone.normal,
      };
    }
    final update = m.thisDevice ? null : _g.syncUpdateFor(widget.groupId, m.dev);
    return SettingsRow(
      key: ValueKey('member-${m.dev}'),
      icon: Icons.smartphone,
      title: m.thisDevice ? '$label (you)' : label,
      // Location remains the first line. Compatibility is independent of the location route and only appears
      // when the engine positively reports that this member needs an update.
      statusWidget: update == null
          ? statusText(context, [Part(line, tone)])
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                statusText(context, [Part(line, tone)]),
                statusText(context, [Part(update, Tone.warn)]),
              ],
            ),
      statusLines: 2,
      chevron: !m.thisDevice,
      trailing: m.thisDevice ? Text('Change', key: const ValueKey('own-name-change'), style: TextStyle(color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w500)) : null,
      onTap: m.thisDevice ? () => _changeMyName(label) : () => _memberTapped(m, g, label),
    );
  }

  /// "Change" on this device's own row: the one name this device has in all its groups. The engine sends it to the groups already
  /// joined too, but members get it only over time, and the dialog says so (see ownNameNote).
  Future<void> _changeMyName(String inThisGroup) async {
    final field = TextEditingController(text: _g.hasOwnName ? _g.myName : '');
    final name = await showDialog<String>(
      context: context,
      builder: (d) => StatefulBuilder(
        builder: (d, set) => AlertDialog(
          title: const Text('Your name in groups'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              YourGroupNameField(controller: field, autofocus: true, onChanged: (_) => set(() {})),
              const SizedBox(height: 12),
              Text(ownNameNote(inThisGroup), key: const ValueKey('own-name-note')),
            ],
          ),
          actions: [
            TextButton(key: const ValueKey('own-name-cancel'), onPressed: () => Navigator.pop(d), child: const Text('Cancel')),
            FilledButton(key: const ValueKey('own-name-save'), onPressed: !nameOk(field.text) ? null : () => Navigator.pop(d, field.text.trim()), child: const Text('Save')),
          ],
        ),
      ),
    );
    // The field is left to be collected, not disposed here: the dialog still draws it while it closes.
    if (name == null || !mounted) return;
    // Said only once it went through: a refused rename says why (in _run) and nothing else.
    final saved = await _run(() async {
      await _g.setMyName(name);
      return true;
    });
    if (saved == true && mounted) say(context, ownNameSaved(name));
  }
}


/// "YOUR LOCATION": the switch; while it is on Exact or Approximate, and Pause for 1 hour, Until tomorrow and Stop.
class _YourLocation extends StatelessWidget {
  const _YourLocation({
    required this.group,
    required this.busy,
    required this.now,
    required this.onSwitch,
    required this.onPrecision,
    required this.onPause,
    required this.onTomorrow,
    required this.onStop,
    required this.onResume,
    this.onResumeAll,
    this.heldByAll = false,
    this.allUntil,
    this.onBackground,
    this.always = true,
    this.fixedLocation = false,
    this.place,
    this.placeRead = false,
    this.onPlace,
  });

  final Group group;
  final bool busy;
  final DateTime now;

  /// The phone lets Cache have the location all the time ("Keep sharing when Cache is closed" can only work then).
  final bool always;

  /// Cache on Linux: no GPS, so the place the server was told it is in is shown and changed here.
  final bool fixedLocation;
  final FixedLocation? place;
  final bool placeRead;
  final VoidCallback? onPlace;
  final void Function(bool on) onSwitch;
  final void Function(GroupPrecision p) onPrecision;
  final void Function(Duration d) onPause;
  final VoidCallback onTomorrow, onStop, onResume;

  /// The pause over every group holds this group (until [allUntil], when known): the line says so, and "Resume all groups"
  /// ([onResumeAll], the one action that ends it) stands in for "Share again now", which would not change anything.
  final bool heldByAll;
  final DateTime? allUntil;
  final VoidCallback? onResumeAll;

  /// "Keep sharing when Cache is closed" for this group (a phone; null where there is no background location).
  final void Function(bool on)? onBackground;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final s = group.sharing;
    final on = s.isSharing || s.isPaused;
    final sub = heldByAll ? allPausedLine(allUntil, now) : yourLocationLine(s, group.name, now);
    final action = on ? 'Share my location' : fixedLocation ? 'Share approximate device location' : 'Share approximate location';
    final small = TextStyle(fontSize: 13, color: k.secondary);
    // Large text: the three pause buttons stack instead of squeezing their words into thirds of the width.
    final stack = MediaQuery.textScalerOf(context).scale(14) > 14 * 1.3;
    final pauses = [
      ('1 hour', const ValueKey('pause-hour'), () => onPause(const Duration(hours: 1))),
      ('Until 8 AM tomorrow', const ValueKey('pause-tomorrow'), onTomorrow),
      ('Stop', const ValueKey('stop'), onStop),
    ];
    Widget pauseButton((String, ValueKey<String>, VoidCallback) b) => OutlinedButton(
      key: b.$2,
      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48), padding: const EdgeInsets.symmetric(horizontal: 4)),
      onPressed: busy ? null : b.$3,
      child: Text(b.$1, maxLines: stack ? 2 : 1, softWrap: stack, textAlign: TextAlign.center, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
    );
    return Container(
      key: const ValueKey('your-location'),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
      decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('YOUR LOCATION', style: TextStyle(fontSize: 12, letterSpacing: 0.7, color: k.secondary, fontWeight: FontWeight.w500)),
          const SizedBox(height: 6),
          // One control for a screen reader: "Share my location with Family", its state, and the line under it.
          MergeSemantics(
            child: Row(
              children: [
                Icon(Icons.my_location, color: k.secondary),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Semantics(label: '$action with ${group.name}', excludeSemantics: true, child: Text(action, style: const TextStyle(fontSize: 17))),
                      Text(sub, key: const ValueKey('your-location-line'), style: small),
                    ],
                  ),
                ),
                Switch(key: const ValueKey('share-switch'), value: on, onChanged: busy ? null : onSwitch),
              ],
            ),
          ),
          if (fixedLocation && placeRead) ...[
            const SizedBox(height: 10),
            InkWell(
              key: const ValueKey('device-location'),
              onTap: busy ? null : onPlace,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  children: [
                    Icon(Icons.place_outlined, color: k.secondary),
                    const SizedBox(width: 12),
                    Expanded(
                      child: place == null
                          ? Text("Set this device's location", style: TextStyle(fontSize: 15, color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w500))
                          : Text.rich(TextSpan(children: [
                              TextSpan(text: "This device's location: ${place!.display} · "),
                              TextSpan(text: 'Change', style: TextStyle(color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w500)),
                            ]), style: const TextStyle(fontSize: 15)),
                    ),
                  ],
                ),
              ),
            ),
            if (place == null && s.isSharing) Text('This device has no GPS, so nothing is shared with ${group.name} until you set where it is.', style: small),
          ],
          if (s.isPaused && heldByAll && onResumeAll != null) ...[
            const SizedBox(height: 12),
            SizedBox(width: double.infinity, child: OutlinedButton(key: const ValueKey('resume-all'), style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)), onPressed: busy ? null : onResumeAll, child: const Text('Resume all groups'))),
          ] else if (s.isPaused) ...[
            const SizedBox(height: 12),
            SizedBox(width: double.infinity, child: OutlinedButton(key: const ValueKey('resume'), style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)), onPressed: busy ? null : onResume, child: const Text('Share again now'))),
          ],
          if (on && onBackground != null) ...[
            const SizedBox(height: 4),
            MergeSemantics(
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Keep sharing when Cache is closed', style: TextStyle(fontSize: 15)),
                        Text(backgroundLine(s.background, group.name, always: always), key: const ValueKey('background-line'), style: small),
                      ],
                    ),
                  ),
                  Switch(key: const ValueKey('background-switch'), value: s.background, onChanged: busy ? null : onBackground),
                ],
              ),
            ),
          ],
          if (s.isSharing) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<GroupPrecision>(
                key: const ValueKey('precision'),
                showSelectedIcon: false,
                segments: const [ButtonSegment(value: GroupPrecision.exact, label: Text('Exact')), ButtonSegment(value: GroupPrecision.approx, label: Text('Approximate'))],
                selected: {s.precision},
                onSelectionChanged: busy ? null : (v) => onPrecision(v.first),
              ),
            ),
            const SizedBox(height: 6),
            Text(s.precision == GroupPrecision.approx ? 'Approximate shows you as a circle about 1 mile across.' : 'Exact shows where you are on the map.', style: small),
            const SizedBox(height: 12),
            Text('Pause or stop', style: small),
            const SizedBox(height: 6),
            if (stack)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (i, b) in pauses.indexed) ...[if (i > 0) const SizedBox(height: 8), pauseButton(b)],
                ],
              )
            else
              Row(
                children: [
                  for (final (i, b) in pauses.indexed) ...[if (i > 0) const SizedBox(width: 8), Expanded(child: pauseButton(b))],
                ],
              ),
          ],
        ],
      ),
    );
  }
}

/// "Invite people": one short page with the ways in, each named for what it does (a code or QR, a link, a phone next to you), then
/// this person's own linked devices apart from them.
class InvitePeoplePage extends StatelessWidget {
  const InvitePeoplePage({super.key, required this.env, required this.groupId});

  final GroupsEnv env;
  final String groupId;

  @override
  Widget build(BuildContext context) {
    final g = env.groups;
    final name = g.byId(groupId)?.name ?? 'the group';
    void open(Widget page) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
    return SettingsPage(
      title: 'Invite people to $name',
      children: [
        SettingsGroup(
          rows: [
            SettingsRow(key: const ValueKey('invite-show-code'), icon: Icons.qr_code_2, title: 'Show a code or QR', onTap: () => open(InviteCodePage(env: env, groupId: groupId))),
            SettingsRow(key: const ValueKey('invite-send-link'), icon: Icons.share_outlined, title: 'Send a link', onTap: () => open(InviteCodePage(env: env, groupId: groupId, shareAtOnce: true))),
            SettingsRow(key: const ValueKey('invite-nearby'), icon: Icons.wifi_tethering, title: 'Invite a phone next to you', onTap: () => open(AddDevicesPage(env: env, groupId: groupId))),
          ],
        ),
        NoteText(approverText((g.byId(groupId)?.memberCount ?? 2) <= 1)),
        ListenableBuilder(
          listenable: g.sharing,
          builder: (context, _) => g.sharing.peers.isEmpty
              ? const SizedBox.shrink()
              : SettingsGroup(
                  label: 'Add your own devices',
                  rows: [
                    SettingsRow(key: const ValueKey('invite-linked'), icon: Icons.devices_other, title: 'Your linked devices', onTap: () => open(AddDevicesPage(env: env, groupId: groupId, linked: true))),
                  ],
                ),
        ),
      ],
    );
  }
}

/// "Invite a phone next to you" (Nearby: invite, checked with three words), or with [linked] "Your linked devices" (each is asked on
/// that device, then another member says yes).
class AddDevicesPage extends StatefulWidget {
  const AddDevicesPage({super.key, required this.env, required this.groupId, this.linked = false});

  final GroupsEnv env;
  final String groupId;

  /// This person's own linked devices instead of the phones nearby.
  final bool linked;

  @override
  State<AddDevicesPage> createState() => _AddDevicesPageState();
}

class _AddDevicesPageState extends State<AddDevicesPage> {
  GroupsController get _g => widget.env.groups;
  SharingState get _s => _g.sharing;
  NearbyController? _nearby;
  final Set<String> _picked = {};
  Set<String> _memberDevs = {};
  String? _inviting;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _s.addListener(_rebuild);
    if (!widget.linked) {
      final n = _nearby = widget.env.nearby?.call() ?? NearbyController(_s.groupNearby);
      n.addListener(_rebuild);
      n.open();
    }
    _loadMembers();
  }

  @override
  void dispose() {
    _s.removeListener(_rebuild);
    final n = _nearby;
    if (n != null) {
      n.removeListener(_rebuild);
      n.close();
      if (widget.env.nearby == null) n.dispose();
    }
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  Future<void> _loadMembers() async {
    try {
      final m = await _g.members(widget.groupId);
      if (mounted) setState(() => _memberDevs = {for (final x in m) x.dev});
    } catch (_) {}
  }

  /// Asks each picked linked device to join: the person accepts on that device, then another member says yes (the engine's
  /// `group_add_linked` answers an invite that waits, or the group when the device was already in).
  Future<void> _addPicked() async {
    if (_busy || _picked.isEmpty) return;
    setState(() => _busy = true);
    var asked = 0, already = 0;
    String? failed;
    for (final id in _picked.toList()) {
      try {
        if (await _s.addLinkedToGroup(widget.groupId, id)) {
          asked++;
        } else {
          already++;
        }
      } catch (e) {
        failed = _why(e);
      }
    }
    await _g.refresh();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _picked.clear();
    });
    if (failed != null) {
      say(context, failed);
    } else {
      say(context, linkedAddedText(asked: asked, already: already));
      Navigator.of(context).pop();
    }
  }

  Future<void> _invite(NearbyDevice d) async {
    if (_inviting != null) return;
    setState(() => _inviting = d.id);
    final groupName = _g.byId(widget.groupId)?.name ?? 'the group';
    final who = d.name ?? 'the phone';
    try {
      final inv = await _s.inviteNearbyToGroup(widget.groupId, d.id);
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (c) => WordsDialog(
          title: 'Invite $who to $groupName?',
          text: 'Check that $who shows the same three words.',
          words: inv.words,
          ok: 'Invite',
          cancel: 'Cancel',
          onOk: () => Navigator.pop(c, true),
          onCancel: () => Navigator.pop(c, false),
        ),
      );
      if (ok == true) {
        await _s.confirmGroupInvite(inv.id);
        if (mounted) say(context, 'Invited $who');
      }
    } catch (e) {
      if (mounted) say(context, _why(e));
    } finally {
      if (mounted) setState(() => _inviting = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final groupName = _g.byId(widget.groupId)?.name ?? 'the group';
    if (widget.linked) return _linked(groupName);
    final nearby = _nearby!;
    return SettingsPage(
      title: 'Invite a phone next to you',
      children: [
        NoteText(kInviterNearbyHint),
        if (!nearby.available)
          const NoteText("Finding phones nearby doesn't work on this device. Show a code or QR instead.")
        else if (nearby.devices.isEmpty)
          NoteText(nearby.looked ? 'No phones found yet.' : 'Looking for phones…', key: const ValueKey('nearby-empty'))
        else
          SettingsGroup(
            label: 'Nearby',
            rows: [
              for (final d in nearby.devices)
                SettingsRow(
                  key: ValueKey('nearby-${d.id}'),
                  icon: Icons.smartphone,
                  title: d.name ?? 'Phone nearby',
                  status: [Part(d.via == 'bluetooth' ? 'Nearby, over Bluetooth' : 'Nearby, over Wi-Fi')],
                  trailing: _inviting == d.id
                      ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5))
                      : OutlinedButton(key: ValueKey('invite-${d.id}'), onPressed: _inviting != null ? null : () => _invite(d), child: const Text('Invite')),
                ),
            ],
          ),
        SettingsGroup(
          rows: [
            SettingsRow(
              key: const ValueKey('invite-code-row'),
              icon: Icons.qr_code_2,
              title: 'Show a code or QR instead',
              onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => InviteCodePage(env: widget.env, groupId: widget.groupId))),
            ),
          ],
        ),
      ],
    );
  }

  Widget _linked(String groupName) {
    final linked = [for (final p in _s.peers) if (!_memberDevs.contains(p['id'])) p];
    final n = _picked.length;
    return SettingsPage(
      title: 'Add your devices to $groupName',
      bottom: linked.isEmpty
          ? null
          : Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              child: FilledButton(
                key: const ValueKey('add-picked'),
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
                onPressed: n == 0 || _busy ? null : _addPicked,
                child: Text(n == 0 ? 'Add devices' : (n == 1 ? 'Add 1 device' : 'Add $n devices')),
              ),
            ),
      children: [
        if (linked.isEmpty)
          const NoteText('All your linked devices are already in this group.')
        else ...[
          SettingsGroup(
            label: 'Your linked devices',
            rows: [
              for (final p in linked)
                SettingsRow(
                  key: ValueKey('linked-${p['id']}'),
                  icon: Icons.devices_other,
                  title: p['name'] as String? ?? '',
                  status: peerStatus(p, entryHost: _s.entryHostOf),
                  statusLines: 2,
                  trailing: Checkbox(value: _picked.contains(p['id']), onChanged: (v) => setState(() => v == true ? _picked.add(p['id'] as String) : _picked.remove(p['id'])), semanticLabel: 'Add ${p['name']}'),
                  onTap: () => setState(() => _picked.contains(p['id']) ? _picked.remove(p['id']) : _picked.add(p['id'] as String)),
                ),
            ],
          ),
          NoteText(linkedJoinNote(alone: (_g.byId(widget.groupId)?.memberCount ?? 2) <= 1)),
        ],
      ],
    );
  }
}

/// "Show a code or QR": a code good for a short time for any number of phones, as a QR and as text. [shareAtOnce] ("Send a link") opens
/// the share sheet with the invite message as soon as the code is made.
class InviteCodePage extends StatefulWidget {
  const InviteCodePage({super.key, required this.env, required this.groupId, this.shareAtOnce = false, this.renderQr = renderInviteQr});

  final GroupsEnv env;
  final String groupId;
  final bool shareAtOnce;
  final Future<Uint8List> Function(String link) renderQr;

  @override
  State<InviteCodePage> createState() => _InviteCodePageState();
}

class _InviteCodePageState extends State<InviteCodePage> {
  GroupInviteCode? _code;
  DateTime? _endsAt;
  String? _groupName;
  String? _httpsLink;
  String? _problem;
  Timer? _expiry;
  bool _expired = false;
  bool _sharing = false;
  final _shareAnchor = GlobalKey();

  @override
  void initState() {
    super.initState();
    _make();
  }

  @override
  void dispose() {
    _expiry?.cancel();
    super.dispose();
  }

  Future<void> _make() async {
    _expiry?.cancel();
    setState(() {
      _problem = null;
      _expired = false;
      _code = null;
    });
    try {
      final c = await widget.env.groups.sharing.groupInviteCode(widget.groupId);
      if (!mounted) return;
      final now = widget.env.groups.now;
      final ends = c.expires ?? now.add(c.validFor);
      final name = clipLinkName(widget.env.groups.byId(widget.groupId)?.name);
      final left = ends.difference(now);
      setState(() {
        _code = c;
        _endsAt = ends;
        _groupName = name.isEmpty ? null : name;
        _httpsLink = buildGroupInviteUrl(c.code, groupName: _groupName, anchor: c.anchor);
        _expired = left <= Duration.zero;
      });
      if (left > Duration.zero) _expiry = Timer(left, () => mounted ? setState(() => _expired = true) : null);
      if (widget.shareAtOnce && !_expired) {
        WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_share(c)));
      }
    } catch (e) {
      if (mounted) setState(() => _problem = _why(e));
    }
  }

  bool _canShare(GroupInviteCode code) {
    if (!mounted || !identical(_code, code) || ModalRoute.of(context)?.isCurrent == false) return false;
    if (!_expired && !_endsAt!.isAfter(widget.env.groups.now)) setState(() => _expired = true);
    return !_expired;
  }

  Rect? _shareOrigin() {
    final box = _shareAnchor.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    final bounds = Offset.zero & MediaQuery.sizeOf(context);
    final origin = (box.localToGlobal(Offset.zero) & box.size).intersect(bounds);
    return origin.isEmpty ? null : origin;
  }

  Future<void> _dispatchShare(ShareParams params) async {
    final share = widget.env.shareInvite;
    if (share == null) {
      await SharePlus.instance.share(params);
    } else {
      await share(params);
    }
  }

  Future<void> _share(GroupInviteCode c) async {
    if (_sharing || !_canShare(c)) return;
    setState(() => _sharing = true);
    final link = _httpsLink;
    final name = _groupName ?? 'the group';
    final message = link == null
        ? inviteMessage(group: name, link: buildLinkUrl(c.code, groupName: _groupName, anchor: c.anchor), code: c.code, until: _endsAt!, now: widget.env.groups.now)
        : 'Join $name in Cache.\n$link';
    InviteShareFiles? storage;
    XFile? file;
    try {
      final imagesSupported = plat.isAndroid || plat.isIOS || widget.env.shareInvite != null;
      if (link == null || !imagesSupported || !systemShareAvailable()) {
        await shareOrCopy(context, message, copied: 'Invite copied', share: widget.env.share ??
            (text) => _dispatchShare(ShareParams(text: text, sharePositionOrigin: _shareOrigin())));
        return;
      }
      try {
        final bytes = await widget.renderQr(link);
        if (!_canShare(c)) return;
        if (widget.env.shareInvite != null) {
          file = XFile.fromData(bytes, mimeType: 'image/png', name: 'Cache-invite.png');
        } else {
          storage = InviteShareFiles(await appTempPath(), android: plat.isAndroid);
          file = await storage.write(bytes);
        }
      } catch (_) {
        if (mounted && _canShare(c)) say(context, 'The QR picture could not be made. You can still send the link.');
      }
      if (!_canShare(c)) return;
      await _dispatchShare(ShareParams(
        text: message,
        files: file == null ? null : [file],
        fileNameOverrides: file == null ? null : [storage == null ? 'Cache-invite.png' : file.name],
        sharePositionOrigin: _shareOrigin(),
      ));
    } catch (_) {
      if (mounted) say(context, 'The share sheet could not open. Try again.');
    } finally {
      if (file != null) storage?.releaseLater(file);
      if (mounted) setState(() => _sharing = false);
    }
  }

  static Future<void> _systemShare(String text) => SharePlus.instance.share(ShareParams(text: text)).then((_) {});

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final code = _code;
    final pill = OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48));
    return SettingsPage(
      title: widget.shareAtOnce ? 'Send a link' : 'Show a code or QR',
      children: [
        if (_problem != null) ...[NoteText(_problem!), FilledButton(onPressed: _make, child: const Text('Try again'))]
        else if (code == null)
          const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator()))
        else if (_expired) ...[
          const NoteText('This code has expired.'),
          FilledButton(key: const ValueKey('new-code'), onPressed: _sharing ? null : _make, child: const Text('Make a new code')),
        ] else ...[
          Container(
            key: _shareAnchor,
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 18),
            decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(20)),
            child: Column(
              children: [
                LinkQr(link: buildLinkUrl(code.code, groupName: _groupName, anchor: code.anchor)),
                const SizedBox(height: 16),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: SelectableText(code.code, key: const ValueKey('invite-code'), textAlign: TextAlign.center, style: const TextStyle(fontFamily: 'monospace', fontSize: 26, fontWeight: FontWeight.w600, letterSpacing: 1)),
                ),
                const SizedBox(height: 6),
                Text(inviteCodeNote(_endsAt!, widget.env.groups.now, alone: (widget.env.groups.byId(widget.groupId)?.memberCount ?? 2) <= 1, perGroup: code.perGroup), key: const ValueKey('invite-note'), textAlign: TextAlign.center, style: TextStyle(color: k.secondary)),
              ],
            ),
          ),
          if (_httpsLink == null) const NoteText('Update Cache to send a web link and QR picture. You can still send this invite to someone with Cache.'),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  key: const ValueKey('copy-code'),
                  style: pill,
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: code.code));
                    say(context, 'Copied');
                  },
                  child: const Text('Copy code'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton(key: const ValueKey('share-link'), style: pill, onPressed: _sharing ? null : () => _share(code), child: const Text('Send a link')),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

/// Shows a Nearby invite this device was given ("Matt's Pixel invites you to Family", the three words, Not now or Join) over whatever it
/// wraps, once for each invite. Join waits for the inviter to check the words, then opens the group.
class GroupInviteGate extends StatefulWidget {
  const GroupInviteGate({super.key, required this.env, required this.child, this.taps, this.requestTaps, this.muted});

  /// True while the Groups module is off: no invite shows then (it shows once Groups is back on, while it lasts). Groups off in the
  /// engine (`groups_off`) counts the same.
  final bool Function()? muted;

  final GroupsEnv env;
  final Widget child;

  /// The ids of invites whose notification was tapped: the invite shows again if its prompt is not up (null: no notifications).
  final Stream<String>? taps;

  /// Taps on a join request's notification or its Approve and Reject buttons (null: no notifications).
  final Stream<GroupRequestTap>? requestTaps;

  @override
  State<GroupInviteGate> createState() => _GroupInviteGateState();
}

class _GroupInviteGateState extends State<GroupInviteGate> {
  final Set<String> _shown = {};
  bool _up = false;
  StreamSubscription<String>? _tapSub;
  StreamSubscription<GroupRequestTap>? _reqSub;

  @override
  void initState() {
    super.initState();
    widget.env.groups.addListener(_check);
    _tapSub = widget.taps?.listen(_tapped);
    _reqSub = widget.requestTaps?.listen(_requestTapped);
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  @override
  void dispose() {
    widget.env.groups.removeListener(_check);
    _tapSub?.cancel();
    _reqSub?.cancel();
    super.dispose();
  }

  /// A join request's notification: a button sends its answer; the notification itself shows the question over the page.
  Future<void> _requestTapped(GroupRequestTap tap) async {
    final g = widget.env.groups;
    if (g.requests.every((r) => r.id != tap.request)) await g.refresh();
    if (!mounted) return;
    final r = g.requests.where((r) => r.id == tap.request && r.state == JoinRequestState.pending).firstOrNull;
    if (r == null) return;
    if (tap.approve != null) {
      // Answered already (its card shows no buttons): a button left on an old notification does not answer again.
      if (r.answered != null) return;
      try {
        await g.answerRequest(r.id, approve: tap.approve!);
      } catch (_) {}
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (c) => Dialog(child: Padding(padding: const EdgeInsets.all(8), child: ListenableBuilder(listenable: g, builder: (_, _) => JoinRequestCard(request: g.requests.where((x) => x.id == r.id).firstOrNull ?? r, groups: g)))),
    );
  }

  /// A notification was tapped: the prompt for that invite, when it is still live and no prompt is up.
  void _tapped(String id) => _check(only: id);

  void _check({String? only}) {
    if (!mounted || _up) return;
    if ((widget.muted?.call() ?? false) || widget.env.groups.sharing.groupsOff == true) return;
    final now = widget.env.groups.now;
    final inv = widget.env.groups.invites.where((i) => (only != null ? i.id == only : !_shown.contains(i.id)) && (i.expires == null || i.expires!.isAfter(now))).firstOrNull;
    if (inv == null) return;
    _shown.add(inv.id);
    _up = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) => _InviteDialog(invite: inv, env: widget.env),
    ).whenComplete(() => _up = false).then((_) => _check());
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _InviteDialog extends StatefulWidget {
  const _InviteDialog({required this.invite, required this.env});

  final GroupInvite invite;
  final GroupsEnv env;

  @override
  State<_InviteDialog> createState() => _InviteDialogState();
}

class _InviteDialogState extends State<_InviteDialog> {
  bool _waiting = false;

  /// "Your name in groups" in the invite, while this device still has the name Cache gave it.
  late final bool _askName = !widget.env.groups.hasOwnName;
  final _me = TextEditingController();

  @override
  void dispose() {
    _me.dispose();
    super.dispose();
  }

  /// Cancel was tapped while the join was going: whatever that join comes back with is undone ([_undo]).
  bool _cancelled = false;

  /// The groups held before Join was tapped (null: not known).
  Set<String>? _heldBefore;

  Future<void> _answer(bool join) async {
    final nav = Navigator.of(context);
    final env = widget.env;
    if (!join && _waiting) return _cancel(nav);
    if (join && _askName && !nameOk(_me.text)) return;
    // The groups this device holds before the join: Cancel never leaves one of them (an invite to a group it is in already gives that
    // group back). Not known (the list not read yet): nothing is left.
    _heldBefore = env.groups.loaded ? {for (final g in env.groups.groups) g.id} : null;
    if (join) setState(() => _waiting = true);
    try {
      // The name is set before the answer goes, so the group gets it with the join.
      if (join && _askName) await env.groups.setMyName(_me.text);
      if (_cancelled) return; // cancelled before the join went: nothing to undo
      final r = await env.groups.sharing.answerGroupInvite(widget.invite.id, join: join);
      if (_cancelled) return _undo(r, nav);
      await env.groups.refresh();
      // Cancel tapped during that refresh closed the dialog already: the join is undone all the same.
      if (_cancelled) return _undo(r, nav);
      if (!mounted) return;
      nav.pop();
      if (r != null && r.pending) {
        await nav.push(MaterialPageRoute<void>(builder: (_) => JoinWaitingPage(env: env, request: r.request!, groupName: r.groupName, expires: r.expires)));
      } else if (r?.group != null) {
        await nav.push(MaterialPageRoute<void>(builder: (_) => GroupPage(env: env, groupId: r!.group!, justJoined: true)));
      }
    } catch (e) {
      if (_cancelled) return; // the join it cancelled did not go through: nothing to undo
      if (!mounted) return;
      nav.pop();
      if (nav.context.mounted) say(nav.context, _why(e));
    }
  }

  /// Cancel while the join is going: the dialog closes and the invite is declined at once, and the join already sent is undone when it
  /// answers ([_undo]), so it cannot carry on by itself.
  Future<void> _cancel(NavigatorState nav) async {
    if (_cancelled) return;
    _cancelled = true;
    nav.pop();
    try {
      await widget.env.groups.sharing.answerGroupInvite(widget.invite.id, join: false);
    } catch (_) {
      // The invite may be used up by the join already sent; that join is undone when it answers.
    }
  }

  /// The join sent before Cancel answered: a request that waits is cancelled (withdrawn at the group), and a group already joined is
  /// left. A failure to undo is said, as the device may then still be in (or still asking to join) the group.
  Future<void> _undo(GroupJoin? r, NavigatorState nav) async {
    final groups = widget.env.groups;
    final ctx = nav.context;
    try {
      if (r != null && r.pending && r.request != null) {
        await groups.dismissJoining(r.request!);
      } else if (r != null && r.group != null && !r.alreadyMember && _heldBefore != null && !_heldBefore!.contains(r.group)) {
        // Left only when this join brought the group in.
        // With the admission this join was given: if another way in let the device in meanwhile, the engine keeps the group (kept) and
        // the refresh in leave lists it as joined.
        await groups.leave(r.group!, admission: r.admission);
      }
    } catch (_) {
      if (ctx.mounted) say(ctx, inviteCancelUndoFailed(widget.invite.name));
    }
  }

  @override
  Widget build(BuildContext context) {
    final i = widget.invite;
    final from = i.from.isEmpty ? 'A device' : i.from;
    final text = _waiting
        ? (i.linked ? 'Joining…' : 'Waiting for $from to confirm…')
        : (i.linked ? linkedInviteText(from, i.name, i.memberCount) : 'Check that $from shows the same three words.');
    return WordsDialog(
      title: i.name.isEmpty ? '$from invites you to a group' : '$from invites you to ${i.name}',
      text: text,
      words: i.words,
      ok: 'Join',
      cancel: _waiting ? 'Cancel' : 'No thanks',
      waiting: _waiting,
      extra: _askName && !_waiting ? YourGroupNameField(controller: _me, onChanged: (_) => setState(() {})) : null,
      onOk: _askName && !nameOk(_me.text) ? null : () => _answer(true),
      onCancel: () => _answer(false),
    );
  }
}

/// The Groups module's screen (its tile in Modules, and the bar spot when it takes one): what the Groups section of Sharing and sync
/// held, each group with what this device's location is doing there, then "Join with a code" and "Create a group".
class GroupsScreen extends StatelessWidget {
  const GroupsScreen({super.key, required this.env, this.openJoin});

  /// The groups this device is in; null where the app has none (tests).
  final GroupsEnv? env;
  final Future<void> Function(BuildContext)? openJoin;

  @override
  Widget build(BuildContext context) {
    final e = env;
    if (e == null) return Scaffold(appBar: AppBar(title: const Text('Groups')), body: const Center(child: Text('Groups are not available on this device')));
    return SettingsPage(title: 'Groups', children: [GroupsSection(env: e, openJoin: openJoin)]);
  }
}
