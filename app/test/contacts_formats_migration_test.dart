// The one-time migration that gives Contacts notebooks made before the "format" hint their tap-to-call and tap-to-email hints.
// It matches by the template (`contacts`) and the fields' creation ids (f1 to f4, all text), never by label.

import 'package:cache/notebook/notebook_model.dart';
import 'package:cache/notebook/notebook_state.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/notebook_fake.dart';

LogField _t(String label, {String? fid, String? format, FieldType type = FieldType.text}) => LogField(fid: fid, label: label, type: type, format: format);

/// A Contacts notebook as it was made before the hints: four plain text fields.
List<LogField> _old() => [_t('Phone'), _t('Email'), _t('Call sign'), _t('Address')];

Future<(NotebookState, FakeNotebookBackend)> _world() async {
  final backend = FakeNotebookBackend();
  final nb = fakeNotebook(backend);
  await nb.start();
  return (nb, backend);
}

Future<Notebook> _make(NotebookState nb, List<LogField> fields, {String template = 'contacts', String name = 'Contacts'}) =>
    nb.saveNotebook(template: template, def: NotebookDef(name: name, fields: fields), templateRef: 'templates/contacts@1');

List<String?> _formats(Notebook b) => [for (final f in b.def.fields) f.format];

void main() {
  test('applies once to a Contacts notebook made before the change', () async {
    final (nb, _) = await _world();
    final made = await _make(nb, _old());
    expect(_formats(made), [null, null, null, null]);
    expect(await nb.giveContactsFormats(), 1);
    expect(_formats(nb.notebook(made.id)!), ['tel', 'email', null, null]);
  });

  test('a second run changes nothing', () async {
    final (nb, backend) = await _world();
    final made = await _make(nb, _old());
    await nb.giveContactsFormats();
    final rev = (await nb.storedNotebook(made.id))!.rev;
    backend.calls.clear();
    expect(await nb.giveContactsFormats(), 0);
    expect(backend.calls.where((c) => c == 'notebook_save'), isEmpty);
    expect((await nb.storedNotebook(made.id))!.rev, rev);
  });

  test('a field moved, added, hidden or retyped leaves the whole notebook alone', () async {
    final (nb, _) = await _world();
    final moved = await _make(nb, [_t('Email', fid: 'f2'), _t('Phone', fid: 'f1'), _t('Call sign', fid: 'f3'), _t('Address', fid: 'f4')], name: 'Moved');
    final added = await _make(nb, [..._old(), _t('Pager')], name: 'Added');
    final retyped = await _make(nb, [_t('Phone'), _t('Email', type: FieldType.number), _t('Call sign'), _t('Address')], name: 'Retyped');
    final hidden = await _make(nb, [_t('Phone'), LogField(label: 'Email', type: FieldType.text, hidden: true), _t('Call sign'), _t('Address')], name: 'Hidden');
    expect(await nb.giveContactsFormats(), 0);
    for (final b in [moved, added, retyped, hidden]) {
      expect(_formats(nb.notebook(b.id)!).whereType<String>(), isEmpty, reason: b.def.name);
    }
  });

  test('a field that already has a format is left alone, the other one still gets its hint', () async {
    final (nb, _) = await _world();
    final made = await _make(nb, [_t('Phone', format: 'email'), _t('Email'), _t('Call sign'), _t('Address')]);
    expect(await nb.giveContactsFormats(), 1);
    expect(_formats(nb.notebook(made.id)!), ['email', 'email', null, null]);
  });

  test('a notebook that is not from the Contacts template is left alone, whatever its fields are called', () async {
    final (nb, _) = await _world();
    final log = await _make(nb, _old(), template: 'log', name: 'Look-alike');
    expect(await nb.giveContactsFormats(), 0);
    expect(_formats(nb.notebook(log.id)!), [null, null, null, null]);
  });

  test('the saved definition carries the formats and bumps the revision, so a sync sends them', () async {
    final (nb, _) = await _world();
    var changes = 0;
    final made = await _make(nb, _old());
    final before = (await nb.storedNotebook(made.id))!.rev;
    nb.onChanged = () => changes++;
    await nb.giveContactsFormats();
    final stored = (await nb.storedNotebook(made.id))!;
    expect(stored.rev, greaterThan(before));
    expect(changes, 1);
    expect(stored.def.toJson()['fields'], [
      {'fid': 'f1', 'label': 'Phone', 'type': 'text', 'format': 'tel'},
      {'fid': 'f2', 'label': 'Email', 'type': 'text', 'format': 'email'},
      {'fid': 'f3', 'label': 'Call sign', 'type': 'text'},
      {'fid': 'f4', 'label': 'Address', 'type': 'text'},
    ]);
    expect(stored.templateRef, 'templates/contacts@1');
  });

  test('start runs it, so an existing Contacts notebook has the hints when the app opens', () async {
    final backend = FakeNotebookBackend();
    final first = fakeNotebook(backend);
    final made = await _make(first, _old());
    final second = fakeNotebook(backend);
    await second.start();
    expect(_formats(second.notebook(made.id)!), ['tel', 'email', null, null]);
  });
}
