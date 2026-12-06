import 'package:flutter/material.dart';

import '../layout/adaptive.dart';
import '../theme.dart';
import 'emergency_number.dart';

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

/// The emergency number for this device's region, as text (the same choice the dialer uses).
String currentEmergencyNumber() => emergencyNumberFor(deviceRegion());

/// The wording shown next to the number where this device cannot dial.
const String kUseAPhoneText = 'Use a phone. Put it on speaker.';

/// Opens the dialer (never places the call); says so when it cannot.
Future<void> dialEmergency(BuildContext context, Future<bool> Function()? openDialer) async {
  final ok = await (openDialer ?? () => openEmergencyDialer())();
  if (!ok && context.mounted) {
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text("Couldn't open the phone app. Dial the emergency number yourself.")));
  }
}

/// "Emergency number: 911" as text, with "Use a phone. Put it on speaker." where there is no dialer.
class EmergencyNumberLine extends StatelessWidget {
  const EmergencyNumberLine({super.key, required this.canCall, this.big = false});

  final bool canCall;
  final bool big;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final number = currentEmergencyNumber();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      Text.rich(
        TextSpan(children: [
          TextSpan(text: 'Emergency number: ', style: TextStyle(fontSize: big ? 20 : 16, color: k.secondary)),
          TextSpan(text: number, style: TextStyle(fontSize: big ? 32 : 22, fontWeight: FontWeight.w800, color: k.emergency)),
        ]),
        key: const ValueKey('emergency-number'),
      ),
      if (!canCall) Text(kUseAPhoneText, key: const ValueKey('use-a-phone'), style: TextStyle(fontSize: big ? 18 : 15, color: k.text)),
    ]);
  }
}

/// A bar fixed to the bottom of a screen.
class FirstAidBottomBar extends StatelessWidget {
  const FirstAidBottomBar({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.surface,
    elevation: 6,
    child: SafeArea(
      top: false,
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1100),
          child: Padding(padding: EdgeInsets.fromLTRB(MediaQuery.sizeOf(context).width >= 900 ? 24 : 16, 8, MediaQuery.sizeOf(context).width >= 900 ? 24 : 16, 8), child: child),
        ),
      ),
    ),
  );
}
