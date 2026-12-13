import 'dart:convert';
import 'dart:io';

import 'package:cache/nav/voice_guidance/voice_level.dart';
import 'package:cache/screens/settings/maps_page.dart';
import 'package:cache/sharing/settings_files.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings_rig.dart';

void main() {
  group('Voice guidance levels', () {
    test('three defaults, one per group of ways of travel; Rally only for off-road vehicles; unbuilt steps hidden behind one constant', () {
      expect(VoiceTravelGroup.road.defaultLevel, VoiceLevel.callouts);
      expect(VoiceTravelGroup.offroadVehicle.defaultLevel, VoiceLevel.copilot);
      expect(VoiceTravelGroup.foot.defaultLevel, VoiceLevel.callouts);
      // Once every step is built:
      expect(VoiceTravelGroup.road.offeredFor(allBuilt: true), [VoiceLevel.directionsOnly, VoiceLevel.landmarks, VoiceLevel.callouts, VoiceLevel.copilot]);
      expect(VoiceTravelGroup.offroadVehicle.offeredFor(allBuilt: true), VoiceLevel.values);
      expect(VoiceTravelGroup.foot.offeredFor(allBuilt: true), [VoiceLevel.directionsOnly, VoiceLevel.landmarks, VoiceLevel.callouts]);
      // Now: only the steps that are built.
      expect(kVoiceStepsBeyondLandmarksBuilt, isFalse);
      for (final g in VoiceTravelGroup.values) {
        expect(g.offered, [VoiceLevel.directionsOnly, VoiceLevel.landmarks]);
      }
    });

    test('the names the settings helper keeps are the enum\'s', () {
      expect(kVoiceLevelNames, [for (final l in VoiceLevel.values) l.name]);
      expect(kVoiceGroupNames, [for (final g in VoiceTravelGroup.values) g.name]..sort());
    });
  });

  testWidgets('MapsState keeps a level per group in maps.json, reads it back, and takes a linked device\'s choices', (tester) async {
    final r = await SettingsRig.create(tester);
    await tester.runAsync(() async {
      expect(r.maps.voiceLevelForMode('drive'), VoiceLevel.landmarks, reason: 'the default, brought down to the highest step built');
      expect(r.maps.voiceLevelsChosen, isEmpty);
      r.maps.setVoiceLevel(VoiceTravelGroup.foot, VoiceLevel.directionsOnly);
      expect(r.maps.voiceLevelForMode('walk'), VoiceLevel.directionsOnly);
      expect(r.maps.voiceLevelForMode('offroad_foot'), VoiceLevel.directionsOnly);
      expect(r.maps.voiceLevelForMode('bike'), VoiceLevel.landmarks);
      await r.maps.flush();
      final file = jsonDecode(File('${r.dir.path}/maps.json').readAsStringSync()) as Map;
      expect(file['voice_guidance'], {'foot': 'directionsOnly'});
      // A choice of a step that is not built yet is kept, and brought down when used.
      r.maps.setVoiceLevels({'road': 'rally', 'offroadVehicle': 'copilot', 'nonsense': 'landmarks', 'foot': 'nope'});
      expect(r.maps.voiceLevelsChosen, {'offroadVehicle': 'copilot', 'road': 'rally'});
      expect(r.maps.voiceLevelForMode('drive'), VoiceLevel.landmarks);
      // The settings helper reads and writes the same file field.
      final files = SettingsFiles(IoSettingsFileAccess(r.dir));
      await r.maps.flush();
      expect(await files.read('maps.voice_guidance'), {'offroadVehicle': 'copilot', 'road': 'rally'});
      await files.write('maps.voice_guidance', {'foot': 'landmarks'});
      await r.maps.reload();
      expect(r.maps.voiceLevelsChosen, {'foot': 'landmarks'});
    });
    await r.dispose(tester);
  });

  testWidgets('Settings > Maps: the Voice guidance group has a line per group of travel, offers only the built steps, and keeps the pick', (tester) async {
    final r = await SettingsRig.create(tester);
    await r.show(tester, MapsPage(deps: r.deps));
    expect(find.text('VOICE GUIDANCE'), findsOneWidget);
    expect(find.text('Driving and biking'), findsOneWidget);
    expect(find.text('Off-road vehicles'), findsOneWidget);
    expect(find.text('Walking and on foot'), findsOneWidget);
    expect(find.text('Landmarks', findRichText: true), findsNWidgets(3));
    await tester.tap(find.byKey(const ValueKey('voice-guidance-road')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('voice-level-directionsOnly')), findsOneWidget);
    expect(find.byKey(const ValueKey('voice-level-landmarks')), findsOneWidget);
    expect(find.byKey(const ValueKey('voice-level-callouts')), findsNothing, reason: 'not built yet');
    expect(find.byKey(const ValueKey('voice-level-copilot')), findsNothing);
    expect(find.byKey(const ValueKey('voice-level-rally')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('voice-level-directionsOnly')));
    await tester.pumpAndSettle();
    expect(r.maps.voiceLevelFor(VoiceTravelGroup.road), VoiceLevel.directionsOnly);
    expect(find.text('Directions only', findRichText: true), findsOneWidget);
    await tester.runAsync(() => r.maps.flush());
    await r.dispose(tester);
  });
}
