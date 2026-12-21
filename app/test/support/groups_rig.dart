import 'dart:async';


import 'package:cache/groups/groups_controller.dart';
import 'package:cache/groups/groups_env.dart';
import 'package:cache/groups/groups_map_state.dart';
import 'package:cache/platform/device_lock.dart';
import 'package:cache/sharing/link_scan.dart';
import 'package:cache/sharing/nearby.dart';
import 'package:cache/sharing/sharing_state.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'settings_rig.dart';
import 'sync_fake.dart';

/// The engine's group calls, answered from lists a test sets: a fake SharingState's engine for the Groups screens.
class GroupsFake extends FakeSync {
  int rev = 1, positionsRev = 1, syncCursor = 1;

  /// The engine's durable Groups off (`status.groups_off`); null: an engine that does not say.
  bool? groupsOff;
  final Map<String, String> memberCompatibility = {};
  final Map<String, Map<String, String>> groupItemsByPath = {};
  final List<Map<String, Object?>> groupItemLookupArgs = [];

  /// The pause over every group (`group_pause_all`), in Unix seconds; null: none.
  int? pausedAll;

  /// While set, a join from an invite (`group_answer` with join) does not answer until it completes.
  Completer<void>? holdJoin;

  /// Runs as each call arrives, before it is answered (another change made while that call is under way).
  Future<void> Function(String method, Map<String, Object?> args)? before;

  /// While set, a join from an invite answers with this group (one the device holds already), with `already_member` when the flag is set.
  String? joinGivesGroup;
  bool? joinAlreadyFlag;
  String? codeJoinGivesGroup;

  /// The `admission` a join answer carries (null: an engine that does not say), and the group's latest admission as the engine holds it
  /// (null: the same as the answer's). A `group_leave` with an `admission` other than the latest keeps the group and answers `kept`.
  int? joinAdmission;
  int? latestAdmission;

  /// What `group_invite_code` gives: the code, and the anchor (null: an engine without it).
  String inviteCode = 'CACHE-AAAA-BBBB-CCCC-DDDD';
  String? inviteAnchor;

  /// Linked devices the engine finds in the group already when one is added (`group_add_linked` then answers `{ok, group, version}`).
  final Set<String> linkedAlreadyIn = {};

  /// The server's fixed place (Cache on Linux): {lat, lon, label?}, or null.
  Map<String, Object?>? deviceLocation;

  /// The time the fake's codes expire from (a render fixes it).
  DateTime Function() clock = DateTime.now;

  /// `groups` rows: {group, name, members, admin, version, location: {state, precision, paused_until}, events}.
  final List<Map<String, Object?>> groups = [];
  final Map<String, List<Map<String, Object?>>> members = {};
  final Map<String, List<Map<String, Object?>>> positions = {};
  final List<Map<String, Object?>> invites = [];
  final List<Map<String, Object?>> nearby = [];

  /// `group_join_requests` rows, `group_activity` rows (oldest first), and how this device's own request stands (waiting, joined,
  /// rejected, expired).
  final List<Map<String, Object?>> joinRequests = [];
  final List<Map<String, Object?>> activity = [];
  String joinState = 'waiting';

  /// `group_joining` rows: requests this device made that survived a restart.
  final List<Map<String, Object?>> joining = [];

  /// A removal or a rename is asked of the other members (the engine's `pending`) instead of being done at once.
  bool changeWaits = false;
  String? joinedGroup;

  /// What `group_make_admin` was asked (the call exists in the engine once the groups-gaps lane lands).
  final List<Map<String, Object?>> madeAdmin = [];

  /// A refusal the next call of that method throws (the engine's plain message).
  final Map<String, String> refuse = {};

  /// `group_place_events`: the events a test sets (each a map as the engine gives it, with `group` and `seq`); `seq` is the number held now.
  final List<Map<String, Object?>> placeEvents = [];
  int placeSeq = 0;

  /// Each group's "Arrival notifications" switch (on until a test or the screen turns it off).
  final Map<String, bool> arrivalNotices = {};

  /// Adds an event as if a member told it (the engine counts a change of its groups).
  void addPlaceEvent(Map<String, Object?> e) {
    placeEvents.add({...e, 'seq': ++placeSeq, 'mine': e['mine'] ?? false});
    bump();
  }

  void bump() => rev++;

  Map<String, Object?> add(String id, String name, {bool admin = true, String state = 'off', String precision = 'approx', int? pausedUntil, List<Map<String, Object?>>? who}) {
    final g = <String, Object?>{
      'group': id,
      'name': name,
      'members': who?.length ?? 1,
      'admin': admin,
      'version': 1,
      'location': {'state': state, 'precision': precision, 'paused_until': pausedUntil},
      'events': <Object?>[],
    };
    groups.add(g);
    members[id] = who ?? [{'dev': 'me', 'name': 'Test phone', 'admin': admin, 'added_at': 1700000000000, 'this_device': true}];
    bump();
    syncCursor++;
    return g;
  }

  Map<String, Object?> _group(Object? id) => groups.firstWhere((g) => g['group'] == id);

  @override
  Future<Map<String, dynamic>> call(String method, [Map<String, Object?> args = const {}]) async {
    if (method == 'group_item_for_path') groupItemLookupArgs.add(Map.of(args));
    await before?.call(method, args);
    final why = refuse.remove(method);
    if (why != null) throw CacheSearchException('refused', why);
    switch (method) {
      case 'status':
        return {...await super.call(method, args), 'groups_rev': rev, 'positions_rev': positionsRev, 'groups_off': ?groupsOff};
      case 'groups':
        calls.add(method);
        return {'groups': [for (final g in groups) {...g, 'location': _shown(g['location']! as Map<String, Object?>)}]};
      case 'group_snapshot':
        return {
          'enabled': true, 'state': 'ok', 'epoch': 'groups-test', 'cursor': syncCursor,
          'groups': [
            for (final g in groups)
              {
                'group': g['group'], 'name': g['name'], 'on': true,
                'kinds': [
                  for (final kind in ['library', 'maps', 'models', 'videos', 'notebooks', 'settings', 'api_keys'])
                    {
                      'kind': kind, 'on': true, 'publication': 'published', 'status': 'up_to_date',
                      'selection': [
                        for (final item in groupItemsByPath.values.where((item) => item['kind'] == kind))
                          {
                            'id': item['id'], 'kind': kind, 'title': 'Fixture item', 'private': false,
                            'selected': true, 'publication': 'received', 'status': item['status'] ?? 'up_to_date',
                            'active_circles': [{'group': g['group'], 'kind': kind}],
                          },
                      ],
                    },
                ],
              },
          ],
          'inventory': [],
        };
      case 'group_changes_since':
        return {'enabled': true, 'state': 'ok', 'epoch': 'groups-test', 'cursor': syncCursor, 'changes': []};
      case 'group_sync_status':
        return {
          'members': [
            for (final row in members[args['group']] ?? const [])
              {'device': row['dev'], 'compatibility': {'state': memberCompatibility[row['dev']] ?? 'compatible'}},
          ],
        };
      case 'group_item_for_path':
        final unit = args['unit'] as Map?;
        final item = groupItemsByPath[args['path'] as String?] ??
            (unit == null
                ? null
                : groupItemsByPath.values.where((item) => item['folder'] == unit['folder'] && item['unit_name'] == unit['name']).firstOrNull);
        return {'enabled': true, 'item': item == null ? null : {'id': item['id']}};
      case 'group_members':
        calls.add(method);
        return {'group': args['group'], 'members': members[args['group']] ?? []};
      case 'group_invites':
        calls.add(method);
        return {'invites': invites};
      case 'group_positions':
        calls.add(method);
        return {'group': args['group'], 'rev': positionsRev, 'positions': positions[args['group']] ?? []};
      case 'group_create':
        await super.call(method, args);
        final id = 'g${groups.length + 1}';
        add(id, args['name'] as String);
        return {'ok': true, 'group': id};
      case 'group_set_location':
        await super.call(method, args);
        final g = _group(args['group']);
        final loc = Map<String, Object?>.of(g['location']! as Map<String, Object?>);
        if (args['only_if_paused'] == true && _shown(loc)['state'] != 'paused') {
          return {'ok': true, 'group': args['group'], 'location': _shown(loc)};
        }
        if (args['on'] == true) loc['state'] = 'sharing';
        if (args['on'] == false) loc['state'] = 'off';
        if (args['precision'] != null) loc['precision'] = args['precision'];
        if (args['background'] != null) loc['background'] = args['background'];
        if (args.containsKey('paused_until')) {
          loc['paused_until'] = args['paused_until'];
          if (args['paused_until'] != null) loc['state'] = 'paused';
        }
        if (args['on'] == true && args['paused_until'] == null) loc['paused_until'] = null;
        g['location'] = loc;
        bump();
        return {'ok': true, 'group': args['group'], 'location': _shown(loc)};
      case 'group_pause_all':
        // As the engine: one pause over every group, kept apart from each group's own (the later end counts); null ends it.
        await super.call(method, args);
        pausedAll = args['paused_until'] as int?;
        bump();
        return {'ok': true, 'paused_until': pausedAll};
      case 'group_invite_code':
        await super.call(method, args);
        return {'code': inviteCode, 'anchor': ?inviteAnchor, 'expires': clock().millisecondsSinceEpoch + 900000, 'valid_secs': 900};
      case 'group_join_code':
        await super.call(method, args);
        if (codeJoinGivesGroup != null) return {'ok': true, 'group': codeJoinGivesGroup, 'already_member': true};
        final expires = clock().millisecondsSinceEpoch + 3600000;
        if (!joining.any((r) => r['request'] == 'req1')) {
          joining.add({'request': 'req1', 'group_name': 'Family', 'state': 'waiting', 'expires': expires});
          bump();
        }
        return {'ok': true, 'pending': true, 'request': 'req1', 'group_name': 'Family', 'expires': expires};
      case 'group_join_status':
        calls.add(method);
        if (joinState == 'joined' && joinedGroup == null) {
          joinedGroup = 'joined${groups.length}';
          add(joinedGroup!, 'Family', admin: true, who: [
            {'dev': 'adm', 'name': 'Matt\'s Pixel', 'admin': true, 'added_at': 1700000000000, 'this_device': false},
            {'dev': 'me', 'name': 'Test phone', 'admin': true, 'added_at': 1700000000000, 'this_device': true},
          ]);
        }
        return {'state': joinState, 'group': joinState == 'joined' ? joinedGroup : null, 'group_name': 'Family', 'by_name': joinState == 'rejected' ? 'Mom' : null};
      case 'group_joining':
        calls.add(method);
        return {'joining': [for (final r in joining) if (r['state'] != 'cancelling') Map<String, Object?>.of(r)]};
      case 'group_join_dismiss':
        await super.call(method, args);
        // As the engine: a request that still waits is kept as cancelling (it is withdrawn at the group in the background) and no longer
        // listed; a refused or run-out one is dropped.
        final w = joining.where((r) => r['request'] == args['request'] && r['state'] == 'waiting').firstOrNull;
        if (w != null) {
          w['state'] = 'cancelling';
        } else {
          joining.removeWhere((r) => r['request'] == args['request']);
        }
        bump();
        return {'ok': true};
      case 'group_join_requests':
        calls.add(method);
        return {'requests': [for (final r in joinRequests) Map<String, Object?>.of(r)]};
      case 'group_join_answer':
        await super.call(method, args);
        for (final r in joinRequests) {
          if (r['request'] == args['request'] && r['state'] == 'pending') {
            r['state'] = args['approve'] == true ? 'approved' : 'rejected';
            r['by_me'] = true;
            r['by_name'] = 'Test phone';
          }
        }
        bump();
        return {'ok': true, 'state': 'sent'};
      case 'group_activity':
        await super.call(method, args);
        final only = args['group'];
        final since = args['since'] as int? ?? 0;
        return {
          'activity': [for (final a in activity.reversed) if ((only == null || a['group'] == only) && (a['t']! as int) > since) Map<String, Object?>.of(a)],
        };
      case 'group_invite_nearby':
        await super.call(method, args);
        return {'invite': 'inv1', 'words': ['maple', 'river', 'lamp'], 'expires': clock().millisecondsSinceEpoch + 120000, 'valid_secs': 120};
      case 'group_answer':
        await super.call(method, args);
        // A join that takes a while (the inviter confirms): held until the test lets it go.
        if (args['join'] == true && holdJoin != null) await holdJoin!.future;
        // An invite to a group this device is in already: the engine gives that group back.
        if (args['join'] == true && joinGivesGroup != null) return {'ok': true, 'group': joinGivesGroup, 'already_member': ?joinAlreadyFlag, 'admission': ?joinAdmission};
        if (args['join'] == true && changeWaits) return {'ok': true, 'pending': true, 'request': 'req1', 'group_name': 'Family'};
        if (args['join'] == true) {
          final id = 'joined${groups.length}';
          add(id, 'Family', admin: false, who: [
            {'dev': 'adm', 'name': 'Matt\'s Pixel', 'admin': true, 'added_at': 1700000000000, 'this_device': false},
            {'dev': 'me', 'name': 'Test phone', 'admin': false, 'added_at': 1700000000000, 'this_device': true},
          ]);
          invites.clear();
          return {'ok': true, 'group': id, 'admission': ?joinAdmission};
        }
        invites.clear();
        return {'ok': true};
      case 'group_leave':
        await super.call(method, args);
        if (args['admission'] != null && args['admission'] != (latestAdmission ?? joinAdmission)) return {'ok': true, 'kept': true};
        groups.removeWhere((g) => g['group'] == args['group']);
        bump();
        return {'ok': true};
      case 'group_rename':
        await super.call(method, args);
        if (changeWaits) return {'ok': true, 'pending': true, 'request': 'c1'};
        _group(args['group'])['name'] = args['name'];
        bump();
        return {'ok': true, 'direct': true};
      case 'group_remove':
        await super.call(method, args);
        if (changeWaits) return {'ok': true, 'pending': true, 'request': 'c1'};
        members[args['group']]?.removeWhere((m) => m['dev'] == args['dev']);
        _group(args['group'])['version'] = (_group(args['group'])['version']! as int) + 1;
        bump();
        return {'ok': true};
      case 'group_add_linked':
        // The linked device is asked first (an invite it answers), then another member says yes: nothing changes here yet.
        await super.call(method, args);
        // A device in the group already: the engine answers the group, and nothing is sent.
        if (linkedAlreadyIn.contains(args['peer'])) return {'ok': true, 'group': args['group'], 'version': 3};
        return {'ok': true, 'pending': true, 'invite': 'linv1', 'expires': clock().millisecondsSinceEpoch + 600000};
      case 'groups_set_enabled':
        await super.call(method, args);
        groupsOff = args['on'] != true;
        bump();
        return {'ok': true};
      case 'groups_enable_for_join':
        await super.call(method, args);
        for (final g in groups) {
          final location = g['location']! as Map<String, Object?>;
          if (location['state'] != 'off') {
            location['state'] = 'paused';
            location.remove('paused_until');
          }
        }
        groupsOff = false;
        bump();
        return {'ok': true, 'off': false};
      case 'group_make_admin':
        await super.call(method, args);
        madeAdmin.add(Map.of(args));
        for (final m in members[args['group']] ?? const <Map<String, Object?>>[]) {
          if (m['dev'] == args['dev']) m['admin'] = true;
        }
        bump();
        return {'ok': true};
      case 'group_report_position':
        return super.call(method, args);
      case 'device_location':
        calls.add(method);
        return {'location': deviceLocation};
      case 'device_location_set':
        await super.call(method, args);
        final label = args['label'];
        deviceLocation = {'lat': args['lat'], 'lon': args['lon'], if (label is String && label.isNotEmpty) 'label': label};
        return {'ok': true, 'location': deviceLocation};
      case 'device_location_clear':
        await super.call(method, args);
        deviceLocation = null;
        return {'ok': true, 'location': null};
      case 'group_place_settings':
        await super.call(method, args);
        if (args['arrival_notices'] != null) arrivalNotices[args['group']! as String] = args['arrival_notices']! as bool;
        return {'group': args['group'], 'arrival_notices': arrivalNotices[args['group']] ?? true};
      case 'group_place_events':
        {
          await super.call(method, args);
          final since = (args['since'] as int?) ?? 0;
          final only = args['group'];
          return {
            'seq': placeSeq,
            'groups': [for (final g in groups) {'group': g['group'], 'arrival_notices': arrivalNotices[g['group']] ?? true}],
            'events': args['baseline'] == true ? <Object?>[] : [for (final e in placeEvents) if ((e['seq']! as int) > since && (only == null || e['group'] == only)) e],
          };
        }
      case 'nearby_list':
        return {'devices': nearby};
      default:
        return super.call(method, args);
    }
  }
}

Map<String, Object?> member(String dev, String name, {bool admin = false, bool me = false}) => {'dev': dev, 'name': name, 'admin': admin, 'added_at': 1700000000000, 'this_device': me};

Map<String, Object?> position(String dev, String name, {String state = 'live', String precision = 'exact', double? lat = 43.6, double? lon = -116.2, double acc = 10, DateTime? at, DateTime? until, bool me = false}) => {
  'dev': dev,
  'name': name,
  'this_device': me,
  'state': state,
  'precision': precision,
  'lat': lat,
  'lon': lon,
  'acc': acc,
  't': (at ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000,
  'until': until == null ? null : until.millisecondsSinceEpoch ~/ 1000,
  'hops': 0,
};

/// A SharingState on [GroupsFake], with the groups controller, the screens' environment and the map state over it.
class GroupsRig {
  GroupsRig._(this.r, this.fake);

  final SettingsRig r;
  final GroupsFake fake;
  late final SharingState sharing;
  late final GroupsController groups;
  late final GroupsEnv env;
  late final GroupsMapState map;
  DateTime clock = DateTime.now();

  static Future<GroupsRig> create(WidgetTester tester, {GroupsEnv Function(GroupsController)? makeEnv, GroupsFake? fake, bool groupExchange = false, bool startSharing = true}) async {
    final r = await SettingsRig.create(tester);
    final g = GroupsRig._(r, fake ?? GroupsFake());
    g.fake.clock = () => g.clock;
    g.sharing = SharingState(policy: r.policy, supportDir: () async => r.dir, kinds: const [], opener: (_) async => g.fake, groupExchange: groupExchange);
    if (startSharing) await tester.runAsync(g.sharing.setUp);
    return g;
  }

  /// Builds the controller and the rest once the fake's groups are set.
  Future<void> start(WidgetTester tester, {GroupsEnv Function(GroupsController)? makeEnv, NearbyController Function()? nearby}) async {
    groups = GroupsController(sharing, clock: () => clock);
    env = makeEnv?.call(groups) ?? GroupsEnv(groups: groups, scanner: null, nearby: nearby, confirmLock: (_, _) async => DeviceLockResult.ok, ios: false);
    map = GroupsMapState(groups, clock: () => clock);
    await settle(tester);
  }

  /// Lets the fake's answers arrive (real time, a moment), then draws a frame.
  Future<void> settle(WidgetTester tester, {int ms = 40}) async {
    await tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> dispose(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    map.dispose();
    groups.dispose();
    sharing.dispose();
    await r.dispose(tester);
  }
}

/// A camera that reads [code] as soon as its screen opens (a test has no camera).
class FakeLinkScanner implements LinkScanner {
  FakeLinkScanner(this.code);

  final String code;
  bool opened = false;

  @override
  Widget view({required void Function(String text) onText, required void Function(ScanProblem problem) onProblem}) {
    opened = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => onText(code));
    return const ColoredBox(color: Colors.black);
  }

  @override
  Future<void> openSettings() async {}
}

/// A `group_join_requests` row.
Map<String, Object?> joinRequest(String id, String name, {String group = 'g1', String groupName = 'Family', String state = 'pending', String? byName, bool byMe = false, bool hostIsMe = false}) => {
  'request': id,
  'group': group,
  'group_name': groupName,
  'name': name,
  'state': state,
  'by_name': byName,
  'by_me': byMe,
  'host_is_me': hostIsMe,
  'created': 1700000000000,
  'expires': 1700003600000,
};

/// A `group_activity` row.
Map<String, Object?> activityRow(int n, String kind, Map<String, Object?> data, {String group = 'g1', String groupName = 'Family', int? t}) => {
  'group': group,
  'group_name': groupName,
  'n': n,
  't': t ?? 1700000000000 + n * 60000,
  'kind': kind,
  'data': data,
};

extension on GroupsFake {
  /// A group's location as the engine lists it: a group that shares is paused while the pause over every group lasts.
  Map<String, Object?> _shown(Map<String, Object?> loc) {
    final all = pausedAll;
    if (all == null || all <= clock().millisecondsSinceEpoch ~/ 1000 || loc['state'] == 'off') return loc;
    final own = loc['paused_until'] as int?;
    return {...loc, 'state': 'paused', 'paused_until': own != null && own > all ? own : all};
  }
}
