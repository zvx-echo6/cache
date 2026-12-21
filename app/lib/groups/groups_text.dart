/// The words and colours the Groups screens use: one location-centred vocabulary for what a member's place is doing, a stable colour
/// and initial for each member, and times as people say them. Pure functions (no widgets), so the group page, the map and the member
/// sheet say the same thing.
library;

import 'dart:convert' show utf8;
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
      return "You're not sharing your location";
  }
}

/// "7 devices" / "1 device".
String devicesText(int n) => n == 1 ? '1 device' : '$n devices';

/// What a member's row says about their place. [thisDevice] speaks of "your".
String memberStatusText(GroupPosition? p, DateTime now) {
  if (p == null) return 'No location update received yet';
  switch (p.state) {
    case GroupPositionState.live:
      final what = p.precision == GroupPrecision.approx ? 'Sharing approximate location' : 'Sharing location';
      return '$what · ${agoText(p.at, now)}';
    case GroupPositionState.lastKnown:
      return p.at == null ? 'Last shared a while ago' : 'Last shared ${pastText(p.at!, now)}';
    case GroupPositionState.paused:
      return p.until == null ? 'Paused' : 'Paused until ${untilText(p.until!, now)}';
    case GroupPositionState.off:
      return 'Not sharing location';
  }
}

/// A member's name, or what to call one this device does not know yet.
String memberName(String? name) => (name == null || name.trim().isEmpty) ? 'A device' : name.trim();

/// The names Cache gives a device before its owner names it (see main.dart's `deviceName`; a browser's server names itself).
const String kDefaultAndroidName = 'Android device';
const String kDefaultIPhoneName = 'iPhone';
const Set<String> kDefaultDeviceNames = {kDefaultAndroidName, kDefaultIPhoneName, 'Cache device'};

/// The name is one Cache gave the device, not one a person chose (or there is none): such members can't be told apart.
bool isDefaultName(String? name) => name == null || name.trim().isEmpty || kDefaultDeviceNames.contains(name.trim());

/// What each member is called on the screens, by device: their name, and where two others share one, a number after it ("iPhone (1)",
/// "iPhone (2)", in the order of their device keys, so every screen numbers them the same). This device is left out of the numbering:
/// its own row says "(you)".
Map<String, String> memberLabels(Iterable<({String dev, String? name, bool me})> members) {
  final byName = <String, List<String>>{};
  final out = <String, String>{};
  for (final m in members) {
    // No name known for it (an engine that does not keep the name a member joined with): the start of its device key, so it is never
    // a bare "A device (1)" in the remove sheet.
    if (m.name == null || m.name!.trim().isEmpty) {
      out[m.dev] = m.me ? memberName(m.name) : unnamedMemberLabel(m.dev);
      continue;
    }
    final n = memberName(m.name);
    out[m.dev] = n;
    if (!m.me) (byName[n.toLowerCase()] ??= []).add(m.dev);
  }
  for (final devs in byName.values) {
    if (devs.length < 2) continue;
    devs.sort();
    for (final (i, d) in devs.indexed) {
      out[d] = '${out[d]} (${i + 1})';
    }
  }
  return out;
}

/// The line under a request from a device that never set a name.
const String kUnnamedRequestNote = "This phone hasn't set a name. Only approve if you're expecting someone to join right now.";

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
  if (r.state != JoinRequestState.approved) return '$by said no to $who';
  // This device's own yes to a request made with its code: the engine waits for the joining phone to confirm (its next look, a few
  // seconds), so the member shows a moment later. That wait is normal, not a failure.
  if (r.kind == 'join' && r.hostIsMe && r.byMe) return 'You let $who in. It shows in the group once its phone confirms, usually within a few seconds.';
  return '$by let $who in';
}

/// A request this device answered that the member holding it has not decided yet. The engine does not say whether the answer reached
/// that member, or whether it was used (a member can take it and not use it), so the words say neither: only where it goes and who
/// decides.
String queuedAnswerText(JoinRequest r) {
  final holder = r.hostName == null || r.hostName!.isEmpty ? 'the member that holds the request' : r.hostName!;
  return 'You said ${r.answered == true ? 'yes' : 'no'}. Your answer goes to $holder, which holds the request and makes the change. You can\'t answer again here.';
}

/// Cancelling a join that waits did not go through: the card stays and keeps waiting.
const String kJoinCancelFailed = 'The request could not be cancelled. Try again.';

/// A yes was given, but the change could not be made; the engine opened the request again.
String _failedText(ActivityEntry e, String doing) {
  const still = 'The request is still open.';
  if (e.text('by') == null && !e.byThisDevice) return '${doing[0].toUpperCase()}${doing.substring(1)} did not go through. $still';
  return '${_who(e)} said yes to $doing, but it did not go through. $still';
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
    // A yes was given and the change could not be made (the request is open again), or the request was called off.
    case 'join_failed':
      return _failedText(e, 'letting ${_dev(e)} in');
    case 'add_failed':
      return _failedText(e, 'adding ${_dev(e)}');
    case 'remove_failed':
      return _failedText(e, 'removing ${_dev(e)}');
    case 'rename_failed':
      return _failedText(e, 'renaming the group to ${_dev(e)}');
    case 'join_withdrawn':
      return '${_dev(e)} stopped asking to join';
    case 'add_withdrawn':
      return '${_dev(e)} cancelled, so it was not added';
    case 'remove_withdrawn':
      return '${_who(e)} called off removing ${_dev(e)}';
    case 'rename_withdrawn':
      return '${_who(e)} called off renaming the group to ${_dev(e)}';
    case 'you_removed':
      return 'You were removed from ${e.groupName}${e.text('by_name') == null ? '' : ' by ${e.text('by_name')}'}';
    case 'joined':
      return '${_dev(e)} joined';
    case 'left':
      return '${_dev(e)} left';
    case 'removed':
      return '${_who(e)} removed ${_dev(e)}';
    case 'item_deleted':
      return e.text('message') ?? 'item deleted';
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
    case 'join_rejected' || 'join_expired' || 'add_approved' || 'add_rejected' || 'add_expired' || 'remove_approved' || 'remove_rejected' || 'remove_expired' || 'rename_approved' || 'rename_rejected' || 'rename_expired':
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

/// The note on "Create a group".
const String kCreateNote = 'Everyone in the group is equal. Anyone can invite or remove someone. When there is someone else in the group, another member says yes first. Anyone can leave.';

/// While a typed or scanned code looks for the group (on a slow link the engine can take several minutes).
const String kLookingForGroup = 'Looking for the group… this can take a few minutes on a slow connection.';

/// Why Groups asks for notifications.
const String kNotificationsWhy = 'Cache tells you when someone asks to join, leaves, or renames the group.';

/// The note under "Your name in groups" (on a group's own row). The engine gives this device's current name with the member lists it
/// sends, to groups already joined too (groups.rs names_to_give), and members take it from this device: a new name reaches them, but
/// only when their Cache next gets the member list from this device or someone new joins, so for a while some may see the old one.
String ownNameNote(String inThisGroup) => 'This name goes to all your groups, including the ones you are already in. Some members may see your old name for a while. Here you are $inThisGroup.';

/// Said once a new name is saved.
String ownNameSaved(String name) => 'Saved. Your groups get $name over time; some members may see your old name for a while.';

/// What this device's own row in a group says about its location: the same words as the other members' rows ("Not sharing location").
/// The time is that of the last location this device has (the engine does not say when the others got it), so it is worded as such,
/// never as a send. [placeSet]: a device with a location typed in (Cache on Linux) has one even while it is not sharing it.
String ownStatusText(GroupSharing s, GroupPosition? mine, DateTime now, {bool placeSet = false}) {
  switch (s.state) {
    case GroupShareState.sharing:
      final what = s.precision == GroupPrecision.approx ? 'Sharing approximate location' : 'Sharing location';
      final at = mine?.hasPlace == true ? mine!.at : null;
      return at == null ? '$what · No location from this device yet' : '$what · Last location from this device ${agoText(at, now) == 'now' ? 'just now' : agoText(at, now)}';
    case GroupShareState.paused:
      return s.pausedUntil == null ? 'Paused' : 'Paused until ${untilText(s.pausedUntil!, now)}';
    case GroupShareState.off:
      return placeSet ? 'Location set · not sharing' : 'Not sharing location';
  }
}

/// A removal needs a positive screen-lock answer (a phone) or the sign-in password typed again (Cache on Linux).
const String kNoLockToRemove = 'Set up a screen lock before removing a member.';
const String kNoPasswordToRemove = 'Set a sign-in password for Cache Server before removing a member.';

/// What the remove sheet says will happen. In a group of two nobody else can answer, so it happens at once; the sheet says that plainly.
String removeNote(String name, String group, {required bool needsApproval, required bool onlyTwo, bool browser = false}) {
  const what = 'Anything already on their phone stays there.';
  final stops = 'They stop seeing $group, and $group stops seeing them. $what';
  if (needsApproval) return 'Another member has to say yes before it happens. $stops';
  if (onlyTwo) return 'You are the only two members. Removing $name takes effect when you ${browser ? 'confirm' : 'unlock'}. $stops';
  return stops;
}

/// The snack after "Stop": what stopping does and does not do.
const String kStoppedNote = "You've stopped sending your location. Offline members may still see your last shared location.";

/// The group page once this device is no longer in the group.
String removedText(String group, {String? by, bool left = false}) {
  if (left) return 'You left $group.';
  final who = by == null || by.trim().isEmpty ? 'You were removed from $group.' : '$by removed you from $group.';
  return "$who You can't see its members any more, and nothing new goes to them. They may still see your last shared location.";
}

/// The line on a group's page while the pause over every group holds it (see GroupsController.heldByAll).
String allPausedLine(DateTime? until, DateTime now) =>
    'All your groups are paused${until == null ? '' : ' until ${untilText(until, now)}'}. Nothing new goes to any group; members may still see your last shared location.';

/// "Share again now" ended the group's own pause, and the pause over every group still holds it.
const String kStillHeldByAll = 'Still paused: all your groups are paused. Resume all groups to share with every group again.';

/// The line under "Share my location" on a group's page. Off says what is true: nothing new is sent (members who were offline may still
/// have the last place).
String yourLocationLine(GroupSharing s, String group, DateTime now) {
  if (s.isSharing) return 'Only people in $group see it.';
  if (s.isPaused) {
    final when = s.pausedUntil == null ? 'Paused' : 'Paused until ${untilText(s.pausedUntil!, now)}';
    return '$when. Nothing new goes to $group; members may still see your last shared location.';
  }
  return "Off. You're not sending your location to $group.";
}

/// The line under "Keep sharing when Cache is closed". Off is the start for every group, including the ones shared with before the
/// choice was made for each group, so it says how to get it back.
/// [always]: the phone lets Cache have the location all the time; without it the choice cannot work yet, and the line says what to do.
String backgroundLine(bool on, String group, {bool always = true}) =>
    on
        ? (always
            ? '$group sees where you are even when Cache is closed.'
            : 'On, but the phone lets Cache use your location only while it is open. To keep sharing with $group when Cache is closed, allow location all the time for Cache in the phone\'s settings.')
        : 'Off. $group sees where you are only while Cache is open. Turn this on to keep sharing when Cache is closed.';

/// The hint on the inviter's Nearby page: what the other person opens.
const String kInviterNearbyHint = 'Ask them to open Groups > Join a group > Find a phone nearby on their phone, and keep it open.';

/// Under "Your linked devices" on the add page: they are asked first, like anyone else.
/// Under "Your linked devices" on the add page: they are asked first, like anyone else. [alone]: nobody else to say yes.
String linkedJoinNote({bool alone = false}) =>
    alone ? 'Each device is asked on its own screen first. You are the only member, so it joins once it says yes.' : 'Each device is asked on its own screen first. Then someone else in the group says yes.';

/// The snack once linked devices were asked.
String linkedAskedText(int n) => n == 1 ? 'Asked 1 device. Accept it on that device.' : 'Asked $n devices. Accept it on each device.';

/// The snack after adding linked devices: those asked, and those that turned out to be in the group already (nothing was sent to them).
String linkedAddedText({required int asked, required int already}) {
  final inAlready = already == 0 ? '' : (already == 1 ? '1 device is already in the group.' : '$already devices are already in the group.');
  if (asked == 0) return inAlready.isEmpty ? 'Nothing to add.' : inAlready;
  return inAlready.isEmpty ? linkedAskedText(asked) : '${linkedAskedText(asked)} $inAlready';
}

/// Under an invite code: until when it works, and that a member says yes to each request.
/// One code at a time: a new code made on this phone (for any group) ends the one before. [alone]: this device is the only member, so it
/// is the one that says yes.
String inviteCodeNote(DateTime until, DateTime now, {bool alone = false}) =>
    'Anyone with this code can ask to join until ${untilText(until, now)}, or until you make another code on this phone. ${approverText(alone)}';

/// Who says yes to someone new: another member, or this device when it is the only one.
String approverText(bool alone) => alone ? 'You say yes to each one, as you are the only member.' : 'Someone in the group says yes to each one.';

/// What "Send a link" sends: the link, and the code with where to type it for someone whose app does not open links.
String inviteMessage({required String group, required String link, required String code, required DateTime until, required DateTime now}) =>
    'Join my group "$group" in Cache: $link\nNo link? Open Cache > Groups > Join a group > Enter code and type $code. Works until ${untilText(until, now)}, unless I make a new code before then.';

/// The card of a request this device made, while it waits: who to ask, that the page need not stay open, and when it ends.
String waitingText(String group, DateTime? expires, DateTime now) {
  final ends = expires == null ? '' : ' The request ends at ${untilText(expires, now)}.';
  return 'Ask someone in $group to open Cache and tap Approve. You can close this page; the answer shows in Groups.$ends';
}

/// The Groups screen while there are none: what Groups is for.
const String kGroupsIntro = 'Share where you are with family or friends. No account or server. Everyone in a group is equal.';

/// "Find a phone nearby" (the person joining): what to ask the inviter to tap.
const String kJoinNearbyHint = 'Ask someone in the group to tap Invite people > Invite a phone next to you on their phone.';

/// "2 members" / "1 member".
String membersText(int n) => n == 1 ? '1 member' : '$n members';

/// The notification when this device's own request to join is answered or runs out.
({String title, String body}) ownJoinText(PendingJoin p) {
  final g = p.groupName.isEmpty ? 'the group' : p.groupName;
  switch (p.state) {
    case JoinWait.joined:
      return (title: "You're in $g", body: 'Open Cache to choose whether to share your location.');
    case JoinWait.rejected:
      return (title: 'Not accepted', body: p.byName == null ? 'A member of $g said no, so you were not added.' : '${p.byName} said no, so you were not added to $g.');
    case JoinWait.cancelling:
      return (title: 'Request cancelled', body: 'You cancelled your request to join $g.');
    case JoinWait.expired:
    case JoinWait.waiting:
      return (title: 'Nobody answered', body: 'Nobody in $g said yes in time. Ask a member to try again.');
  }
}

/// A past time as people say it: "1:05 PM" today, "yesterday 1:05 PM", "Wed 1:05 PM" this week, else "Dec 9, 1:05 PM".
String pastText(DateTime t, DateTime now) {
  final l = t.toLocal(), n = now.toLocal();
  final days = DateTime(n.year, n.month, n.day).difference(DateTime(l.year, l.month, l.day)).inDays;
  if (days <= 0) return clockText(t);
  if (days == 1) return 'yesterday ${clockText(t)}';
  if (days < 7) {
    const wd = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    return '${wd[l.weekday - 1]} ${clockText(t)}';
  }
  const mo = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return '${mo[l.month - 1]} ${l.day}, ${clockText(t)}';
}

/// The map sheet's line when an action did not go through for some groups: "Still sharing with Family. Try again."
String sheetFailedText(List<String> groups, {required bool stillSharing}) {
  final who = groups.length <= 1 ? (groups.isEmpty ? 'a group' : groups.single) : '${groups.sublist(0, groups.length - 1).join(', ')} and ${groups.last}';
  return stillSharing ? 'Still sharing with $who. Try again.' : 'That did not go through for $who. Try again.';
}

/// The longest name a group or a member may have: 64 bytes of UTF-8, as the engine takes it (fewer letters when they are not plain
/// ASCII).
const int kNameMaxBytes = 64;

/// A name the engine will take: not empty, and no longer than [kNameMaxBytes].
bool nameOk(String s) => s.trim().isNotEmpty && utf8.encode(s.trim()).length <= kNameMaxBytes;

/// The field's error for [s]: "That name is too long." past the limit, else null.
String? nameProblem(String s) => utf8.encode(s.trim()).length > kNameMaxBytes ? 'That name is too long.' : null;

/// A member whose name is not known: "Unnamed device 3F2A", from the start of its device key (the same on every screen).
String unnamedMemberLabel(String dev) {
  final k = dev.replaceAll(RegExp('[^0-9A-Za-z]'), '');
  return k.isEmpty ? 'Unnamed device' : 'Unnamed device ${k.substring(0, k.length < 4 ? k.length : 4).toUpperCase()}';
}

/// Cancel was tapped while joining from an invite, and the join that had already gone could not be undone.
String inviteCancelUndoFailed(String group) =>
    'The join to ${group.isEmpty ? 'the group' : group} could not be undone. Open Groups to check, and leave the group there if it shows.';

/// What the engine says (cache_sync groups.rs) when a join from a link or QR cannot be checked against the group it names, or the
/// group that answered is not that one. Matched as the engine's machine text, never shown as it is.
const String kEngineStaleInvite = 'this invite is too old to check: ask for a fresh invite';
const String kEngineWrongGroup = 'that is not the group this device was invited to';

/// The plain words for those two, each with the way out: a fresh invite from the person who sent this one.
const String kStaleInvite = 'This invite is too old for Cache to check that it leads to the right group, so it did not join. Ask the person who invited you for a fresh invite.';
const String kWrongGroupInvite = 'This code led to a different group than the invite named, so Cache did not join it. Ask the person who invited you for a fresh invite.';

/// The message "Ask for a fresh invite" sends (the share sheet, to whoever sent the invite).
String freshInviteAsk(String group) =>
    'Could you send me a new invite to ${group.isEmpty ? 'your group' : '"$group"'} in Cache? The one I have is too old to use.';

/// The plain words for a join that did not go through: [kStaleInvite] and [kWrongGroupInvite] for those two engine answers (which
/// offer a fresh invite); else the engine's own message.
({String text, bool askFresh}) joinProblemText(String engineMessage) {
  final m = engineMessage.trim().toLowerCase();
  if (m.contains(kEngineStaleInvite)) return (text: kStaleInvite, askFresh: true);
  if (m.contains(kEngineWrongGroup)) return (text: kWrongGroupInvite, askFresh: true);
  if (m.contains('not being shown any more') || m.contains('that code is not right')) {
    return (text: 'This code has expired or been replaced. Ask the person who invited you for a fresh invite.', askFresh: true);
  }
  if (m.contains('no device announcing that code was heard')) {
    return (text: 'Cache could not reach the device that sent this invite. Ask the sender to come online, then try again.', askFresh: false);
  }
  return (text: engineMessage, askFresh: false);
}

/// The invite dialog for an invite from one of this person's linked devices (no words to check): who says yes before this device is in.
/// The inviting device alone in the group ([members] 1) lets it in itself, so no one else is waited for.
String linkedInviteText(String from, String group, int members) =>
    members == 1 ? '$from is the only member of $group, so no one else needs to say yes.' : 'Someone else in $group says yes before you are in.';
