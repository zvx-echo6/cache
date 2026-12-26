import 'dart:async';

import 'package:flutter/widgets.dart';

import '../sharing/groups_models.dart';
import 'groups_controller.dart';

/// Where a group invite's notification goes (the phone's notifications; a fake in tests).
abstract class GroupInviteSink {
  /// Shows the notification for invite [id]. [expires] ends it by itself. Returns false when it could not be shown.
  Future<bool> show({required String id, required String title, required String body, DateTime? expires});

  /// Takes the notification for invite [id] away (nothing happens when there is none).
  Future<void> cancel(String id);
}

/// The notification title and body for [invite], in the words the invite prompt uses for the names.
({String title, String body}) groupInviteNoticeText(GroupInvite invite) {
  final from = invite.from.isEmpty ? 'A device' : invite.from;
  return (title: '$from invited you to a group', body: invite.name.isEmpty ? 'Open Cache to join.' : '${invite.name}. Open Cache to join.');
}

/// Tells the person about a Nearby group invite while Cache is in the background (Android). The invite is the one
/// [GroupsController] already holds, so no new listening or polling exists: this runs wherever the app's process is alive (the
/// connection service keeps it so while sharing runs with a linked device).
///
/// One notification for each invite, never repeated while the invite stays; taken away when the invite is answered, has expired,
/// or the person comes back to Cache (the prompt is then up). Not shown while Cache is in front: the prompt is.
class GroupInviteNotices {
  GroupInviteNotices({required this.groups, required this.sink, bool Function()? inBackground, bool Function()? muted})
      : _inBackground = (() => !(muted?.call() ?? false) && (inBackground ?? _systemBackground)()) {
    groups.addListener(check);
  }

  final GroupsController groups;
  final GroupInviteSink sink;
  final bool Function() _inBackground;

  /// The invites told about and still up in the notifications, by id, with when each ends.
  final Map<String, DateTime?> _up = {};

  /// Every invite already told about (never again).
  final Set<String> _told = {};
  Timer? _timer;
  bool _disposed = false;

  static bool _systemBackground() {
    final s = WidgetsBinding.instance.lifecycleState;
    return s != null && s != AppLifecycleState.resumed;
  }

  bool _live(GroupInvite i, DateTime now) => i.expires == null || i.expires!.isAfter(now);

  /// Looks at the invites now: tells about a new one (in the background), takes away those answered or expired.
  void check() {
    if (_disposed) return;
    final now = groups.now;
    final live = {for (final i in groups.invites) if (_live(i, now)) i.id: i};
    for (final id in _up.keys.toList()) {
      if (!live.containsKey(id)) _drop(id);
    }
    // an expired or answered invite is forgotten, so the set cannot grow without end
    _told.removeWhere((id) => !live.containsKey(id));
    if (_inBackground()) {
      for (final i in live.values) {
        if (_told.add(i.id)) {
          _up[i.id] = i.expires;
          final t = groupInviteNoticeText(i);
          unawaited(sink.show(id: i.id, title: t.title, body: t.body, expires: i.expires));
        }
      }
    }
    _plan(now);
  }

  /// Cache came to the front: its prompt shows the invite, so the notifications go. They are not shown again for the same invite.
  void onFront() {
    for (final id in _up.keys.toList()) {
      _drop(id);
    }
    _plan(groups.now);
  }

  void _drop(String id) {
    _up.remove(id);
    unawaited(sink.cancel(id));
  }

  /// A look at the invites at the soonest end among the notifications, so an invite that runs out is taken away on time.
  void _plan(DateTime now) {
    _timer?.cancel();
    _timer = null;
    DateTime? soonest;
    for (final e in _up.values) {
      if (e != null && (soonest == null || e.isBefore(soonest))) soonest = e;
    }
    if (soonest == null) return;
    final wait = soonest.difference(now);
    _timer = Timer(wait.isNegative ? Duration.zero : wait + const Duration(milliseconds: 50), check);
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    groups.removeListener(check);
  }
}
