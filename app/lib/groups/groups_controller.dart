import 'dart:async';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/foundation.dart';

import '../sharing/groups_models.dart';
import '../sharing/sharing_state.dart';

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
  bool _busy = false, _again = false, _disposed = false;

  Group? byId(String id) => groups.where((g) => g.id == id).firstOrNull;

  /// Any group this device is sharing its location with now.
  bool get anySharing => groups.any((g) => g.sharing.isSharing);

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
    if (!loaded || rev != _seenRev) unawaited(refresh());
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
          final here = {for (final x in g) x.id};
          _hideDecided({for (final x in groups) if (!here.contains(x.id)) x.id});
          groups = g;
          invites = i;
          requests = [for (final r in q) if (!_hiddenRequests.contains(r.id)) r];
          joining = j;
          error = null;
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

  /// Closes the card of a request that was refused or ran out.
  Future<void> dismissJoining(String request) => _then(sharing.dismissJoin(request));

  /// How the request this device made stands.
  Future<JoinStatus> joinStatus(String request) => sharing.groupJoinStatus(request);

  /// This device's answer to a join request; the first answer anyone gives counts.
  Future<void> answerRequest(String request, {required bool approve}) => _then(sharing.answerJoinRequest(request, approve: approve));

  /// The requests still waiting for an answer, for [group] when given.
  List<JoinRequest> openRequests({String? group}) => [for (final r in requests) if (r.state == JoinRequestState.pending && (group == null || r.group == group)) r];

  /// A group's activity, newest first.
  Future<List<ActivityEntry>> activity(String group) => sharing.groupActivity(group: group);

  Future<void> leave(String group) {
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

  Future<GroupChange> remove(String group, String dev) => _then(sharing.removeFromGroup(group, dev));

  Future<GroupChange> rename(String group, String name) => _then(sharing.renameGroup(group, name.trim()));

  Future<void> setOn(String group, {required bool on}) => _then(sharing.setGroupLocation(group, on: on, clearPause: on));

  /// Starts sharing with [group] at [precision] (the share prompt after joining, the switch on the group page).
  Future<void> start(String group, GroupPrecision precision) => _then(sharing.setGroupLocation(group, on: true, precision: precision, clearPause: true));

  Future<void> setPrecision(String group, GroupPrecision p) => _then(sharing.setGroupLocation(group, precision: p));

  /// "Pause for 1 hour" and "Until tomorrow": paused until [until].
  Future<void> pause(String group, DateTime until) => _then(sharing.setGroupLocation(group, pausedUntil: until));

  /// "Stop": off until it is turned on again.
  Future<void> stop(String group) => _then(sharing.setGroupLocation(group, on: false, clearPause: true));

  /// Pauses every group until [until]; null ends it.
  Future<void> pauseAll(DateTime? until) => _then(sharing.pauseAllGroups(until));

  Future<List<GroupMember>> members(String group) => sharing.groupMembers(group);

  /// The time "Until tomorrow" ends: 8 AM tomorrow, this phone's time.
  static DateTime tomorrowMorning(DateTime now) {
    final n = now.toLocal();
    return DateTime(n.year, n.month, n.day + 1, 8);
  }

  @override
  void dispose() {
    _disposed = true;
    sharing.removeListener(_onSharing);
    super.dispose();
  }
}
