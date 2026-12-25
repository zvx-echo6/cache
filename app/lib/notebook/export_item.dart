import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:share_plus/share_plus.dart';

import '../app_fs.dart';
import '../platform.dart' as plat;
import '../platform/share_or_copy.dart';
import 'notebook_model.dart';
import 'notebook_text.dart';
import 'sync/formats.dart';
import 'vcard.dart';

const String gpxMime = 'application/gpx+xml';
const String markdownMime = 'text/markdown';
const String vCardMime = 'text/vcard';

/// One file made from an item, ready to share.
class ExportFile {
  const ExportFile(this.name, this.mime, this.bytes);
  final String name;
  final String mime;
  final Uint8List bytes;
}

/// A file name from [title] that Windows and iOS accept: the characters they reject are dropped, spaces are trimmed (a name
/// cannot end in a dot or space either), it is kept short, and an empty result becomes "Cache export". [ext] has no dot.
String exportFileName(String? title, String ext) {
  var s = (title ?? '').replaceAll(RegExp(r'[\x00-\x1f<>:"/\\|?*]+'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (s.length > 80) s = s.substring(0, 80).trim();
  s = s.replaceAll(RegExp(r'[. ]+$'), '');
  if (s.isEmpty || RegExp(r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])$', caseSensitive: false).hasMatch(s)) s = 'Cache export';
  return '$s.$ext';
}

String _xml(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;')
    .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]'), '');

/// One waypoint as GPX 1.1: name, position, elevation when known ([ele], metres) and a description.
String gpxForPlace({required String name, required double lat, required double lon, double? ele, String? description}) {
  final desc = (description ?? '').trim();
  return '<?xml version="1.0" encoding="UTF-8"?>\n'
      '<gpx version="1.1" creator="Cache" xmlns="http://www.topografix.com/GPX/1/1">\n'
      '  <wpt lat="$lat" lon="$lon">\n'
      '${ele == null ? '' : '    <ele>$ele</ele>\n'}'
      '    <name>${_xml(name)}</name>\n'
      '${desc.isEmpty ? '' : '    <desc>${_xml(desc)}</desc>\n'}'
      '  </wpt>\n'
      '</gpx>\n';
}

ExportFile _gpxFile(NbEntry e) {
  final p = e.place!;
  final name = entryTitle(e);
  return ExportFile(exportFileName(name, 'gpx'), gpxMime, Uint8List.fromList(utf8.encode(gpxForPlace(name: name, lat: p.lat, lon: p.lon, description: e.body))));
}

/// A saved place as a GPX file with one waypoint. The entry must have a place.
ExportFile exportPlace(NbEntry e) => _gpxFile(e);

/// An entry as Markdown (the same properties-then-text note Cache writes for Obsidian, without photo links: the photos are not
/// in the file).
ExportFile exportEntryMarkdown(NbEntry e, Notebook book) {
  final taken = <String>[];
  final fields = <String, Object?>{};
  for (final f in book.def.fields) {
    final fid = f.fid;
    if (fid == null) continue;
    final k = propName(f.label, taken: taken);
    taken.add(k);
    if (e.values.containsKey(fid)) fields[k] = e.values[fid];
  }
  final doc = EntryDoc(
    id: e.id,
    notebook: book.def.name,
    when: wallTime(e.occurredAt),
    title: e.title,
    body: e.body ?? '',
    place: e.place,
    fields: fields,
    private: e.private,
  );
  return ExportFile(exportFileName(entryTitle(e), 'md'), markdownMime, Uint8List.fromList(utf8.encode(renderObsidian(doc))));
}

/// A Contacts entry as one vCard named after the contact.
ExportFile exportContact(NbEntry e, Notebook book) {
  final card = vCardFromEntry(e, book.def);
  return ExportFile(exportFileName(card.name, 'vcf'), vCardMime, Uint8List.fromList(utf8.encode(writeVCard(card))));
}

/// What an entry's Export gives: a vCard in a Contacts notebook, a GPX waypoint for a place in a Places notebook, else Markdown.
ExportFile exportEntry(NbEntry e, Notebook book) {
  if (book.template == 'contacts') return exportContact(e, book);
  if ((book.template == 'places' || book.savedPlaces) && e.place != null) return exportPlace(e);
  return exportEntryMarkdown(e, book);
}

/// Hands a file to the person. Replaced in tests.
Future<void> Function(BuildContext context, ExportFile file) shareExportFile = _shareExportFile;

Future<void> _shareExportFile(BuildContext context, ExportFile f) async {
  if (plat.isWeb || !systemShareAvailable()) {
    saveFileInBrowser(f.name, f.mime, f.bytes);
    return;
  }
  final box = context.findRenderObject() as RenderBox?;
  final origin = box != null && box.hasSize && box.size.isFinite && !box.size.isEmpty ? box.localToGlobal(Offset.zero) & box.size : null;
  final dir = await Directory(await appTempPath()).createTemp('item-export-');
  try {
    final file = File('${dir.path}/${f.name}');
    await file.writeAsBytes(f.bytes, flush: true);
    await SharePlus.instance.share(ShareParams(files: [XFile(file.path, name: f.name, mimeType: f.mime)], fileNameOverrides: [f.name], sharePositionOrigin: origin));
  } finally {
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // The platform temp area also expires on its own.
    }
  }
}

/// Makes the file and shares it; a failure says so in a snack bar.
Future<void> runExport(BuildContext context, ExportFile Function() make, {required void Function(String message) onFail}) async {
  try {
    await shareExportFile(context, make());
  } catch (_) {
    onFail('The file could not be exported.');
  }
}
