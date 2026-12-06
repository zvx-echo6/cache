import 'package:flutter/material.dart';

import '../layout/adaptive.dart';

/// Use the space assigned to the route. A narrow pane on a large monitor
/// still needs the compact layout, just like a split-screen tablet.
class FirstAidFrame extends StatelessWidget {
  const FirstAidFrame({super.key, required this.builder, this.desktopMaxWidth = kDesktopDetailMaxWidth});

  final Widget Function(BuildContext context, bool split) builder;

  final double desktopMaxWidth;

  static bool fits(BuildContext context, double width, double height) {
    final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
    return width >= kTwoColumnMinWidth * scale.clamp(1, 2) + 48 && height >= kShortHeight;
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final split = fits(context, box.maxWidth, box.maxHeight);
      return ContentWidth(
        maxWidth: split ? desktopMaxWidth : kContentMaxWidth,
        child: SizedBox.expand(
          child: Padding(
            padding: split ? const EdgeInsets.fromLTRB(24, 24, 24, 16) : EdgeInsets.zero,
            child: builder(context, split),
          ),
        ),
      );
    },
  );
}

/// Both columns can grow with the text scale and scroll as one document.
class FirstAidColumns extends StatelessWidget {
  const FirstAidColumns({super.key, required this.left, required this.right, this.leftFlex = 2, this.rightFlex = 3});

  final Widget left, right;
  final int leftFlex, rightFlex;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.only(bottom: 24),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(flex: leftFlex, child: left),
        const SizedBox(width: kTwoColumnGap),
        Expanded(flex: rightFlex, child: right),
      ],
    ),
  );
}

/// Wrap entries at their natural height, including at larger text sizes.
class FirstAidGrid extends StatelessWidget {
  const FirstAidGrid({super.key, required this.children, this.minColumnWidth = 300});

  final List<Widget> children;
  final double minColumnWidth;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      const gap = 12.0;
      final double width = box.maxWidth >= minColumnWidth * 2 + gap
          ? (box.maxWidth - gap) / 2
          : box.maxWidth;
      return Wrap(
        spacing: gap, runSpacing: gap,
        children: [for (final child in children) SizedBox(width: width, child: child)],
      );
    },
  );
}
