/// The groups the engine's `group_*` calls speak of, as typed values (parsed from the engine's JSON; no screens are in here).
///
/// Times: the engine gives group times in Unix seconds (`t`, `paused_until`, `until`) and invite and event times in Unix
/// milliseconds (`expires`, `added_at`, an event's `t`); here every time is a [DateTime]. A pause "until turned back on" has no
/// end time: it is a [GroupSharing.state] of paused with a null [GroupSharing.pausedUntil].
library;

import 'dart:convert';

/// How exactly a group sees this device's place: the real one, or one snapped to an area.
enum GroupPrecision {
  exact,
  approx;

  static GroupPrecision parse(Object? v) => v == 'exact' ? exact : approx;

  /// The engine's word for it (`group_set_location{precision}`).
  String get wire => name;
}

/// What this device does about sharing its location with one group.
enum GroupShareState {
  sharing,
  paused,
  off;

  static GroupShareState parse(Object? v) => switch (v) {
    'sharing' => sharing,
    'paused' => paused,
    _ => off,
  };
}

/// A time in Unix seconds as the engine gives it, or null. A number the engine uses for "until turned back on" (the largest it has)
/// does not come across as a time, so it is null here too.
DateTime? _fromSeconds(Object? v) {
  if (v is! num || !v.isFinite) return null;
  // Past year 3000 is not a time anyone set.
  if (v < 0 || v > 32503680000) return null;
  return DateTime.fromMillisecondsSinceEpoch(v.toInt() * 1000);
}

DateTime? _fromMillis(Object? v) {
  if (v is! num || !v.isFinite || v < 0 || v > 32503680000000) return null;
  return DateTime.fromMillisecondsSinceEpoch(v.toInt());
}

Map<String, dynamic> _map(Object? v) => v is Map ? Map<String, dynamic>.from(v) : const {};

/// This device's location sharing with one group (`groups[].location`, and the answer of `group_set_location`).
class GroupSharing {
  const GroupSharing({required this.state, required this.precision, this.pausedUntil, this.background = false});

  final GroupShareState state;
  final GroupPrecision precision;

  /// When a pause ends ([state] is paused); null for a pause with no end time, and always null when not paused.
  final DateTime? pausedUntil;

  /// The person chose "Yes, keep sharing" for this group: positions go to it while Cache is closed too. False ("Only while Cache is
  /// open", and every group from before the choice was kept per group): the engine drops background fixes for it.
  final bool background;

  bool get isPaused => state == GroupShareState.paused;
  bool get isSharing => state == GroupShareState.sharing;

  factory GroupSharing.fromJson(Object? json) {
    final j = _map(json);
    return GroupSharing(
      state: GroupShareState.parse(j['state']),
      precision: GroupPrecision.parse(j['precision']),
      pausedUntil: _fromSeconds(j['paused_until']),
      background: j['background'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is GroupSharing && other.state == state && other.precision == precision && other.pausedUntil == pausedUntil && other.background == background;

  @override
  int get hashCode => Object.hash(state, precision, pausedUntil, background);
}

/// Something that happened to a group's members lately: kind is `joined` or `left` (the engine keeps these in memory only).
class GroupEvent {
  const GroupEvent({required this.at, required this.kind, required this.dev, this.name});

  final DateTime? at;
  final String kind;
  final String dev;
  final String? name;

  factory GroupEvent.fromJson(Object? json) {
    final j = _map(json);
    return GroupEvent(at: _fromMillis(j['t']), kind: j['kind'] as String? ?? '', dev: j['dev'] as String? ?? '', name: j['name'] as String?);
  }
}

/// A group this device is in (one row of `groups`).
class Group {
  const Group({
    required this.id,
    required this.name,
    required this.memberCount,
    required this.isAdmin,
    required this.version,
    required this.sharing,
    this.events = const [],
  });

  /// The group's id (hex), what every group call takes as `group`.
  final String id;
  final String name;
  final int memberCount;

  /// This device can sign changes to the group (the engine makes every member able to; an older group is made so when one runs).
  final bool isAdmin;

  /// The version of the group's member list.
  final int version;
  final GroupSharing sharing;
  final List<GroupEvent> events;

  factory Group.fromJson(Object? json) {
    final j = _map(json);
    return Group(
      id: j['group'] as String? ?? '',
      name: j['name'] as String? ?? '',
      memberCount: (j['members'] as num?)?.toInt() ?? 0,
      isAdmin: j['admin'] == true,
      version: (j['version'] as num?)?.toInt() ?? 0,
      sharing: GroupSharing.fromJson(j['location']),
      events: [for (final e in (j['events'] as List?) ?? const []) GroupEvent.fromJson(e)],
    );
  }

  /// The rows of the `groups` answer.
  static List<Group> listFrom(Map<String, dynamic> answer) => [for (final g in (answer['groups'] as List?) ?? const []) Group.fromJson(g)];
}

/// A device in a group (one row of `group_members`).
class GroupMember {
  const GroupMember({required this.dev, required this.name, required this.isAdmin, required this.addedAt, required this.thisDevice});

  /// The device's key (what `group_remove` takes as `dev`).
  final String dev;

  /// What this device knows it as; null when it does not know yet.
  final String? name;
  final bool isAdmin;
  final DateTime? addedAt;
  final bool thisDevice;

  factory GroupMember.fromJson(Object? json) {
    final j = _map(json);
    return GroupMember(
      dev: j['dev'] as String? ?? '',
      name: j['name'] as String?,
      isAdmin: j['admin'] == true,
      addedAt: _fromMillis(j['added_at']),
      thisDevice: j['this_device'] == true,
    );
  }

  static List<GroupMember> listFrom(Map<String, dynamic> answer) => [for (final m in (answer['members'] as List?) ?? const []) GroupMember.fromJson(m)];
}

/// A Nearby invite this device was given (one row of `group_invites`): shown with its three words, answered with join or not now.
class GroupInvite {
  const GroupInvite({
    required this.id,
    required this.group,
    required this.name,
    required this.memberCount,
    required this.from,
    required this.words,
    required this.expires,
    this.linked = false,
  });

  /// One of this person's own linked devices invited this one (`linked`): there are no words to check, and another member still
  /// says yes.
  final bool linked;

  /// The invite's id (what `group_answer` takes as `invite`).
  final String id;

  /// The group's id (hex) and the name it has.
  final String group;
  final String name;
  final int memberCount;

  /// The inviting device's name.
  final String from;

  /// The three words both phones show; the person checks they match.
  final List<String> words;
  final DateTime? expires;

  factory GroupInvite.fromJson(Object? json) {
    final j = _map(json);
    return GroupInvite(
      id: j['invite'] as String? ?? '',
      group: j['group'] as String? ?? '',
      name: j['name'] as String? ?? '',
      memberCount: (j['members'] as num?)?.toInt() ?? 0,
      from: j['from'] as String? ?? '',
      words: [for (final w in (j['words'] as List?) ?? const []) '$w'],
      expires: _fromMillis(j['expires']),
      linked: j['linked'] == true,
    );
  }

  static List<GroupInvite> listFrom(Map<String, dynamic> answer) => [for (final i in (answer['invites'] as List?) ?? const []) GroupInvite.fromJson(i)];
}

/// An invite code a member shows (`group_invite_code`): good for [validFor] from when it was made, for any number of devices.
class GroupInviteCode {
  const GroupInviteCode({required this.code, required this.expires, required this.validFor, this.anchor, this.perGroup = false});

  final String code;

  /// The group id and the hash of its member list (96 hex characters), for the link and the QR only; null from an engine without it.
  final String? anchor;
  final DateTime? expires;
  final Duration validFor;
  final bool perGroup;

  factory GroupInviteCode.fromJson(Map<String, dynamic> j) =>
      GroupInviteCode(code: j['code'] as String? ?? '', anchor: j['anchor'] as String?, expires: _fromMillis(j['expires']), validFor: Duration(seconds: (j['valid_secs'] as num?)?.toInt() ?? 0), perGroup: j['per_group'] == true);
}

/// A Nearby invite this device sent (`group_invite_nearby`): the other device shows the same [words]; the person taps Invite only
/// when they match ([SharingState.confirmGroupInvite]).
class GroupNearbyInvite {
  const GroupNearbyInvite({required this.id, required this.words, required this.expires, required this.validFor});

  final String id;
  final List<String> words;
  final DateTime? expires;
  final Duration validFor;

  factory GroupNearbyInvite.fromJson(Map<String, dynamic> j) => GroupNearbyInvite(
    id: j['invite'] as String? ?? '',
    words: [for (final w in (j['words'] as List?) ?? const []) '$w'],
    expires: _fromMillis(j['expires']),
    validFor: Duration(seconds: (j['valid_secs'] as num?)?.toInt() ?? 0),
  );
}

/// How a member's place stands.
enum GroupPositionState {
  /// Sharing, heard from in the last 30 minutes.
  live,

  /// Sharing, not heard from for 30 minutes (the place is where it was then), or a pause that ran out with nothing new heard.
  lastKnown,

  /// The member paused: no place; [GroupPosition.until] says until when.
  paused,

  /// The member stopped sharing: no place.
  off;

  static GroupPositionState parse(Object? v) => switch (v) {
    'live' => live,
    'last_known' => lastKnown,
    'paused' => paused,
    _ => off,
  };
}

/// One member's position in a group (one row of `group_positions`). [lat] and [lon] are null when there is no place to show (paused,
/// off, or this device with no fix yet).
class GroupPosition {
  const GroupPosition({
    required this.dev,
    required this.name,
    required this.thisDevice,
    required this.state,
    required this.precision,
    this.lat,
    this.lon,
    this.accuracyM,
    this.at,
    this.until,
    this.hops = 0,
  });

  final String dev;
  final String? name;
  final bool thisDevice;
  final GroupPositionState state;
  final GroupPrecision precision;
  final double? lat;
  final double? lon;

  /// The accuracy in metres (the top of its class); for [GroupPrecision.approx] the size of the area to draw is at least this.
  final double? accuracyM;

  /// When the place was taken (the member's own clock).
  final DateTime? at;

  /// When a pause ends; null for no end time or when not paused.
  final DateTime? until;

  /// How many hops away the member's record came from.
  final int hops;

  bool get hasPlace => lat != null && lon != null;

  factory GroupPosition.fromJson(Object? json) {
    final j = _map(json);
    return GroupPosition(
      dev: j['dev'] as String? ?? '',
      name: j['name'] as String?,
      thisDevice: j['this_device'] == true,
      state: GroupPositionState.parse(j['state']),
      precision: GroupPrecision.parse(j['precision']),
      lat: (j['lat'] as num?)?.toDouble(),
      lon: (j['lon'] as num?)?.toDouble(),
      accuracyM: (j['acc'] as num?)?.toDouble(),
      at: _fromSeconds(j['t']),
      until: _fromSeconds(j['until']),
      hops: (j['hops'] as num?)?.toInt() ?? 0,
    );
  }

  /// The rows of a `group_positions` answer.
  static List<GroupPosition> listFrom(Map<String, dynamic> answer) => [for (final p in (answer['positions'] as List?) ?? const []) GroupPosition.fromJson(p)];
}

/// What `group_positions` answered: the counter ([rev], the same number `status` gives as `positions_rev` when nothing changed since)
/// and the rows.
class GroupPositions {
  const GroupPositions({required this.rev, required this.positions});

  final int rev;
  final List<GroupPosition> positions;

  factory GroupPositions.fromJson(Map<String, dynamic> j) => GroupPositions(rev: (j['rev'] as num?)?.toInt() ?? 0, positions: GroupPosition.listFrom(j));
}

/// What `group_join_code` gave: the group joined at once, or (a code asks the members first) the request that waits for an answer.
class GroupJoin {
  const GroupJoin({this.group, this.request, this.groupName = '', this.expires, this.alreadyMember = false, this.admission});

  /// Which admission of this device to the group this reply is (the engine's `admission`; null: an engine that does not say). A leave
  /// that passes it only takes effect while it is still the group's latest admission.
  final int? admission;

  /// The engine found this device in the group already (`already_member`): nothing was joined, so nothing is to be undone.
  final bool alreadyMember;

  /// The group's id when this device is in (a request that was answered returns through [JoinStatus] instead).
  final String? group;

  /// The request waiting for an answer from the group's members.
  final String? request;
  final String groupName;

  /// When the request stops waiting for an answer (null: not said).
  final DateTime? expires;

  bool get pending => group == null && request != null;

  factory GroupJoin.fromJson(Map<String, dynamic> j) => GroupJoin(group: j['group'] as String?, alreadyMember: j['already_member'] == true, admission: (j['admission'] as num?)?.toInt(), request: j['pending'] == true ? j['request'] as String? : null, groupName: j['group_name'] as String? ?? '', expires: _fromMillis(j['expires']));
}

/// How a request this device made stands (`group_join_status`).
enum JoinWait {
  waiting,
  joined,
  rejected,
  expired,

  /// This device cancelled it (`group_join_dismiss`) and the engine is withdrawing it at the group: it is not waiting any more.
  cancelling;

  static JoinWait parse(Object? v) => switch (v) {
    'joined' => joined,
    'cancelling' => cancelling,
    'rejected' => rejected,
    'expired' => expired,
    _ => waiting,
  };
}

class JoinStatus {
  const JoinStatus({required this.state, this.group, this.groupName = '', this.byName});

  final JoinWait state;

  /// The group's id once [state] is joined.
  final String? group;
  final String groupName;

  /// Who said no (when the engine knows the name).
  final String? byName;

  factory JoinStatus.fromJson(Map<String, dynamic> j) => JoinStatus(state: JoinWait.parse(j['state']), group: j['group'] as String?, groupName: j['group_name'] as String? ?? '', byName: j['by_name'] as String?);
}

/// Where a join request stands on a member's phone.
enum JoinRequestState {
  pending,
  approved,
  rejected;

  static JoinRequestState parse(Object? v) => switch (v) {
    'approved' => approved,
    'rejected' => rejected,
    _ => pending,
  };
}

/// A device asks to join a group (one row of `group_join_requests`): every member sees it, any member answers, the first answer wins.
class JoinRequest {
  const JoinRequest({
    required this.id,
    required this.group,
    required this.groupName,
    required this.name,
    required this.state,
    required this.byMe,
    required this.hostIsMe,
    this.kind = 'join',
    this.old = '',
    this.hostName,
    this.byName,
    this.answered,
    this.expires,
    this.host = '',
    this.dev = '',
  });

  /// The device id of the member that started it ('' when unknown) and of the device it is about (a removal's target; '' otherwise).
  final String host;
  final String dev;

  /// What `group_join_answer` takes as `request`.
  final String id;

  /// The group's id (hex) and its name.
  final String group;
  final String groupName;

  /// The name the asking device gave.
  final String name;
  final JoinRequestState state;

  /// Who answered (when it is answered) and whether this device did.
  final String? byName;
  final bool byMe;

  /// What is asked: join (a code), add (a Nearby device), remove, or rename.
  final String kind;

  /// A rename: the name the group has now (`name` is the new one).
  final String old;

  /// The member that started it (null: this device) and its name. A change's starter never answers it.
  final String? hostName;

  /// This device made the code and holds the request.
  final bool hostIsMe;

  /// This device sent its answer (true: yes) and waits for it to go through.
  final bool? answered;
  final DateTime? expires;

  factory JoinRequest.fromJson(Object? json) {
    final j = _map(json);
    return JoinRequest(
      id: j['request'] as String? ?? '',
      group: j['group'] as String? ?? '',
      groupName: j['group_name'] as String? ?? '',
      name: j['name'] as String? ?? '',
      state: JoinRequestState.parse(j['state']),
      byName: j['by_name'] as String?,
      byMe: j['by_me'] == true,
      hostIsMe: j['host_is_me'] == true,
      kind: j['kind'] as String? ?? 'join',
      old: j['old'] as String? ?? '',
      hostName: j['host_name'] as String?,
      answered: j['answered'] as bool?,
      expires: _fromMillis(j['expires']),
      host: j['host'] as String? ?? '',
      dev: j['dev'] as String? ?? '',
    );
  }

  /// This device may answer it: the starter of a change never does (a join by code is started by the joiner, so its host does).
  bool get canAnswer => kind == 'join' || !hostIsMe;

  static List<JoinRequest> listFrom(Map<String, dynamic> answer) => [for (final r in (answer['requests'] as List?) ?? const []) JoinRequest.fromJson(r)];
}

/// The engine uses these prefixes for file holds. API key holds have their own recovery path.
String? fileRecoveryKey(Object? key) =>
    key is String && (key.startsWith('group:') || key.startsWith('linked:')) ? key : null;

/// Older engines did not say whether a restore publishes to a group.
bool fileRestoreReshares(String key, Object? reshares) =>
    reshares is bool ? reshares : key.startsWith('group:');

/// One line of a group's activity log (`group_activity`): [kind] says what happened and [data] holds what that kind needs. Kinds are
/// open: a reader shows one it does not know as a plain line (see `activityText`).
class ActivityEntry {
  const ActivityEntry({required this.group, required this.groupName, required this.n, required this.at, required this.kind, required this.data});

  final String group;
  final String groupName;

  /// Counts up in the group on this device.
  final int n;
  final DateTime at;
  final String kind;
  final Map<String, dynamic> data;

  /// A text value of [data], null when it is missing or empty.
  String? text(String key) {
    final v = data[key];
    return v is String && v.isNotEmpty ? v : null;
  }

  /// This device did it (it added, removed or renamed): no notification is made for it.
  bool get byThisDevice => data['self'] == true;

  String? get recentlyDeletedKey => kind == 'item_deleted' ? fileRecoveryKey(data['recoveryKey']) : null;

  factory ActivityEntry.fromJson(Object? json) {
    final j = _map(json);
    return ActivityEntry(
      group: j['group'] as String? ?? '',
      groupName: j['group_name'] as String? ?? '',
      n: (j['n'] as num?)?.toInt() ?? 0,
      at: _fromMillis(j['t']) ?? DateTime.fromMillisecondsSinceEpoch(0),
      kind: j['kind'] as String? ?? '',
      data: _map(j['data']),
    );
  }

  /// The rows of the `group_activity` answer (newest first, as the engine gives them).
  static List<ActivityEntry> listFrom(Map<String, dynamic> answer) => [for (final a in (answer['activity'] as List?) ?? const []) ActivityEntry.fromJson(a)];
}

/// What `group_remove` and `group_rename` gave: the change was made at once (nobody else could answer it), or a request now waits.
class GroupChange {
  const GroupChange({required this.pending, this.request});

  final bool pending;
  final String? request;

  factory GroupChange.fromJson(Map<String, dynamic> j) => GroupChange(pending: j['pending'] == true, request: j['request'] as String?);
}

/// A request this device made to join a group and has not finished with (one row of `group_joining`): it survives a restart, so the
/// screen can show again that it waits, was refused or ran out.
class PendingJoin {
  const PendingJoin({required this.request, required this.groupName, required this.state, this.group, this.byName, this.expires});

  final String request;
  final String groupName;
  final JoinWait state;
  final String? group;
  final String? byName;

  /// When the request stops waiting (null: not said).
  final DateTime? expires;

  factory PendingJoin.fromJson(Object? json) {
    final j = _map(json);
    return PendingJoin(request: j['request'] as String? ?? '', groupName: j['group_name'] as String? ?? '', state: JoinWait.parse(j['state']), group: j['group'] as String?, byName: j['by_name'] as String?, expires: _fromMillis(j['expires']));
  }

  static List<PendingJoin> listFrom(Map<String, dynamic> answer) => [for (final a in (answer['joining'] as List?) ?? const []) PendingJoin.fromJson(a)];
}

/// The place a device without GPS (Cache on Linux) has been told it is in (`device_location`): shared with groups like a phone's
/// position.
class FixedLocation {
  const FixedLocation({required this.lat, required this.lon, this.label});

  final double lat;
  final double lon;
  final String? label;

  /// The coordinates as shown when there is no name.
  String get coords => '${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)}';

  /// The name, or the coordinates.
  String get display => (label != null && label!.trim().isNotEmpty) ? label! : coords;

  static FixedLocation? fromJson(Object? json) {
    if (json is! Map || json['lat'] is! num || json['lon'] is! num) return null;
    final l = json['label'];
    return FixedLocation(lat: (json['lat'] as num).toDouble(), lon: (json['lon'] as num).toDouble(), label: l is String && l.isNotEmpty ? l : null);
  }

  @override
  bool operator ==(Object other) => other is FixedLocation && other.lat == lat && other.lon == lon && other.label == label;

  @override
  int get hashCode => Object.hash(lat, lon, label);
}

/// The seven kinds in the engine's group catalogue.
enum GroupSyncKind { library, maps, models, videos, notebooks, settings, apiKeys;
  static GroupSyncKind fromWire(Object? value) =>
      _groupEnum(values, value == 'api_keys' ? 'apiKeys' : value);
}

enum GroupPublication { unpublished, published, received, withdrawn, deleted }

enum GroupSyncStatus {
  upToDate, downloading, waitingForSpace, updateRequired, unavailable, indexRejected;

  static GroupSyncStatus fromWire(Object? value) => switch (value) {
    'up_to_date' => upToDate,
    'waiting_for_space' => waitingForSpace,
    'update_required' => updateRequired,
    'index_rejected' => indexRejected,
    'downloading' => downloading,
    'unavailable' => unavailable,
    String _ => throw const _UnknownGroupValue('GroupSyncStatus'),
    _ => throw const FormatException('Invalid group sync status'),
  };
}

typedef GroupCircle = ({String group, GroupSyncKind kind});
typedef GroupCheckpoint = ({String epoch, int cursor});
typedef GroupFile = ({String folder, String relativePath, String path, bool dependency});
typedef GroupUnit = ({String folder, String name, String path});
typedef GroupVideoKey = (String instance, String uuid);
typedef GroupSyncCall = Future<Map<String, dynamic>> Function(String method, Map<String, Object?> args);

class _UnknownGroupValue implements Exception {
  const _UnknownGroupValue(this.type);
  final String type;
}

T _groupEnum<T extends Enum>(List<T> values, Object? value) {
  if (value is! String) throw FormatException('Invalid $T');
  return values.where((entry) => entry.name == value).firstOrNull ?? (throw _UnknownGroupValue(T.toString()));
}

List<T> _groupRows<T>(Object? value, T Function(Map<String, dynamic>) parse, [void Function(String)? onUnknown]) {
  final rows = <T>[];
  for (final row in value as List) {
    try {
      rows.add(parse((row as Map).cast<String, dynamic>()));
    } on _UnknownGroupValue catch (error) {
      onUnknown?.call(error.type);
    }
  }
  return List.unmodifiable(rows);
}

GroupCircle _groupCircle(Map<String, dynamic> row) =>
    (group: row['group'] as String, kind: GroupSyncKind.fromWire(row['kind']));

GroupFile _groupFile(Map<String, dynamic> row) => (
  folder: row['folder'] as String, relativePath: row['relative_path'] as String,
  path: row['path'] as String, dependency: row['dependency'] == true,
);

GroupCheckpoint _groupCheckpoint(Map<String, dynamic> row) =>
    (epoch: row['epoch'] as String, cursor: row['cursor'] as int);

class GroupItemSelection {
  GroupItemSelection.fromJson(Map<String, dynamic> row, {void Function(String)? onUnknown})
      : id = row['id'] as String,
        kind = GroupSyncKind.fromWire(row['kind']),
        title = row['title'] as String?,
        isPrivate = row['private'] as bool,
        selected = row['selected'] as bool,
        publication = _groupEnum(GroupPublication.values, row['publication']),
        status = GroupSyncStatus.fromWire(row['status']),
        issue = row['reason'] as String?,
        activeCircles = _groupRows(row['active_circles'], _groupCircle, onUnknown);

  final String id;
  final GroupSyncKind kind;
  final String? title, issue;
  final bool isPrivate, selected;
  final GroupPublication publication;
  final GroupSyncStatus status;
  final List<GroupCircle> activeCircles;
}

class GroupKindState {
  GroupKindState.fromJson(Map<String, dynamic> row, {void Function(String)? onUnknown})
      : kind = GroupSyncKind.fromWire(row['kind']),
        on = row['on'] as bool,
        selections = _groupRows(row['selection'], (row) => GroupItemSelection.fromJson(row, onUnknown: onUnknown), onUnknown),
        publication = _groupEnum(GroupPublication.values, row['publication']),
        status = GroupSyncStatus.fromWire(row['status']);

  final GroupSyncKind kind;
  final bool on;
  final List<GroupItemSelection> selections;
  final GroupPublication publication;
  final GroupSyncStatus status;
}

enum GroupMemberCompatibility { compatible, updateRequired, unknown }

class GroupSyncGroup {
  GroupSyncGroup.fromJson(Map<String, dynamic> row, {void Function(String)? onUnknown})
      : id = row['group'] as String,
        name = row['name'] as String,
        on = row['on'] as bool,
        kinds = Map.unmodifiable({
          for (final kind in _groupRows(row['kinds'], (row) => GroupKindState.fromJson(row, onUnknown: onUnknown), onUnknown))
            kind.kind: kind,
        });

  final String id, name;
  final bool on;
  final Map<GroupSyncKind, GroupKindState> kinds;

  String? updateMessage(GroupMemberCompatibility? compatibility) =>
      on && compatibility == GroupMemberCompatibility.updateRequired ? 'Update Cache to sync with $name' : null;
}

class GroupInstalledItem {
  GroupInstalledItem.fromJson(Map<String, dynamic> row, {void Function(String)? onUnknown})
      : id = row['id'] as String,
        kind = GroupSyncKind.fromWire(row['kind']),
        title = row['title'] as String?,
        isPrivate = row['private'] as bool,
        managed = row['managed'] as bool,
        unit = switch (row['unit']) {
          final Map unit => (folder: unit['folder'] as String, name: unit['name'] as String, path: unit['path'] as String),
          null => null,
          _ => throw FormatException('Invalid group inventory unit'),
        },
        files = _groupRows(row['files'], _groupFile),
        activeCircles = _groupRows(row['active_circles'], _groupCircle, onUnknown);

  final String id;
  final GroupSyncKind kind;
  final String? title;
  final bool isPrivate, managed;
  final GroupUnit? unit;
  final List<GroupFile> files;
  final List<GroupCircle> activeCircles;
}

class GroupSyncSnapshot {
  GroupSyncSnapshot.fromJson(Map<String, dynamic> row, {void Function(String)? onUnknown})
      : enabled = row['enabled'] as bool,
        available = _available(row),
        checkpoint = row['enabled'] == true && _available(row) ? _groupCheckpoint(row) : null,
        groups = row['enabled'] == true && _available(row)
            ? Map.unmodifiable({
                for (final g in _groupRows(row['groups'], (row) => GroupSyncGroup.fromJson(row, onUnknown: onUnknown), onUnknown))
                  g.id: g,
              })
            : const {},
        inventory = row['enabled'] == true && _available(row)
            ? Map.unmodifiable({
                for (final i in _groupRows(row['inventory'], (row) => GroupInstalledItem.fromJson(row, onUnknown: onUnknown), onUnknown))
                  i.id: i,
              })
            : const {},
        _groupsWire = jsonEncode(row['groups']);

  const GroupSyncSnapshot.unavailable()
      : enabled = true, available = false, checkpoint = null, groups = const {}, inventory = const {}, _groupsWire = 'null';

  final bool enabled, available;
  final GroupCheckpoint? checkpoint;
  final Map<String, GroupSyncGroup> groups;
  final Map<String, GroupInstalledItem> inventory;
  final String _groupsWire;

  Set<String> get knownItems => {
    ...inventory.keys,
    for (final group in groups.values)
      for (final kind in group.kinds.values)
        for (final item in kind.selections)
          if (item.publication != GroupPublication.deleted) item.id,
  };

  /// Inventory changes are journaled. Group names and switches can also
  /// change with the roster revision alone.
  bool sameState(GroupSyncSnapshot other) =>
      enabled == other.enabled && available == other.available && checkpoint == other.checkpoint && _groupsWire == other._groupsWire;

  static bool _available(Map<String, dynamic> row) => switch (row['state']) {
    'ok' => true,
    'unavailable' => false,
    _ => throw FormatException('Invalid group catalogue state'),
  };
}

enum GroupChangeType { install, update, hold, delete, restore, unavailable, selection, publication }

class GroupSyncChange {
  GroupSyncChange.fromJson(Map<String, dynamic> row)
      : checkpoint = _groupCheckpoint(row),
        kind = GroupSyncKind.fromWire(row['kind']),
        id = row['id'] as String,
        type = _groupEnum(GroupChangeType.values, row['type']),
        group = row['group'] as String?,
        files = _groupRows(row['files'], _groupFile),
        previousFiles = _groupRows(row['previous_files'], _groupFile);

  final GroupCheckpoint checkpoint;
  final GroupSyncKind kind;
  final String id;
  final GroupChangeType type;
  final String? group;
  final List<GroupFile> files, previousFiles;
}

class GroupSyncDelta {
  GroupSyncDelta.fromJson(Map<String, dynamic> row, {void Function(String)? onUnknown})
      : enabled = row['enabled'] as bool,
        available = GroupSyncSnapshot._available(row),
        reset = row['reset'] == true,
        checkpoint = row['enabled'] == true && GroupSyncSnapshot._available(row) ? _groupCheckpoint(row) : null,
        changes = GroupSyncSnapshot._available(row) ? _groupRows(row['changes'], GroupSyncChange.fromJson, onUnknown) : const [];

  final bool enabled, available, reset;
  final GroupCheckpoint? checkpoint;
  final List<GroupSyncChange> changes;

  static Future<GroupSyncDelta> read(GroupSyncCall call, GroupCheckpoint checkpoint, {void Function(String)? onUnknown}) async =>
      GroupSyncDelta.fromJson(await call('group_changes_since', {
        'epoch': checkpoint.epoch, 'cursor': checkpoint.cursor,
      }), onUnknown: onUnknown);
}

/// The snapshot supplies current paths even if a replay mentions superseded
/// files. A reset requires a full metadata pass. If a snapshot raced ahead
/// of its delta, the next pass still replays from the delta's cursor.
class GroupSyncUpdate {
  const GroupSyncUpdate(this.snapshot, this.changes, {required this.full, this.through, this.heldAfterReset = const []});

  final GroupSyncSnapshot snapshot;
  final List<GroupSyncChange> changes;
  final bool full;
  final GroupCheckpoint? through;
  final List<GroupInstalledItem> heldAfterReset;
  GroupCheckpoint? get appliedCheckpoint => through ?? snapshot.checkpoint;

  Set<GroupSyncKind> get kinds => full ? GroupSyncKind.values.toSet() : {
    for (final c in changes)
      if (c.type != GroupChangeType.unavailable && (c.group == null || c.kind == GroupSyncKind.notebooks)) c.kind,
  };

  static Iterable<GroupVideoKey> _videoKeys(Iterable<GroupFile> files) sync* {
    for (final file in files) {
      if (file.folder != 'videos') continue;
      if (file.relativePath.split('/') case ['downloads', final instance, final uuid, _, ...]) {
        yield (instance, uuid);
      }
    }
  }

  Set<GroupVideoKey> get installedVideos => {
    for (final item in snapshot.inventory.values)
      if (item.kind == GroupSyncKind.videos) ...{
        if (item.unit case (folder: 'videos', :final name, path: _))
          if (name.split('/') case [final instance, final uuid]) (instance, uuid),
        ..._videoKeys(item.files),
      },
  };

  Set<GroupVideoKey> get removedVideos {
    final removed = _videoKeys(_removedFiles(GroupSyncKind.videos)).toSet();
    return removed.isEmpty ? removed : removed.difference(installedVideos);
  }

  Set<String> get installedLibraries => {
    for (final item in snapshot.inventory.values)
      if (item.kind == GroupSyncKind.library) ...{
        if (item.unit case (folder: 'libraries', :final name, path: _)) name,
        for (final file in item.files)
          if (file.folder == 'libraries')
            if (file.relativePath.split('/') case [final name, _, ...]) name,
      },
  };

  Set<String> get removedLibraries {
    final current = installedLibraries;
    return {
      for (final file in _removedFiles(GroupSyncKind.library))
        if (file.folder == 'libraries')
          if (file.relativePath.split('/') case [final name, _, ...])
            if (!current.contains(name)) name,
    };
  }

  Iterable<GroupFile> _removedFiles(GroupSyncKind kind) sync* {
    final gone = changes.where((change) => change.kind == kind &&
        (change.type == GroupChangeType.hold || change.type == GroupChangeType.delete));
    if (gone.isNotEmpty) {
      final known = snapshot.knownItems;
      for (final change in gone) {
        if (!known.contains(change.id)) yield* change.previousFiles;
      }
    }
    for (final item in heldAfterReset) {
      if (item.kind == kind) yield* item.files;
    }
  }

  /// A reset loses the delete records. Only reconcile a missing unit when
  /// recovery still identifies it as held and the new catalogue has no
  /// live, unavailable or incoming entry for it.
  static Future<List<GroupInstalledItem>> _heldAfterReset(
    GroupSyncCall call,
    GroupSyncSnapshot? previous,
    GroupSyncSnapshot current,
    void Function(String)? log,
  ) async {
    if (previous == null || !current.enabled) return const [];
    final known = current.knownItems;
    final missing = previous.inventory.values.where((item) =>
        (item.kind == GroupSyncKind.library || item.kind == GroupSyncKind.videos) && !known.contains(item.id));
    if (missing.isEmpty) return const [];
    try {
      final recovery = await call('group_recovery_list', {'includeExpired': true});
      final held = {for (final row in recovery['items'] as List) (row as Map)['itemId'] as String};
      return missing.where((item) => held.contains(item.id)).toList();
    } catch (error) {
      log?.call('Group recovery could not be checked (${error.runtimeType})');
      return const [];
    }
  }

  static Future<GroupSyncUpdate?> read(
    GroupSyncCall call,
    GroupCheckpoint? since, {
    GroupSyncSnapshot? current,
    bool refreshSnapshot = false,
    void Function(String)? log,
  }) async {
    final unknownTypes = <String>{};
    void onUnknown(String type) {
      if (unknownTypes.add(type)) log?.call('Group sync skipped an unknown $type');
    }
    final delta = since == null ? null : await GroupSyncDelta.read(call, since, onUnknown: onUnknown);
    if (delta?.available == false) return null;
    final through = delta?.checkpoint;
    if (current != null && !refreshSnapshot && delta?.reset == false &&
        through == since && through == current.checkpoint) {
      return GroupSyncUpdate(current, const [], full: false, through: through);
    }
    final snapshot = GroupSyncSnapshot.fromJson(await call('group_snapshot', const {}), onUnknown: onUnknown);
    if (!snapshot.available) return null;
    final reset = delta?.reset == true ||
        (since != null && since.epoch != snapshot.checkpoint?.epoch) ||
        (through != null && through.epoch != snapshot.checkpoint?.epoch);
    return GroupSyncUpdate(snapshot, reset ? const [] : delta?.changes ?? const [],
        full: current == null || since == null || reset,
        heldAfterReset: reset ? await _heldAfterReset(call, current, snapshot, log) : const [],
        through: reset ? null : through);
  }
}

typedef GroupDeleteTarget = ({String folder, String name, String? path});

/// Only a successful, current lookup can authorize the old local delete.
class GroupDeletion {
  GroupDeletion(this.call, {required this.enabled, this.afterHold});

  final GroupSyncCall call;
  final bool Function() enabled;
  final Future<void> Function()? afterHold;
  final Map<String, Future<bool>> _holding = {};

  Future<String?> _itemId(GroupDeleteTarget target) async {
    final result = await call('group_item_for_path', {
      if (target.path case final path?) 'path': path
      else 'unit': {'folder': target.folder, 'name': target.name},
    });
    if (result['enabled'] != true || !result.containsKey('item')) {
      throw const FormatException('Missing group item lookup');
    }
    final item = result['item'] as Map?;
    if (item == null) return null;
    final id = item['id'];
    if (id is! String || id.isEmpty) throw const FormatException('Missing group item ID');
    return id;
  }

  /// Validate a user edit inside a catalogue unit. An area, region or book has
  /// its own deletion record, so editing it cannot hold the containing unit.
  Future<void> checkEdit(String folder, String name, {String? path}) async {
    if (enabled()) await _itemId((folder: folder, name: name, path: path));
  }

  /// Files within a group package must be repaired by the engine. An
  /// unreadable lookup leaves the caller's file untouched.
  Future<bool> protects(GroupDeleteTarget target) async => enabled() && await _itemId(target) != null;

  Future<bool> hold(String folder, String name, {String? path, Future<void> Function(String id)? onHeld}) async =>
      (await holdAll([(folder: folder, name: name, path: path)], onHeld: onHeld)).isNotEmpty;

  /// Read every target before changing any of them, including operations
  /// which also delete ordinary items. Duplicate native IDs are held once.
  Future<Set<GroupDeleteTarget>> holdAll(List<GroupDeleteTarget> targets, {Future<void> Function(String id)? onHeld}) async {
    if (!enabled()) return {};
    final active = <GroupDeleteTarget, String>{};
    for (final target in targets) {
      if (await _itemId(target) case final id?) active[target] = id;
    }
    // An item no group uses (the engine answers held: false) is an ordinary local file: it is not held, and the caller deletes it.
    final local = <String>{};
    try {
      for (final id in active.values.toSet()) {
        final held = await (_holding[id] ??= _hold(id).whenComplete(() {
          _holding.remove(id);
        }));
        if (!held) {
          local.add(id);
          continue;
        }
        await onHeld?.call(id);
      }
    } finally {
      if (active.values.any((id) => !local.contains(id))) await afterHold?.call();
    }
    return {for (final e in active.entries) if (!local.contains(e.value)) e.key};
  }

  Future<bool> _hold(String id) async {
    final reply = await call('group_delete_item', {'id': id});
    if (reply['ok'] != true) throw StateError('Group item could not be held');
    return reply['held'] != false;
  }
}
