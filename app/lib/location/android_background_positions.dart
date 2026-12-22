import 'dart:async';

import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';

/// Cache owns the Android foreground service so requests can change while the
/// phone is locked. Permission, service status and foreground-only fixes stay
/// on geolocator.
class AndroidBackgroundPositions {
  const AndroidBackgroundPositions({this.onGroupHeartbeat});

  final Future<void> Function()? onGroupHeartbeat;

  static const _control = MethodChannel('co.cache/background_location');
  static const _events = EventChannel('co.cache/background_location_events');
  static final _references = Expando<String>();

  Stream<Position> positions(LocationSettings settings) {
    if (settings is! AndroidSettings || settings.foregroundNotificationConfig == null) {
      return Geolocator.getPositionStream(locationSettings: settings);
    }
    return _events.receiveBroadcastStream(settings.toJson()).transform(
      StreamTransformer.fromHandlers(
        handleData: (raw, out) {
          if (raw == 'groupHeartbeat') {
            final beat = onGroupHeartbeat;
            if (beat != null) unawaited(beat());
          } else {
            out.add(decode(raw as Map));
          }
        },
        handleError: (error, stack, out) => out.addError(
          switch (error) {
            PlatformException(code: 'PERMISSION_DENIED', :final message) => PermissionDeniedException(message),
            PlatformException(code: 'LOCATION_SERVICES_DISABLED') => const LocationServiceDisabledException(),
            _ => error,
          },
          stack,
        ),
      ),
    );
  }

  Future<bool> update(LocationSettings settings) async {
    if (settings is! AndroidSettings || settings.foregroundNotificationConfig == null) return false;
    return await _control.invokeMethod<bool>('update', settings.toJson()) ?? false;
  }

  static Position decode(Map raw) {
    final fix = Position.fromMap(raw);
    if (raw['height_reference'] case final String reference) _references[fix] = reference;
    return fix;
  }

  static String? heightReference(Position fix) => _references[fix];
}

/// Keeps the Groups demand separate from the merged notification text.
class SharedAndroidSettings extends AndroidSettings {
  SharedAndroidSettings({
    required this.groupSharing,
    super.accuracy,
    super.distanceFilter,
    super.intervalDuration,
    super.forceLocationManager,
    super.maxUpdateAge,
    super.useMSLAltitude,
    super.foregroundNotificationConfig,
  });

  final bool groupSharing;

  @override
  Map<String, dynamic> toJson() => {...super.toJson(), 'groupSharing': groupSharing};
}
