import 'dart:async';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

import '../../app_fs.dart';
import 'device_api.dart';
import 'local_files.dart';

const int kLibraryIconMaxBytes = 4 * 1024 * 1024;
const int kLibraryIconMaxPixels = 16 * 1024 * 1024;
const int kLibraryIconEdge = 256;
const int kLibraryIconStoredBytes = 512 * 1024;

/// Decode a bounded image and keep one small PNG without the original metadata.
Future<Uint8List> libraryIconPng(Uint8List bytes) async {
  if (bytes.isEmpty || bytes.length > kLibraryIconMaxBytes) {
    throw const FormatException('Choose a picture smaller than 4 MB.');
  }
  try {
    // ImageDescriptor dimensions are unavailable on Flutter web. Use the
    // already-pinned decoder on both targets, with limits on each decoder as
    // well as the header check before allocating the first frame's pixels.
    img.Decoder? decoder;
    for (final candidate in <img.Decoder>[
      img.PngDecoder(maxPixels: kLibraryIconMaxPixels),
      img.JpegDecoder(maxPixels: kLibraryIconMaxPixels),
      img.WebPDecoder()..maxPixels = kLibraryIconMaxPixels,
      img.GifDecoder()..maxPixels = kLibraryIconMaxPixels,
    ]) {
      if (candidate.isValidFile(bytes)) {
        decoder = candidate;
        break;
      }
    }
    final info = decoder?.startDecode(bytes);
    if (decoder == null || info == null) {
      throw const FormatException('Choose a PNG, JPEG, WebP or GIF picture.');
    }
    if (info.width <= 0 || info.height <= 0 ||
        info.width * info.height > kLibraryIconMaxPixels) {
      throw const FormatException('Choose a picture no larger than 16 megapixels.');
    }
    var image = decoder.decodeFrame(0);
    if (image == null || image.width <= 0 || image.height <= 0 ||
        image.width * image.height > kLibraryIconMaxPixels) {
      throw const FormatException('Choose a PNG, JPEG, WebP or GIF picture.');
    }
    // GIF/WebP frames can occupy only part of their logical canvas. Keep the
    // first displayed image's shape and placement without decoding later
    // animation frames or allocating their canvases.
    int? frameX;
    int? frameY;
    img.Color? background;
    if (info is img.GifInfo) {
      final first = info.frames.first;
      frameX = first.x;
      frameY = first.y;
      final colors = info.globalColorMap;
      if (first.transparent < 0 && colors != null) {
        final index = info.backgroundColor?.r.toInt() ?? 0;
        if (index < 0 || index >= colors.numColors) {
          throw const FormatException('Choose a valid picture.');
        }
        background = colors.color(index);
      }
    } else if (info is img.WebPInfo && info.hasAnimation) {
      frameX = info.frames.first.x;
      frameY = info.frames.first.y;
    }
    if (frameX != null && frameY != null &&
        (frameX != 0 || frameY != 0 || image.width != info.width || image.height != info.height)) {
      if (frameX < 0 || frameY < 0 || frameX + image.width > info.width || frameY + image.height > info.height) {
        throw const FormatException('Choose a valid picture.');
      }
      final canvas = img.Image(width: info.width, height: info.height,
        numChannels: 4, exif: image.exif);
      if (background != null) img.fill(canvas, color: background);
      img.compositeImage(canvas, image, dstX: frameX, dstY: frameY, blend: img.BlendMode.direct);
      image = canvas;
    }
    if (image.exif.imageIfd.hasOrientation && image.exif.imageIfd.orientation != 1) {
      image = img.bakeOrientation(image);
    }
    final longest = image.width >= image.height ? image.width : image.height;
    if (longest > kLibraryIconEdge) {
      final scale = kLibraryIconEdge / longest;
      image = img.copyResize(image,
        width: (image.width * scale).round().clamp(1, kLibraryIconEdge).toInt(),
        height: (image.height * scale).round().clamp(1, kLibraryIconEdge).toInt(),
        interpolation: img.Interpolation.average,
      );
    }
    // A fresh image carries only pixels, never EXIF, text, location, profiles
    // or animation metadata copied by the decoder/resize operation.
    final rgba = image.convert(format: img.Format.uint8, numChannels: 4)
      .getBytes(order: img.ChannelOrder.rgba);
    final clean = img.Image.fromBytes(width: image.width, height: image.height,
      bytes: rgba.buffer, bytesOffset: rgba.offsetInBytes, numChannels: 4,
      order: img.ChannelOrder.rgba);
    final png = img.encodePng(clean);
    if (png.length > kLibraryIconStoredBytes) {
      throw const FormatException('Choose a smaller picture.');
    }
    return png;
  } on FormatException {
    rethrow;
  } catch (_) {
    throw const FormatException('Choose a valid PNG, JPEG, WebP or GIF picture no larger than 16 megapixels.');
  }
}

/// Called from the menu action so the browser can show its own file chooser.
Future<Uint8List?> pickBrowserLibraryIcon({Future<LocalFile?> Function()? pick}) async {
  final file = await (pick?.call() ?? pickLocalFile(accept: const ['image/png', 'image/jpeg', 'image/webp', 'image/gif']));
  if (file == null) return null;
  if (file.size > kLibraryIconMaxBytes) throw const FormatException('Choose a picture smaller than 4 MB.');
  return file.readAll();
}

/// Icons for installed host items. Reads use the existing confined AppFs roots;
/// writes send only an installed item's opaque id to the host, which owns its
/// install/delete lock. A caller's absolute path is never used. Other tabs see
/// changes on DeviceLibrary's refresh/focus cycle. Reading bytes also catches a
/// same-sized replacement with a preserved timestamp. Core ZIM illustrations
/// are kept only in this store's memory and reread on refresh.
class LibraryIconStore extends ChangeNotifier {
  LibraryIconStore(this.fs, {this.saveItem});

  final AppFs fs;
  final Future<void> Function(String id, List<int> png)? saveItem;
  final Map<String, _Icon> _watched = {};
  final Map<String, Future<void>> _reads = {};
  Map<String, String> _installed = {};
  Future<void> _queue = Future.value();
  bool _disposed = false;

  static String? _key(String kind, String name) {
    if ((kind != 'zim' && kind != 'library') || name.isEmpty || name == '.' || name == '..' ||
        name.contains('/') || name.contains('\\') || name.contains('\u0000')) {
      return null;
    }
    return '$kind/$name';
  }

  static String _itemPath(String key) => key.startsWith('zim/') ? 'zims/${key.substring(4)}' : 'libraries/${key.substring(8)}';
  static String _path(String key) => key.startsWith('zim/') ? '${_itemPath(key)}.icon.png' : '${_itemPath(key)}/icon.png';

  /// Registers only icons the UI actually uses; no background copy of every
  /// library picture is read just because a device has a large collection.
  bool contains(String kind, String name) {
    final key = _key(kind, name);
    return !_disposed && saveItem != null && key != null && _installed.containsKey(key);
  }

  Uint8List? bytesFor(String kind, String name, {Future<Uint8List?> Function()? illustration}) {
    final key = _key(kind, name);
    if (_disposed || key == null || !_installed.containsKey(key)) return null;
    final existing = _watched[key];
    if (existing != null) {
      if (illustration != null) existing.illustration = illustration;
      if (existing.png == null && !existing.asked && existing.illustration != null) unawaited(_read(key));
      return existing.png;
    }
    _watched[key] = _Icon()..illustration = illustration;
    unawaited(_read(key));
    return null;
  }

  Future<void> refresh(Iterable<DeviceItem> items) async {
    if (_disposed) return;
    _installed = {for (final i in items) if (i.id.isNotEmpty && _key(i.kind, i.name) != null) _key(i.kind, i.name)!: i.id};
    _watched.removeWhere((key, _) => !_installed.containsKey(key));
    for (final key in _watched.keys.toList()) {
      if (_disposed) return;
      await _reads[key];
      final icon = _watched[key];
      if (icon == null) continue;
      icon
        ..asked = false
        ..illustrationPng = null;
      await _read(key);
    }
  }

  Future<T> _serial<T>(Future<T> Function() work) {
    final next = _queue.then((_) => work());
    _queue = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<Uint8List?> _bytes(String path) async {
    final st = await fs.stat(AppRoot.docs, path);
    if (st == null || st.isDir || st.size > kLibraryIconMaxBytes) return null;
    final bytes = await fs.readBytes(AppRoot.docs, path);
    return bytes == null || bytes.length > kLibraryIconMaxBytes ? null : bytes;
  }

  Future<void> _read(String key) => _reads[key] ??= _serial(() async {
    final icon = _watched[key];
    if (_disposed || icon == null || !_installed.containsKey(key)) return;
    try {
      var bytes = await _bytes(_path(key));
      if (bytes == null && key.startsWith('zim/') && !icon.asked && icon.illustration != null) {
        icon.asked = true;
        final own = await icon.illustration!();
        if (own != null && own.isNotEmpty) {
          icon.illustrationPng = await libraryIconPng(own);
        }
      }
      final usingIllustration = bytes == null && icon.illustrationPng != null;
      bytes ??= icon.illustrationPng;
      final fingerprint = bytes == null ? null : sha256.convert(bytes).toString();
      if (icon.read && icon.fingerprint == fingerprint) {
        icon.usingIllustration = usingIllustration;
        return;
      }
      Uint8List? png;
      if (bytes != null) {
        try {
          png = await libraryIconPng(bytes);
        } on FormatException {
          // Invalid legacy/catalogue artwork is a letter, not a broken row.
        }
      }
      if (_disposed || !identical(_watched[key], icon) || !_installed.containsKey(key)) return;
      icon
        ..read = true
        ..fingerprint = fingerprint
        ..usingIllustration = usingIllustration
        ..png = png;
      notifyListeners();
    } catch (_) {
      // A temporary read error keeps the last good image and retries at refresh.
    }
  }).whenComplete(() { _reads.remove(key); });

  String _selected(String kind, String name) {
    final key = _key(kind, name);
    if (_disposed || key == null || !_installed.containsKey(key)) throw StateError('This library is no longer available.');
    return key;
  }

  /// The host checks the item and writes the shared sidecar under one lock.
  Future<void> save(String kind, String name, Uint8List bytes) async {
    final key = _selected(kind, name);
    final write = saveItem;
    if (write == null) throw StateError('This host does not support changing library icons.');
    final png = await libraryIconPng(bytes);
    await _serial(() async {
      _selected(kind, name);
      await write(_installed[key]!, png);
    });
    if (_disposed) return;
    _watched.putIfAbsent(key, _Icon.new);
    await _read(key);
  }

  /// Reread the ZIM's own picture into memory; never replace a saved choice or
  /// create a host-side cache that could outlive removal/reinstallation.
  Future<bool> refreshIllustration(String name, Future<Uint8List?> Function() read) async {
    final key = _selected('zim', name);
    await _reads[key];
    if (_disposed) return false;
    _selected('zim', name);
    final icon = _watched.putIfAbsent(key, _Icon.new)
      ..illustration = read
      ..illustrationPng = null
      ..asked = false;
    await _read(key);
    return !_disposed && identical(_watched[key], icon) && icon.usingIllustration && icon.png != null;
  }

  @override
  void dispose() {
    _disposed = true;
    _watched.clear();
    super.dispose();
  }
}

class _Icon {
  bool read = false;
  bool asked = false;
  bool usingIllustration = false;
  Future<Uint8List?> Function()? illustration;
  Uint8List? illustrationPng;
  String? fingerprint;
  Uint8List? png;
}
