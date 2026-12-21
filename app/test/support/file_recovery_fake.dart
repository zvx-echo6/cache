/// A local sync engine's file recovery replies.
class FileRecoveryFake {
  FileRecoveryFake(this.now);

  final DateTime Function() now;
  final rows = <Map<String, Object?>>[];
  final calls = <(String, Map<String, Object?>)>[];
  int earlyCount = 0;
  bool running = true;
  bool failList = false;
  bool filesPending = false;
  bool? filesFailed;
  Map<String, Object?> restoreReplyFields = const {};
  final reshareRequired = <String>{};

  void hold(String key, String title, String parent, {
    String kind = 'File', bool private = false, bool expired = false, int bytes = 1024, bool? announced, bool? reshares,
  }) {
    final end = now().add(Duration(days: expired ? -1 : 7));
    rows.add({
      'id': key.split(':').last,
      'key': key,
      'title': private ? null : title,
      'parent': parent,
      'kind': kind,
      'private': private,
      'deletedAt': end.subtract(const Duration(days: 30)).millisecondsSinceEpoch,
      'expiresAt': end.millisecondsSinceEpoch,
      'bytes': bytes,
      'announced': ?announced,
      'reshares': ?reshares,
    });
    if (reshares == true) reshareRequired.add(key);
  }

  bool _expired(Map<String, Object?> row) => (row['expiresAt'] as int) <= now().millisecondsSinceEpoch;

  Future<Map<String, dynamic>> call(String method, Map<String, Object?> args) async {
    calls.add((method, args));
    if (!running) return {};
    switch (method) {
      case 'group_recovery_list':
        if (failList) throw StateError('File recovery list temporarily unavailable');
        final id = args['id'] ?? args['key'];
        return {
          'items': [
            for (final row in rows)
              if ((id == null || row['key'] == id || row['id'] == id) && (args['includeExpired'] == true || !_expired(row))) row,
          ],
          'held_bytes': rows.fold<int>(0, (bytes, row) => bytes + (row['bytes'] as int)),
          'files_pending': filesPending,
        };
      case 'group_recovery_restore':
        final row = rows.where((row) => row['key'] == args['id']).firstOrNull;
        if (row == null) return {'ok': false, 'reason': 'missing'};
        if (_expired(row)) return {'ok': false, 'reason': 'expired'};
        if (reshareRequired.contains(row['key']) && args['reshare'] != true) {
          return {'ok': false, 'error': 'proof_required', 'reshares': true};
        }
        rows.remove(row);
        return {'ok': true, 'itemId': 'restored', 'ties': {}, ...restoreReplyFields};
      case 'group_recovery_purge_expired':
      case 'group_recovery_purge_all':
      case 'group_recovery_purge':
        final before = rows.length;
        if (!filesPending && filesFailed != true) {
          rows.removeWhere((row) => switch (method) {
            'group_recovery_purge_all' => true,
            'group_recovery_purge' => row['key'] == args['id'],
            _ => _expired(row) && row['announced'] != false,
          });
        }
        return {'count': before - rows.length, 'files_pending': filesPending, 'files_failed': ?filesFailed};
      case 'group_early_expiry_status':
        return {'count': earlyCount, 'latestAt': earlyCount == 0 ? null : now().toIso8601String()};
      case 'group_early_expiry_mark_seen':
        earlyCount = 0;
        return {'ok': true};
      default:
        throw StateError('Unexpected engine method $method');
    }
  }
}
