import 'dart:async';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/foundation.dart';

import '../layout/layout_state.dart';
import '../layout/modules.dart';
import '../sharing/groups_models.dart';
import '../sharing/sharing_state.dart';
import 'groups_text.dart' show isDefaultName;

/// The groups this device is in, kept up to date for the screens: the list, what the engine says changed (`groups_rev`), the Nearby
/// invites this device was given, and every group action the screens take (each refreshes the list after it).
///
/// It only asks the engine; the engine (Reticulum) does the groups. Where there is none, [error] says why and the list stays empty.
class GroupsController extends ChangeNotifier {
  GroupsController(this.sharing, {DateTime Function()? clock, this._inviteLayout})
      : _clock = clock ?? DateTime.now {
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

  /// Whether the latest membership read succeeded (so an unread list never counts as empty).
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
  bool _detailsBusy = false, _detailsAgain = false;
  GroupSyncSnapshot? _seenSync;

  Group? byId(String id) => groups.where((g) => g.id == id).firstOrNull;

  GroupSyncGroup? syncOf(String id) => sharing.groupSync?.groups[id];

  String? syncUpdateFor(String group, String member) =>
      syncOf(group)?.updateMessage(sharing.groupMemberCompatibility(group, member));

  /// The name each group had while this device was in it (the page of a group it was removed from still names it).
  final Map<String, String> _names = {};
  String? byIdEver(String id) => _names[id];

  /// Groups this device left itself in this run (its page says "You left", not "removed").
  final Set<String> leftGroups = {};

  /// Answered requests whose card a page already showed: an answer shows for one visit, then lives in Activity only.
  final Set<String> answeredShown = {};

  final _joined = StreamController<Group>.broadcast();

  /// A group this device just got into after asking to join (its request was said yes to). The engine drops a request from
  /// `group_joining` once it is in, so each request last seen waiting is asked about by its own id (`group_join_status`), and the
  /// group is the one the engine names for it: never guessed from a name or from a group that happens to appear.
  Stream<Group> get joinedGroups => _joined.stream;

  /// Requests this device made that were last seen waiting, asked about until the engine says how they ended; and how often the engine
  /// did not know one (it is let go after a few).
  final Set<String> _waitingIds = {};
  final Map<String, int> _statusMisses = {};

  /// Requests whose join was announced already (a request is told once, whether it was seen waiting first or only seen joined).
  final Set<String> _announcedJoins = {};

  Future<List<Group>> _joinedNow(List<Group> g, List<PendingJoin> j) async {
    final here = {for (final x in g) x.id: x};
    final nowById = {for (final p in j) p.request: p};
    final out = <Group>[];
    for (final id in _waitingIds.toList()) {
      final n = nowById[id];
      if (_cancelled.contains(id) || (n != null && n.state != JoinWait.waiting && n.state != JoinWait.joined)) {
        _waitingIds.remove(id);
        continue;
      }
      if (n != null && n.state == JoinWait.waiting) continue;
      String? group = n?.group;
      if (group == null) {
        try {
          final s = await sharing.groupJoinStatus(id);
          if (s.state != JoinWait.joined) {
            if (s.state != JoinWait.waiting) _waitingIds.remove(id);
            continue;
          }
          group = s.group;
        } catch (_) {
          if ((_statusMisses[id] = (_statusMisses[id] ?? 0) + 1) >= 3) _waitingIds.remove(id);
          continue;
        }
      }
      final hit = group == null ? null : here[group];
      if (hit == null) continue; // in, but the group is not listed yet: the next refresh looks again
      _waitingIds.remove(id);
      _announcedJoins.add(id);
      out.add(hit);
    }
    // A request that let this device in is kept by the engine as a "joined" row while the group is held here (so a join that completed
    // while the app was closed is still told). Once its group is listed it is announced (once), then dismissed: the group stays.
    for (final p in j) {
      if (p.state != JoinWait.joined || _cancelled.contains(p.request)) continue;
      final hit = p.group == null ? null : here[p.group];
      if (hit == null) continue; // in, but the group is not listed yet: the next refresh looks again
      _waitingIds.remove(p.request);
      if (_announcedJoins.add(p.request)) out.add(hit);
      try {
        await sharing.dismissJoin(p.request);
      } catch (_) {
        // not cleared: the row is still there next time, and is not announced again
      }
    }
    for (final p in j) {
      if (p.state == JoinWait.waiting && !_cancelled.contains(p.request)) _waitingIds.add(p.request);
    }
    return out;
  }

  /// Any group this device is sharing its location with now.
  bool get anySharing => groups.any((g) => g.sharing.isSharing);

  /// Any group this device shares with now that also gets its position while Cache is closed (the background service runs only then).
  bool get anyBackground => groups.any((g) => g.sharing.isSharing && g.sharing.background);

  void _onSharing() {
    if (_disposed) return;
    final sync = sharing.groupSync;
    if (!identical(sync, _seenSync)) {
      _seenSync = sync;
      notifyListeners();
    }
    if (!sharing.running) {
      if (groups.isNotEmpty || invites.isNotEmpty || requests.isNotEmpty || joining.isNotEmpty || loaded || error != null) {
        groups = const [];
        invites = const [];
        requests = const [];
        joining = const [];
        loaded = false;
        error = null;
        _seenRev = null;
        notifyListeners();
      }
      return;
    }
    final rev = sharing.groupsRev;
    final posMoved = sharing.positionsRev != _seenPosRev && groups.any((g) => g.sharing.isPaused);
    if (rev != _seenRev || posMoved || (!loaded && !_busy)) unawaited(refresh());
    if (offError != null) unawaited(_settleInviteActivation());
  }

  /// Asks the engine for the groups and the invites again.
  Future<void> refresh() async {
    if (_busy) {
      _again = true;
      return;
    }
    await _refreshMembership();
    await _refreshDetails();
  }

  Future<void> _refreshMembership() async {
    _busy = true;
    try {
      do {
        _again = false;
        _seenRev = sharing.groupsRev;
        _seenPosRev = sharing.positionsRev;
        try {
          final g = await sharing.groups();
          if (_disposed || !sharing.running) return;
          final here = {for (final x in g) x.id};
          _hideDecided({for (final x in groups) if (!here.contains(x.id)) x.id});
          groups = g;
          for (final x in g) {
            _names[x.id] = x.name;
          }
          loaded = true;
          error = null;
        } catch (e) {
          if (_disposed || !sharing.running) return;
          loaded = false;
          error = e is CacheSearchException ? e.message : 'Groups are not available right now';
        }
        notifyListeners();
        if (loaded) unawaited(_settleInviteActivation());
      } while (_again && !_disposed && sharing.running);
    } finally {
      _busy = false;
    }
  }

  Future<void> _refreshDetails() async {
    if (_disposed || !sharing.running) return;
    if (_detailsBusy) {
      _detailsAgain = true;
      return;
    }
    _detailsBusy = true;
    try {
      do {
        _detailsAgain = false;
        try {
          final i = await sharing.groupInvites();
          final q = await sharing.groupJoinRequests();
          List<PendingJoin> j = const [];
          try {
            j = await sharing.groupJoining();
          } catch (_) {
            // an engine without the list: nothing waits
          }
          if (_disposed || !sharing.running) return;
          final came = await _joinedNow(groups, j);
          if (_disposed || !sharing.running) return;
          invites = i;
          requests = [for (final r in q) if (!_hiddenRequests.contains(r.id)) r];
          joining = [for (final p in j) if (p.state != JoinWait.joined && !_cancelled.contains(p.request)) p];
          for (final x in came) {
            _joined.add(x);
          }
          notifyListeners();
        } catch (_) {
          // A failed invite or join read leaves the last details and the membership list alone.
        }
      } while (_detailsAgain && !_disposed && sharing.running);
    } finally {
      _detailsBusy = false;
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
  Future<GroupJoin> join(String code, {String? anchor, String? name}) =>
      _then(sharing.joinGroupWithCode(code.trim(), anchor: anchor, name: name));

  bool _joiningByCode = false;
  bool _settlingInviteActivation = false;
  LayoutState? _inviteLayout;

  static const _joinSettingsUnavailable = CacheSearchException('sync', 'Groups settings could not be read. Try again.');

  Future<void> prepareInviteJoin(LayoutState layout) async {
    _inviteLayout = layout;
    if (!layout.ready) await layout.reload();
    if (!layout.ready) throw _joinSettingsUnavailable;
    await setUpModule(enableForJoin: () async {
      final settings = Listenable.merge([layout, sharing]);
      bool ready() => layout.ready && layout.modulesSeeded && !sharing.groupsHeldForLayout;
      if (!ready()) {
        final done = Completer<void>();
        void changed() {
          if (ready() && !done.isCompleted) done.complete();
        }
        settings.addListener(changed);
        try {
          await done.future.timeout(kEngineWait, onTimeout: () => throw _joinSettingsUnavailable);
        } finally {
          settings.removeListener(changed);
        }
      }
      if (layout.optionalOn(OptionalModule.groups) && sharing.groupsOff == false) return;
      if (layout.inviteGroupsActivation == null) {
        final held = await sharing.groups();
        final waiting = await sharing.groupJoining();
        await layout.persistInviteGroupsActivation(InviteGroupsActivation(
          {for (final group in held) group.id},
          {for (final request in waiting) if (request.state == JoinWait.waiting) request.request},
        ));
      }
      await sharing.enableGroupsForJoin();
      try {
        await layout.persistOptionalOn(OptionalModule.groups, true);
      } catch (_) {
        await sharing.setGroupsEnabled(false);
        throw const CacheSearchException('sync', 'The Groups setting could not be saved. Try again.');
      }
    });
  }

  /// A provisional switch is durable so an app restart can still resolve the request. Compare current engine state rather than
  /// the card's lifetime. Existing memberships alone do not turn an unsuccessful invite into a permanent enable.
  Future<void> _settleInviteActivation({bool joined = false}) async {
    final layout = _inviteLayout;
    final activation = layout?.inviteGroupsActivation;
    if (layout == null || activation == null || !layout.ready || _disposed ||
        _joiningByCode || _settlingInviteActivation || _moduleChanging || !sharing.running) {
      return;
    }
    _settlingInviteActivation = true;
    try {
      final waiting = joined ? const <PendingJoin>[] : await sharing.groupJoining();
      final held = joined ? const <Group>[] : await sharing.groups();
      if (!identical(layout.inviteGroupsActivation, activation) || _joiningByCode || _moduleChanging || _disposed) return;
      final gained = joined || held.any((group) => !activation.groupsBefore.contains(group.id));
      if (!gained && waiting.any((r) => r.state == JoinWait.waiting && !activation.requestsBefore.contains(r.request))) return;

      beginModuleChange();
      try {
        if (!gained && sharing.groupsOff != true) await sharing.setGroupsEnabled(false);
        final keepOn = gained && layout.optionalOn(OptionalModule.groups);
        await layout.persistOptionalOn(OptionalModule.groups, keepOn, finishInviteActivation: true);
        offError = null;
      } finally {
        _moduleChanging = false;
      }
    } catch (e) {
      // The marker survives an unavailable engine or disk. Recheck it on the next Groups refresh.
      offError = e is CacheSearchException ? e.message : 'The Groups setting could not be saved';
    } finally {
      _settlingInviteActivation = false;
    }
  }

  Future<GroupJoin> joinWithName(String code, String name, {
    String? anchor,
    Future<void> Function()? beforeJoin,
    VoidCallback? onNameSaveFailed,
  }) => _whileJoining<GroupJoin>(() async {
    await beforeJoin?.call();
    final n = name.trim();
    final newName = n.isEmpty || n == myName ? null : n;
    final result = await join(code, anchor: anchor, name: newName);
    if (newName != null && (result.pending || result.group != null)) {
      try {
        await setMyName(newName);
      } catch (_) {
        onNameSaveFailed?.call();
      }
    }
    final layout = _inviteLayout;
    final activation = layout?.inviteGroupsActivation;
    // A retry can return a request that was already waiting when the switch was turned on.
    if (layout != null && activation != null && activation.requestsBefore.contains(result.request)) {
      await layout.persistInviteGroupsActivation(InviteGroupsActivation(
        activation.groupsBefore, {...activation.requestsBefore}..remove(result.request),
      ));
    }
    return result;
  });

  Future<void> joinNearbyFromInvite(Future<void> Function() openNearby) =>
      _whileJoining<void>(openNearby);

  Future<T> _whileJoining<T>(Future<T> Function() join) async {
    if (_joiningByCode || _settlingInviteActivation) throw const CacheSearchException('sync', 'Another join is already in progress.');
    _joiningByCode = true;
    GroupJoin? result;
    try {
      final value = await join();
      if (value is GroupJoin) result = value;
      return value;
    } finally {
      _joiningByCode = false;
      await _settleInviteActivation(joined: result?.group != null);
    }
  }

  /// Closes the card of a request that was refused or ran out, or cancels one that still waits (the engine withdraws it at the group in
  /// the background). The card goes at once; asked twice, the second does nothing.
  Future<void> dismissJoining(String request) async {
    if (!_cancelled.add(request)) return;
    joining = [for (final p in joining) if (p.request != request) p];
    notifyListeners();
    try {
      await _then(sharing.dismissJoin(request));
      await _settleInviteActivation();
    } catch (_) {
      _cancelled.remove(request);
      await refresh();
      rethrow;
    }
  }

  /// How the request this device made stands.
  Future<JoinStatus> joinStatus(String request) async {
    final status = await sharing.groupJoinStatus(request);
    if (status.state != JoinWait.waiting) {
      await _settleInviteActivation(joined: status.state == JoinWait.joined && status.group != null);
    }
    return status;
  }

  /// This device's answer to a join request; the first answer anyone gives counts.
  /// A request this device answered already, waiting for the member that holds it, is not answered again (its card has no buttons,
  /// and an old notification's buttons do nothing).
  Future<void> answerRequest(String request, {required bool approve}) async {
    final r = requests.where((x) => x.id == request).firstOrNull;
    if (r != null && r.answered != null && !r.hostIsMe) return;
    // The first tap counts: a second answer (a double tap, the other button, a notification's) goes nowhere, even before a refresh shows
    // the first.
    if (!_answeredHere.add(request)) return;
    notifyListeners();
    try {
      await _then(sharing.answerJoinRequest(request, approve: approve));
    } catch (_) {
      // not sent: it can be answered again
      _answeredHere.remove(request);
      notifyListeners();
      rethrow;
    }
  }

  /// Requests answered from this device in this run (the answer sent, or on its way): never answered again from here.
  final Set<String> _answeredHere = {};
  bool answeredHere(String request) => _answeredHere.contains(request);

  /// The requests still waiting for an answer, for [group] when given.
  List<JoinRequest> openRequests({String? group}) => [for (final r in requests) if (r.state == JoinRequestState.pending && (group == null || r.group == group)) r];

  /// A group's activity, newest first.
  Future<List<ActivityEntry>> activity(String group) => sharing.groupActivity(group: group);

  /// True: the engine kept the group ([admission] was no longer its latest one: another way in let this device in meanwhile).
  Future<bool> leave(String group, {int? admission}) async {
    _held(group);
    leftGroups.add(group);
    if (admission == null) {
      _hideDecided({group});
      return _then(sharing.leaveGroup(group));
    }
    var kept = false;
    try {
      kept = await sharing.leaveGroup(group, admission: admission);
      if (kept) {
        leftGroups.remove(group);
      } else {
        _hideDecided({group});
      }
    } finally {
      await refresh();
    }
    return kept;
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

  Future<void> setOn(String group, {required bool on}) {
    if (!on) _held(group);
    return _then(sharing.setGroupLocation(group, on: on, clearPause: on));
  }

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

  /// How long turning Groups off waits for a sharing engine that is starting.
  static const Duration kEngineWait = Duration(seconds: 15);

  /// Why Groups could not be turned off: the engine that keeps the choice is not running.
  static const String kOffNeedsSharing = 'the sharing engine is not running, so it cannot keep the choice yet. Turn on Sharing and sync, then try again';

  Future<void> _untilRunning(Duration limit, {bool waitForStartup = false}) async {
    bool ready() => sharing.running && (!waitForStartup || !sharing.starting);
    if (ready()) return;
    final done = Completer<void>();
    void look() {
      if (ready() && !done.isCompleted) done.complete();
    }
    sharing.addListener(look);
    try {
      await done.future.timeout(limit, onTimeout: () {});
    } finally {
      sharing.removeListener(look);
    }
  }

  /// Turns Groups off in the engine for the module switch (the switch moves only when this went through). A sharing engine that is
  /// starting is waited for (up to [kEngineWait]); one that is not running refuses, so the switch never shows Off before the engine
  /// has it.
  Future<void> moduleOff() async {
    beginModuleChange();
    try {
      _wantOn = false;
      // The switch shows Off only once the engine has it: a sharing engine still starting is waited for; one that is not running
      // cannot be told, so the switch stays on and says why.
      if (!sharing.running && sharing.enabled) await _untilRunning(kEngineWait);
      if (!sharing.running) throw const CacheSearchException('not_running', kOffNeedsSharing);
      await setEnabled(false);
      offError = null;
    } catch (_) {
      _moduleChanging = false;
      rethrow;
    }
    endModuleChange();
  }

  Future<void> setUpModule({Future<void> Function()? enableForJoin}) async {
    if (enableForJoin == null) {
      if (!sharing.enabled) await sharing.setUp();
      await moduleOn();
      return;
    }
    if (_moduleChanging) throw const CacheSearchException('sync', 'Groups settings are changing. Try again.');
    beginModuleChange();
    try {
      await _reconciling?.future;
      _wantOn = false;
      if (!sharing.running && !sharing.starting) await sharing.setUp().timeout(kEngineWait);
      if (sharing.starting) await _untilRunning(kEngineWait, waitForStartup: true);
      if (!sharing.running || sharing.starting || sharing.error != null) {
        throw const CacheSearchException('sync', 'Sharing and sync could not start. Try again.');
      }
      await enableForJoin();
      offError = null;
    } finally {
      _moduleChanging = false;
    }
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
  Completer<void>? _reconciling;

  Future<void> reconcileModule({required bool moduleOn, required void Function(bool on) setModuleOn}) async {
    if (_disposed || !sharing.running || _moduleChanging || _reconciling != null) return;
    final done = _reconciling = Completer<void>();
    try {
      await _reconcileModule(moduleOn, setModuleOn);
    } finally {
      _reconciling = null;
      done.complete();
    }
  }

  Future<void> _reconcileModule(bool moduleOn, void Function(bool on) setModuleOn) async {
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
  Future<void> pause(String group, DateTime until) {
    _held(group);
    return _then(sharing.setGroupLocation(group, pausedUntil: until));
  }

  /// "Stop": off until it is turned on again.
  Future<void> stop(String group) {
    _held(group);
    return _then(sharing.setGroupLocation(group, on: false, clearPause: true));
  }

  /// Pauses every group until [until]; null ends it. Only "Resume all groups" ends it from this app ([resumeAll]).
  Future<void> pauseAll(DateTime? until) async {
    if (until != null) _heldAll = ++_heldSeq;
    await _then(sharing.pauseAllGroups(until));
    _allPaused = until != null;
    _allPausedUntil = until;
    notifyListeners();
  }

  /// A pause over every group (`group_pause_all`, set from Cache Server's page or by [pauseAll]) is known to hold, until
  /// [_allPausedUntil] (null: its end is not known). The engine lists only each group's state, so it is known when this app set it, or
  /// once a group's own pause was ended and the group stayed paused.
  bool _allPaused = false;
  DateTime? _allPausedUntil;

  /// The end of the pause over every group, when one is known to hold now.
  ({DateTime? until})? get allPaused {
    final u = _allPausedUntil;
    if (!_allPaused || (u != null && !u.isAfter(now)) || !groups.any((g) => g.sharing.isPaused)) return null;
    return (until: u);
  }

  /// [group] is held by the pause over every group: ending its own pause would not make it share again, so its page says so and offers
  /// "Resume all groups" instead of "Share again now".
  bool heldByAll(String group) {
    final s = byId(group)?.sharing;
    final all = allPaused;
    if (s == null || !s.isPaused || all == null) return false;
    final mine = s.pausedUntil, end = all.until;
    return mine == null || end == null || !mine.isAfter(end);
  }

  /// "Share again now" on one group: ends that group's own pause, and nothing else. A pause over every group is never lifted here
  /// (that would share with every group it holds): when the group stays paused, that pause is what holds it, and from then on its page
  /// says so ([heldByAll]). Answers whether the group shares now.
  Future<bool> resume(String group) async {
    // The engine's own answer is read (not the list, which a refresh already under way may not have updated yet).
    final s = await _then(sharing.setGroupLocation(group, on: true, clearPause: true));
    if (!s.isPaused) return true;
    _allPaused = true;
    _allPausedUntil = s.pausedUntil;
    notifyListeners();
    return false;
  }

  /// "Resume all groups", the one action that ends the pause over every group: that pause, then each paused group's own. A group is
  /// resumed only while it is still paused when its turn comes: one stopped, turned off, paused again or left meanwhile (here or from
  /// another device) is left as it is, and so is every group once a new pause over all of them was set.
  Future<void> resumeAll() async {
    final began = _heldSeq;
    await pauseAll(null);
    for (final g in await sharing.groups()) {
      if (!g.sharing.isPaused) continue;
      // The engine's list is read again just before each write (not a list read when Resume all was tapped).
      final now = (await sharing.groups()).where((x) => x.id == g.id).firstOrNull;
      if (now == null || !now.sharing.isPaused) continue;
      // No await between this check and the write: a Stop tapped here before it is seen.
      if (_heldAll > began) return;
      if ((_heldAt[g.id] ?? 0) > began) continue;
      await _then(sharing.setGroupLocation(g.id, on: true, clearPause: true, onlyIfPaused: true));
    }
  }

  /// The order of the changes made here that stop or hold sharing (Stop, Pause, Leave, a pause over all): [resumeAll] never undoes
  /// one made after it began.
  int _heldSeq = 0;
  int _heldAll = 0;
  final Map<String, int> _heldAt = {};
  void _held(String group) => _heldAt[group] = ++_heldSeq;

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
