import 'dart:typed_data';

import 'package:cache_voice/prepare.dart';

/// Fewest words a piece of a prompt may have; a shorter one is joined to its neighbour.
const int kMinPieceWords = 3;

const String _breaks = '.!?,;';

int _wordCount(String text) => text.split(RegExp(r'\s+')).where((w) => w.runes.any(_isLetterOrDigit)).length;

bool _isLetterOrDigit(int rune) {
  final c = String.fromCharCode(rune);
  return c.toLowerCase() != c.toUpperCase() || (rune >= 0x30 && rune <= 0x39);
}

/// A prompt split for building: at sentence ends first, then at commas and semicolons, a break being a mark followed by a space or
/// the end. A piece with fewer than [kMinPieceWords] words is joined to the next one (a short last piece joins the one before).
/// The same text always gives the same pieces, so a piece built for one prompt serves every prompt that holds it ("turn left
/// onto Main Street." after "In half a mile," and after "In 300 meters,"). This only cuts text for the engine; it reads no meaning.
List<String> splitPrompt(String text) {
  final raw = <String>[];
  final current = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    final ch = text[i];
    current.write(ch);
    final atBreak = _breaks.contains(ch) && (i + 1 == text.length || text[i + 1].trim().isEmpty);
    if (atBreak) {
      final piece = current.toString().trim();
      if (piece.isNotEmpty) raw.add(piece);
      current.clear();
    }
  }
  final rest = current.toString().trim();
  if (rest.isNotEmpty) raw.add(rest);

  final merged = <String>[];
  var pending = '';
  for (final piece in raw) {
    pending = pending.isEmpty ? piece : '$pending $piece';
    if (_wordCount(pending) >= kMinPieceWords) {
      merged.add(pending);
      pending = '';
    }
  }
  if (pending.isNotEmpty) {
    if (merged.isEmpty) {
      merged.add(pending);
    } else {
      merged[merged.length - 1] = '${merged.last} $pending';
    }
  }
  return merged;
}

/// Pieces of audio played as one (same sample rate).
PcmAudio mergeAudio(List<PcmAudio> parts) {
  if (parts.length == 1) return parts.single;
  final total = parts.fold<int>(0, (n, p) => n + p.samples.length);
  final out = Int16List(total);
  var at = 0;
  for (final p in parts) {
    out.setRange(at, at + p.samples.length, p.samples);
    at += p.samples.length;
  }
  return PcmAudio(out, parts.first.sampleRate);
}
