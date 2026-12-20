import 'groups_models.dart' show GroupSyncCall;

bool _isLinkedHold(Object? key) => key is String && key.startsWith('linked:');

Iterable<Map> _linkedHolds(Map<String, dynamic> reply) =>
    (reply['items'] as List? ?? const []).whereType<Map>().where((row) => _isLinkedHold(row['key']));

/// Limits recovery to linked-device files when Groups is off. The engine's
/// bulk calls and byte total cover both sources, so use its keyed purge here.
Future<Map<String, dynamic>> linkedFileRecovery(
  GroupSyncCall call,
  String method,
  Map<String, Object?> args,
) async {
  switch (method) {
    case 'group_recovery_list':
      final rows = _linkedHolds(await call(method, args)).toList();
      return {
        'items': rows,
        'held_bytes': rows.fold<int>(0, (bytes, row) => bytes + (row['bytes'] as int)),
      };
    case 'group_recovery_restore':
    case 'group_recovery_purge':
      if (!_isLinkedHold(args['id'] ?? args['key'])) return {'ok': false, 'reason': 'missing', 'count': 0};
      return call(method, args);
    case 'group_recovery_purge_all':
    case 'group_recovery_purge_expired':
      final reply = await call('group_recovery_list', {'includeExpired': true});
      final expired = method == 'group_recovery_purge_expired';
      final now = DateTime.now().millisecondsSinceEpoch;
      var count = 0;
      var failed = false;
      for (final row in _linkedHolds(reply)) {
        if (expired && (row['announced'] == false || (row['expiresAt'] as int) > now)) continue;
        final result = await call('group_recovery_purge', {'id': row['key']});
        final removed = result['count'] as int? ?? 0;
        count += removed;
        failed = failed || (result['files_failed'] as bool? ??
            (removed == 0 && result['reason'] != 'missing' && result['files_pending'] == true));
      }
      return {'count': count, 'files_pending': failed, 'files_failed': failed};
    default:
      return call(method, args);
  }
}
