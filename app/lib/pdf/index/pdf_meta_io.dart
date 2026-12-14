import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:pdfium_dart/pdfium_dart.dart' as pdfium_bindings;
import 'package:pdfrx/pdfrx.dart';
import 'package:cache_search/temporary_file.dart';

pdfium_bindings.PDFium? _pdfium;

var _tmpCount = 0;

/// Opens a PDF to index from a temporary file of its [bytes], never from the bytes themselves: pdfrx opens bytes over 1 MB through
/// a read callback that, for every read PDFium makes, asks the app's isolate for the bytes and blocks PDFium's worker until it
/// answers. When that answer does not come (the app's isolate busy or stopped: seen on iPhone, a library's PDFs stuck at "0 of 37"),
/// the worker waits for ever, and every PDF after it too. A file is read by PDFium itself. Returns the document and what removes
/// the file (after the document is disposed).
Future<(PdfDocument, Future<void> Function())> openPdfForIndexing(Uint8List bytes, String name, {void Function(String step)? onStep}) async {
  final scratch = await TemporaryDirectory.create(Directory.systemTemp, 'pdfindex');
  final dir = scratch.directory;
  final f = File('${dir.path}/${_tmpCount++}.pdf');
  Future<void> remove() async {
    try {
      await scratch.close();
    } catch (_) {}
  }

  try {
    onStep?.call('Copying to a file');
    await f.writeAsBytes(bytes, flush: true);
    onStep?.call('Opening');
    return (await PdfDocument.openFile(f.path, firstAttemptByEmptyPassword: true), remove);
  } catch (_) {
    await remove();
    rethrow;
  }
}

/// The PDFium pdfrx loaded (the same library: pdfrx's module path, given by the isolate that asks, since the worker isolate has
/// its own copy of pdfrx's settings).
pdfium_bindings.PDFium _lib(String? modulePath) => _pdfium ??= pdfium_bindings.getPdfium(modulePath: modulePath ?? Pdfrx.pdfiumModulePath);

/// A PDFium call that fills a UTF-16LE buffer and answers its length in bytes with the closing 0 (asked first with no buffer).
String? _utf16(int Function(Pointer<Void> buffer, int length) call) {
  // each PDFium call holds the process's one PDFium lock (pdfrx's worker has the core's, set before it started), and no more than one
  final n = PdfiumLock.hold(() => call(nullptr, 0));
  if (n <= 2) return null;
  final buf = calloc<Uint8>(n);
  try {
    final got = PdfiumLock.hold(() => call(buf.cast<Void>(), n));
    if (got <= 2) return null;
    final s = String.fromCharCodes(buf.cast<Uint16>().asTypedList((got < n ? got : n) ~/ 2 - 1));
    return s.trim().isEmpty ? null : s;
  } finally {
    calloc.free(buf);
  }
}

/// The metadata Title and each page's printed label of the document [handle] (an FPDF_DOCUMENT), with [pageCount] pages.
///
/// It runs in pdfrx's own PDFium worker isolate ([PdfrxEntryFunctions.compute]), never in the app's isolate: a PDF over 1 MB is
/// opened with a read callback that belongs to that worker isolate, and PDFium calls it whenever it reads more of the file
/// (these two calls do). Called from the app's isolate, PDFium would call the worker's callback from the wrong isolate, and the
/// Dart VM aborts the app ("Cannot invoke native callback from a different isolate"; build 32 crashed so on every start once a
/// library with a big PDF was queued).
Future<({String? title, List<String?>? labels})> readPdfMeta(int handle, int pageCount) =>
    PdfrxEntryFunctions.instance.compute(_readPdfMetaOnWorker, (handle: handle, pageCount: pageCount, modulePath: Pdfrx.pdfiumModulePath));

({String? title, List<String?>? labels}) _readPdfMetaOnWorker(({int handle, int pageCount, String? modulePath}) m) {
  final pdfium = _lib(m.modulePath);
  final handle = m.handle;
  final pageCount = m.pageCount;
  final doc = Pointer<pdfium_bindings.fpdf_document_t__>.fromAddress(handle);
  final tag = 'Title'.toNativeUtf8();
  try {
    final title = _utf16((b, n) => pdfium.FPDF_GetMetaText(doc, tag.cast<Char>(), b, n));
    final labels = [for (var i = 0; i < pageCount; i++) _utf16((b, n) => pdfium.FPDF_GetPageLabel(doc, i, b, n))];
    return (title: title, labels: labels.any((l) => l != null) ? labels : null);
  } finally {
    calloc.free(tag);
  }
}
