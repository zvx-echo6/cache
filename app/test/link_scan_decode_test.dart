import 'dart:typed_data';

import 'package:cache/sharing/link_scan.dart';
import 'package:cache/sharing/link_scan_decode.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';

// The production QR encoder is independent of the browser's decoder. Render its
// modules into the RGBA layout returned by canvas.getImageData, with a quiet zone.
({int size, Uint8List rgba}) _frame(String text, {bool rotate = false}) {
  final qr = QrImage(QrCode.fromData(data: text, errorCorrectLevel: QrErrorCorrectLevel.Q));
  const scale = 4, margin = 4;
  final size = (qr.moduleCount + margin * 2) * scale;
  final rgba = Uint8List(size * size * 4)..fillRange(0, size * size * 4, 255);
  for (var y = 0; y < size; y++) {
    for (var x = 0; x < size; x++) {
      final row = y ~/ scale - margin, col = x ~/ scale - margin;
      if (row < 0 || col < 0 || row >= qr.moduleCount || col >= qr.moduleCount || !qr.isDark(row, col)) continue;
      final dx = rotate ? size - 1 - y : x, dy = rotate ? x : y;
      final i = (dy * size + dx) * 4;
      rgba[i] = 12;
      rgba[i + 1] = 24;
      rgba[i + 2] = 36;
    }
  }
  return (size: size, rgba: rgba);
}

void main() {
  const short = 'CACHE-7KQF-M2XD-P4WN-R7TA-H3JC-V6YB-Q5LE-W2FS-ZQ';
  final legacy = 'CACHE1-${List.generate(593, (i) => 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'[(i * 7 + i ~/ 5) % 32]).join()}';

  for (final text in ['cachelink://link/$short', short, 'cachelink://link/$legacy']) {
    for (final rotate in [false, true]) {
      test('browser decodes ${text.length}-character link${rotate ? ' rotated' : ''}', () {
        final frame = _frame(text, rotate: rotate);
        final read = decodeLinkQrRgba(width: frame.size, height: frame.size, rgba: frame.rgba);
        expect(read, text);
        expect(scannedLinkCode(read!), text.startsWith('cachelink:') ? text.substring('cachelink://link/'.length) : text);
      });
    }
  }

  test('a non-Cache QR is readable but cannot become a pairing code', () {
    const unrelated = 'https://example.org/';
    final frame = _frame(unrelated);
    final read = decodeLinkQrRgba(width: frame.size, height: frame.size, rgba: frame.rgba);
    expect(read, unrelated);
    expect(scannedLinkCode(read!), isNull);
  });

  test('blank, truncated and oversized frames are skipped without opening or linking anything', () {
    expect(decodeLinkQrRgba(width: 80, height: 80, rgba: Uint8List(80 * 80 * 4)..fillRange(0, 80 * 80 * 4, 255)), isNull);
    expect(decodeLinkQrRgba(width: 80, height: 80, rgba: Uint8List(12)), isNull);
    expect(decodeLinkQrRgba(width: 0, height: 0, rgba: Uint8List(0)), isNull);
    expect(decodeLinkQrRgba(width: kLinkScanMaxDimension + 1, height: 1, rgba: Uint8List((kLinkScanMaxDimension + 1) * 4)), isNull);
  });
}
