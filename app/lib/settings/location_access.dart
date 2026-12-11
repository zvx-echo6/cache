import 'package:geolocator/geolocator.dart';

/// How far the person has let Cache use the phone's position.
enum LocationAccess {
  /// Allowed all the time, so alerts and updates can work in the background.
  always,

  /// Allowed while Cache is open.
  whileUsing,

  /// Not allowed (never asked, or said no this time): asking again shows the system prompt.
  denied,

  /// Refused for good: only the phone's settings can change it.
  blocked,
}

/// Reads the real permission, behind a seam for tests. (LocationService does the asking; this tells "always" from "while using",
/// which it does not.)
abstract class LocationAccessProbe {
  Future<LocationAccess> read();

  /// Asks the phone for "all the time" once "while using" is given (Android 11 and later sends the person to the settings page for
  /// it; iPhone shows "Change to Always Allow"), and gives what the phone allows afterwards. The default only reads.
  Future<LocationAccess> upgrade() => read();
}

class GeolocatorAccessProbe implements LocationAccessProbe {
  @override
  Future<LocationAccess> upgrade() async {
    try {
      if (await read() == LocationAccess.whileUsing) await Geolocator.requestPermission();
    } catch (_) {}
    return read();
  }

  @override
  Future<LocationAccess> read() async {
    try {
      return switch (await Geolocator.checkPermission()) {
        LocationPermission.always => LocationAccess.always,
        LocationPermission.whileInUse => LocationAccess.whileUsing,
        LocationPermission.deniedForever => LocationAccess.blocked,
        _ => LocationAccess.denied,
      };
    } catch (_) {
      return LocationAccess.denied;
    }
  }
}
