import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../theme.dart';

/// A small square icon: the picture when there is one, else the first letter of the name.
class LetterIcon extends StatelessWidget {
  const LetterIcon({super.key, required this.title, this.file, this.bytes, this.size = 32, this.tint = false});

  final String title;
  final File? file;
  final Uint8List? bytes;
  final double size;

  /// The picture goes through the theme's [CacheTokens.brandFilter] (null in the full-colour themes: no change).
  final bool tint;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final letter = title.isEmpty ? '?' : title.characters.first.toUpperCase();
    final fallback = Center(child: Text(letter, style: TextStyle(fontSize: size * 0.42, fontWeight: FontWeight.w700, color: k.accent)));
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: size,
        height: size,
        color: k.background,
        child: file == null && bytes == null
            ? fallback
            : () {
                final picture = bytes != null
                    ? Image.memory(bytes!, fit: BoxFit.cover, errorBuilder: (_, _, _) => fallback)
                    : Image.file(file!, fit: BoxFit.cover, errorBuilder: (_, _, _) => fallback);
                final f = tint ? k.brandFilter : null;
                return f == null ? picture : ColorFiltered(colorFilter: f, child: picture);
              }(),
      ),
    );
  }
}
