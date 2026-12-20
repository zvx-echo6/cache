import 'dart:convert';

/// The host side of the E8 bridge, with a controllable policy and staged
/// deliveries. The Rust fixtures exercise the actual roster and wire checks.
class GroupPreferencesRig {
  GroupPreferencesRig(this.writer);

  final String writer;
  static const group = 'fixture-group';
  bool enabled = true;
  bool groupsOn = true;
  bool member = true;
  String mode = 'Match';
  Set<String> fields = {'appearance.theme'};
  Set<String> keyNames = {};
  bool places = false;
  int now = 100;
  int _next = 0;
  final revoked = <String>{};
  final remainingChecks = <String, int>{};
  final inbox = <Map<String, dynamic>>[];
  final holds = <String, Map<String, dynamic>>{};
  final logs = <String>[];
  final calls = <String>[];
  Map<String, dynamic> projected = {};
  Map<String, dynamic> inventory = {};

  Map<String, dynamic> get events =>
      (projected['events'] as Map? ?? const {}).cast<String, dynamic>();
  Iterable<String> get offeredKeys =>
      ((projected['keys'] as Map?)?.keys ?? const []).cast<String>();
  List<Map<String, dynamic>> get recovery =>
      holds.values.where((row) => row['ready'] == true).toList();

  Future<Map<String, dynamic>> call(
    String method,
    Map<String, dynamic> args,
  ) async {
    calls.add(method);
    switch (method) {
      case 'group_preference_status':
        if (!enabled) return {'enabled': false};
        return {
          'enabled': true,
          'groups_on': groupsOn,
          'writer': writer,
          'circles': [
            if (member)
              {
                'group': group,
                'membership': 'member',
                'roster': 'test-roster',
                'settings_generation': 'settings',
                'keys_generation': 'keys',
                'mode': mode,
                'fields': fields.toList(),
                'key_names': keyNames.toList(),
                'places': places,
              },
          ],
        };
      case 'group_preference_inventory':
        inventory = args;
        return {'ok': true};
      case 'group_preference_publish':
        projected = (jsonDecode(jsonEncode(args)) as Map)
            .cast<String, dynamic>();
        return {'ok': true};
      case 'group_settings_preview':
        return {
          'mode': mode,
          'fields': fields.toList(),
          'key_names': keyNames
              .where((name) => (inventory['key_names'] as List).contains(name))
              .toList(),
        };
      case 'group_preference_inbox':
        return {
          'deliveries': inbox
              .where(
                (row) =>
                    (row['delivery']['kind'] == 'key') ==
                    (args['keys'] == true),
              )
              .toList(),
        };
      case 'group_preference_check':
        final id = args['id'] as String;
        final remaining = remainingChecks[id];
        if (remaining != null) remainingChecks[id] = remaining - 1;
        return {
          'allowed':
              member &&
              !revoked.contains(id) &&
              (remaining == null || remaining > 0),
        };
      case 'group_preference_ack':
        inbox.removeWhere((row) => row['id'] == args['id']);
        return {'allowed': true};
      case 'group_preference_hold':
      case 'group_preference_hold_local':
        final id = args['id'] as String;
        final local = method == 'group_preference_hold_local';
        if (!local && (!member || revoked.contains(id))) {
          return {'allowed': false};
        }
        final name = local
            ? args['name']
            : inbox.firstWhere((row) => row['id'] == id)['name'];
        holds[id] = {
          'ready': false,
          'kind': 'API key',
          'title': name,
          'key': 'api_key:$id',
          'id': id,
          'deletedAt': now,
          'expiresAt': now + Duration(days: args['days'] as int).inMilliseconds,
        };
        return {'allowed': true};
      case 'group_preference_hold_commit':
        final row = holds[args['id']];
        if (row == null) return {'present': false};
        if (row['ready'] != true) logs.add('API key held: ${row['title']}');
        row['ready'] = true;
        return {'present': true};
      case 'group_preference_hold_ids':
        return {'ids': holds.keys.toList()};
      case 'group_preference_hold_remove':
        holds.remove(args['id']);
        return {'ok': true};
      case 'group_recovery_list':
        return {'items': recovery};
      default:
        throw StateError('Unexpected group preferences method $method');
    }
  }

  String offer(
    String name,
    Object? value,
    int revision, {
    String from = 'writer',
    bool key = false,
    Map<String, int>? removed,
    Map<String, int>? added,
  }) {
    final id = 'receipt-$writer-${_next++}';
    inbox.add({
      'id': id,
      'group': group,
      'name': name,
      'writer': from,
      'delivery': {
        'kind': key ? 'key' : 'setting',
        'revision': revision,
        'value': value,
        'removed': ?removed,
        'added': ?added,
      },
    });
    return id;
  }

  void receiveSettings(GroupPreferencesRig from) {
    for (final e in from.events.entries) {
      final event = e.value as Map;
      offer(
        e.key,
        event['value'],
        event['revision'] as int,
        from: from.writer,
        removed: (event['removed'] as Map?)?.cast<String, int>(),
        added: (event['added'] as Map?)?.cast<String, int>(),
      );
    }
  }
}
