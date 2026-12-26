import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../notebook/notebook_model.dart';
import '../notebook/notebook_state.dart';
import '../notebook/notebook_text.dart';
import '../notebook/sync/formats.dart';
import '../notebook/templates.dart';
import '../notebook/vcard.dart';
import '../platform/app_log.dart' show logError;
import '../screens/notebooks/places_screen.dart' show importPlacesInto;
import 'file_inbox.dart';
import 'imported_bar.dart';

/// What Cache does with a file another app opened in it. One value per kind; a new kind (a contact card, say) is one more value
/// here, one more line in [incomingKindOf] and one more case in [openIncomingFile]'s switch.
enum IncomingKind {
  /// A GPX file: tracks (`trk`) become tracks, waypoints become places.
  gpx,

  /// A KML or KMZ file: its points become places.
  kml,

  /// A Markdown note: one new entry in the Notes notebook.
  markdown,

  /// A vCard file: each card becomes a contact in the Contacts notebook.
  vcard,
}

const String kCantOpenFile = "Cache can't open this file.";

/// The kind of file [name] is, by its extension; a name with no known extension is told by what the file starts with ([head], the
/// first bytes). Null: Cache does not know the file. A file format check, not a reading of what a person wrote.
IncomingKind? incomingKindOf(String name, List<int> head) {
  final dot = name.lastIndexOf('.');
  final ext = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  switch (ext) {
    case 'gpx':
      return IncomingKind.gpx;
    case 'kml' || 'kmz':
      return IncomingKind.kml;
    case 'md' || 'markdown':
      return IncomingKind.markdown;
    case 'vcf' || 'vcard':
      return IncomingKind.vcard;
  }
  if (ext.isNotEmpty) return null;
  final start = latin1.decode(head.take(1024).toList(), allowInvalid: true).toLowerCase();
  if (start.contains('<gpx')) return IncomingKind.gpx;
  if (start.contains('<kml')) return IncomingKind.kml;
  if (start.trimLeft().startsWith('begin:vcard')) return IncomingKind.vcard;
  return null;
}

/// Opens a file that came in from another app: imports it with Cache's own importers and says what happened in a snackbar, with
/// Show and Undo. A file Cache does not know or cannot read gets "Cache can't open this file." and nothing else; no dialog.
///
/// [templates] gives the notebook templates (for making the Notes notebook); [onShowList] opens a notebook, [onOpenTrack] a track,
/// [onOpenEntry] an entry.
Future<void> openIncomingFile(
  BuildContext context,
  IncomingFile file, {
  required NotebookState nb,
  required DateTime Function() now,
  Future<Templates> Function()? templates,
  void Function(String notebookId)? onShowList,
  ValueChanged<NbEntry>? onOpenTrack,
  ValueChanged<NbEntry>? onOpenEntry,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  // A file opened after another replaces the earlier file's line (its Undo is for that file only while it shows).
  messenger.removeCurrentSnackBar();
  // The screen that began this may be gone by the time a line is due (the phone can replace it while the file is read), and a
  // gone messenger throws; the line goes to a messenger that is live now. A line that cannot be shown is logged, never thrown.
  void say(String text) {
    final m = liveMessenger(messenger);
    if (m == null) return logError('Open in Cache: no screen to show a line on');
    try {
      m
        ..removeCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(text)));
    } catch (e, s) {
      logError('Open in Cache: could not show a line', error: e, stack: s);
    }
  }

  try {
    if (file.path.isEmpty) return say(kCantOpenFile);
    final copy = File(file.path);
    try {
      // A file that opens Cache from closed arrives before the notebook list has been read. Handled then, it would see no notebooks
      // and make new ones (a notebook named after the file, a second "Notes"). It waits for the first load, as a warm open never has to.
      if (nb.loading) await nb.start();
      IncomingKind? kind;
      try {
        final f = await copy.open();
        try {
          kind = incomingKindOf(file.name, await f.read(1024));
        } finally {
          await f.close();
        }
      } on FileSystemException {
        return say(kCantOpenFile);
      }
      if (!context.mounted) return;
      switch (kind) {
        case null:
          say(kCantOpenFile);
        case IncomingKind.gpx || IncomingKind.kml:
          await _importPlaces(context, file, nb: nb, now: now, onShowList: onShowList, onOpenTrack: onOpenTrack);
        case IncomingKind.markdown:
          await _importNote(context, messenger, file, nb: nb, now: now, templates: templates ?? loadTemplates, onOpenEntry: onOpenEntry);
        case IncomingKind.vcard:
          await _importContacts(context, messenger, file, nb: nb, now: now, templates: templates ?? loadTemplates, onShowList: onShowList);
      }
    } finally {
      // The copy has been read; the phone's cache folder does not keep it.
      try {
        if (await copy.exists()) await copy.parent.delete(recursive: true);
      } on FileSystemException {
        // Left for the phone to clear.
      }
    }
  } catch (e, s) {
    logError('Open in Cache failed', error: e, stack: s, detail: file.name);
    say(kCantOpenFile);
  }
}

/// GPX or KML: the "Add from a file" importer (importPlacesInto), into the saved places notebook as the map's own "Add from a file"
/// does. Undo removes the places, tracks and notebooks this file added.
Future<void> _importPlaces(
  BuildContext context,
  IncomingFile file, {
  required NotebookState nb,
  required DateTime Function() now,
  void Function(String notebookId)? onShowList,
  ValueChanged<NbEntry>? onOpenTrack,
}) async {
  final target = nb.notebooks.where((n) => n.savedPlaces).firstOrNull?.id;
  Set<String> booksBefore = {}, entriesBefore = {};
  await importPlacesInto(
    context,
    nb,
    notebookId: target,
    now: now,
    onOpen: onShowList,
    onOpenTrack: onOpenTrack,
    failText: kCantOpenFile,
    pick: (use) async {
      booksBefore = {for (final n in nb.notebooks) n.id};
      entriesBefore = target == null ? {} : {for (final e in await nb.entries(target)) e.id};
      return use(file.path, file.name);
    },
    undoFor: (r) async {
      final newBooks = {for (final n in nb.notebooks) if (!booksBefore.contains(n.id)) n.id};
      final newEntries = <String>{
        if (target != null) for (final e in await nb.entries(target)) if (!entriesBefore.contains(e.id)) e.id,
        ...?(r['track_ids'] as List?)?.whereType<String>(),
      };
      if (newBooks.isEmpty && newEntries.isEmpty) return null;
      return () async {
        // A notebook this file made goes whole; entries it added to a notebook that was already there go one by one.
        for (final id in newBooks) {
          await nb.deleteNotebookPermanently(id);
        }
        for (final id in newEntries) {
          if (await nb.entry(id) case final e? when !newBooks.contains(e.notebookId)) await nb.deleteEntryPermanently(id);
        }
      };
    },
  );
}

/// Markdown: one new, ordinary entry in the Notes notebook (made, named "Notes", when there is none). The note is read with the
/// Obsidian reader for its title, date, place and text, but it is a new entry with a new id: no id, notebook or sync mark in the
/// file is taken over, so it is editable and not tied to an Obsidian folder.
Future<void> _importNote(
  BuildContext context,
  ScaffoldMessengerState messenger,
  IncomingFile file, {
  required NotebookState nb,
  required DateTime Function() now,
  required Future<Templates> Function() templates,
  ValueChanged<NbEntry>? onOpenEntry,
}) async {
  final String text;
  try {
    text = utf8.decode(await File(file.path).readAsBytes());
  } on FormatException {
    liveMessenger(messenger)
      ?..removeCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text(kCantOpenFile)));
    return;
  }
  final stem = file.name.contains('.') ? file.name.substring(0, file.name.lastIndexOf('.')) : file.name;
  final at = now();
  final fallbackWhen = wallTime(isoLocal(at));
  final doc = parseObsidian(text.startsWith('\uFEFF') ? text.substring(1) : text,
          fallbackId: '', fallbackNotebook: 'Notes', fieldProps: const {}, fallbackWhen: fallbackWhen, fallbackTitle: stem) ??
      // Front matter that cannot be read: the whole text is the note's text.
      EntryDoc(id: '', notebook: 'Notes', when: fallbackWhen, title: stem, body: text.trim());

  final (home, madeBook) = await _bookFor(nb, 'notes', 'Notes', templates);
  final entry = await nb.saveEntry(
    notebookId: home.id,
    occurredAt: withOffset(doc.when, offsetOf(null, now: at)),
    title: doc.title,
    body: doc.body,
    place: doc.place,
    private: doc.private,
  );
  final m = liveMessenger(messenger);
  if (m == null) return;
  final title = (entry.title ?? '').trim();
  m
    ..removeCurrentSnackBar()
    ..showSnackBar(importedBar(
      context.mounted ? context : m.context,
      m,
      message: title.isEmpty ? 'Added a note to ${home.name}.' : 'Added "$title" to ${home.name}.',
      onShow: onOpenEntry == null ? null : () => onOpenEntry(entry),
      onUndo: () async {
        await nb.deleteEntryPermanently(entry.id);
        // The Notes notebook this note made goes with it, unless something else has been written in it since.
        if (madeBook && (await nb.entries(home.id)).isEmpty) await nb.deleteNotebookPermanently(home.id);
      },
    ));
}

/// The person's notebook of [template] (not one that came from a group), or a new one named [name] made from that template when
/// there is none. Returns it and whether it was just made.
Future<(Notebook, bool)> _bookFor(NotebookState nb, String template, String name, Future<Templates> Function() templates) async {
  final have = nb.notebooks.where((n) => n.template == template && n.groupOrigin == null).firstOrNull;
  if (have != null) return (have, false);
  final t = (await templates()).byId(template);
  if (t == null) throw StateError('no $template template');
  var made = name;
  for (var i = 2; nb.nameTaken(made); i++) {
    made = '$name $i';
  }
  final book = await nb.saveNotebook(
    template: t.template,
    def: t.def.copyWith(name: made),
    private: t.private,
    map: false,
    templateRef: t.ref,
  );
  return (book, true);
}

/// vCard: each card in the file becomes one entry in the Contacts notebook (made, named "Contacts", when there is none). Undo
/// removes every entry the file added, and the notebook if the file made it.
Future<void> _importContacts(
  BuildContext context,
  ScaffoldMessengerState messenger,
  IncomingFile file, {
  required NotebookState nb,
  required DateTime Function() now,
  required Future<Templates> Function() templates,
  void Function(String notebookId)? onShowList,
}) async {
  final String text;
  try {
    text = utf8.decode(await File(file.path).readAsBytes());
  } on FormatException {
    liveMessenger(messenger)
      ?..removeCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text(kCantOpenFile)));
    return;
  }
  final cards = [for (final c in parseVCards(text.startsWith('\uFEFF') ? text.substring(1) : text)) if (!c.isEmpty) c];
  if (cards.isEmpty) {
    liveMessenger(messenger)
      ?..removeCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text(kCantOpenFile)));
    return;
  }
  final (home, madeBook) = await _bookFor(nb, 'contacts', 'Contacts', templates);
  final occurredAt = isoLocal(now());
  final ids = <String>[];
  for (final c in cards) {
    final parts = entryPartsFromVCard(c, home.def);
    final e = await nb.saveEntry(notebookId: home.id, occurredAt: occurredAt, title: parts.title.isEmpty ? null : parts.title, body: parts.body, values: parts.values);
    ids.add(e.id);
  }
  final m = liveMessenger(messenger);
  if (m == null) return;
  final named = cards.first.name.trim();
  m
    ..removeCurrentSnackBar()
    ..showSnackBar(importedBar(
      context.mounted ? context : m.context,
      m,
      message: cards.length == 1
          ? (named.isEmpty ? 'Added 1 contact to ${home.name}.' : 'Added "$named" to ${home.name}.')
          : 'Added ${cards.length} contacts to ${home.name}.',
      onShow: onShowList == null ? null : () => onShowList(home.id),
      onUndo: () async {
        for (final id in ids) {
          await nb.deleteEntryPermanently(id);
        }
        if (madeBook && (await nb.entries(home.id)).isEmpty) await nb.deleteNotebookPermanently(home.id);
      },
    ));
}
