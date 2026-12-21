import 'package:cache/platform/launch_clock.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('release and the first interactive frame can precede app and core readiness', () {
    final lines = <String>[];
    final c = LaunchClock(lines.add)..begin();
    c.firstShellFrame();
    c.firstRasterizedFrame();
    c.overlayReleased(requiresPin: false);
    c.firstShellFrame();
    c.coreReady();
    c.coreReady();
    c.appReady();
    expect(lines, [
      contains('Dart entry'),
      contains('first rasterized frame'),
      contains('overlay released'),
      contains('first Shell frame after release'),
      contains('search core finished'),
      contains('app ready'),
    ]);
  });

  test('the lock screen and first Shell frame are recorded separately', () {
    final lines = <String>[];
    final c = LaunchClock(lines.add)..begin();
    c.overlayReleased(requiresPin: true);
    c.firstShellFrame();
    expect(lines[1], contains('PIN required: true'));
    expect(lines[2], contains('after PIN'));
  });
}
