import 'dart:io';

import 'package:cache/platform/app_log.dart';
import 'package:cache/platform/multicast_lock.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a multicast lock that fails is logged with its error, and sharing goes on without it', () async {
    final dir = Directory.systemTemp.createTempSync('multicast-log');
    addTearDown(() async {
      await appLog.close();
      dir.deleteSync(recursive: true);
    });
    await appLog.open(dir);
    const channel = MethodChannel('test/multicast-fails');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (c) async => throw PlatformException(code: 'NO_LOCK', message: 'denied by the system'));
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    expect(await MulticastLock(channel: channel).acquire(), isFalse);
    await appLog.flush();
    final text = [for (final f in appLog.logFiles.reversed) f.readAsStringSync()].join();
    expect(text, contains('Multicast lock could not be taken'));
    expect(text, contains('PlatformException'), reason: 'the error is named by its type at Standard level');
  });
}
