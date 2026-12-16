import 'dart:io';

import 'package:cache/location/location_service.dart';
import 'package:cache/nav/nav_state.dart';
import 'package:cache/nav/speaker.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/nav/voice_names.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../nav_fakes.dart';
import 'settings_rig.dart' show RigPositionSource;

class VoiceNavRig {
  VoiceNavRig._(this.nav, this.backend, this.gps, this.location);

  final NavState nav;
  final FakeBackend backend;
  final FakeNavPosition gps;
  final LocationService location;

  static Future<VoiceNavRig> create({
    required Speaker speaker,
    required VoiceNamesResolver resolver,
    required ValueListenable<int?> generation,
    FakeBackend? backend,
    DateTime Function()? clock,
  }) async {
    final dir = await Directory.systemTemp.createTemp('voice_nav_');
    addTearDown(() => dir.delete(recursive: true));
    final location = LocationService(
      source: RigPositionSource(),
      settingsDirOverride: dir,
    );
    await location.init();
    final gps = FakeNavPosition();
    final map = backend ?? FakeBackend();
    final nav = NavState(
      backend: map,
      location: location,
      speaker: speaker,
      positionSource: gps,
      fmt: const Fmt(UnitSystem.imperial),
      resolveVoiceNames: resolver,
      voiceNamesGeneration: generation,
      clock: clock,
    );
    addTearDown(() async {
      if (nav.guiding) await nav.end();
      nav.dispose();
      location.dispose();
      await gps.controller.close();
    });
    return VoiceNavRig._(nav, map, gps, location);
  }

  Future<void> progress(
    double fraction, {
    bool offRoute = false,
    bool arrived = false,
    void Function()? beforeFix,
  }) async {
    backend.onProgress = (route, _, _) async => MapProgress.fromJson(
      fakeProgressJson(
        route.raw,
        fraction,
        offRoute: offRoute,
        arrived: arrived,
      ),
    );
    beforeFix?.call();
    gps.controller.add(fixAt(42.5, -113.8));
    await pumpEventQueue(times: 2);
  }
}
