import 'dart:async';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../groups/group_change_notices.dart';
import '../groups/group_invite_notices.dart';
import '../groups/group_place_notices.dart' show GroupPlaceSink;
import '../platform.dart' as plat;
import '../settings/app_settings.dart';
import 'alert_watch.dart';
import 'browser_notification.dart';

/// Shows alert pop-ups (local notifications: nothing goes through a server) and reports which one was tapped.
abstract class AlertNotifier {
  /// Shows [a] the way [delivery] says (silent in quiet hours). Returns false when it could not be shown.
  Future<bool> show(NewAlert a, AlertDelivery delivery);
}

/// The phone's notifications. Two Android channels, so the person can tune each in system settings: "Alerts" (sound and vibration)
/// and "Alerts during quiet hours" (silent). On iPhone an extreme alert is Time Sensitive, so it can come through Focus.
class LocalAlertNotifier implements AlertNotifier {
  LocalAlertNotifier._();

  static final LocalAlertNotifier instance = LocalAlertNotifier._();

  final FlutterLocalNotificationsPlugin _plugin = FlutterLocalNotificationsPlugin();
  bool _ready = false;
  final StreamController<AlertFocus> _taps = StreamController<AlertFocus>.broadcast();

  /// A pop-up was tapped while the app was running.
  Stream<AlertFocus> get taps => _taps.stream;
  AlertFocus? _pendingDesktopFocus;

  bool showDesktopNotice(Map<String, dynamic> notice) {
    final focus = AlertFocus.fromPayload(notice['payload'] as String?);
    if (focus == null) return false;
    return showBrowserNotification(title: notice['title'] as String, body: notice['body'] as String, tag: focus.address,
      quiet: notice['quiet'] == true, extreme: notice['extreme'] == true, onTap: () => _taps.add(focus));
  }

  final StreamController<String> _inviteTaps = StreamController<String>.broadcast();

  /// A group invite's notification was tapped while the app was running: the invite's id (the invite prompt shows it).
  Stream<String> get groupInviteTaps => _inviteTaps.stream;

  /// The Android channel for group invites ("Group invites"): its own, so the person can tune it in system settings.
  static const kGroupInviteChannel = 'cache-group-invites';

  /// Shows a notification for a Nearby group invite (Android and iPhone). [expires] ends it by itself on Android; on the iPhone it stays until the invite is answered or cancelled. Returns false when it could not be shown.
  Future<bool> showGroupInvite({required String id, required String title, required String body, DateTime? expires}) async {
    // A browser shows its own notification (browser_notification.dart); a tap brings the invite up like the phone's does.
    if (plat.isWeb) return showBrowserNotification(title: title, body: body, tag: groupInvitePayload(id), quiet: false, extreme: false, onTap: () => _inviteTaps.add(id));
    if (!plat.isAndroid && !plat.isIOS) return false;
    try {
      await init();
      final left = expires?.difference(DateTime.now());
      await _plugin.show(
        id: id.hashCode & 0x7fffffff,
        title: title,
        body: body,
        payload: groupInvitePayload(id),
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            kGroupInviteChannel,
            'Group invites',
            channelDescription: 'A device nearby invites you to a group',
            importance: Importance.high,
            priority: Priority.high,
            icon: 'ic_stat_cache',
            category: AndroidNotificationCategory.event,
            timeoutAfter: left != null && left > Duration.zero ? left.inMilliseconds : null,
          ),
          iOS: DarwinNotificationDetails(presentSound: true, interruptionLevel: InterruptionLevel.active),
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// The Android channel for a member arriving or landing ("Group arrivals"): its own, so the person can tune it in system settings.
  static const kGroupPlaceChannel = 'cache-group-arrivals';

  /// Shows a notification for a member arriving in a town or landing (Android and iPhone; on the iPhone the notification permission is the one the group changes ask for). Returns false when it could not be shown.
  Future<bool> showGroupPlace({required String id, required String title, required String body}) async {
    if (plat.isWeb) return showBrowserNotification(title: title, body: body, tag: 'place:$id', quiet: false, extreme: false, onTap: () {});
    if (!plat.isAndroid && !plat.isIOS) return false;
    try {
      await init();
      await _plugin.show(
        id: ('place:$id').hashCode & 0x7fffffff,
        title: title,
        body: body,
        notificationDetails: NotificationDetails(
          android: const AndroidNotificationDetails(
            kGroupPlaceChannel,
            'Group arrivals',
            channelDescription: 'A member of a group arrives in a town or lands',
            importance: Importance.defaultImportance,
            priority: Priority.defaultPriority,
            icon: 'ic_stat_cache',
            category: AndroidNotificationCategory.event,
          ),
          iOS: DarwinNotificationDetails(presentSound: true, interruptionLevel: InterruptionLevel.active),
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Takes a group invite's notification away.
  Future<void> cancelGroupInvite(String id) async {
    if (!plat.isAndroid && !plat.isIOS) return;
    try {
      await init();
      await _plugin.cancel(id: id.hashCode & 0x7fffffff);
    } catch (_) {}
  }

  final StreamController<GroupRequestTap> _requestTaps = StreamController<GroupRequestTap>.broadcast();

  /// A join request's notification, or one of its Approve and Reject buttons, was tapped while the app was running.
  Stream<GroupRequestTap> get groupRequestTaps => _requestTaps.stream;

  /// The Android channel for what happens in the person's groups ("Group changes").
  static const kGroupChangeChannel = 'cache-group-changes';

  /// Shows a notification for a change in a group (Android only). With [request] it asks about that join request and carries the
  /// buttons Approve and Reject (they open Cache and send the answer). Returns false when it could not be shown.
  Future<bool> showGroupChange({required String id, required String title, required String body, String? request}) async {
    // A browser has no action buttons here: a tap on a join request opens the app, where the request's card has Approve and Reject.
    if (plat.isWeb) {
      return showBrowserNotification(
        title: title,
        body: body,
        tag: id,
        quiet: false,
        extreme: false,
        onTap: () {
          if (request != null) _requestTaps.add(GroupRequestTap(request, null));
        },
      );
    }
    if (!plat.isAndroid && !plat.isIOS) return false;
    try {
      await init();
      await _plugin.show(
        id: id.hashCode & 0x7fffffff,
        title: title,
        body: body.isEmpty ? null : body,
        payload: request == null ? null : groupRequestPayload(request),
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            kGroupChangeChannel,
            'Group changes',
            channelDescription: 'Someone asks to join a group, joins, leaves, is removed, or the group is renamed',
            importance: Importance.high,
            priority: Priority.high,
            icon: 'ic_stat_cache',
            category: AndroidNotificationCategory.event,
            actions: request == null
                ? null
                : const [
                    AndroidNotificationAction(kRequestApprove, 'Approve', showsUserInterface: true),
                    AndroidNotificationAction(kRequestReject, 'Reject', showsUserInterface: true),
                  ],
          ),
          iOS: DarwinNotificationDetails(presentSound: true, interruptionLevel: InterruptionLevel.active, categoryIdentifier: request == null ? null : kRequestCategory),
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Takes a group change's notification away.
  Future<void> cancelGroupChange(String id) async {
    if (!plat.isAndroid && !plat.isIOS) return;
    try {
      await init();
      await _plugin.cancel(id: id.hashCode & 0x7fffffff);
    } catch (_) {}
  }

  static const kRequestApprove = 'approve', kRequestReject = 'reject';

  /// The iPhone category that gives a join request's notification its Approve and Reject buttons.
  static const kRequestCategory = 'group-request';

  static const _loud = AndroidNotificationDetails(
    'cache-alerts',
    'Alerts',
    channelDescription: 'Warnings and fires near the places you watch',
    importance: Importance.high,
    priority: Priority.high,
    icon: 'ic_stat_cache',
    category: AndroidNotificationCategory.event,
  );

  static const _quiet = AndroidNotificationDetails(
    'cache-alerts-quiet',
    'Alerts during quiet hours',
    channelDescription: 'Alerts that arrive during your quiet hours, without sound',
    importance: Importance.low,
    priority: Priority.low,
    playSound: false,
    enableVibration: false,
    icon: 'ic_stat_cache',
  );

  /// Sets the plugin up (safe to call again). In the app, [onTap] gets taps while it runs; the tap that started the app is
  /// returned by [launchFocus].
  Future<void> init() async {
    if (_ready) return;
    // A browser shows its own notifications (browser_notification.dart); the phone's plugin has nothing to set up there.
    if (plat.isWeb) {
      _ready = true;
      listenDesktopAlertLinks((payload) {
        final focus = AlertFocus.fromPayload(payload);
        if (focus == null) return;
        if (_taps.hasListener) {
          _taps.add(focus);
        } else {
          _pendingDesktopFocus = focus;
        }
      });
      return;
    }
    await _plugin.initialize(
      settings: InitializationSettings(
        android: const AndroidInitializationSettings('ic_stat_cache'),
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
          notificationCategories: [
            DarwinNotificationCategory(kRequestCategory, actions: [
              DarwinNotificationAction.plain(kRequestApprove, 'Approve', options: {DarwinNotificationActionOption.foreground}),
              DarwinNotificationAction.plain(kRequestReject, 'Reject', options: {DarwinNotificationActionOption.foreground}),
            ]),
          ],
        ),
      ),
      onDidReceiveNotificationResponse: (r) {
        final request = groupRequestFromPayload(r.payload);
        if (request != null) {
          _requestTaps.add(GroupRequestTap(request, r.actionId == kRequestApprove ? true : (r.actionId == kRequestReject ? false : null)));
          return;
        }
        final invite = groupInviteFromPayload(r.payload);
        if (invite != null) {
          _inviteTaps.add(invite);
          return;
        }
        final f = AlertFocus.fromPayload(r.payload);
        if (f != null) _taps.add(f);
      },
    );
    _ready = true;
  }

  /// The pop-up that opened the app, if one did.
  Future<AlertFocus?> launchFocus() async {
    if (plat.isWeb) {
      await init();
      final focus = _pendingDesktopFocus;
      _pendingDesktopFocus = null;
      return focus;
    }
    await init();
    final d = await _plugin.getNotificationAppLaunchDetails();
    if (d == null || !d.didNotificationLaunchApp) return null;
    return AlertFocus.fromPayload(d.notificationResponse?.payload);
  }

  @override
  Future<bool> show(NewAlert a, AlertDelivery delivery) async {
    if (delivery == AlertDelivery.none) return false;
    if (plat.isWeb) {
      final f = AlertFocus.fromPayload(a.payload);
      return showBrowserNotification(
        title: a.title,
        body: a.body,
        tag: a.item.address,
        quiet: delivery == AlertDelivery.silent,
        extreme: a.extreme,
        onTap: () {
          if (f != null) _taps.add(f);
        },
      );
    }
    try {
      await init();
      final quiet = delivery == AlertDelivery.silent;
      await _plugin.show(
        id: a.item.address.hashCode & 0x7fffffff,
        title: a.title,
        body: a.body.isEmpty ? null : a.body,
        payload: a.payload,
        notificationDetails: NotificationDetails(
          android: quiet ? _quiet : _loud,
          iOS: DarwinNotificationDetails(
            presentSound: !quiet,
            interruptionLevel: a.extreme && !quiet ? InterruptionLevel.timeSensitive : (quiet ? InterruptionLevel.passive : InterruptionLevel.active),
          ),
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }
}

/// The payload of a group invite's notification, and the invite id read back from it (null for any other payload).
String groupInvitePayload(String inviteId) => 'group-invite:$inviteId';

String? groupInviteFromPayload(String? payload) {
  const p = 'group-invite:';
  if (payload == null || !payload.startsWith(p) || payload.length == p.length) return null;
  return payload.substring(p.length);
}

/// The phone's notifications for group invites ([GroupInviteNotices] tells it what to show).
class LocalGroupInviteSink implements GroupInviteSink {
  const LocalGroupInviteSink();

  @override
  Future<bool> show({required String id, required String title, required String body, DateTime? expires}) =>
      LocalAlertNotifier.instance.showGroupInvite(id: id, title: title, body: body, expires: expires);

  @override
  Future<void> cancel(String id) => LocalAlertNotifier.instance.cancelGroupInvite(id);
}

/// The payload of a join request's notification, and the request id read back from it (null for any other payload).
String groupRequestPayload(String request) => 'group-request:$request';

String? groupRequestFromPayload(String? payload) {
  const p = 'group-request:';
  if (payload == null || !payload.startsWith(p) || payload.length == p.length) return null;
  return payload.substring(p.length);
}

/// A tap on a join request's notification: [approve] is true for its Approve button, false for Reject, null for the notification itself.
class GroupRequestTap {
  const GroupRequestTap(this.request, this.approve);

  final String request;
  final bool? approve;
}

/// The phone's notifications for group changes ([GroupChangeNotices] tells it what to show).
class LocalGroupChangeSink implements GroupChangeSink {
  const LocalGroupChangeSink();

  @override
  Future<bool> show({required String id, required String title, required String body, String? request}) =>
      LocalAlertNotifier.instance.showGroupChange(id: id, title: title, body: body, request: request);

  @override
  Future<void> cancel(String id) => LocalAlertNotifier.instance.cancelGroupChange(id);
}

/// The phone's notifications for a member arriving in a town or landing ([GroupPlaceNotices] tells it what to show).
class LocalGroupPlaceSink implements GroupPlaceSink {
  const LocalGroupPlaceSink();

  @override
  Future<bool> show({required String id, required String title, required String body}) => LocalAlertNotifier.instance.showGroupPlace(id: id, title: title, body: body);
}
