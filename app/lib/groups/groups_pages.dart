import 'dart:async';
import 'dart:convert' show utf8;

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../location/position_source.dart' show LocationPermissionState;
import '../platform.dart' as plat;
import '../platform/device_lock.dart';
import '../platform/share_or_copy.dart' show shareOrCopy;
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
import 'groups_env.dart';
import 'groups_sheets.dart';
import 'groups_text.dart';

String _why(Object e) => e is CacheSearchException ? e.message : 'That did not work. Try again.';

/// The Groups part of Settings > Sharing and sync: each group with what this device's location is doing there, then "Join with a code"
/// and "Create a group".
class GroupsSection extends StatelessWidget {
  const GroupsSection({super.key, required this.env});

  final GroupsEnv env;

  @override
  Widget build(BuildContext context) {
    final g = env.groups;
    return ListenableBuilder(
      listenable: g,
      builder: (context, _) {
        final now = g.now;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final p in g.joining) Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: JoinWaitingCard(key: ValueKey('joining-${p.request}'), env: env, request: p.request, groupName: p.groupName, initial: p.state, onJoined: (_) => g.refresh(), onBack: () => g.dismissJoining(p.request)),
            ),
            for (final r in g.requests) Padding(padding: const EdgeInsets.only(bottom: 12), child: JoinRequestCard(key: ValueKey('card-${r.id}'), request: r, groups: g, showGroup: true)),
            SettingsGroup(
              label: 'Groups',
              rows: [
                for (final x in g.groups)
                  SettingsRow(
                    key: ValueKey('group-${x.id}'),
                    icon: Icons.group_outlined,
                    title: x.name,
                    status: [
                      Part('${devicesText(x.memberCount)} · '),
                      Part(yourSharingText(x.sharing, now), x.sharing.isSharing ? Tone.ok : (x.sharing.isPaused ? Tone.warn : Tone.normal)),
                    ],
                    statusLines: 2,
                    onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => GroupPage(env: env, groupId: x.id))),
                  ),
                SettingsRow(
                  key: const ValueKey('join-with-code'),
                  icon: Icons.qr_code_scanner,
                  title: 'Join with a code',
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => JoinGroupPage(env: env))),
                ),
                SettingsRow(
                  key: const ValueKey('create-group'),
                  icon: Icons.add,
                  title: 'Create a group',
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => CreateGroupPage(env: env))),
                ),
              ],
            ),
            if (g.error != null && g.groups.isEmpty) Padding(padding: const EdgeInsets.only(top: 6), child: NoteText(g.error!)),
          ],
        );
      },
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
  bool _busy = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    final name = _name.text.trim();
    if (name.isEmpty || _busy) return;
    setState(() => _busy = true);
    try {
      final id = await widget.env.groups.create(name);
      if (!mounted) return;
      await Navigator.of(context).pushReplacement(MaterialPageRoute<void>(builder: (_) => GroupPage(env: widget.env, groupId: id)));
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
          onSubmitted: (_) => _create(),
          decoration: const InputDecoration(hintText: 'Group name', border: OutlineInputBorder()),
        ),
        const NoteText('Everyone in the group can add people and remove devices. Anyone can leave.'),
        FilledButton(key: const ValueKey('group-create'), onPressed: _busy || _name.text.trim().isEmpty ? null : _create, child: _busy ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.5)) : const Text('Create')),
      ],
    );
  }
}

/// "Join a group": scan a member's QR code or type the code; then a confirm, the wait while the engine finds a member, and the group
/// page with the question about sharing the location.
class JoinGroupPage extends StatefulWidget {
  const JoinGroupPage({super.key, required this.env, this.initialCode, this.groupName});

  final GroupsEnv env;
  final String? initialCode;

  /// What the group is called, when the invite said (the code alone does not): the confirm names it. Null: "this group".
  final String? groupName;

  @override
  State<JoinGroupPage> createState() => _JoinGroupPageState();
}

class _JoinGroupPageState extends State<JoinGroupPage> {
  late final _code = TextEditingController(text: widget.initialCode ?? '');
  bool _busy = false;
  /// The request waiting for a member's answer (null: none yet), what the group is called, how it stands, and the poll that asks.
  String? _request;
  String _asked = '';
  String? _problem;

  LinkScanner? get _scanner => widget.env.scanner ?? defaultLinkScanner();

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  bool get _valid => isShortLinkCode(_code.text.trim());

  /// The name a scanned QR or an opened link carried, and the code it came with (a different code typed later does not use it).
  String? _linkName, _linkNameFor;

  /// The name for the code now in the box: the one the page was given, or the one its link or QR carried for this same code.
  String get _knownName {
    final c = _code.text.trim().replaceAll(RegExp(r'\s'), '').toUpperCase();
    if (_linkName != null && _linkNameFor == c) return _linkName!;
    final given = widget.groupName?.trim() ?? '';
    final first = (widget.initialCode ?? '').trim().replaceAll(RegExp(r'\s'), '').toUpperCase();
    return given.isNotEmpty && (widget.initialCode == null || first == c) ? given : '';
  }

  String get _confirmTitle {
    final n = _knownName;
    return n.isEmpty ? 'Join this group?' : 'Join $n?';
  }

  Future<void> _scan() async {
    final scanner = _scanner;
    if (scanner == null) return;
    String? name;
    final read = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => LinkScanScreen(scanner: scanner, onGroupName: (n) => name = n)));
    if (read != null && mounted) {
      setState(() {
        _code.text = read;
        _linkName = name;
        _linkNameFor = read.replaceAll(RegExp(r'\s'), '').toUpperCase();
      });
    }
  }

  Future<void> _join() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _problem = null;
    });
    try {
      final r = await widget.env.groups.join(_checked(_code.text));
      if (!mounted) return;
      if (r.pending) {
        setState(() {
          _busy = false;
          _request = r.request;
          _asked = r.groupName;
        });
        return;
      }
      await _open(r.group!);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _problem = e is BadLinkCode ? e.message : _why(e);
        });
      }
    }
  }

  /// The members said yes: the group page.
  Future<void> _open(String id) async {
    await widget.env.groups.refresh();
    if (!mounted) return;
    await Navigator.of(context).pushReplacement(MaterialPageRoute<void>(builder: (_) => GroupPage(env: widget.env, groupId: id, askToShare: true)));
  }

  /// "Back" on the rejected and expired screens: back to the code.
  void _again() => setState(() {
    _request = null;
    _code.clear();
  });

  static String _checked(String text) {
    final c = linkCodeFrom(text.trim());
    if (!isShortLinkCode(c)) throw const BadLinkCode('That is not a group invite code. It starts with CACHE-.');
    return c;
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final scanner = _scanner;
    return SettingsPage(
      title: 'Join a group',
      children: _request != null ? [JoinWaitingCard(env: widget.env, request: _request!, groupName: _asked, onJoined: _open, onBack: _again)] : [
        NoteText(scanner != null ? 'Scan the QR code on a member\'s phone, or type the invite code.' : 'Type the invite code a member shows you.'),
        if (scanner != null)
          FilledButton.icon(
            key: const ValueKey('join-scan'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: _busy ? null : _scan,
            icon: const Icon(Icons.qr_code_scanner),
            label: const Text('Scan a code'),
          ),
        TextField(
          key: const ValueKey('join-code'),
          controller: _code,
          enabled: !_busy,
          autocorrect: false,
          textCapitalization: TextCapitalization.characters,
          style: const TextStyle(fontFamily: 'monospace', fontSize: 18),
          onChanged: (_) => setState(() => _problem = null),
          decoration: const InputDecoration(hintText: 'CACHE-…', border: OutlineInputBorder()),
        ),
        if (_problem != null) Text(_problem!, key: const ValueKey('join-problem'), style: TextStyle(color: k.emergency)),
        if (_valid)
          Container(
            key: const ValueKey('join-confirm'),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(20)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_confirmTitle, key: const ValueKey('join-confirm-title'), style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 6),
                Text(_busy ? 'Looking for the group… this can take up to a minute.' : 'Your location stays off until you turn it on.', style: TextStyle(color: k.secondary)),
                const SizedBox(height: 14),
                if (_busy)
                  const LinearProgressIndicator()
                else
                  Row(
                    children: [
                      Expanded(child: OutlinedButton(key: const ValueKey('join-cancel'), onPressed: () => setState(_code.clear), child: const Text('Cancel'))),
                      const SizedBox(width: 12),
                      Expanded(child: FilledButton(key: const ValueKey('join-go'), onPressed: _join, child: const Text('Join'))),
                    ],
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

/// A group: this device's location with it, then the members, invite, and leave.
class GroupPage extends StatefulWidget {
  const GroupPage({super.key, required this.env, required this.groupId, this.askToShare = false});

  final GroupsEnv env;
  final String groupId;

  /// Just joined: the share prompt opens over the page once it shows.
  final bool askToShare;

  @override
  State<GroupPage> createState() => _GroupPageState();
}

class _GroupPageState extends State<GroupPage> {
  GroupsController get _g => widget.env.groups;
  SharingState get _s => _g.sharing;

  List<GroupMember> _members = const [];
  Map<String, GroupPosition> _positions = const {};
  StreamSubscription<List<GroupPosition>>? _sub;
  int _membersFor = -1;
  bool _busy = false;

  /// Cache on Linux: the place the server was told it is in (null: none, or not read yet: [_placeRead]).
  FixedLocation? _place;
  bool _placeRead = false;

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
    _sub =_s.positions(widget.groupId).listen((rows) {
      if (mounted) setState(() => _positions = {for (final p in rows) p.dev: p});
    }, onError: (Object _) {});
    _loadMembers();
    if (widget.askToShare) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        final g = _g.byId(widget.groupId);
        final p = await showSharePrompt(context, g?.name ?? 'the group');
        if (p != null && mounted) await _turnOn(p);
      });
    }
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

  /// Turning sharing on: the phone's permission first (the explainer before it, when the phone has not given "all the time"), and the
  /// switch goes on only once there is a permission.
  Future<void> _turnOn(GroupPrecision precision) async {
    final env = widget.env;
    final name = _g.byId(widget.groupId)?.name ?? 'the group';
    final loc = env.location;
    if (loc != null) {
      final probe = env.access ?? GeolocatorAccessProbe();
      final level = await probe.read();
      var wantsAlways = false;
      if (level != LocationAccess.always) {
        if (!mounted) return;
        final choice = await showLocationExplainer(context, groupName: name, ios: env.ios ?? plat.isIOS);
        if (choice == null) return;
        wantsAlways = choice == ExplainerChoice.continueOn;
      }
      final got = await loc.request(explain: () async => true);
      if (!got && loc.permission != LocationPermissionState.granted) {
        if (mounted) say(context, 'Cache cannot see where you are yet. Turn location on for Cache in the phone\'s settings, then try again.');
        return;
      }
      // "All the time" is a second step, after "while using" (Android 11 and later and iPhone both work that way): Continue goes on to it.
      if (wantsAlways && await probe.read() == LocationAccess.whileUsing) await probe.upgrade();
    }
    await env.askNotifications?.call();
    await _run(() => _g.start(widget.groupId, precision));
    env.background?.apply();
  }

  Future<void> _pause(Duration d) => _run(() => _g.pause(widget.groupId, _g.now.add(d)));

  Future<void> _invitePeople() => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => InviteCodePage(env: widget.env, groupId: widget.groupId)));

  Future<void> _addDevices() => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => AddDevicesPage(env: widget.env, groupId: widget.groupId)));

  Future<void> _memberTapped(GroupMember m, Group g) async {
    final act = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(padding: const EdgeInsets.fromLTRB(24, 0, 24, 8), child: Text(memberName(m.name), style: Theme.of(c).textTheme.titleLarge)),
            ListTile(key: const ValueKey('member-remove'), minTileHeight: 56, leading: Icon(Icons.person_remove_outlined, color: c.t.emergency), title: Text('Remove from ${g.name}', style: TextStyle(color: c.t.emergency)), onTap: () => Navigator.pop(c, 'remove')),
          ],
        ),
      ),
    );
    if (!mounted || act == null) return;
    if (act == 'remove') {
      if (!await confirmRemoveSheet(context, deviceName: memberName(m.name), groupName: g.name, needsApproval: g.memberCount > 2) || !mounted) return;
      final lock = await (widget.env.confirmLock ?? (t, d) => DeviceLock.confirm(title: t, description: d))('Remove ${memberName(m.name)}?', 'Confirm with your screen lock to remove ${memberName(m.name)} from ${g.name}.');
      if (lock == DeviceLockResult.cancelled || !mounted) return;
      final ch = await _run(() => _g.remove(widget.groupId, m.dev));
      if (ch != null && ch.pending && mounted) say(context, 'Asked the other members to approve removing ${memberName(m.name)}.');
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
    if (g == null) {
      return SettingsPage(title: 'Group', children: [NoteText(_g.loaded ? 'You are no longer in this group.' : 'Loading…')]);
    }
    final now = _g.now;
    return SettingsPage(
      title: g.name,
      children: [
        _YourLocation(
          group: g,
          busy: _busy,
          now: now,
          onSwitch: (on) => on ? _turnOn(g.sharing.precision) : _run(() => _g.stop(widget.groupId)),
          onPrecision: (p) => _run(() => _g.setPrecision(widget.groupId, p)),
          onPause: _pause,
          onTomorrow: () => _run(() => _g.pause(widget.groupId, GroupsController.tomorrowMorning(now))),
          onStop: () => _run(() => _g.stop(widget.groupId)),
          onResume: () => _turnOn(g.sharing.precision),
          fixedLocation: widget.env.fixedLocation,
          place: _place,
          placeRead: _placeRead,
          onPlace: _setPlace,
        ),
        for (final r in _g.requests.where((r) => r.group == widget.groupId)) JoinRequestCard(key: ValueKey('card-${r.id}'), request: r, groups: _g),
        FilledButton.icon(
          key: const ValueKey('invite-people'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
          onPressed: _invitePeople,
          icon: const Icon(Icons.person_add_alt_1),
          label: const Text('Invite people'),
        ),
        SettingsGroup(rows: [SettingsRow(key: const ValueKey('add-device-nearby'), icon: Icons.bluetooth_searching, title: 'Add a device nearby', onTap: _addDevices)]),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const GroupLabel('Members'),
            SettingsGroup(rows: [for (final m in _members) _memberRow(m, g, now)]),
          ],
        ),
        SettingsGroup(rows: [SettingsRow(key: const ValueKey('group-activity'), icon: Icons.history, title: 'Activity', onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ActivityPage(groups: _g, groupId: widget.groupId, groupName: g.name, openPlace: widget.env.openPlace))))]),
        ArrivalNoticesRow(key: const ValueKey('arrival-notices-row'), sharing: _s, group: widget.groupId),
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

  SettingsRow _memberRow(GroupMember m, Group g, DateTime now) {
    final p = _positions[m.dev];
    final String line;
    Tone tone = Tone.normal;
    if (m.thisDevice) {
      line = switch (g.sharing.state) {
        GroupShareState.sharing => '${g.sharing.precision == GroupPrecision.approx ? 'Sharing approximate location' : 'Sharing location'} · now',
        GroupShareState.paused => g.sharing.pausedUntil == null ? 'Paused' : 'Paused until ${untilText(g.sharing.pausedUntil!, now)}',
        GroupShareState.off => 'Location is off',
      };
      tone = g.sharing.isSharing ? Tone.ok : Tone.normal;
    } else {
      line = memberStatusText(p, now);
      tone = switch (p?.state) {
        GroupPositionState.live => Tone.ok,
        GroupPositionState.lastKnown => Tone.warn,
        _ => Tone.normal,
      };
    }
    return SettingsRow(
      key: ValueKey('member-${m.dev}'),
      icon: Icons.smartphone,
      title: m.thisDevice ? '${memberName(m.name)} (this device)' : memberName(m.name),
      status: [Part(line, tone)],
      statusLines: 2,
      chevron: !m.thisDevice,
      onTap: m.thisDevice ? null : () => _memberTapped(m, g),
    );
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
    this.fixedLocation = false,
    this.place,
    this.placeRead = false,
    this.onPlace,
  });

  final Group group;
  final bool busy;
  final DateTime now;

  /// Cache on Linux: no GPS, so the place the server was told it is in is shown and changed here.
  final bool fixedLocation;
  final FixedLocation? place;
  final bool placeRead;
  final VoidCallback? onPlace;
  final void Function(bool on) onSwitch;
  final void Function(GroupPrecision p) onPrecision;
  final void Function(Duration d) onPause;
  final VoidCallback onTomorrow, onStop, onResume;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final s = group.sharing;
    final on = s.isSharing || s.isPaused;
    final sub = s.isSharing
        ? 'Only devices in ${group.name} see it.'
        : s.isPaused
            ? (s.pausedUntil == null ? 'Paused. Nobody in ${group.name} sees where you are.' : 'Paused until ${untilText(s.pausedUntil!, now)}. Nobody in ${group.name} sees where you are.')
            : 'Off. Nobody in ${group.name} sees where you are.';
    final small = TextStyle(fontSize: 13, color: k.secondary);
    return Container(
      key: const ValueKey('your-location'),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
      decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('YOUR LOCATION', style: TextStyle(fontSize: 12, letterSpacing: 0.7, color: k.secondary, fontWeight: FontWeight.w500)),
          const SizedBox(height: 6),
          Row(
            children: [
              Icon(Icons.my_location, color: k.secondary),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [const Text('Share my location', style: TextStyle(fontSize: 17)), Text(sub, style: small)],
                ),
              ),
              Switch(key: const ValueKey('share-switch'), value: on, onChanged: busy ? null : onSwitch),
            ],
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
          if (s.isPaused) ...[
            const SizedBox(height: 12),
            SizedBox(width: double.infinity, child: OutlinedButton(key: const ValueKey('resume'), style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)), onPressed: busy ? null : onResume, child: const Text('Share again now'))),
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
            Text('Pause sharing', style: small),
            const SizedBox(height: 6),
            Row(
              children: [
                for (final (i, b) in [('1 hour', const ValueKey('pause-hour')), ('Until tomorrow', const ValueKey('pause-tomorrow')), ('Stop', const ValueKey('stop'))].indexed) ...[
                  if (i > 0) const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton(
                      key: b.$2,
                      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48), padding: const EdgeInsets.symmetric(horizontal: 4)),
                      onPressed: busy ? null : () => i == 0 ? onPause(const Duration(hours: 1)) : (i == 1 ? onTomorrow() : onStop()),
                      child: Text(b.$1, maxLines: 1, softWrap: false, textAlign: TextAlign.center, style: const TextStyle(fontSize: 13)),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// "Add devices to Family": linked devices (join at once), Nearby devices (invite, checked with three words), and a code or QR.
class AddDevicesPage extends StatefulWidget {
  const AddDevicesPage({super.key, required this.env, required this.groupId});

  final GroupsEnv env;
  final String groupId;

  @override
  State<AddDevicesPage> createState() => _AddDevicesPageState();
}

class _AddDevicesPageState extends State<AddDevicesPage> {
  GroupsController get _g => widget.env.groups;
  SharingState get _s => _g.sharing;
  late final NearbyController _nearby = widget.env.nearby?.call() ?? NearbyController(_s.callQuiet);
  final Set<String> _picked = {};
  Set<String> _memberDevs = {};
  String? _inviting;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _s.addListener(_rebuild);
    _nearby.addListener(_rebuild);
    _nearby.open();
    _loadMembers();
  }

  @override
  void dispose() {
    _s.removeListener(_rebuild);
    _nearby.removeListener(_rebuild);
    _nearby.close();
    if (widget.env.nearby == null) _nearby.dispose();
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

  Future<void> _addPicked() async {
    if (_busy || _picked.isEmpty) return;
    setState(() => _busy = true);
    var added = 0;
    String? failed;
    for (final id in _picked.toList()) {
      try {
        await _s.addLinkedToGroup(widget.groupId, id);
        added++;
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
      say(context, added == 1 ? 'Added 1 device' : 'Added $added devices');
      Navigator.of(context).pop();
    }
  }

  Future<void> _invite(NearbyDevice d) async {
    if (_inviting != null) return;
    setState(() => _inviting = d.id);
    final groupName = _g.byId(widget.groupId)?.name ?? 'the group';
    final who = d.name ?? 'the device';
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
    final k = context.t;
    final groupName = _g.byId(widget.groupId)?.name ?? 'the group';
    final linked = [for (final p in _s.peers) if (!_memberDevs.contains(p['id'])) p];
    final n = _picked.length;
    return SettingsPage(
      title: 'Add devices to $groupName',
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
        if (linked.isNotEmpty) ...[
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
          const NoteText('Your linked devices join right away.'),
        ],
        if (_nearby.available)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const GroupLabel('Nearby'),
              if (_nearby.devices.isEmpty)
                NoteText(_nearby.looked ? 'No devices found yet. Open Add devices on the other device too.' : 'Looking for devices…')
              else
                SettingsGroup(
                  rows: [
                    for (final d in _nearby.devices)
                      SettingsRow(
                        key: ValueKey('nearby-${d.id}'),
                        icon: Icons.smartphone,
                        title: d.name ?? 'Device nearby',
                        status: [Part(d.via == 'bluetooth' ? 'Nearby, over Bluetooth' : 'Nearby, over Wi-Fi')],
                        trailing: _inviting == d.id
                            ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5))
                            : OutlinedButton(key: ValueKey('invite-${d.id}'), onPressed: _inviting != null ? null : () => _invite(d), child: const Text('Invite')),
                      ),
                  ],
                ),
            ],
          ),
        SettingsGroup(
          rows: [
            SettingsRow(
              key: const ValueKey('invite-code-row'),
              icon: Icons.qr_code_2,
              title: 'Invite with a code or QR',
              trailing: Icon(Icons.chevron_right, color: k.secondary),
              chevron: false,
              onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => InviteCodePage(env: widget.env, groupId: widget.groupId))),
            ),
          ],
        ),
      ],
    );
  }
}

/// "Invite with a code or QR": a code good for 15 minutes for any number of devices, as a QR and as text.
class InviteCodePage extends StatefulWidget {
  const InviteCodePage({super.key, required this.env, required this.groupId});

  final GroupsEnv env;
  final String groupId;

  @override
  State<InviteCodePage> createState() => _InviteCodePageState();
}

class _InviteCodePageState extends State<InviteCodePage> {
  GroupInviteCode? _code;
  String? _problem;
  Timer? _expiry;
  bool _expired = false;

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
    setState(() {
      _problem = null;
      _expired = false;
      _code = null;
    });
    try {
      final c = await widget.env.groups.sharing.groupInviteCode(widget.groupId);
      if (!mounted) return;
      setState(() => _code = c);
      _expiry?.cancel();
      final left = c.expires == null ? c.validFor : c.expires!.difference(widget.env.groups.now);
      if (left > Duration.zero) _expiry = Timer(left, () => mounted ? setState(() => _expired = true) : null);
    } catch (e) {
      if (mounted) setState(() => _problem = _why(e));
    }
  }

  static Future<void> _systemShare(String text) => SharePlus.instance.share(ShareParams(text: text)).then((_) {});

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final code = _code;
    final pill = OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48));
    return SettingsPage(
      title: 'Invite with a code or QR',
      children: [
        if (_problem != null) ...[NoteText(_problem!), FilledButton(onPressed: _make, child: const Text('Try again'))]
        else if (code == null)
          const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator()))
        else if (_expired) ...[
          const NoteText('This code has expired.'),
          FilledButton(key: const ValueKey('new-code'), onPressed: _make, child: const Text('Make a new code')),
        ] else ...[
          Container(
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 18),
            decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(20)),
            child: Column(
              children: [
                LinkQr(link: buildLinkUrl(code.code, groupName: widget.env.groups.byId(widget.groupId)?.name)),
                const SizedBox(height: 16),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: SelectableText(code.code, key: const ValueKey('invite-code'), textAlign: TextAlign.center, style: const TextStyle(fontFamily: 'monospace', fontSize: 26, fontWeight: FontWeight.w600, letterSpacing: 1)),
                ),
                const SizedBox(height: 6),
                Text('Anyone can join with this for ${code.validFor.inMinutes} minutes', textAlign: TextAlign.center, style: TextStyle(color: k.secondary)),
              ],
            ),
          ),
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
                child: OutlinedButton(
                  key: const ValueKey('share-link'),
                  style: pill,
                  onPressed: () => shareOrCopy(context, buildLinkUrl(code.code, groupName: widget.env.groups.byId(widget.groupId)?.name), share: widget.env.share ?? _systemShare, copied: 'Link copied'),
                  child: const Text('Share link'),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

/// Shows a Nearby invite this device was given ("Matt's Pixel invites you to Family", the three words, Not now or Join) over whatever it
/// wraps, once for each invite. Join waits for the inviter to check the words, then opens the group with the share prompt.
class GroupInviteGate extends StatefulWidget {
  const GroupInviteGate({super.key, required this.env, required this.child, this.taps, this.requestTaps});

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

  Future<void> _answer(bool join) async {
    final nav = Navigator.of(context);
    final env = widget.env;
    if (join) setState(() => _waiting = true);
    try {
      final r = await env.groups.sharing.answerGroupInvite(widget.invite.id, join: join);
      await env.groups.refresh();
      if (!mounted) return;
      nav.pop();
      if (r != null && r.pending) {
        await nav.push(MaterialPageRoute<void>(builder: (_) => JoinWaitingPage(env: env, request: r.request!, groupName: r.groupName)));
      } else if (r?.group != null) {
        await nav.push(MaterialPageRoute<void>(builder: (_) => GroupPage(env: env, groupId: r!.group!, askToShare: true)));
      }
    } catch (e) {
      if (!mounted) return;
      nav.pop();
      if (nav.context.mounted) say(nav.context, _why(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final i = widget.invite;
    final from = i.from.isEmpty ? 'A device' : i.from;
    return WordsDialog(
      title: '$from invites you to ${i.name}',
      text: _waiting ? 'Waiting for $from to confirm…' : 'Check that $from shows the same three words.',
      words: i.words,
      ok: 'Join',
      cancel: _waiting ? 'Cancel' : 'Not now',
      waiting: _waiting,
      onOk: () => _answer(true),
      onCancel: () => _answer(false),
    );
  }
}

/// The Groups module's screen (its tile in Modules, and the bar spot when it takes one): what the Groups section of Sharing and sync
/// held, each group with what this device's location is doing there, then "Join with a code" and "Create a group".
class GroupsScreen extends StatelessWidget {
  const GroupsScreen({super.key, required this.env});

  /// The groups this device is in; null where the app has none (tests).
  final GroupsEnv? env;

  @override
  Widget build(BuildContext context) {
    final e = env;
    if (e == null) return Scaffold(appBar: AppBar(title: const Text('Groups')), body: const Center(child: Text('Groups are not available on this device')));
    return SettingsPage(title: 'Groups', children: [GroupsSection(env: e)]);
  }
}
