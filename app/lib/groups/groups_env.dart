import 'package:flutter/widgets.dart' show BuildContext;

import '../location/location_service.dart';
import '../sharing/groups_models.dart' show FixedLocation;
import '../platform/device_lock.dart';
import '../settings/location_access.dart';
import '../sharing/link_scan.dart';
import '../sharing/nearby.dart';
import 'groups_background_location.dart';
import 'groups_controller.dart';
import 'group_place_events.dart' show GroupPlaceEvent;

/// What the Groups screens need besides the groups themselves. The app gives the real ones; a test gives its own (or leaves them out).
class GroupsEnv {
  GroupsEnv({
    required this.groups,
    this.location,
    this.access,
    this.scanner,
    this.share,
    this.nearby,
    this.confirmLock,
    this.ios,
    this.background,
    this.openPlace,
    this.askNotifications,
    this.fixedLocation = false,
    this.pickSpot,
  });

  final GroupsController groups;

  /// The phone's position (the app's one location plumbing); null: sharing is turned on without asking for the permission (tests).
  final LocationService? location;

  /// Reads how far Cache may use the position (Always, While using, ...), for the explainer; null: the explainer is always shown.
  final LocationAccessProbe? access;

  /// Reads a code with the camera; null: this platform's own (none on Linux and the web).
  final LinkScanner? scanner;

  /// Sends text through the phone's share sheet; the real one when null.
  final Future<void> Function(String text)? share;

  /// The Nearby list for "Add devices"; one on the sharing engine when null.
  final NearbyController Function()? nearby;

  /// The screen lock before a device is removed; the real one when null.
  final Future<DeviceLockResult> Function(String title, String description)? confirmLock;

  /// The iPhone wording of the location explainer; null: this platform's.
  final bool? ios;

  /// The background position service, told when sharing starts or the permission changes; null in tests.
  final GroupsBackgroundLocation? background;

  /// Opens a place event (a row of the Activity) on the Maps tab: a pin for an exact sharer, an area for an approximate one; null in tests.
  final void Function(GroupPlaceEvent event)? openPlace;

  /// Asks for notification permission (iPhone; null: nothing to ask), run right before this device first shares its location with a group.
  final Future<void> Function()? askNotifications;

  /// Cache on Linux (a browser): the device has no GPS, so a group's "Your location" shows the place the server was told it is in, with
  /// "Set this device's location", where a phone would ask for the location permission.
  final bool fixedLocation;

  /// Picks a point on the map (the app's own "Choose on map" picker) for the device's location; null: only coordinates can be typed.
  final Future<FixedLocation?> Function(BuildContext context, FixedLocation? start)? pickSpot;
}
