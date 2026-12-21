import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as image;
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart' show XFile;

const inviteShareRetention = Duration(minutes: 15);

/// The shared PNG has a white four-module margin and square modules at an integer scale.
Future<Uint8List> renderInviteQr(String link) => compute(_encodeQr, link);

Uint8List _encodeQr(String link) {
  const margin = 4;
  final code = QrValidator.validate(data: link, errorCorrectionLevel: QrErrorCorrectLevel.Q).qrCode;
  if (code == null) throw const FormatException('The invite QR could not be encoded');
  final qr = QrImage(code);
  final modules = qr.moduleCount + 2 * margin;
  final scale = 1024 ~/ modules;
  final pixels = image.Image(width: modules * scale, height: modules * scale);
  image.fill(pixels, color: image.ColorRgb8(255, 255, 255));
  final black = image.ColorRgb8(0, 0, 0);
  for (var row = 0; row < qr.moduleCount; row++) {
    for (var col = 0; col < qr.moduleCount; col++) {
      if (!qr.isDark(row, col)) continue;
      final x = (col + margin) * scale;
      final y = (row + margin) * scale;
      image.fillRect(pixels, x1: x, y1: y, x2: x + scale - 1, y2: y + scale - 1, color: black);
    }
  }
  return image.encodePng(pixels);
}

/// Owns the input file passed to share_plus. Its unique neutral basename also keeps Android from reusing a content URI
/// that an earlier recipient may still hold. The name carries no group, code or invite data.
class InviteShareFiles {
  InviteShareFiles(this.tempPath, {required this.android});

  final String tempPath;
  final bool android;

  Directory get _root => Directory('$tempPath/cache-group-invites');
  static final _ownedName = RegExp(r'^share-[A-Za-z0-9]+$');

  String _directoryName(Directory directory) => directory.uri.pathSegments.lastWhere((part) => part.isNotEmpty);
  String _fileName(Directory directory) => 'Cache-invite-${_directoryName(directory)}.png';

  Future<XFile> write(Uint8List bytes) async {
    await _root.create(recursive: true);
    final directory = await _root.createTemp('share-');
    final name = _fileName(directory);
    try {
      final file = await File('${directory.path}/$name').writeAsBytes(bytes);
      return XFile(file.path, mimeType: 'image/png', name: name);
    } catch (_) {
      await _remove(directory);
      rethrow;
    }
  }

  void releaseLater(XFile file) {
    final parent = File(file.path).parent;
    Timer(inviteShareRetention, () => unawaited(_remove(parent)));
  }

  Future<void> removeStale({DateTime? now}) async {
    final cutoff = (now ?? DateTime.now()).subtract(inviteShareRetention);
    try {
      await for (final entry in _root.list(followLinks: false)) {
        if (entry is! Directory || !_ownedName.hasMatch(_directoryName(entry))) continue;
        if ((await entry.stat()).modified.isBefore(cutoff)) await _remove(entry);
      }
    } on FileSystemException {
      // Cache files are best-effort and may already have been discarded by the OS.
    }
  }

  Future<void> _remove(Directory directory) async {
    // Only remove an Android share_plus copy whose exact name came from one of our own staging directories.
    if (android) {
      try {
        await File('$tempPath/share_plus/${_fileName(directory)}').delete();
      } on FileSystemException {
        // share_plus may have already cleared its copy.
      }
    }
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      // The OS may have already cleared the cache.
    }
  }
}
