import 'dart:typed_data';

import 'package:zxing2/qrcode.dart';

/// Bound local decoding work to a camera preview, never a full-resolution photo.
const kLinkScanMaxDimension = 640;

/// Reads one local RGBA camera frame. No frame or decoded text is sent anywhere.
/// The scan screen applies the same Cache-link validation as a typed code.
String? decodeLinkQrRgba({required int width, required int height, required Uint8List rgba}) {
  if (width < 1 || height < 1 || width > kLinkScanMaxDimension || height > kLinkScanMaxDimension || rgba.length != width * height * 4) {
    return null;
  }
  final pixels = Int32List(width * height);
  for (var i = 0; i < pixels.length; i++) {
    final j = i * 4;
    pixels[i] = 0xFF000000 | (rgba[j] << 16) | (rgba[j + 1] << 8) | rgba[j + 2];
  }
  final bitmap = BinaryBitmap(HybridBinarizer(RGBLuminanceSource(width, height, pixels)));
  try {
    return QRCodeReader().decode(bitmap, hints: DecodeHints()..put(DecodeHintType.tryHarder)).text;
  } on ReaderException {
    return null; // No complete, readable QR code in this frame; try the next one.
  }
}
