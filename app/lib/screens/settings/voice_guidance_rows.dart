import 'package:flutter/material.dart';

import '../../maps/maps_state.dart';
import '../../nav/voice_guidance/voice_level.dart';
import '../../theme.dart';
import 'widgets.dart';

/// The Voice guidance control for Settings > Maps: how much the voice says while guiding. One line for each group of ways of
/// travel (the step is kept for each group), each opening the steps that group is offered. Steps not built yet are hidden
/// ([kVoiceStepsBeyondLandmarksBuilt]); Rally is offered only for the off-road vehicles. The car follows the phone.
List<Widget> voiceGuidanceSection(BuildContext context, MapsState maps) {
  return [
    SettingsGroup(
      label: 'Voice guidance',
      rows: [
        for (final g in VoiceTravelGroup.values)
          SettingsRow(
            key: ValueKey('voice-guidance-${g.key}'),
            icon: Icons.record_voice_over_outlined,
            title: voiceGroupTitle(g),
            status: [Part(maps.voiceLevelFor(g).title)],
            onTap: () => _pick(context, maps, g),
          ),
      ],
    ),
    const NoteText('How much the voice says while you are guided. Android Auto and CarPlay follow this phone.'),
  ];
}

/// The name of a group of ways of travel on the control.
String voiceGroupTitle(VoiceTravelGroup g) => switch (g) {
      VoiceTravelGroup.road => 'Driving and biking',
      VoiceTravelGroup.offroadVehicle => 'Off-road vehicles',
      VoiceTravelGroup.foot => 'Walking and on foot',
    };

Future<void> _pick(BuildContext context, MapsState maps, VoiceTravelGroup g) async {
  final current = maps.voiceLevelFor(g);
  final picked = await showDialog<VoiceLevel>(
    context: context,
    builder: (ctx) => SimpleDialog(
      title: Text(voiceGroupTitle(g)),
      children: [
        for (final l in g.offered)
          SimpleDialogOption(
            key: ValueKey('voice-level-${l.key}'),
            onPressed: () => Navigator.pop(ctx, l),
            child: Row(
              children: [
                Expanded(child: Text(l.title, style: TextStyle(fontWeight: l == current ? FontWeight.w600 : FontWeight.w400))),
                if (l == current) Icon(Icons.check, color: ctx.t.accent),
              ],
            ),
          ),
      ],
    ),
  );
  if (picked != null) maps.setVoiceLevel(g, picked);
}
