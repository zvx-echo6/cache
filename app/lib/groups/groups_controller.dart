import 'dart:async';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/foundation.dart';

import '../sharing/groups_models.dart';
import '../sharing/sharing_state.dart';
import 'groups_text.dart' show isDefaultName;

/// The groups this device is in, kept up to date for the screens: the list, what the engine says changed (`groups_rev`), the Nearby
/// invites this device was given, and every group action the screens take (each refreshes the list after it).
///
/// It only asks the engine; the engine (Reticulum) does the groups. Where there is none, [error] says why and the list stays empty.
class GroupsController extends ChangeNotifier {
  GroupsController(this.sharing, {DateTime Function()? clock}) : _clock = clock ?? DateTime.now {
    sharing.addListener(_onSharing);
    _onSharing();
  }

  final SharingState sharing;
  final DateTime Function() _clock;

  DateTime get now => _clock();

  List<Group> groups = const [];
  List<GroupInvite> invites = const [];

  /// Devices asking to join a group this device is in; every member sees them and any member answers.
  List<JoinRequest> requests = const [];

  /// Requests this device made to join a group that it waits on or was answered (kept by the engine across a restart).
  List<PendingJoin> joining = const [];

  /// Set once the first answer is in (so the page can tell "looking" from "no groups").
  bool loaded = false;

  /// The engine's plain reason when it could not answer, else null.
  String? error;

  int? _seenRev;

  /// The engine's `positions_rev` when the groups were last read: it also moves with time alone (a pause that ran out), which
  /// `groups_rev` does not, so a paused group is read again when it moves.
  int? _seenPosRev;

  /// Join requests this device cancelled (`group_join_dismiss`): hidden at once, never taken for a join that went through, and not
  /// dismissed twice (a second dismiss would drop the withdrawal the engine still sends).
  final Set<String> _cancelled = {};
  bool _busy = false, _again = false, _disposed = false;

  Group? byId(String id) => groups.where((g) => g.id == id).firstOrNull;

  /// The name each group had while this device was in it (the page of a group it was removed from still names it).
  final Map<String, String> _names = {};
  String? byIdEver(String id) => _names[id];

  /// Groups this device left itself in this run (its page says "You left", not "removed").
  final Set<String> leftGroups = {};

  /// Answered requests whose card a page already showed: an answer shows for one visit, then lives in Activity only.
  final Set<String> answeredShown = {};

  final _joined = StreamController<Group>.broadcast();

  /// A group this device just got into after asking to join (its request was said yes to). The engine drops a request from
  /// `group_joining` once it is in, so this is seen as the waiting request going while its group appears (or, from an engine that keeps
  /// it, the request turning `joined`).
  Stream<Group> get joinedGroups => _joined.stream;

  List<Group> _joinedNow(List<Group> g, List<PendingJoin> j) {
    final known = {for (final x in groups) x.id};
    final fresh = [for (final x in g) if (!known.contains(x.id)) x];
    if (fresh.isEmpty) return const [];
    final nowById = {for (final p in j) p.request: p};
    final out = <Group>[];
    final gone = <PendingJoin>[];
    for (final p in joining) {
      if (p.state != JoinWait.waiting || _cancelled.contains(p.request)) continue;
      final n = nowById[p.request];
      if (n == null) {
        gone.add(p);
      } else if (n.state == JoinWait.joined) {
        final hit = fresh.where((x) => x.id == n.group || (n.group == null && x.name == n.groupName)).firstOrNull;
        if (hit != null && fresh.remove(hit)) out.add(hit);
      }
    }
    for (final p in gone) {
      final hit = fresh.where((x) => x.id == p.group || x.name == p.groupName).firstOrNull ?? (gone.length == 1 && fresh.length == 1 ? fresh.single : null);
      if (hit != null && fresh.remove(hit)) out.add(hit);
    }
    return out;
  }

  /// Any group this device is sharing its location with now.
  bool get anySharing => groups.any((g) => g.sharing.isSharing);

  /// Any group this device shares with now that also gets its position while Cache is closed (the background service runs only then).
  bool get anyBackground => groups.any((g) => g.sharing.isSharing && g.sharing.background);

  void _onSharing() {
    if (_disposed) return;
    if (!sharing.running) {
      if (groups.isNotEmpty || invites.isNotEmpty || requests.isNotEmpty || loaded) {
        groups = const [];
        invites = const [];
        requests = const [];
        joining = const [];
        loaded = false;
        _seenRev = null;
        notifyListeners();
      }
      return;
    }
    final rev = sharing.groupsRev;
    final posMoved = sharing.positionsRev != _seenPosRev && groups.any((g) => g.sharing.isPaused);
    if (!loaded || rev != _seenRev || posMoved) unawaited(refresh());
  }

  /// Asks the engine for the groups and the invites again.
  Future<void> refresh() async {
    if (_busy) {
      _again = true;
      return;
    }
    _busy = true;
    try {
      do {
        _again = false;
        _seenRev = sharing.groupsRev;
        _seenPosRev = sharing.positionsRev;
        try {
          final g = await sharing.groups();
          final i = await sharing.groupInvites();
          final q = await sharing.groupJoinRequests();
          List<PendingJoin> j = const [];
          try {
            j = await sharing.groupJoining();
          } catch (_) {
            // an engine without the list: nothing waits
          }
          if (_disposed) return;
          final came = loaded ? _joinedNow(g, j) : const <Group>[];
          final here = {for (final x in g) x.id};
          _hideDecided({for (final x in groups) if (!here.contains(x.id)) x.id});
          groups = g;
          for (final x in g) {
            _names[x.id] = x.name;
          }
          invites = i;
          requests = [for (final r in q) if (!_hiddenRequests.contains(r.id)) r];
          joining = [for (final p in j) if (!_cancelled.contains(p.request)) p];
          error = null;
          for (final x in came) {
            _joined.add(x);
          }
        } catch (e) {
          if (_disposed) return;
          error = e is CacheSearchException ? e.message : 'Groups are not available right now';
        }
        loaded = true;
        notifyListeners();
      } while (_again && !_disposed);
    } finally {
      _busy = false;
    }
  }

  Future<T> _then<T>(Future<T> action) async {
    try {
      return await action;
    } finally {
      await refresh();
    }
  }

  /// A new group; its id.
  Future<String> create(String name) => _then(sharing.createGroup(name.trim()));

  /// Joins with a code (typed or scanned): the group when it is in, or the request that waits for a member's yes.
  Future<GroupJoin> join(String code) => _then(sharing.joinGroupWithCode(code.trim()));

  /// Closes the card of a request that was refused or ran out, or cancels one that still waits (the engine withdraws it at the group in
  /// the background). The card goes at once; asked twice, the second does nothing.
  Future<void> dismissJoining(String request) async {
    if (!_cancelled.add(request)) return;
    joining = [for (final p in joining) if (p.request != request) p];
    notifyListeners();
    try {
      await _then(sharing.dismissJoin(request));
    } catch (_) {
      _cancelled.remove(request);
      await refresh();
      rethrow;
    }
  }

  /// How the request this device made stands.
  Future<JoinStatus> joinStatus(String request) => sharing.groupJoinStatus(request);

  /// This device's answer to a join request; the first answer anyone gives counts.
  Future<void> answerRequest(String request, {required bool approve}) => _then(sharing.answerJoinRequest(request, approve: approve));

  /// The requests still waiting for an answer, for [group] when given.
  List<JoinRequest> openRequests({String? group}) => [for (final r in requests) if (r.state == JoinRequestState.pending && (group == null || r.group == group)) r];

  /// A group's activity, newest first.
  Future<List<ActivityEntry>> activity(String group) => sharing.groupActivity(group: group);

  Future<void> leave(String group) {
    leftGroups.add(group);
    _hideDecided({group});
    return _then(sharing.leaveGroup(group));
  }

  /// Ids of answered requests of a group this device left or was removed from: the engine keeps them for an hour, and they must not show
  /// again if the device is let back in.
  final Set<String> _hiddenRequests = {};

  void _hideDecided(Set<String> gone) {
    for (final r in requests) {
      if (gone.contains(r.group) && r.state != JoinRequestState.pending) _hiddenRequests.add(r.id);
    }
  }

  /// Whether a member other than this device can also answer [r]: not its starter (for a change) and not the device a removal is about.
  bool othersCanAnswer(JoinRequest r) {
    final g = byId(r.group);
    if (g == null) return false;
    final out = <String>{};
    if (r.kind != 'join') {
      if (r.host.isNotEmpty) out.add(r.host);
      if (r.kind == 'remove' && r.dev.isNotEmpty) out.add(r.dev);
    }
    return g.memberCount - 1 - out.length > 0;
  }

  /// Removes [dev] from [group]. [fresh]: a browser's proof that the sign-in password was just typed.
  Future<GroupChange> remove(String group, String dev, {String? fresh}) => _then(sharing.removeFromGroup(group, dev, fresh: fresh));

  Future<GroupChange> rename(String group, String name) => _then(sharing.renameGroup(group, name.trim()));

  Future<void> setOn(String group, {required bool on}) => _then(sharing.setGroupLocation(group, on: on, clearPause: on));

  /// Starts sharing with [group] at [precision] (the share prompt after joining, the switch on the group page).
  /// [background]: the person's answer to "Keep sharing when Cache is closed?" for this group (null: left as it is).
  Future<void> start(String group, GroupPrecision precision, {bool? background}) => _then(sharing.setGroupLocation(group, on: true, precision: precision, clearPause: true, background: background));

  /// "Keep sharing when Cache is closed" for [group] alone.
  Future<void> setBackground(String group, bool on) => _then(sharing.setGroupLocation(group, background: on));

  DateTime? _moduleTriedAt;

  /// True while Groups is being turned on or off from its module switch ([beginModuleChange] .. [endModuleChange]): the switch and the
  /// engine are not brought in line meanwhile, so the two cannot undo each other half-way.
  bool get moduleChanging => _moduleChanging;
  bool _moduleChanging = false;

  /// Groups was turned on while the engine could not be told (sharing not running yet): it is told once it runs.
  bool _wantOn = false;

  /// Why the engine could not be told that Groups is off (More modules shows it); null when it was, or nothing is waiting.
  String? offError;

  void beginModuleChange() => _moduleChanging = true;

  /// The switch has moved: the guard ends after the current turn of events (the switch moves right after its gate answers).
  void endModuleChange() => unawaited(Future<void>(() => _moduleChanging = false));

  /// Turns Groups off in the engine for the module switch (the switch moves only when this went through). Not running: nothing to tell
  /// now; [reconcileModule] tells it once it runs.
  Future<void> moduleOff() async {
    beginModuleChange();
    try {
      _wantOn = false;
      if (sharing.running) await setEnabled(false);
      offError = null;
    } catch (_) {
      _moduleChanging = false;
      rethrow;
    }
    endModuleChange();
  }

  /// Turns Groups on in the engine for the module switch, before the switch moves (a refusal leaves it off).
  Future<void> moduleOn() async {
    beginModuleChange();
    try {
      if (sharing.running) {
        await setEnabled(true);
      } else {
        _wantOn = true;
      }
      offError = null;
    } catch (_) {
      _moduleChanging = false;
      rethrow;
    }
    endModuleChange();
  }

  /// Brings the Groups module switch and the engine's durable Groups off ([SharingState.groupsOff], kept across a restart) in line,
  /// with the engine as the record:
  ///  - the engine says off and the switch is on: the switch goes off ([setModuleOn]);
  ///  - the switch is off and the engine is on (it was turned off while the engine could not be told): the engine is told off. A
  ///    refusal is kept in [offError] (and shown), and tried again a minute later at the earliest;
  ///  - Groups was turned on while the engine could not be told: the engine is told on.
  /// Nothing happens while the switch is being moved, while sharing is not running, or when the engine does not say (an older engine).
  Future<void> reconcileModule({required bool moduleOn, required void Function(bool on) setModuleOn}) async {
    if (_disposed || !sharing.running || _moduleChanging) return;
    final off = sharing.groupsOff;
    if (off == null) return;
    if (_wantOn && moduleOn && off) {
      if (!_tryNow()) return;
      try {
        await setEnabled(true);
        _wantOn = false;
        _moduleTriedAt = null;
      } catch (_) {}
      return;
    }
    _wantOn = false;
    if (off && moduleOn) {
      setModuleOn(false);
      return;
    }
    if (!off && !moduleOn) {
      if (!_tryNow()) return;
      try {
        await setEnabled(false);
        _moduleTriedAt = null;
        if (offError != null) {
          offError = null;
          notifyListeners();
        }
      } catch (e) {
        offError = e is CacheSearchException ? e.message : 'The engine did not answer';
        notifyListeners();
      }
    }
  }

  bool _tryNow() {
    final last = _moduleTriedAt;
    if (last != null && now.difference(last) < const Duration(minutes: 1)) return false;
    _moduleTriedAt = now;
    return true;
  }

  /// Turns the Groups module off or on in the engine: off, nothing goes out to any group (each group keeps its own choice for later).
  Future<void> setEnabled(bool on) => _then(sharing.setGroupsEnabled(on));

  Future<void> setPrecision(String group, GroupPrecision p) => _then(sharing.setGroupLocation(group, precision: p));

  /// "Pause for 1 hour" and "Until tomorrow": paused until [until].
  Future<void> pause(String group, DateTime until) => _then(sharing.setGroupLocation(group, pausedUntil: until));

  /// "Stop": off until it is turned on again.
  Future<void> stop(String group) => _then(sharing.setGroupLocation(group, on: false, clearPause: true));

  /// Pauses every group until [until]; null ends it.
  Future<void> pauseAll(DateTime? until) => _then(sharing.pauseAllGroups(until));

  /// "Share again now": ends this group's own pause and, when a pause over every group (`group_pause_all`, which wins over a group's
  /// own setting) still holds it, that one too.
  Future<void> resume(String group) async {
    await setOn(group, on: true);
    if (byId(group)?.sharing.isPaused ?? false) await pauseAll(null);
  }

  Future<List<GroupMember>> members(String group) => sharing.groupMembers(group);

  /// The notifications question was offered in this run (it is offered again only right after a create or a join).
  bool notificationsOffered = false;

  /// What this device is called in its groups: the one device name Sharing and sync shows too.
  String get myName => sharing.name;

  /// The person chose this device's name (it is not the one Cache gave it): "Your name in groups" starts with it.
  bool get hasOwnName => !isDefaultName(sharing.name) && sharing.name != sharing.deviceName;

  /// Sets this device's name (the same one Sharing and sync shows). Nothing is sent when it is empty or unchanged.
  Future<void> setMyName(String name) async {
    final n = name.trim();
    if (n.isEmpty || n == sharing.name) return;
    await sharing.rename(n);
    notifyListeners();
  }

  /// The time "Until tomorrow" ends: 8 AM tomorrow, this phone's time.
  static DateTime tomorrowMorning(DateTime now) {
    final n = now.toLocal();
    return DateTime(n.year, n.month, n.day + 1, 8);
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_joined.close());
    sharing.removeListener(_onSharing);
    super.dispose();
  }
}
