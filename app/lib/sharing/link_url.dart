import 'dart:convert';

/// The link a device's link-code QR carries, and how an incoming link is read back. The form lives only here.
///
/// The link is `cachelink://link/<payload>`. The payload is in the path, never the host: hosts are case-insensitive, and a
/// camera or a browser may lowercase one, which would damage a payload. The scheme and the host ("link") are matched without
/// regard to case; the payload keeps its case.
///
/// Phase 1 payload: the link code the app shows, `CACHE1-<Base32>` (builds before 55) or the short `CACHE-XXXX-XXXX-…` (build 55:
/// 34 base32 characters in groups of four), unchanged. Its characters are A to Z, 2 to 7 and the
/// hyphen, all unreserved in an address, so it needs no escaping and the link carries exactly the code the person could type.
/// The code is Base32 (case-insensitive), so even a payload whose case was changed still decodes in the core.
/// `cachelink:<payload>` (no slashes, no host) is accepted too.

/// Short code (the form the engine makes now): `CACHE-` and groups of four letters and digits split by dashes, for example
/// `CACHE-7KQF-M2XD-P4WN-R7TA-H3JC-V6YB-Q5LE-W2FS-ZQ`. The link is `cachelink://link/CACHE-7KQF-...`, dashes kept (the engine ignores
/// case, spaces and dashes, so it reads the same with or without them; kept, the link is what the person sees under the QR).
/// A long `CACHE1-` code still works the same way.

/// The scheme registered with the phone (AndroidManifest.xml, Info.plist).
const kLinkScheme = 'cachelink';

/// What comes before the payload in the link a device shows.
const kLinkPrefix = '$kLinkScheme://link/';

/// A group invite link may carry the group's name after the code as `?n=<name>` (UTF-8, URL-encoded, at most [kLinkNameMaxBytes] bytes).
/// Builds before this read a link by cutting everything from the first `?` or `#`, so they take such a link as the plain code; the typed
/// code never carries a name.
const kLinkNameKey = 'n';
const kLinkNameMaxBytes = 64;

/// A group invite link and QR also carry the invite's anchor (`group_invite_code`'s `anchor`: the 32-hex group id and the 64-hex hash
/// of its member list) as `a=<anchor>`, which the joining device gives back to `group_join_code` so that it takes only that group.
/// Builds before this cut at the first `?`, so they still read the plain code. A typed code carries no anchor.
const kLinkAnchorKey = 'a';
final _anchor = RegExp(r'^[0-9a-fA-F]{96}$');

/// [anchor] when it has the anchor's form (96 hex characters), lowercased; else null.
String? cleanAnchor(String? anchor) {
  final a = (anchor ?? '').trim();
  return _anchor.hasMatch(a) ? a.toLowerCase() : null;
}

/// [name] cut to at most [kLinkNameMaxBytes] bytes of UTF-8 on a character boundary, trimmed.
String clipLinkName(String? name) {
  final t = (name ?? '').replaceAll(_displayControls, ' ').trim();
  if (utf8.encode(t).length <= kLinkNameMaxBytes) return t;
  final out = StringBuffer();
  var bytes = 0;
  for (final r in t.runes) {
    final c = String.fromCharCode(r);
    final n = utf8.encode(c).length;
    if (bytes + n > kLinkNameMaxBytes) break;
    bytes += n;
    out.write(c);
  }
  return out.toString().trim();
}

/// The longest payload read. A code is at most about 1,100 characters (a computer with many addresses); anything longer is
/// refused before it is decoded.
const kLinkMaxPayload = 2048;

/// The two messages the sync engine already gives for a code it cannot read (cache_sync, `decode_code`).
const kNotACode = 'this is not a Cache link code';
const kDamagedCode = 'the link code is damaged';

/// What the engine's `kind` is for a code made by a newer Cache (`CACHE2-` and up), and what the person is told for it.
const kNewerCodeKind = 'link_code_newer';
const kNewerCode = 'This link code is from a newer Cache; update Cache here and try again.';

/// Thrown for a link or code that cannot be read; [message] is the person-facing text.
class BadLinkCode implements Exception {
  const BadLinkCode(this.message, {this.newer = false});

  /// For a code made by a newer Cache.
  const BadLinkCode.newer() : this(kNewerCode, newer: true);
  final String message;

  /// True when the code is from a newer Cache (not damaged, not something else).
  final bool newer;

  @override
  String toString() => message;
}

/// Whether [code] is a short link code (`CACHE-`, then groups; not the `CACHE1-` form). Case, spaces and dashes do not matter, as in the engine.
bool isShortLinkCode(String code) => RegExp(r'^CACHE-[A-Z0-9-]+$').hasMatch(code.replaceAll(RegExp(r'\s'), '').toUpperCase());

/// The Reticulum destination embedded in a valid short device code, as lower-case hex; null for other codes.
String? shortLinkDestination(String code) {
  final body = code.replaceAll(RegExp(r'[\s-]'), '').toUpperCase();
  if (body.length != 39 || !body.startsWith('CACHE')) return null;
  try {
    if (decodeLinkCode(code).id.isNotEmpty) return null;
  } on BadLinkCode {
    return null;
  }
  final bytes = _base32(body.substring('CACHE'.length));
  if (bytes == null || bytes.length != 21) return null;
  return bytes.take(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// Whether [code] is a group invite code rather than a device link code. Both start `CACHE-`; the body tells them apart: a group
/// invite is 16 base32 characters (a 10 byte destination prefix and secret), or 20 with the fifth group the engine adds to check the
/// group (CACHE-XXXX-XXXX-XXXX-XXXX-YYYY); a device link code is 34 (cache_sync, `SHORT_LEN`).
bool isGroupInviteCode(String code) => _groupBody(code) != null;

/// The link to show in a QR and to share, for [code] (a short `CACHE-…` or a long `CACHE1-…` link code), with a group invite's name
/// and anchor when given.
String buildLinkUrl(String code, {String? groupName, String? anchor}) {
  final base = '$kLinkPrefix${code.replaceAll(RegExp(r'\s'), '')}';
  final n = clipLinkName(groupName);
  final a = cleanAnchor(anchor);
  final query = [if (n.isNotEmpty) '$kLinkNameKey=${Uri.encodeQueryComponent(n)}', if (a != null) '$kLinkAnchorKey=$a'];
  return query.isEmpty ? base : '$base?${query.join('&')}';
}

/// The group name a link carries (see [kLinkNameKey]); null when it carries none, or [text] is a bare code.
String? linkGroupNameFrom(String text) {
  final n = clipLinkName(_linkQuery(text)?[kLinkNameKey]);
  return n.isEmpty ? null : n;
}

/// The anchor a group invite link carries (see [kLinkAnchorKey]); null when it carries none, or [text] is a bare code.
String? linkAnchorFrom(String text) => cleanAnchor(_linkQuery(text)?[kLinkAnchorKey]);

Map<String, String>? _linkQuery(String text) {
  final t = text.replaceAll(RegExp(r'\s'), '');
  final q = t.indexOf('?');
  if (q < 0) return null;
  var query = t.substring(q + 1);
  final h = query.indexOf('#');
  if (h >= 0) query = query.substring(0, h);
  try {
    return Uri.splitQueryString(query);
  } on Object {
    return null;
  }
}

final _payload = RegExp(r'^[A-Za-z0-9-]+$');

/// Whether [text] is a `cachelink:` link of either form.
bool isLinkUrl(String text) => text.trim().toLowerCase().startsWith('$kLinkScheme:');

/// The link code inside [text]: from a `cachelink://link/<payload>` or `cachelink:<payload>` link, or [text] itself (whitespace
/// removed) when it is not a link. Throws [BadLinkCode] for a link with no usable payload and for anything oversized.
String linkCodeFrom(String text) {
  var t = text.replaceAll(RegExp(r'\s'), '');
  if (t.length > kLinkMaxPayload + kLinkPrefix.length) throw const BadLinkCode(kNotACode);
  if (!isLinkUrl(t)) {
    if (t.length > kLinkMaxPayload) throw const BadLinkCode(kNotACode);
    return t;
  }
  t = t.substring(kLinkScheme.length + 1);
  if (t.startsWith('//')) {
    final rest = t.substring(2);
    final slash = rest.indexOf('/');
    // The host is "link", in any case; anything else is not our link.
    if (slash < 0 || rest.substring(0, slash).toLowerCase() != 'link') throw const BadLinkCode(kNotACode);
    t = rest.substring(slash + 1);
  }
  final cut = t.indexOf(RegExp(r'[?#]'));
  if (cut >= 0) t = t.substring(0, cut);
  if (t.contains('%')) {
    try {
      t = Uri.decodeComponent(t);
    } on Object {
      throw const BadLinkCode(kNotACode);
    }
  }
  if (t.endsWith('/')) t = t.substring(0, t.length - 1);
  if (t.isEmpty || t.length > kLinkMaxPayload || !_payload.hasMatch(t)) throw const BadLinkCode(kNotACode);
  return t;
}

/// What a link code says about its device, read without any connection (no network, no engine).
class LinkCodeInfo {
  const LinkCodeInfo({required this.id, required this.name});

  /// The device's key, as the engine writes it (the same text as a linked device's `id`).
  final String id;
  final String name;
}

const _b32 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

List<int>? _base32(String s) {
  final out = <int>[];
  var bits = 0, acc = 0;
  for (final c in s.toUpperCase().split('')) {
    final v = _b32.indexOf(c);
    if (v < 0) return null;
    acc = ((acc << 5) | v) & 0xFFFFFF;
    bits += 5;
    if (bits >= 8) {
      bits -= 8;
      out.add((acc >> bits) & 0xFF);
    }
  }
  return out;
}

/// The device a `CACHE1-` link code belongs to. Throws [BadLinkCode] with the engine's own messages when it is not one.
LinkCodeInfo decodeLinkCode(String code) {
  final s = code.replaceAll(RegExp(r'\s'), '').toUpperCase();
  if (!s.startsWith('CACHE1-') && s.startsWith('CACHE') && !RegExp(r'^CACHE\d+-').hasMatch(s)) {
    // A short code (build 55): `CACHE-` and 34 base32 characters, in groups of four; the prefix's dash may be missing. It names
    // no device the app can read (the engine knows the destination; the name and key come back in the pairing).
    final body = s.substring(5).replaceAll('-', '');
    if (body.length != 34 || _base32(body) == null) throw const BadLinkCode(kNotACode);
    return const LinkCodeInfo(id: '', name: '');
  }
  if (!s.startsWith('CACHE1-')) {
    // `CACHE<n>-` with n above 1 is made by a newer Cache; a number too big to read is newer too.
    final n = RegExp(r'^CACHE(\d+)-').firstMatch(s)?.group(1);
    if (n != null && (BigInt.parse(n) > BigInt.one)) throw const BadLinkCode.newer();
    throw const BadLinkCode(kNotACode);
  }
  final bytes = _base32(s.substring(7));
  if (bytes == null) throw const BadLinkCode(kDamagedCode);
  try {
    final j = jsonDecode(utf8.decode(bytes)) as Map;
    final a = j['a'];
    final id = a is Map ? a['id'] : null;
    if (id is! String || id.isEmpty || j['t'] is! String) throw const BadLinkCode(kDamagedCode);
    return LinkCodeInfo(id: id, name: j['n'] is String ? j['n'] as String : '');
  } on FormatException {
    throw const BadLinkCode(kDamagedCode);
  } on TypeError {
    throw const BadLinkCode(kDamagedCode);
  }
}

const _groupInvitePath = 'https://cached.info/join';
const groupInvitePrefix = '$_groupInvitePath#';
const _inviteHeaderBytes = 3;
const _inviteCodeBytes = 10;
const _inviteAnchorBytes = 48;
const _inviteRequiredBytes = _inviteHeaderBytes + _inviteCodeBytes + _inviteAnchorBytes;
final _inviteFragment = RegExp(r'^[A-Za-z0-9_-]{82,167}$');
final _urlScheme = RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:');
final _groupCode = RegExp(r'^CACHE([A-Z2-7]{16}(?:[A-Z2-7]{4})?)$');
final _displayControls = RegExp(r'[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+', unicode: true);

/// An untrusted invite. Keep the code and anchor together through submission.
class GroupInviteLink {
  const GroupInviteLink({required this.code, this.anchor, this.name});

  final String code;
  final String? anchor;
  final String? name;
}

String _groupCodeFromBody(String body) =>
    'CACHE-${[for (var i = 0; i < body.length; i += 4) body.substring(i, i + 4)].join('-')}';

String? _groupBody(String code) {
  if (code.length > kLinkMaxPayload) return null;
  return _groupCode.firstMatch(code.replaceAll(RegExp(r'[\s-]'), '').toUpperCase())?.group(1);
}

String? _inviteName(String? hint) {
  final name = clipLinkName(hint);
  return name.isEmpty ? null : name;
}

String _inviteBase64(List<int> bytes) => base64UrlEncode(bytes).replaceAll('=', '');

/// The v1 wire form includes all 20 tag bits and the entire roster anchor.
String? buildGroupInviteUrl(String code, {required String? anchor, String? groupName}) {
  final body = _groupBody(code);
  final fullAnchor = cleanAnchor(anchor);
  if (body == null || body.length != 20 || fullAnchor == null) return null;
  var header = 1;
  for (final char in body.substring(16).split('')) {
    header = (header << 5) | _b32.indexOf(char);
  }
  final bytes = [
    header >> 16,
    (header >> 8) & 255,
    header & 255,
    ..._base32(body.substring(0, 16))!,
    for (var i = 0; i < fullAnchor.length; i += 2) int.parse(fullAnchor.substring(i, i + 2), radix: 16),
    ...utf8.encode(_inviteName(groupName) ?? ''),
  ];
  return '$groupInvitePrefix${_inviteBase64(bytes)}';
}

GroupInviteLink _decodeGroupInviteUrl(String text) {
  const bad = BadLinkCode('This group invite link is damaged. Ask for a fresh invite.');
  if (text == _groupInvitePath || text.length > groupInvitePrefix.length + 167) throw bad;
  final fragment = text.substring(groupInvitePrefix.length);
  if (!_inviteFragment.hasMatch(fragment)) throw bad;
  try {
    final bytes = base64Url.decode(base64Url.normalize(fragment));
    if (bytes.length < _inviteRequiredBytes ||
        bytes.length > _inviteRequiredBytes + kLinkNameMaxBytes ||
        _inviteBase64(bytes) != fragment ||
        bytes[0] >> 4 != 1) {
      throw bad;
    }
    final body = StringBuffer();
    var accumulator = 0;
    var bits = 0;
    for (final byte in bytes.getRange(_inviteHeaderBytes, _inviteHeaderBytes + _inviteCodeBytes)) {
      accumulator = (accumulator << 8) | byte;
      bits += 8;
      while (bits >= 5) {
        bits -= 5;
        body.write(_b32[(accumulator >> bits) & 31]);
      }
      accumulator &= (1 << bits) - 1;
    }
    final tag = ((bytes[0] & 15) << 16) | (bytes[1] << 8) | bytes[2];
    for (var shift = 15; shift >= 0; shift -= 5) {
      body.write(_b32[(tag >> shift) & 31]);
    }
    return GroupInviteLink(
      code: _groupCodeFromBody(body.toString()),
      anchor: bytes.getRange(_inviteHeaderBytes + _inviteCodeBytes, _inviteRequiredBytes)
          .map((byte) => byte.toRadixString(16).padLeft(2, '0')).join(),
      name: _inviteName(utf8.decode(bytes.sublist(_inviteRequiredBytes))),
    );
  } on FormatException {
    throw bad;
  }
}

/// Null for device links and ordinary text. A damaged, recognized group invite throws.
GroupInviteLink? groupInviteFrom(String text) {
  final input = text.trim();
  // Match the spelling before a URI parser can normalize the authority or path.
  if (input == _groupInvitePath || input.startsWith(groupInvitePrefix)) return _decodeGroupInviteUrl(input);
  final legacy = isLinkUrl(text);
  if (!legacy && _urlScheme.hasMatch(input)) throw const BadLinkCode(kNotACode);
  if (text.length > kLinkMaxPayload + kLinkPrefix.length) return null;

  final String code;
  try {
    code = legacy ? linkCodeFrom(text) : text;
  } on BadLinkCode {
    // An unreadable legacy payload cannot be classified as a group code. Sharing still says why it cannot be read.
    return null;
  }
  final body = _groupBody(code);
  if (body == null) {
    final compact = code.replaceAll(RegExp(r'[\s-]'), '').toUpperCase();
    if (isShortLinkCode(code) && (compact.length == 21 || compact.length == 25)) {
      throw const BadLinkCode('This group invite code is damaged. Ask for a fresh invite.');
    }
    return null;
  }

  String? anchor;
  if (legacy) {
    final query = text.split('#').first;
    final start = query.indexOf('?');
    if (start >= 0) {
      for (final field in query.substring(start + 1).split('&')) {
        final equal = field.indexOf('=');
        final key = equal < 0 ? field : field.substring(0, equal);
        if (_decodeLegacyQueryPart(key) != kLinkAnchorKey) continue;
        final raw = equal < 0 ? null : _decodeLegacyQueryPart(field.substring(equal + 1));
        if (anchor != null || raw == null || !_anchor.hasMatch(raw)) {
          throw const BadLinkCode('This group invite has a damaged roster anchor. Ask for a fresh invite.');
        }
        anchor = raw.toLowerCase();
      }
    }
  }
  return GroupInviteLink(code: _groupCodeFromBody(body), anchor: anchor, name: legacy ? _inviteName(linkGroupNameFrom(text)) : null);
}

String? _decodeLegacyQueryPart(String text) {
  try {
    return Uri.decodeQueryComponent(text);
  } on FormatException {
    return null;
  } on ArgumentError {
    return null;
  }
}
