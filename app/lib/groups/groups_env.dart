import 'package:flutter/widgets.dart' show BuildContext;
import 'package:share_plus/share_plus.dart' show ShareParams;

import '../location/location_service.dart';
import '../nav/notification_access.dart' show NotificationPermission;
import '../sharing/groups_models.dart' show FixedLocation;
import '../platform/device_lock.dart';
import '../platform/fresh_auth.dart' show FreshAuthAnswer;
import '../platform/owner_check.dart';
import '../settings/location_access.dart';
import '../sharing/link_scan.dart';
import '../sharing/nearby.dart';
import '../sharing/settings_sync.dart' show SettingsSync;
import 'groups_background_location.dart';
import 'groups_controller.dart';
import 'group_place_events.dart' show GroupPlaceEvent;

/// What the Groups screens need besides the groups themselves. The app gives the real ones; a test gives its own (or leaves them out).
class GroupsEnv {
  GroupsEnv({
    required this.groups,
    this.settingsSync,
    this.location,
    this.access,
    this.scanner,
    this.share,
    this.shareInvite,
    this.nearby,
    this.confirmLock,
    this.serverPassword,
    this.ios,
    this.background,
    this.openPlace,
    this.askNotifications,
    this.notificationStatus,
    this.fixedLocation = false,
    this.pickSpot,
  });

  final GroupsController groups;
  final SettingsSync? settingsSync;

  /// The phone's position (the app's one location plumbing); null: sharing is turned on without asking for the permission (tests).
  final LocationService? location;

  /// Reads how far Cache may use the position (Always, While using, ...), for the explainer; null: the explainer is always shown.
  final LocationAccessProbe? access;

  /// Reads a code with the camera; null: this platform's own (none on Linux and the web).
  final LinkScanner? scanner;

  /// Sends text through the phone's share sheet; the real one when null.
  final Future<void> Function(String text)? share;

  /// Sends a group invite with its QR picture through the existing share sheet.
  final Future<void> Function(ShareParams params)? shareInvite;

  /// The Nearby list for "Add devices"; one on the sharing engine when null.
  final NearbyController Function()? nearby;

  /// The screen lock before removing a device or widening sharing.
  final Future<DeviceLockResult> Function(String title, String description)? confirmLock;

  /// Cache on Linux (a browser): checks the server's sign-in password typed again before a removal (no screen lock there); null on a
  /// phone, where [confirmLock] is asked.
  final Future<FreshAuthAnswer> Function(String password)? serverPassword;

  Future<OwnerProof?> confirmShare(BuildContext context, String groupName) {
    final sharing = groups.sharing;
    return confirmSharingOwner(
      context,
      browser: sharing.onServer,
      title: 'Share with $groupName',
      action: 'add to sharing with $groupName',
      lock: confirmLock,
      serverPassword: serverPassword,
      onNoLock: sharing.groupWideningScreenLockAbsent,
    );
  }

  /// The iPhone wording of the location explainer; null: this platform's.
  final bool? ios;

  /// The background position service, told when sharing starts or the permission changes; null in tests.
  final GroupsBackgroundLocation? background;

  /// Opens a place event (a row of the Activity) on the Maps tab: a pin for an exact sharer, an area for an approximate one; null in tests.
  final void Function(GroupPlaceEvent event)? openPlace;

  /// Asks for notification permission (null: nothing to ask): after a create or a join (see [notificationStatus]) and right before this
  /// device first shares its location with a group.
  final Future<void> Function()? askNotifications;

  /// Where the phone's notification permission stands, read without asking; null where the platform cannot say (a browser, tests):
  /// then the Groups screens do not explain it first (the browser asks on its own once there is a group).
  final Future<NotificationPermission?> Function()? notificationStatus;

  /// Cache on Linux (a browser): the device has no GPS, so a group's "Your location" shows the place the server was told it is in, with
  /// "Set this device's location", where a phone would ask for the location permission.
  final bool fixedLocation;

  /// Picks a point on the map (the app's own "Choose on map" picker) for the device's location; null: only coordinates can be typed.
  final Future<FixedLocation?> Function(BuildContext context, FixedLocation? start)? pickSpot;
}
