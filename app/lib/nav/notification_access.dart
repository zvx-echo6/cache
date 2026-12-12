import 'package:flutter/services.dart';

/// Where the phone's notification permission stands for Cache (iPhone): the system shows its prompt only while it is [notAsked].
enum NotificationPermission {
  allowed,
  notAllowed,
  notAsked;

  static NotificationPermission? parse(Object? v) => switch (v) {
    'allowed' => allowed,
    'notAllowed' => notAllowed,
    'notAsked' => notAsked,
    _ => null,
  };
}

/// Whether the app may show notifications, requested through each platform's native permission flow.
/// Android guidance uses an ongoing foreground-service notification; iOS uses its system notification authorization.
abstract class NotificationAccess {
  /// Shows the system prompt when there is one and has not been answered; the answer is whether notifications are allowed.
  Future<bool> request();

  /// Where the permission stands now, read without asking; null where the platform cannot say (Android, a browser).
  Future<NotificationPermission?> status();
}

class PlatformNotificationAccess implements NotificationAccess {
  static const MethodChannel _channel = MethodChannel('co.cache/network_access');

  @override
  Future<bool> request() async {
    try {
      return await _channel.invokeMethod<bool>('notifications') ?? true;
    } on MissingPluginException {
      return true;
    }
  }

  @override
  Future<NotificationPermission?> status() async {
    try {
      return NotificationPermission.parse(await _channel.invokeMethod<String>('notificationStatus'));
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
