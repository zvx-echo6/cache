import 'dart:convert';

import 'notebook_model.dart';

/// vCard (.vcf) for the Contacts notebook: a writer for vCard 3.0 and a reader for 3.0 and 4.0. A machine format, so it is
/// parsed by hand. No screens use it yet.
///
/// One contact as the notebook keeps it: a name, the four fields and notes. A card may carry several phones, emails or
/// addresses; they are all kept here, and joined with ", " when they become one notebook field.
class VCardData {
  const VCardData({this.name = '', this.phones = const [], this.emails = const [], this.callSign = '', this.addresses = const [], this.note = ''});

  /// The formatted name (FN).
  final String name;
  final List<String> phones;
  final List<String> emails;

  /// X-CALLSIGN: the amateur radio call sign.
  final String callSign;

  /// Each address as one line of text (the card's parts joined with ", "), or as written when it was one block of text.
  final List<String> addresses;
  final String note;

  bool get isEmpty => name.isEmpty && phones.isEmpty && emails.isEmpty && callSign.isEmpty && addresses.isEmpty && note.isEmpty;

  @override
  bool operator ==(Object other) =>
      other is VCardData &&
      other.name == name &&
      other.callSign == callSign &&
      other.note == note &&
      _same(other.phones, phones) &&
      _same(other.emails, emails) &&
      _same(other.addresses, addresses);

  @override
  int get hashCode => Object.hash(name, callSign, note, Object.hashAll(phones), Object.hashAll(emails), Object.hashAll(addresses));

  @override
  String toString() => 'VCardData($name, $phones, $emails, $callSign, $addresses, $note)';

  static bool _same(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

const String _crlf = '\r\n';

/// Escapes a text value: backslash, comma, semicolon and line breaks (RFC 2426 section 4, RFC 6350 section 3.4).
String vCardEscape(String s) =>
    s.replaceAll('\\', r'\\').replaceAll(',', r'\,').replaceAll(';', r'\;').replaceAll('\r\n', r'\n').replaceAll('\n', r'\n').replaceAll('\r', r'\n');

/// Undoes [vCardEscape] (`\n` and `\N` are a line break; `\\`, `\,` and `\;` are the character; any other `\x` is `x`).
String vCardUnescape(String s) {
  if (!s.contains('\\')) return s;
  final out = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (c == '\\' && i + 1 < s.length) {
      final n = s[++i];
      out.write(n == 'n' || n == 'N' ? '\n' : n);
    } else {
      out.write(c);
    }
  }
  return out.toString();
}

/// Folds a content line to at most 75 octets (UTF-8) a line, the continuation lines starting with one space; never splits a
/// character. The result has no trailing line break.
String vCardFold(String line) {
  if (utf8.encode(line).length <= 75) return line;
  final out = StringBuffer();
  var used = 0;
  var limit = 75;
  for (final r in line.runes) {
    final ch = String.fromCharCode(r);
    final n = utf8.encode(ch).length;
    if (used + n > limit) {
      out.write(_crlf);
      out.write(' ');
      used = 1;
      limit = 75;
    }
    out.write(ch);
    used += n;
  }
  return out.toString();
}

/// One card as vCard 3.0, lines ending CRLF. FN and N are always written (a card needs them); empty values are left out.
String writeVCard(VCardData c) {
  final lines = <String>[
    'BEGIN:VCARD',
    'VERSION:3.0',
    'FN:${vCardEscape(c.name)}',
    'N:${_structuredName(c.name)}',
    for (final p in c.phones) if (p.isNotEmpty) 'TEL:${vCardEscape(p)}',
    for (final e in c.emails) if (e.isNotEmpty) 'EMAIL:${vCardEscape(e)}',
    // The address is one block of text: it goes in the street part (the third of the seven), so it comes back as it was.
    for (final a in c.addresses) if (a.isNotEmpty) 'ADR:;;${vCardEscape(a)};;;;',
    if (c.callSign.isNotEmpty) 'X-CALLSIGN:${vCardEscape(c.callSign)}',
    if (c.note.isNotEmpty) 'NOTE:${vCardEscape(c.note)}',
    'END:VCARD',
  ];
  return [for (final l in lines) '${vCardFold(l)}$_crlf'].join();
}

/// Several cards in one file.
String writeVCards(Iterable<VCardData> cards) => cards.map(writeVCard).join();

/// N is family;given;additional;prefix;suffix. A name is split at its last space (the last word is the family name); a one-word
/// name is the family name.
String _structuredName(String name) {
  final t = name.trim();
  final i = t.lastIndexOf(' ');
  final family = i < 0 ? t : t.substring(i + 1);
  final given = i < 0 ? '' : t.substring(0, i).trim();
  return '${vCardEscape(family)};${vCardEscape(given)};;;';
}

/// The cards of a .vcf text (vCard 2.1 to 4.0 as far as the properties below go). Properties it does not know are ignored; a
/// card with nothing in it is skipped; text with no card gives an empty list.
List<VCardData> parseVCards(String text) {
  final lines = _unfold(text);
  final cards = <VCardData>[];
  List<_Prop>? props;
  for (final line in lines) {
    final p = _parseLine(line);
    if (p == null) continue;
    if (p.name == 'BEGIN' && p.value.trim().toUpperCase() == 'VCARD') {
      props = [];
    } else if (p.name == 'END' && p.value.trim().toUpperCase() == 'VCARD') {
      if (props != null) {
        final c = _card(props);
        if (!c.isEmpty) cards.add(c);
      }
      props = null;
    } else {
      props?.add(p);
    }
  }
  return cards;
}

/// The lines of [text] with folded lines joined (a line starting with a space or tab continues the one before it) and blank
/// lines dropped.
List<String> _unfold(String text) {
  final raw = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
  final out = <String>[];
  for (final l in raw) {
    if ((l.startsWith(' ') || l.startsWith('\t')) && out.isNotEmpty) {
      out[out.length - 1] += l.substring(1);
    } else {
      out.add(l);
    }
  }
  return [
    for (final l in out)
      if (l.trim().isNotEmpty) l
  ];
}

class _Prop {
  _Prop(this.name, this.params, this.value);

  final String name;

  /// Parameter names (upper case) to their values.
  final Map<String, List<String>> params;
  final String value;
}

/// `[group.]NAME[;PARAM=a,b;PARAM2="x;y"]:value`, or null for a line with no colon.
_Prop? _parseLine(String line) {
  var inQuote = false;
  var colon = -1;
  for (var i = 0; i < line.length; i++) {
    final c = line[i];
    if (c == '"') {
      inQuote = !inQuote;
    } else if (c == ':' && !inQuote) {
      colon = i;
      break;
    }
  }
  if (colon < 0) return null;
  final head = _splitUnquoted(line.substring(0, colon), ';');
  var name = head.first.trim().toUpperCase();
  final dot = name.indexOf('.');
  if (dot >= 0) name = name.substring(dot + 1);
  final params = <String, List<String>>{};
  for (final raw in head.skip(1)) {
    final eq = raw.indexOf('=');
    final key = (eq < 0 ? 'TYPE' : raw.substring(0, eq)).trim().toUpperCase();
    final val = eq < 0 ? raw : raw.substring(eq + 1);
    params.putIfAbsent(key, () => []).addAll([for (final v in _splitUnquoted(val, ',')) v.trim().replaceAll('"', '').toUpperCase()]);
  }
  return _Prop(name, params, line.substring(colon + 1));
}

List<String> _splitUnquoted(String s, String sep) {
  final out = <String>[];
  var inQuote = false;
  var start = 0;
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (c == '"') {
      inQuote = !inQuote;
    } else if (c == sep && !inQuote) {
      out.add(s.substring(start, i));
      start = i + 1;
    }
  }
  out.add(s.substring(start));
  return out;
}

/// Splits a structured value (N, ADR) at its unescaped semicolons and unescapes each part.
List<String> _parts(String v) {
  final out = <String>[];
  final cur = StringBuffer();
  for (var i = 0; i < v.length; i++) {
    final c = v[i];
    if (c == '\\' && i + 1 < v.length) {
      cur.write(c);
      cur.write(v[++i]);
    } else if (c == ';') {
      out.add(vCardUnescape(cur.toString()));
      cur.clear();
    } else {
      cur.write(c);
    }
  }
  out.add(vCardUnescape(cur.toString()));
  return out;
}

String _uri(String v) {
  final t = v.trim();
  return t.toLowerCase().startsWith('tel:') || t.toLowerCase().startsWith('mailto:') ? t.substring(t.indexOf(':') + 1) : t;
}

VCardData _card(List<_Prop> props) {
  var fn = '';
  var nameFromN = '';
  var callSign = '';
  final note = <String>[];
  final phones = <String>[];
  final emails = <String>[];
  final addresses = <String>[];
  for (final p in props) {
    switch (p.name) {
      case 'FN':
        if (fn.isEmpty) fn = vCardUnescape(p.value).trim();
      case 'N':
        if (nameFromN.isEmpty) {
          final n = _parts(p.value);
          String at(int i) => i < n.length ? n[i].trim() : '';
          // family;given;additional;prefix;suffix -> prefix given additional family suffix
          nameFromN = [at(3), at(1), at(2), at(0), at(4)].where((s) => s.isNotEmpty).join(' ');
        }
      case 'TEL':
        final v = _uri(vCardUnescape(p.value)).trim();
        if (v.isNotEmpty) phones.add(v);
      case 'EMAIL':
        final v = _uri(vCardUnescape(p.value)).trim();
        if (v.isNotEmpty) emails.add(v);
      case 'ADR':
        // PO box; extended; street; locality; region; postal code; country
        final a = _parts(p.value).map((s) => s.trim()).where((s) => s.isNotEmpty).join(', ');
        if (a.isNotEmpty) addresses.add(a);
      case 'X-CALLSIGN':
        if (callSign.isEmpty) callSign = vCardUnescape(p.value).trim();
      case 'NOTE':
        final v = vCardUnescape(p.value).trim();
        if (v.isNotEmpty) note.add(v);
    }
  }
  return VCardData(name: fn.isNotEmpty ? fn : nameFromN, phones: phones, emails: emails, callSign: callSign, addresses: addresses, note: note.join('\n'));
}

// ---- The Contacts notebook ----

/// The labels of the Contacts template's fields (templates.json).
const String kContactPhone = 'Phone';
const String kContactEmail = 'Email';
const String kContactCallSign = 'Call sign';
const String kContactAddress = 'Address';

String? _fid(NotebookDef def, String label) {
  for (final f in def.fields) {
    if (!f.hidden && f.fid != null && f.label.toLowerCase() == label.toLowerCase()) return f.fid;
  }
  return null;
}

String _value(NbEntry e, NotebookDef def, String label) {
  final fid = _fid(def, label);
  final v = fid == null ? null : e.values[fid];
  return v is String ? v.trim() : '';
}

/// The items of a Phone or Email field: [entryPartsFromVCard] joins several with ", ", so they are split at the commas (neither a
/// number nor an email holds one). Empty items are dropped.
List<String> _items(String joined) => [for (final p in joined.split(',')) if (p.trim().isNotEmpty) p.trim()];

/// A Contacts-notebook entry as a card: its title is the name, its body the note, and the Phone, Email, Call sign and Address
/// fields (found by label in [def], a saved notebook's definition) the rest. Several phones or emails (joined with ", ")
/// each become their own TEL or EMAIL line. An address stays one block, because an address holds commas itself. An untitled entry gives an empty name.
VCardData vCardFromEntry(NbEntry e, NotebookDef def) {
  final phone = _value(e, def, kContactPhone);
  final email = _value(e, def, kContactEmail);
  final address = _value(e, def, kContactAddress);
  return VCardData(
    name: (e.title ?? '').trim(),
    phones: _items(phone),
    emails: _items(email),
    callSign: _value(e, def, kContactCallSign),
    addresses: address.isEmpty ? const [] : [address],
    note: (e.body ?? '').trim(),
  );
}

/// What a card gives a Contacts-notebook entry: the [title], the [body] (null when there is no note) and the field [values]
/// by field id (from [def], a saved notebook's definition). Several phones, emails or addresses are joined with ", ". Fields
/// the card has nothing for are left out.
({String title, String? body, Map<String, dynamic> values}) entryPartsFromVCard(VCardData c, NotebookDef def) {
  final values = <String, dynamic>{};
  void put(String label, String v) {
    final fid = _fid(def, label);
    if (fid != null && v.isNotEmpty) values[fid] = v;
  }

  put(kContactPhone, c.phones.join(', '));
  put(kContactEmail, c.emails.join(', '));
  put(kContactCallSign, c.callSign);
  put(kContactAddress, c.addresses.join(', '));
  return (title: c.name, body: c.note.isEmpty ? null : c.note, values: values);
}
