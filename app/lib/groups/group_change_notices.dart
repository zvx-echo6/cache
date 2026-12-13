import 'dart:async';

import 'package:flutter/widgets.dart';

import '../nav/notification_access.dart';
import '../sharing/groups_models.dart';
import 'groups_controller.dart';
import 'groups_text.dart';

/// Where a group change's notification goes (the phone's notifications; a fake in tests).
abstract class GroupChangeSink {
  /// Shows the notification [id]. [request] is the join request it asks about (it then carries Approve and Reject); null for the
  /// others. Returns false when it could not be shown.
  Future<bool> show({required String id, required String title, required String body, String? request});

  /// Takes the notification [id] away (nothing happens when there is none).
  Future<void> cancel(String id);
}

/// Tells the person what happened in their groups while Cache is in the background (Android): someone asks to join (with Approve and
/// Reject), someone joined, left, was removed, or the group was renamed. It reads what [GroupsController] and the engine's activity log
/// already hold; nothing new listens or polls, so it works wherever the app's process is alive (the connection service keeps it so
/// while this device is in a group or linked to another) and not when the system has stopped the app.
///
/// One notification for each request and each entry, never repeated; one counts as told only once the phone showed it (a failed one is
/// tried again at the next look). A request's notification stays until the request is answered or has run out, so an unanswered one is
/// still there after Cache was opened and closed again. This device's own joins are told when they are answered (let in, said no to, or
/// run out). What this device did itself is not announced.
class GroupChangeNotices {
  GroupChangeNotices({required this.groups, required this.sink, bool Function()? inBackground, bool Function()? muted})
      : _muted = muted ?? (() => false),
        _inBackground = (() => !(muted?.call() ?? false) && (inBackground ?? _systemBackground)()) {
    _mark = groups.now;
    groups.addListener(check);
    _joinedSub = groups.joinedGroups.listen((g) {
      _inGroups[g.id] = g.name;
      check();
    });
  }

  late final StreamSubscription<Group> _joinedSub;

  /// Groups this device just got into, not told yet (told in the background; a failed show is tried again at the next look).
  final Map<String, String> _inGroups = {};

  final GroupsController groups;
  final GroupChangeSink sink;
  final bool Function() _muted;
  final bool Function() _inBackground;

  /// Entries older than this were there before this started, or were told about already.
  late DateTime _mark;
  final Set<String> _upRequests = {}, _toldRequests = {}, _showing = {};

  /// How each of this device's own join requests stood when last looked at (told when it changes from waiting).
  final Map<String, JoinWait> _joins = {};
  bool _busy = false, _again = false, _disposed = false;

  static bool _systemBackground() {
    final s = WidgetsBinding.instance.lifecycleState;
    return s != null && s != AppLifecycleState.resumed;
  }

  /// The id of the notification for a join request.
  static String requestId(String request) => 'request-$request';

  /// Looks at what the controller holds and at the engine's log now.
  void check() {
    if (_disposed) return;
    _requests();
    if (_busy) {
      _again = true;
      return;
    }
    unawaited(_entries());
  }

  void _requests() {
    // Groups off: a request notification already up goes too (it could not be answered from here until Groups is back on).
    // An answered one too: its card has no buttons any more, so its notification (with Approve and Reject) goes.
    final open = _muted() ? const <String, JoinRequest>{} : {for (final r in groups.openRequests()) if (r.answered == null) r.id: r};
    for (final id in _upRequests.toList()) {
      if (!open.containsKey(id)) {
        _upRequests.remove(id);
        unawaited(sink.cancel(requestId(id)));
      }
    }
    _toldRequests.removeWhere((id) => !open.containsKey(id) && !groups.requests.any((r) => r.id == id));
    _ownJoins();
    _newGroups();
    if (!_inBackground()) return;
    for (final r in open.values) {
      if (r.answered != null || !r.canAnswer || _toldRequests.contains(r.id) || !_showing.add(r.id)) continue;
      final body = [if (isDefaultName(r.name) && (r.kind == 'join' || r.kind == 'add')) kUnnamedRequestNote, if (groups.othersCanAnswer(r)) 'Anyone else in the group can answer.'].join(' ');
      unawaited(_show(requestId(r.id), requestQuestion(r), body, request: r.id).then((ok) {
        _showing.remove(r.id);
        if (!ok || _disposed) return;
        _toldRequests.add(r.id);
        // Answered while it was being shown: it goes at once.
        if (groups.openRequests().any((x) => x.id == r.id && x.answered == null)) {
          _upRequests.add(r.id);
        } else {
          unawaited(sink.cancel(requestId(r.id)));
        }
      }));
    }
  }

  void _newGroups() {
    if (_inGroups.isEmpty) return;
    if (!_inBackground()) {
      _inGroups.clear(); // in front: the Groups screen says so, and offers notifications
      return;
    }
    for (final e in _inGroups.entries.toList()) {
      if (!_showing.add('joined:${e.key}')) continue;
      final t = ownJoinText(PendingJoin(request: '', groupName: e.value, state: JoinWait.joined, group: e.key));
      unawaited(_show('joined-${e.key}', t.title, t.body).then((ok) {
        _showing.remove('joined:${e.key}');
        if (ok) _inGroups.remove(e.key);
      }));
    }
  }

  /// This device's own requests to join: when one is answered or runs out, the person is told (in the background; in front its card
  /// on the Groups screen says so).
  void _ownJoins() {
    for (final p in groups.joining) {
      final was = _joins[p.request];
      _joins[p.request] = p.state;
      if (was == null && p.state != JoinWait.waiting) continue; // already answered when first seen: its card says so
      // Let in: told when its group appears (GroupsController.joinedGroups), as the engine drops the request then.
      if (was == p.state || p.state == JoinWait.waiting || p.state == JoinWait.joined || p.state == JoinWait.cancelling || !_inBackground()) continue;
      final t = ownJoinText(p);
      unawaited(_show('join-${p.request}', t.title, t.body).then((ok) {
        if (!ok) _joins[p.request] = JoinWait.waiting; // told at the next look
      }));
    }
  }

  Future<bool> _show(String id, String title, String body, {String? request}) async {
    try {
      return await sink.show(id: id, title: title, body: body, request: request);
    } catch (_) {
      return false;
    }
  }

  Future<void> _entries() async {
    _busy = true;
    try {
      do {
        _again = false;
        List<ActivityEntry> rows;
        try {
          rows = await groups.sharing.groupActivity(since: _mark);
        } catch (_) {
          return;
        }
        if (_disposed) return;
        final fresh = [for (final e in rows.reversed) if (e.n > 0 && !_done.contains(_key(e))) e];
        if (_inBackground()) {
          for (final e in fresh) {
            final t = e.kind.endsWith('_requested') ? null : groupChangeText(e); // a request is told by its own notification, with its buttons
            if (t == null) {
              _done.add(_key(e));
              continue;
            }
            // Counted as told only once it showed: a failed one is tried again at the next look.
            if (await _show('change-${e.group}-${e.n}', t.title, t.body)) _done.add(_key(e));
            if (_disposed) return;
          }
        } else {
          _done.addAll(fresh.map(_key));
        }
        // The log is read from the oldest entry not yet told (or now, when everything was).
        final waiting = [for (final e in fresh) if (!_done.contains(_key(e))) e.at];
        if (waiting.isEmpty) {
          for (final e in fresh) {
            _mark = e.at.isAfter(_mark) ? e.at : _mark;
          }
        }
      } while (_again && !_disposed);
    } finally {
      _busy = false;
    }
  }

  final Set<String> _done = {};

  static String _key(ActivityEntry e) => '${e.group}/${e.n}';

  /// Cache left the front (the screen locked, another app, the home screen): what came while it was in front and was not answered goes
  /// to the notifications now. Nothing else would look: the controller only tells when the engine's answer changes.
  void onBack() => check();

  /// Cache came to the front. A request's notification stays until the request is answered or runs out (the person may not open the
  /// group page now); what is logged from here on is on screen.
  void onFront() {
    _mark = groups.now;
  }

  void dispose() {
    _disposed = true;
    unawaited(_joinedSub.cancel());
    groups.removeListener(check);
  }
}

/// Asks for notification permission the first time this device shares its location with a group (never at app start), so the group
/// changes can be told about on the iPhone. The system shows its prompt only when it has not been answered; asking again is harmless,
/// but this asks once for each run.
class GroupNotificationAsk {
  GroupNotificationAsk({required this.groups, required this.access}) {
    groups.addListener(check);
  }

  final GroupsController groups;
  final NotificationAccess access;
  bool _asked = false;

  void check() {
    if (!groups.anySharing) return;
    unawaited(ask());
  }

  /// Asks once for each run, whichever way sharing was turned on (the sheet's Exact or Approximate, the group page's switch); the phone
  /// shows its own prompt only if the person has not answered it before.
  Future<void> ask() async {
    if (_asked) return;
    _asked = true;
    try {
      await access.request();
    } catch (_) {}
  }

  void dispose() => groups.removeListener(check);
}
