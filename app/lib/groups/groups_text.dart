/// The words and colours the Groups screens use: one location-centred vocabulary for what a member's place is doing, a stable colour
/// and initial for each member, and times as people say them. Pure functions (no widgets), so the group page, the map and the member
/// sheet say the same thing.
library;

import 'dart:ui' show Color;

import '../sharing/groups_models.dart';
import 'group_place_events.dart' show placeEventOf, placeEventText;

/// "now", "2 min ago", "3 h ago", "yesterday", "4 d ago".
String agoText(DateTime? at, DateTime now) {
  if (at == null) return 'a while ago';
  final d = now.difference(at);
  if (d.inSeconds < 60) return 'now';
  if (d.inMinutes < 60) return '${d.inMinutes} min ago';
  if (d.inHours < 24) return '${d.inHours} h ago';
  if (d.inDays == 1) return 'yesterday';
  return '${d.inDays} d ago';
}

/// The age on a map label, short: "now", "2 min", "2 h".
String shortAge(DateTime? at, DateTime now) {
  if (at == null) return '';
  final d = now.difference(at);
  if (d.inSeconds < 60) return 'now';
  if (d.inMinutes < 60) return '${d.inMinutes} min';
  if (d.inHours < 24) return '${d.inHours} h';
  return '${d.inDays} d';
}

/// "3:15 PM" in the phone's local time.
String clockText(DateTime t) {
  final l = t.toLocal();
  final h = l.hour % 12 == 0 ? 12 : l.hour % 12;
  return '$h:${l.minute.toString().padLeft(2, '0')} ${l.hour < 12 ? 'AM' : 'PM'}';
}

/// A time with its day when it is not today: "3:15 PM", "tomorrow 8:00 AM".
String untilText(DateTime t, DateTime now) {
  final l = t.toLocal(), n = now.toLocal();
  final days = DateTime(l.year, l.month, l.day).difference(DateTime(n.year, n.month, n.day)).inDays;
  if (days <= 0) return clockText(t);
  if (days == 1) return 'tomorrow ${clockText(t)}';
  const wd = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  return '${wd[l.weekday - 1]} ${clockText(t)}';
}

/// How this device's own sharing with one group reads: "Sharing your location", "Paused until 3:15 PM", "Your location is off".
String yourSharingText(GroupSharing s, DateTime now) {
  switch (s.state) {
    case GroupShareState.sharing:
      return s.precision == GroupPrecision.approx ? 'Sharing your approximate location' : 'Sharing your location';
    case GroupShareState.paused:
      return s.pausedUntil == null ? 'Sharing is paused' : 'Paused until ${untilText(s.pausedUntil!, now)}';
    case GroupShareState.off:
      return 'Your location is off';
  }
}

/// "7 devices" / "1 device".
String devicesText(int n) => n == 1 ? '1 device' : '$n devices';

/// What a member's row says about their place. [thisDevice] speaks of "your".
String memberStatusText(GroupPosition? p, DateTime now) {
  if (p == null) return 'Waiting for location';
  switch (p.state) {
    case GroupPositionState.live:
      final what = p.precision == GroupPrecision.approx ? 'Sharing approximate location' : 'Sharing location';
      return '$what · ${agoText(p.at, now)}';
    case GroupPositionState.lastKnown:
      return p.at == null ? 'Not heard from for a while' : 'Not heard from since ${clockText(p.at!)}';
    case GroupPositionState.paused:
      return p.until == null ? 'Paused' : 'Paused until ${untilText(p.until!, now)}';
    case GroupPositionState.off:
      return 'Not sharing location';
  }
}

/// A member's name, or what to call one this device does not know yet.
String memberName(String? name) => (name == null || name.trim().isEmpty) ? 'A device' : name.trim();

/// The capital letter that stands for a member: the first letter or digit of the name.
String memberInitial(String? name) {
  final n = memberName(name);
  for (final r in n.runes) {
    final c = String.fromCharCode(r);
    if (RegExp(r'[A-Za-z0-9]').hasMatch(c)) return c.toUpperCase();
  }
  return n.isEmpty ? '?' : String.fromCharCode(n.runes.first).toUpperCase();
}

/// Colours that read on a dark and a light map, apart from the blue of this phone's own position.
const List<Color> kMemberColors = [
  Color(0xFF26A69A), // teal
  Color(0xFFEF6C00), // orange
  Color(0xFFAB47BC), // purple
  Color(0xFFEC407A), // pink
  Color(0xFF7CB342), // green
  Color(0xFFFBC02D), // amber
  Color(0xFF5C6BC0), // indigo
  Color(0xFFD84315), // brick
  Color(0xFF00ACC1), // cyan
  Color(0xFF8D6E63), // brown
];

/// The colour of a device: the same one every time, on every screen (it comes from the device's key, not from its place in a list).
Color memberColor(String dev) {
  var h = 0x811C9DC5;
  for (final u in dev.codeUnits) {
    h = ((h ^ u) * 0x01000193) & 0xFFFFFFFF;
  }
  return kMemberColors[h % kMemberColors.length];
}

/// "#26A69A" for a map style.
String cssColor(Color c) {
  String two(double v) => (v * 255).round().toRadixString(16).padLeft(2, '0');
  return '#${two(c.r)}${two(c.g)}${two(c.b)}'.toUpperCase();
}

/// "Let Bob's Pixel join Family?", the question every member is asked.
String joinQuestion(String name, String group) => 'Let ${name.isEmpty ? 'a device' : name} join $group?';

/// What a member sees once the request is answered: "Mom let Bob's Pixel in", "You said no to Bob's Pixel".
String joinAnswered(JoinRequest r) {
  final by = r.byMe ? 'You' : (r.byName == null || r.byName!.isEmpty ? 'Someone' : r.byName!);
  final who = r.name.isEmpty ? 'a device' : r.name;
  return r.state == JoinRequestState.approved ? '$by let $who in' : '$by said no to $who';
}

String _who(ActivityEntry e, {String key = 'by_name'}) {
  if (e.byThisDevice) return 'You';
  return e.text(key) ?? 'Someone';
}

String _dev(ActivityEntry e) => e.text('name') ?? 'a device';

/// One line of the activity list, from the entry's kind and what it carries. A kind this version does not know reads as a plain line,
/// so a log made by a newer Cache still lists.
String activityText(ActivityEntry e) {
  // What happened to this device itself (the group it made, its own join): the entries the engine writes with `you`.
  if (e.data['you'] == true) {
    switch (e.kind) {
      case 'created':
        return 'You created the group';
      case 'join_requested':
        return 'You asked to join';
      case 'join_approved':
        return e.text('by_name') == null ? 'Someone let you in' : '${e.text('by_name')} let you in';
      case 'joined':
        return 'You joined';
    }
  }
  switch (e.kind) {
    case 'join_requested':
      return '${_dev(e)} asked to join';
    case 'join_approved':
      return '${_who(e)} let ${_dev(e)} in';
    case 'join_rejected':
      return '${_who(e)} said no to ${_dev(e)}';
    case 'join_expired':
      return '${_dev(e)} asked to join, and nobody answered in time';
    case 'add_requested':
      return '${_who(e)} asked to add ${_dev(e)}';
    case 'add_approved':
      return '${_who(e)} let ${_dev(e)} in';
    case 'add_rejected':
      return '${_who(e)} said no to adding ${_dev(e)}';
    case 'add_expired':
      return 'Adding ${_dev(e)}: nobody answered in time';
    case 'remove_requested':
      return '${_who(e)} asked to remove ${_dev(e)}';
    case 'remove_approved':
      return '${_who(e)} approved removing ${_dev(e)}';
    case 'remove_rejected':
      return '${_who(e)} said no to removing ${_dev(e)}';
    case 'remove_expired':
      return 'Removing ${_dev(e)}: nobody answered in time';
    case 'rename_requested':
      return '${_who(e)} asked to rename the group from ${e.text('old') ?? 'its name'} to ${_dev(e)}';
    case 'rename_approved':
      return '${_who(e)} approved renaming the group to ${_dev(e)}';
    case 'rename_rejected':
      return '${_who(e)} said no to renaming the group to ${_dev(e)}';
    case 'rename_expired':
      return 'Renaming the group to ${_dev(e)}: nobody answered in time';
    case 'you_removed':
      return 'You were removed from ${e.groupName}${e.text('by_name') == null ? '' : ' by ${e.text('by_name')}'}';
    case 'joined':
      return '${_dev(e)} joined';
    case 'left':
      return '${_dev(e)} left';
    case 'removed':
      return '${_who(e)} removed ${_dev(e)}';
    case 'place':
      final p = placeEventOf(e);
      return p == null ? 'a place event' : placeEventText(p);
    case 'renamed':
      final old = e.text('old');
      return '${_who(e)} renamed the group${old == null ? '' : ' from $old'} to ${e.text('name') ?? 'a new name'}';
    default:
      return e.kind.replaceAll('_', ' ');
  }
}

/// The title and body of the notification for a join request or an activity entry; null when it makes none (this device did it, or the
/// kind is not one people are told about).
({String title, String body})? groupChangeText(ActivityEntry e) {
  if (e.byThisDevice) return null;
  final g = e.groupName;
  switch (e.kind) {
    case 'join_requested':
      return (title: joinQuestion(_dev(e), g), body: 'Anyone in the group can answer.');
    case 'add_approved' || 'add_rejected' || 'add_expired' || 'remove_approved' || 'remove_rejected' || 'remove_expired' || 'rename_approved' || 'rename_rejected' || 'rename_expired':
      return (title: g, body: activityText(e));
    case 'you_removed':
      return (title: 'You were removed from $g', body: e.text('by_name') == null ? '' : 'by ${e.text('by_name')}');
    case 'joined':
      return (title: g, body: '${_dev(e)} joined');
    case 'left':
      return (title: g, body: '${_dev(e)} left');
    case 'removed':
      return (title: g, body: '${_who(e)} removed ${_dev(e)}');
    case 'renamed':
      return (title: e.text('name') ?? g, body: '${_who(e)} renamed the group${e.text('old') == null ? '' : ' from ${e.text('old')}'}');
    default:
      return null;
  }
}

String _starter(JoinRequest r) => r.hostIsMe ? 'You' : (r.hostName == null || r.hostName!.isEmpty ? 'Someone' : r.hostName!);

String _devName(JoinRequest r) => r.name.isEmpty ? 'a device' : r.name;

/// The question a member is asked about a request: "Let Bob's Pixel join Family?", "Mom wants to remove Old phone from Family",
/// "Mom wants to rename Family to Trip". (One wording for every kind of change: see [ReqKind] in the engine.)
String requestQuestion(JoinRequest r) {
  switch (r.kind) {
    case 'remove':
      return '${_starter(r)} wants to remove ${_devName(r)} from ${r.groupName}';
    case 'rename':
      return '${_starter(r)} wants to rename ${r.old} to ${r.name}';
    case 'add':
      return '${_starter(r)} wants to add ${_devName(r)} to ${r.groupName}';
    default:
      return joinQuestion(r.name, r.groupName);
  }
}

/// What the member that started a change sees while it waits (it never answers its own change).
String requestWaiting(JoinRequest r) {
  switch (r.kind) {
    case 'remove':
      return 'You asked to remove ${_devName(r)} from ${r.groupName}. Waiting for another member to say yes.';
    case 'rename':
      return 'You asked to rename ${r.old} to ${r.name}. Waiting for another member to say yes.';
    default:
      return 'You asked to add ${_devName(r)} to ${r.groupName}. Waiting for another member to say yes.';
  }
}

/// What a request's card says once any member answered it.
String requestAnswered(JoinRequest r) {
  final by = r.byMe ? 'You' : (r.byName == null || r.byName!.isEmpty ? 'Someone' : r.byName!);
  final yes = r.state == JoinRequestState.approved;
  switch (r.kind) {
    case 'remove':
      return yes ? '$by approved removing ${_devName(r)}' : '$by said no to removing ${_devName(r)}';
    case 'rename':
      return yes ? '$by approved renaming ${r.old} to ${r.name}' : '$by said no to renaming ${r.old}';
    default:
      return joinAnswered(r);
  }
}
