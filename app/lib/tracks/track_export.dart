import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../app_fs.dart';
import '../notebook/notebook_state.dart';
import '../notebook/save_bytes.dart';
import '../platform.dart' as plat;

const trackGpxMime = 'application/gpx+xml';

String trackGpxFileName(String title) {
  final slug = title
      .trim()
      .replaceAll(RegExp(r'[^A-Za-z0-9_-]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  final stem = slug.substring(0, slug.length.clamp(0, 72));
  return stem.isEmpty ? 'track.gpx' : 'track-$stem.gpx';
}

Future<void> exportTrackFile(
  BuildContext context,
  NotebookBackend backend,
  String id,
) async {
  final box = context.findRenderObject() as RenderBox?;
  final origin =
      box != null && box.hasSize && box.size.isFinite && !box.size.isEmpty
      ? box.localToGlobal(Offset.zero) & box.size
      : null;
  final result = await backend.call('track_export', {'id': id});
  final name = trackGpxFileName(result['name'] as String);
  final bytes = Uint8List.fromList(utf8.encode(result['gpx'] as String));
  if (plat.isWeb) {
    saveBytesInBrowser(name, trackGpxMime, bytes);
  } else if (!plat.isAndroid && !plat.isIOS) {
    await FilePicker.saveFile(
      fileName: name,
      bytes: bytes,
      mimeType: trackGpxMime,
    );
  } else {
    final directory = await Directory(
      await appTempPath(),
    ).createTemp('track-export-');
    try {
      final file = File('${directory.path}/$name');
      await file.writeAsBytes(bytes, flush: true);
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path, name: name, mimeType: trackGpxMime)],
          fileNameOverrides: [name],
          sharePositionOrigin: origin,
        ),
      );
    } finally {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        // The platform temp area also has its normal expiry.
      }
    }
  }
}
