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
/// while sharing runs with a linked device) and not when the system has stopped the app.
///
/// One notification for each request and each entry, never repeated. A request's notification goes when the request is answered or has
/// run out, or when the person comes back to Cache (its card is on the group page). What this device did itself is not announced.
class GroupChangeNotices {
  GroupChangeNotices({required this.groups, required this.sink, bool Function()? inBackground}) : _inBackground = inBackground ?? _systemBackground {
    _mark = groups.now;
    groups.addListener(check);
  }

  final GroupsController groups;
  final GroupChangeSink sink;
  final bool Function() _inBackground;

  /// Entries older than this were there before this started, or were told about already.
  late DateTime _mark;
  final Set<String> _upRequests = {}, _toldRequests = {};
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
    final open = {for (final r in groups.openRequests()) r.id: r};
    for (final id in _upRequests.toList()) {
      if (!open.containsKey(id)) {
        _upRequests.remove(id);
        unawaited(sink.cancel(requestId(id)));
      }
    }
    _toldRequests.removeWhere((id) => !open.containsKey(id) && !groups.requests.any((r) => r.id == id));
    if (!_inBackground()) return;
    for (final r in open.values) {
      if (r.answered != null || !r.canAnswer || !_toldRequests.add(r.id)) continue;
      _upRequests.add(r.id);
      unawaited(sink.show(id: requestId(r.id), title: requestQuestion(r), body: groups.othersCanAnswer(r) ? 'Anyone else in the group can answer.' : '', request: r.id));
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
        final fresh = [for (final e in rows.reversed) if (e.n > 0 && !_seen(e)) e];
        for (final e in fresh) {
          _mark = e.at.isAfter(_mark) ? e.at : _mark;
        }
        if (_inBackground()) {
          for (final e in fresh) {
            if (e.kind.endsWith('_requested')) continue; // told by the request's own notification, with its buttons
            final t = groupChangeText(e);
            if (t != null) unawaited(sink.show(id: 'change-${e.group}-${e.n}', title: t.title, body: t.body));
          }
        }
      } while (_again && !_disposed);
    } finally {
      _busy = false;
    }
  }

  final Set<String> _done = {};

  bool _seen(ActivityEntry e) => !_done.add('${e.group}/${e.n}');

  /// Cache left the front (the screen locked, another app, the home screen): what came while it was in front and was not answered goes
  /// to the notifications now. Nothing else would look: the controller only tells when the engine's answer changes.
  void onBack() => check();

  /// Cache came to the front: the request cards are on screen, so the request notifications go.
  void onFront() {
    for (final id in _upRequests.toList()) {
      unawaited(sink.cancel(requestId(id)));
    }
    _upRequests.clear();
    _mark = groups.now;
  }

  void dispose() {
    _disposed = true;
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
