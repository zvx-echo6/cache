// The phone's screen lock on iOS goes through the same channel as Android; desktop (and the web) have none to ask.

import 'package:cache/platform/device_lock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('co.cache/device_lock');

  Future<DeviceLockResult> askOn(TargetPlatform platform, Object? answer, List<Object?> asked) async {
    debugDefaultTargetPlatformOverride = platform;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      asked.add(call.arguments);
      if (answer is PlatformException) throw answer;
      return answer;
    });
    try {
      return await DeviceLock.confirm(title: 'Remove Kid?', description: 'Confirm it is you.');
    } finally {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    }
  }

  test('iOS asks the channel with the title and description, and maps ok, none and cancelled', () async {
    final asked = <Object?>[];
    expect(await askOn(TargetPlatform.iOS, 'ok', asked), DeviceLockResult.ok);
    expect(asked.single, {'title': 'Remove Kid?', 'description': 'Confirm it is you.'});
    expect(await askOn(TargetPlatform.iOS, 'none', []), DeviceLockResult.none);
    expect(await askOn(TargetPlatform.iOS, 'cancelled', []), DeviceLockResult.cancelled);
    expect(await askOn(TargetPlatform.iOS, PlatformException(code: 'x'), []), DeviceLockResult.cancelled);
  });

  test('iOS with no native side answers none', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      expect(await DeviceLock.confirm(title: 't', description: 'd'), DeviceLockResult.none);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('Linux, Windows and macOS never ask the channel and answer none', () async {
    for (final p in [TargetPlatform.linux, TargetPlatform.windows, TargetPlatform.macOS]) {
      final asked = <Object?>[];
      expect(await askOn(p, 'ok', asked), DeviceLockResult.none);
      expect(asked, isEmpty);
    }
  });
}
