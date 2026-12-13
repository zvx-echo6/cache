import 'dart:async';

import 'package:flutter/material.dart';

import '../screens/settings/widgets.dart';
import '../sharing/sharing_state.dart';
import 'group_place_events.dart';
import 'groups_controller.dart';

/// Where a group location notification goes (the phone's notifications; a fake in tests).
abstract class GroupPlaceSink {
  /// Shows the notification for event [id]. Returns false when it could not be shown.
  Future<bool> show({required String id, required String title, required String body});
}

/// The notification for [e] in the group called [groupName]: the group is the title, the event's words the body.
({String title, String body}) groupPlaceNoticeText(GroupPlaceEvent e, String groupName, {String Function(DateTime)? clock}) =>
    (title: groupName.isEmpty ? 'Group' : groupName, body: placeEventText(e, clock: clock));

/// Tells the person about a member arriving in a town or landing, while Cache is running (the connection service keeps it so while
/// location is shared). Every member is told by default; each phone has a per-group switch, "Arrival notifications"
/// ([ArrivalNoticesRow]). Stops never notify. It uses the engine's events as [GroupsController] hears of them (the engine counts a
/// change of its groups whenever an event comes), so there is no new listening or polling, and the app's existing notifications
/// (no new permission).
///
/// One notification for each event, never repeated. Events made by this device are not told to it. What was there when the app started
/// is not told at all (only what comes later).
class GroupPlaceNotices {
  GroupPlaceNotices({required this.groups, required this.sink, this.clock, this.muted}) {
    groups.addListener(check);
  }

  /// True while nothing is to be told (the Groups module is off); null: never.
  final bool Function()? muted;

  final GroupsController groups;
  final GroupPlaceSink sink;
  /// Writes a time of day in the notification (the phone's own by default).
  final String Function(DateTime)? clock;

  int? _since;
  bool _busy = false, _again = false, _disposed = false;
  final Set<String> _told = {};

  SharingState get _sharing => groups.sharing;

  /// Looks at what the engine has now: tells about each new arrival or landing in a group whose switch is on.
  Future<void> check() async {
    if (_disposed || !_sharing.running) return;
    if (_busy) {
      _again = true;
      return;
    }
    _busy = true;
    try {
      do {
        _again = false;
        try {
          final since = _since;
          final feed = await _sharing.groupPlaceEvents(since: since, baseline: since == null);
          if (_disposed) return;
          _since = feed.seq;
          if (since == null) continue;
          for (final e in feed.events) {
            if (e.mine || !e.kind.notifies || !feed.noticesOn(e.group)) continue;
            // a notification is kept only for what came while this phone was looking; an event heard again is not told again
            if (!_told.add(e.id)) continue;
            if (_told.length > 500) _told.clear();
            final t = groupPlaceNoticeText(e, groups.byId(e.group)?.name ?? '', clock: clock);
            if (!(muted?.call() ?? false)) unawaited(sink.show(id: e.id, title: t.title, body: t.body));
          }
        } catch (_) {
          // the engine could not answer now; the next change of the groups asks again
        }
      } while (_again && !_disposed);
    } finally {
      _busy = false;
    }
  }

  void dispose() {
    _disposed = true;
    groups.removeListener(check);
  }
}

/// "Arrival notifications": this phone's switch for being told when a member arrives in a town or lands (on by default). It sits in the
/// group's settings.
class ArrivalNoticesRow extends StatefulWidget {
  const ArrivalNoticesRow({super.key, required this.sharing, required this.group});

  final SharingState sharing;
  final String group;

  @override
  State<ArrivalNoticesRow> createState() => _ArrivalNoticesRowState();
}

class _ArrivalNoticesRowState extends State<ArrivalNoticesRow> {
  bool _on = true, _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final on = await widget.sharing.groupArrivalNotices(widget.group);
      if (mounted) setState(() => _on = on);
    } catch (_) {}
  }

  Future<void> _set(bool on) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _on = on;
    });
    try {
      final now = await widget.sharing.groupArrivalNotices(widget.group, on: on);
      if (mounted) setState(() => _on = now);
    } catch (_) {
      if (mounted) setState(() => _on = !on);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => SettingsGroup(
    rows: [
      SwitchRow(
        key: const ValueKey('arrival-notices'),
        icon: Icons.notifications_outlined,
        title: 'Arrival notifications',
        status: const [Part('Tell me when someone arrives or lands')],
        value: _on,
        onChanged: _busy ? null : _set,
      ),
    ],
  );
}
