import 'dart:convert';

/// An error from the search core: [code] is one of its stable codes (`bad_json`, `not_found`, `conflict`, `expired`,
/// `index_missing`, `index_stale`, `busy`, `unsupported`, `io`, `cancelled`, `no_space`, `damaged`, `not_configured`,
/// `fetch_failed`, `quota`, `key_missing`, `bad_response`, `auth_failed`, `otp_required`, `limit_exceeded`, `offline`,
/// `not_pdf`, `locked`, `embed`, `no_text`, `internal`).
class CacheSearchException implements Exception {
  const CacheSearchException(this.code, this.message, {this.needed, this.available, this.itemIds});

  factory CacheSearchException.fromWire(Map<dynamic, dynamic> error) {
    final items = error['items'];
    return CacheSearchException(
      (error['code'] ?? 'internal').toString(),
      (error['message'] ?? '').toString(),
      needed: error['needed'] is num ? (error['needed'] as num).toInt() : null,
      available: error['available'] is num ? (error['available'] as num).toInt() : null,
      itemIds: items is List ? List<String>.unmodifiable(items.whereType<String>()) : null,
    );
  }

  /// Reads the `{"code","message"}` JSON of cs_last_error (or of a job error). Anything else becomes an
  /// "internal" error that keeps the text.
  factory CacheSearchException.fromJson(String? json) {
    if (json == null) return const CacheSearchException('internal', 'The search core failed without a reason');
    try {
      final j = jsonDecode(json);
      if (j is Map && j['code'] is String) {
        return CacheSearchException.fromWire(j);
      }
    } catch (_) {}
    return CacheSearchException('internal', json);
  }

  final String code;
  final String message;

  /// For `no_space`: the bytes the work needs and those free, when the core says them.
  final int? needed;
  final int? available;

  /// For `contains_group_items`, the native IDs under the requested folder.
  final List<String>? itemIds;

  @override
  String toString() => message.isEmpty ? code : message;
}
