import 'dart:convert';
import 'dart:io';

import 'package:cache/notebook/notebook_model.dart';
import 'package:cache/notebook/templates_model.dart';
import 'package:cache/notebook/vcard.dart';
import 'package:flutter_test/flutter_test.dart';

Templates _templates() => Templates.parse(File('assets/notebook/templates.json').readAsStringSync(), File('assets/notebook/starters.json').readAsStringSync());

/// The Contacts definition as a saved notebook has it: its fields with ids f1 to f4.
NotebookDef _def() {
  final d = _templates().byId('contacts')!.def;
  return d.copyWith(fields: [for (var i = 0; i < d.fields.length; i++) LogField(fid: 'f${i + 1}', label: d.fields[i].label, type: d.fields[i].type)]);
}

NbEntry _entry({String? title, String? body, Map<String, dynamic> values = const {}}) =>
    NbEntry(id: 'e1', notebookId: 'n1', occurredAt: '2026-12-24T09:00:00-07:00', title: title, body: body, values: values);

void main() {
  group('the Contacts template', () {
    test('parses, is among the built-in templates, and has the four text fields', () {
      final t = _templates();
      expect(t.notebooks.map((x) => x.id), containsAll(['journal', 'log', 'notes', 'places', 'repeaters', 'contacts']));
      final c = t.byId('contacts')!;
      expect(c.name, 'Contacts');
      expect(c.template, 'contacts');
      expect(c.def.visible.map((f) => (f.label, f.type)), [
        ('Phone', FieldType.text),
        ('Email', FieldType.text),
        ('Call sign', FieldType.text),
        ('Address', FieldType.text),
      ]);
      expect((c.map, c.def.sort, c.def.icon, c.count(1), c.count(3)), (false, NotebookSort.recent, 'contact', '1 contact', '3 contacts'));
      expect(c.description, isNotEmpty);
      expect(c.def.visible.map((f) => f.format), ['tel', 'email', null, null]);
      expect(c.ref, 'templates/contacts@1');
    });

    test('every built-in template has a unique id', () {
      final ids = _templates().notebooks.map((x) => x.id).toList();
      expect(ids.toSet().length, ids.length);
    });
  });

  group('writing', () {
    test('vCard 3.0 with CRLF line endings and the expected properties', () {
      final s = writeVCard(const VCardData(
        name: 'Ada Lovelace',
        phones: ['+1 208 555 0100'],
        emails: ['ada@example.org'],
        callSign: 'W7ADA',
        addresses: ['12 Main St, Burley ID'],
        note: 'Net control',
      ));
      expect(s.split('\r\n'), [
        'BEGIN:VCARD',
        'VERSION:3.0',
        'FN:Ada Lovelace',
        'N:Lovelace;Ada;;;',
        'TEL:+1 208 555 0100',
        'EMAIL:ada@example.org',
        r'ADR:;;12 Main St\, Burley ID;;;;',
        'X-CALLSIGN:W7ADA',
        'NOTE:Net control',
        'END:VCARD',
        '',
      ]);
      expect(s.replaceAll('\r\n', '').contains('\n'), isFalse);
    });

    test('empty fields are left out, FN and N stay', () {
      final s = writeVCard(const VCardData(name: 'Cher'));
      expect(s, 'BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Cher\r\nN:Cher;;;;\r\nEND:VCARD\r\n');
    });

    test('backslash, comma, semicolon and new lines are escaped', () {
      expect(vCardEscape('a\\b,c;d\ne\r\nf'), r'a\\b\,c\;d\ne\nf');
      expect(vCardUnescape(r'a\\b\,c\;d\ne\Nf'), 'a\\b,c;d\ne\nf');
      final s = writeVCard(const VCardData(name: 'A', note: 'one, two; three\\four\nfive'));
      expect(s, contains(r'NOTE:one\, two\; three\\four\nfive'));
    });

    test('a long line is folded at 75 octets, never inside a character, and unfolds back', () {
      final long = 'Note ${'é' * 120} ${'x' * 100}';
      final s = writeVCard(VCardData(name: 'Folded', note: long));
      for (final line in s.split('\r\n')) {
        expect(utf8.encode(line).length, lessThanOrEqualTo(75), reason: line);
      }
      expect(s, contains('\r\n '));
      expect(parseVCards(s).single.note, long);
    });

    test('a line of exactly 75 octets is not folded, one of 76 is', () {
      expect(vCardFold('A' * 75), 'A' * 75);
      expect(vCardFold('A' * 76), '${'A' * 75}\r\n A');
    });

    test('several cards in one file', () {
      final s = writeVCards(const [VCardData(name: 'One'), VCardData(name: 'Two')]);
      expect('BEGIN:VCARD'.allMatches(s).length, 2);
      expect(parseVCards(s).map((c) => c.name), ['One', 'Two']);
    });
  });

  group('reading', () {
    test('round trip of everything', () {
      const c = VCardData(
        name: 'Zoë O\'Neil; Jr., "the third"',
        phones: ['208-555-0101', '+1 (208) 555-0102'],
        emails: ['z@example.org'],
        callSign: 'KX7ZZZ',
        addresses: ['1 Road\nBoise, ID 83702'],
        note: 'Line one\nLine two, with a comma; and a semicolon \\ backslash',
      );
      expect(parseVCards(writeVCard(c)), [c]);
    });

    test('vCard 4.0 with TYPE parameters, groups, tel: URIs and structured names and addresses', () {
      const text = 'BEGIN:VCARD\n'
          'VERSION:4.0\n'
          'N:Hopper;Grace;Brewster;Rear Admiral;\n'
          'item1.TEL;TYPE=work,voice;VALUE=uri:tel:+1-555-0100\n'
          'item1.X-ABLabel:Office\n'
          'TEL;TYPE="cell":555-0199\n'
          'EMAIL;TYPE=home;PREF=1:grace@example.org\n'
          'ADR;TYPE=home:;;1 Navy Way;Arlington;VA;22202;USA\n'
          'NOTE:Compiler\\, COBOL\n'
          'END:VCARD\n';
      final c = parseVCards(text).single;
      expect(c.name, 'Rear Admiral Grace Brewster Hopper');
      expect(c.phones, ['+1-555-0100', '555-0199']);
      expect(c.emails, ['grace@example.org']);
      expect(c.addresses, ['1 Navy Way, Arlington, VA, 22202, USA']);
      expect(c.note, 'Compiler, COBOL');
      expect(c.callSign, '');
    });

    test('FN wins over N, and the call sign is read', () {
      final c = parseVCards('BEGIN:VCARD\r\nVERSION:3.0\r\nN:Doe;J;;;\r\nFN:Jay Doe\r\nX-CALLSIGN:N0CALL\r\nEND:VCARD\r\n').single;
      expect((c.name, c.callSign), ('Jay Doe', 'N0CALL'));
    });

    test('several cards, in order, with other text around them', () {
      const text = 'junk\n'
          'BEGIN:VCARD\nVERSION:3.0\nFN:First\nEND:VCARD\n'
          '\n'
          'begin:vcard\nversion:4.0\nfn:Second\nend:vcard\n'
          'BEGIN:VCARD\nVERSION:3.0\nEND:VCARD\n'
          'BEGIN:VCARD\nVERSION:3.0\nFN:Third\nEND:VCARD\n';
      expect(parseVCards(text).map((c) => c.name), ['First', 'Second', 'Third']);
    });

    test('unknown properties, photos and extensions are ignored', () {
      const text = 'BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Pat\r\nORG:Acme\r\nTITLE:Boss\r\nBDAY:1990-01-01\r\n'
          'PHOTO;ENCODING=b;TYPE=JPEG:/9j/4AAQSkZJRgABAQEASABIAAD\r\n  more\r\nX-CUSTOM:whatever\r\nURL:https://example.org\r\n'
          'TEL:555\r\nEND:VCARD\r\n';
      final c = parseVCards(text).single;
      expect(c, const VCardData(name: 'Pat', phones: ['555']));
    });

    test('folded lines are unfolded, with tab or space, LF or CRLF', () {
      final c = parseVCards('BEGIN:VCARD\r\nFN:Very Long\r\n  Name\r\nNOTE:abc\r\n\tdef\r\nEND:VCARD\r\n').single;
      expect(c.name, 'Very Long Name');
      expect(c.note, 'abcdef');
      expect(parseVCards('BEGIN:VCARD\nFN:A\n B\nEND:VCARD').single.name, 'AB');
    });

    test('text with no card is an empty list', () {
      expect(parseVCards(''), isEmpty);
      expect(parseVCards('hello'), isEmpty);
      expect(parseVCards('BEGIN:VCARD\nFN:Never closed\n'), isEmpty);
    });
  });

  group('mapping to and from a Contacts entry', () {
    test('entry to card: title is the name, body the note, fields by label', () {
      final c = vCardFromEntry(
        _entry(title: ' Ada ', body: 'Met at the hamfest', values: {'f1': '555-0100', 'f2': 'ada@example.org', 'f3': 'W7ADA', 'f4': '1 Main St'}),
        _def(),
      );
      expect(c, const VCardData(name: 'Ada', phones: ['555-0100'], emails: ['ada@example.org'], callSign: 'W7ADA', addresses: ['1 Main St'], note: 'Met at the hamfest'));
    });

    test('an entry with nothing but a title, or nothing at all', () {
      expect(vCardFromEntry(_entry(title: 'Bob'), _def()), const VCardData(name: 'Bob'));
      expect(vCardFromEntry(_entry(), _def()).isEmpty, isTrue);
    });

    test('card to entry parts: several values are joined, empty ones are left out', () {
      final p = entryPartsFromVCard(
        const VCardData(name: 'Cy', phones: ['1', '2'], emails: ['a@b.c'], addresses: ['x', 'y']),
        _def(),
      );
      expect(p.title, 'Cy');
      expect(p.body, isNull);
      expect(p.values, {'f1': '1, 2', 'f2': 'a@b.c', 'f4': 'x, y'});
    });

    test('entry to .vcf to entry keeps every field', () {
      final def = _def();
      final e = _entry(
        title: 'Dee, "D" Smith',
        body: 'Line 1\nLine 2; ok',
        values: {'f1': '208-555-0100', 'f2': 'dee@example.org', 'f3': 'KX7DEE', 'f4': '9 Elm, Twin Falls\nID 83301'},
      );
      final back = parseVCards(writeVCard(vCardFromEntry(e, def))).single;
      final p = entryPartsFromVCard(back, def);
      expect(p.title, e.title);
      expect(p.body, e.body);
      expect(p.values, e.values);
    });

    test('several phones and emails in an entry are written as their own TEL and EMAIL lines', () {
      final c = vCardFromEntry(_entry(title: 'Cy', values: {'f1': '208-555-0100, 208-555-0101', 'f2': 'a@b.c, d@e.f', 'f4': '9 Elm, Twin Falls ID'}), _def());
      expect(c.phones, ['208-555-0100', '208-555-0101']);
      expect(c.emails, ['a@b.c', 'd@e.f']);
      expect(c.addresses, ['9 Elm, Twin Falls ID']); // the commas of one address do not split it
      final text = writeVCard(c);
      expect(RegExp(r'^TEL:', multiLine: true).allMatches(text).length, 2);
      expect(RegExp(r'^EMAIL:', multiLine: true).allMatches(text).length, 2);
      expect(text, contains('TEL:208-555-0101'));
      expect(text, contains('EMAIL:d@e.f'));
    });

    test('card with several phones and emails to entry to card keeps every value', () {
      final def = _def();
      const card = VCardData(name: 'Cy', phones: ['1', '2', '3'], emails: ['a@b.c', 'd@e.f'], addresses: ['9 Elm, Twin Falls ID']);
      final p = entryPartsFromVCard(parseVCards(writeVCard(card)).single, def);
      final again = parseVCards(writeVCard(vCardFromEntry(_entry(title: p.title, body: p.body, values: p.values), def))).single;
      expect(again.phones, ['1', '2', '3']);
      expect(again.emails, ['a@b.c', 'd@e.f']);
      expect(again.addresses, ['9 Elm, Twin Falls ID']);
    });

    test('a definition without the fields maps only the title and note', () {
      const bare = NotebookDef(name: 'Notes', fields: []);
      final c = vCardFromEntry(_entry(title: 'T', body: 'B', values: {'f1': 'x'}), bare);
      expect(c, const VCardData(name: 'T', note: 'B'));
      expect(entryPartsFromVCard(const VCardData(name: 'T', phones: ['1']), bare).values, isEmpty);
    });
  });
}
