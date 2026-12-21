import 'package:flutter/material.dart';

import 'theme.dart';

/// The artwork made by tool/brand_assets.dart: module tiles, wordmark, logo and the launch scene.
enum BrandTile {
  library,
  maps,
  videos,
  games,
  journal,
  tools,
  weather,
  alerts,
  shortcuts,
  routes,
  chat,
  settings,
  home,
  ask,
}

/// In a single-hue theme (Tactical) the painted art is shown in that hue; otherwise it stays in full colour.
Widget _tinted(BuildContext context, Widget art) {
  final f = context.t.brandFilter;
  return f == null ? art : ColorFiltered(colorFilter: f, child: art);
}

/// A module tile picture (painted stone tile, already cut out of its background).
class BrandTileImage extends StatelessWidget {
  const BrandTileImage(this.tile, {super.key, this.size = 56});

  final BrandTile tile;
  final double size;

  @override
  Widget build(BuildContext context) => _tinted(
    context,
    Image.asset(
      'assets/brand/tiles/${tile.name}.png',
      width: size,
      height: size,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.medium,
      excludeFromSemantics: true,
    ),
  );
}

/// The Cache wordmark: parchment lettering for dark themes, charcoal for light ones.
class BrandWordmark extends StatelessWidget {
  const BrandWordmark({super.key, this.height = 28});

  final double height;

  @override
  Widget build(BuildContext context) {
    final light = Theme.of(context).brightness == Brightness.light;
    return Semantics(
      label: 'Cache',
      child: _tinted(
        context,
        Image.asset(
          light
              ? 'assets/brand/wordmark_charcoal.png'
              : 'assets/brand/wordmark_parchment.png',
          height: height,
          fit: BoxFit.contain,
          alignment: Alignment.centerLeft,
          filterQuality: FilterQuality.medium,
          excludeFromSemantics: true,
        ),
      ),
    );
  }
}

/// The launch artwork covers the app until the UI has the data it needs.
class StartupCover extends StatelessWidget {
  const StartupCover({super.key, required this.themeRead, required this.layoutRead, required this.pinRead, required this.child});

  final bool themeRead, layoutRead, pinRead;
  final Widget child;

  static bool canRelease({required bool themeRead, required bool layoutRead, required bool pinRead}) =>
      themeRead && layoutRead && pinRead;

  bool get released => canRelease(themeRead: themeRead, layoutRead: layoutRead, pinRead: pinRead);

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      ExcludeFocus(
        excluding: !released,
        child: ExcludeSemantics(excluding: !released, child: child),
      ),
      IgnorePointer(
        ignoring: released,
        child: AnimatedOpacity(
          opacity: released ? 0 : 1,
          duration: const Duration(milliseconds: 350),
          curve: Curves.easeOut,
          child: const LaunchScreen(),
        ),
      ),
    ],
  );
}

/// Shown while the app reads its theme, layout and lock state, then fades away.
class LaunchScreen extends StatelessWidget {
  const LaunchScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Brand.charcoal,
      child: _tinted(
        context,
        Stack(
          fit: StackFit.expand,
          children: [
            Image.asset(
              'assets/brand/splash_scene.jpg',
              fit: BoxFit.cover,
              alignment: Alignment.bottomCenter,
            ),
            // Darken the top a little so the logo and wordmark stand out of the sky.
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.center,
                  colors: [Color(0x73000000), Color(0x00000000)],
                ),
              ),
            ),
            Align(
              alignment: const Alignment(0, -0.42),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Image.asset(
                    'assets/brand/logo.png',
                    width: 150,
                    filterQuality: FilterQuality.medium,
                  ),
                  const SizedBox(height: 14),
                  Image.asset(
                    'assets/brand/wordmark_parchment.png',
                    width: 220,
                    filterQuality: FilterQuality.medium,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
