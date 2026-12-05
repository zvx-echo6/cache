import 'dart:typed_data';

import 'package:cache/browse/web/device_api.dart' show DeviceException;
import 'package:cache/library/shelf_server.dart';

/// Cache Server's Bookshelves as a browser sees them, answered from what a test sets.
class FakeShelfServer implements ShelfServer {
  Map<String, dynamic> viewJson = {};
  Map<String, Map<String, Map<String, dynamic>>> factsJson = {};
  String stampText = 's1';
  bool down = false;
  int stamps = 0;
  int views = 0;
  final List<List<Map<String, dynamic>>> sent = [];
  bool canDeleteOwnBooks = false;
  final List<String> deletedBooks = [];
  void Function(String)? onDelete;

  /// The events call (1 = the first) that fails, as a request the server refused (413); the ones before it are kept in [sent].
  int? failOnCall;
  int eventCalls = 0;

  /// `<library>/<doc>` -> the book's PDF; a book not here is a 404, as on the server.
  final Map<String, Uint8List> pdfs = {};
  final List<String> pdfAsked = [];

  @override
  Future<Uint8List> bookPdf(String library, String doc) async {
    pdfAsked.add('$library/$doc');
    return pdfs['$library/$doc'] ?? (throw const DeviceException('not_found', 'no such PDF', status: 404));
  }

  @override
  Future<({String device, String stamp, Map<String, dynamic> view, bool canDeleteOwnBooks})> view() async {
    if (down) throw StateError('down');
    views++;
    return (device: 'server-device', stamp: stampText, view: viewJson, canDeleteOwnBooks: canDeleteOwnBooks);
  }

  @override
  Future<String> stamp() async {
    if (down) throw StateError('down');
    stamps++;
    return stampText;
  }

  @override
  Future<Map<String, Map<String, Map<String, dynamic>>>> facts() async => factsJson;

  @override
  Future<void> events(List<Map<String, dynamic>> events) async {
    if (down) throw StateError('down');
    eventCalls++;
    if (failOnCall == eventCalls) throw const DeviceException('too_large', 'request body too large', status: 413);
    sent.add(events);
  }

  @override
  Future<int> deleteOwnBook(String book) async {
    if (down) throw StateError('down');
    if (!canDeleteOwnBooks) throw const DeviceException('unsupported', 'own-book deletion is not available', status: 404);
    deletedBooks.add(book);
    onDelete?.call(book);
    return 1;
  }
}
