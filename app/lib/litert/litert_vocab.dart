import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Finds the vocabulary the template layer loads for a .litertlm model (the file has none the layer can read).
///
/// 1. The sidecar `<model>.litertlm.vocab` beside the model: a vocabulary-only GGUF, a few MB, not listed or shared as a model.
/// 2. Otherwise a chat GGUF in the same folder (or in [extraGgufs]) whose `general.architecture` is the model's: its vocabulary is
///    the same. The model's architecture comes from its file name ([architectureOf]).
///
/// Returns null when there is none.
String? findLiteRtVocab(String modelPath, {Iterable<String> extraGgufs = const []}) {
  final sidecar = '$modelPath.vocab';
  if (File(sidecar).existsSync()) return sidecar;
  final arch = architectureOf(modelPath);
  if (arch == null) return null;
  final dir = File(modelPath).parent;
  final candidates = <String>[
    if (dir.existsSync())
      for (final e in dir.listSync(followLinks: false))
        if (e is File && e.path.toLowerCase().endsWith('.gguf')) e.path,
    ...extraGgufs,
  ]..sort();
  for (final c in candidates) {
    if (ggufArchitecture(c) == arch) return c;
  }
  return null;
}

/// The llama.cpp architecture of the model family a .litertlm file name names (the families Cache's template layer supports):
/// `gemma4` for Gemma 4, `lfm2` for LFM2.x. Null for any other name.
String? architectureOf(String modelPath) {
  final name = modelPath.split(RegExp(r'[\\/]')).last.toLowerCase();
  if (name.startsWith('gemma-4') || name.startsWith('gemma4')) return 'gemma4';
  if (name.startsWith('lfm2') || name.startsWith('lfm-2')) return 'lfm2';
  return null;
}

/// `general.architecture` of the GGUF at [path], or null when the file is not a GGUF or has no such key. Reads only the start.
String? ggufArchitecture(String path) {
  RandomAccessFile? f;
  try {
    f = File(path).openSync();
    return ggufArchitectureFrom((start, end) {
      f!.setPositionSync(start);
      return f.readSync(end - start);
    });
  } on FileSystemException {
    return null;
  } finally {
    f?.closeSync();
  }
}

/// The same over [read] (the bytes from [start] up to [end], fewer at the end of the file). Walks the metadata keys in order.
String? ggufArchitectureFrom(Uint8List Function(int start, int end) read) {
  var pos = 0;
  Uint8List take(int n) {
    final b = read(pos, pos + n);
    if (b.length != n) throw const FormatException('GGUF cut off');
    pos += n;
    return b;
  }

  int u32() => ByteData.sublistView(take(4)).getUint32(0, Endian.little);
  int u64() => ByteData.sublistView(take(8)).getUint64(0, Endian.little);
  String str() {
    final n = u64();
    if (n > 1 << 20) throw const FormatException('GGUF string too long');
    return utf8.decode(take(n), allowMalformed: true);
  }

  // Sizes of the fixed-width value types: u8 i8 u16 i16 u32 i32 f32 bool u64 i64 f64.
  const fixed = {0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8};
  const kString = 8, kArray = 9;
  void skip(int type) {
    final w = fixed[type];
    if (w != null) {
      pos += w;
      return;
    }
    if (type == kString) {
      final n = u64();
      pos += n;
      return;
    }
    if (type == kArray) {
      final et = u32();
      final n = u64();
      final ew = fixed[et];
      if (ew != null) {
        pos += ew * n;
        return;
      }
      for (var i = 0; i < n; i++) {
        skip(et);
      }
      return;
    }
    throw const FormatException('GGUF value type unknown');
  }

  try {
    if (String.fromCharCodes(take(4)) != 'GGUF') return null;
    u32(); // version
    u64(); // tensor count
    final kvs = u64();
    for (var i = 0; i < kvs; i++) {
      final key = str();
      final type = u32();
      if (key == 'general.architecture' && type == kString) return str();
      skip(type);
    }
  } on FormatException {
    return null;
  }
  return null;
}

/// The ids of those of [wanted] that are tokens in the vocabulary of the GGUF at [path] (`tokenizer.ggml.tokens`; a token's id is its
/// index), ascending. Empty when the file cannot be read or has none of them.
List<int> ggufTokenIds(String path, Set<String> wanted) {
  RandomAccessFile? f;
  try {
    f = File(path).openSync();
    // The token list is read in many small pieces: the file is read a megabyte at a time.
    var at = 0;
    var block = Uint8List(0);
    return ggufTokenIdsFrom((start, end) {
      if (start < at || end > at + block.length) {
        f!.setPositionSync(start);
        at = start;
        block = f.readSync(math.max(end - start, 1 << 20));
      }
      return Uint8List.sublistView(block, start - at, math.min(end - at, block.length));
    }, wanted);
  } on FileSystemException {
    return const [];
  } finally {
    f?.closeSync();
  }
}

/// [ggufTokenIds] over [read] (as for [ggufArchitectureFrom]).
List<int> ggufTokenIdsFrom(Uint8List Function(int start, int end) read, Set<String> wanted) {
  var pos = 0;
  Uint8List take(int n) {
    final b = read(pos, pos + n);
    if (b.length != n) throw const FormatException('GGUF cut off');
    pos += n;
    return b;
  }

  int u32() => ByteData.sublistView(take(4)).getUint32(0, Endian.little);
  int u64() => ByteData.sublistView(take(8)).getUint64(0, Endian.little);
  // Sizes of the fixed-width value types: u8 i8 u16 i16 u32 i32 f32 bool u64 i64 f64.
  const fixed = {0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8};
  const kString = 8, kArray = 9;
  void skip(int type) {
    final w = fixed[type];
    if (w != null) {
      pos += w;
    } else if (type == kString) {
      final n = u64();
      pos += n;
    } else if (type == kArray) {
      final et = u32();
      final n = u64();
      final ew = fixed[et];
      if (ew != null) {
        pos += ew * n;
      } else {
        for (var i = 0; i < n; i++) {
          skip(et);
        }
      }
    } else {
      throw const FormatException('GGUF value type unknown');
    }
  }

  try {
    if (String.fromCharCodes(take(4)) != 'GGUF') return const [];
    u32(); // version
    u64(); // tensor count
    final kvs = u64();
    final lengths = {for (final w in wanted) utf8.encode(w).length};
    for (var k = 0; k < kvs; k++) {
      final keyLength = u64();
      if (keyLength > 1 << 20) throw const FormatException('GGUF string too long');
      final key = utf8.decode(take(keyLength), allowMalformed: true);
      final type = u32();
      if (key != 'tokenizer.ggml.tokens' || type != kArray) {
        skip(type);
        continue;
      }
      if (u32() != kString) return const [];
      final count = u64();
      final ids = <int>[];
      for (var i = 0; i < count; i++) {
        final length = u64();
        if (!lengths.contains(length)) {
          pos += length;
        } else if (wanted.contains(utf8.decode(take(length), allowMalformed: true))) {
          ids.add(i);
        }
      }
      return ids;
    }
  } on FormatException {
    return const [];
  }
  return const [];
}
