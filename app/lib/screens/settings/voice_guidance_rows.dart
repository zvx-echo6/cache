import 'package:flutter/material.dart';

import '../../maps/maps_state.dart';
import '../../nav/voice_guidance/voice_level.dart';
import '../../theme.dart';
import 'widgets.dart';

/// The Voice guidance control for Settings > Maps: how much the voice says while guiding. One line for each group of ways of
/// travel (the step is kept for each group), each opening the steps that group is offered. Steps not built yet are hidden
/// ([kVoiceBuiltThrough]); Rally is offered only for the off-road vehicles. The car follows the phone.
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
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(l.title, style: TextStyle(fontWeight: l == current ? FontWeight.w600 : FontWeight.w400)),
                      if (voiceStepNote(l) != null) Text(voiceStepNote(l)!, style: TextStyle(fontSize: 12, color: ctx.t.secondary)),
                    ],
                  ),
                ),
                if (l == current) Icon(Icons.check, color: ctx.t.accent),
              ],
            ),
          ),
      ],
    ),
  );
  if (picked == null || !context.mounted) return;
  // Rally: the notice is shown once, the first time it is chosen, and needs a tap to turn it on (design 3A.8).
  if (picked == VoiceLevel.rally && !maps.rallyNoticeSeen) {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('rally-notice'),
        title: const Text('Rally'),
        content: const Text(kRallyNotice),
        actions: [
          TextButton(key: const ValueKey('rally-notice-no'), onPressed: () => Navigator.pop(ctx, false), child: const Text('Not now')),
          TextButton(key: const ValueKey('rally-notice-yes'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Turn on Rally')),
        ],
      ),
    );
    if (ok != true) return;
    maps.markRallyNoticeSeen();
  }
  maps.setVoiceLevel(g, picked);
}

/// The line under a step in the list, where the design asks for one: the map-data caveat for Co-pilot (3.5) and what Rally never says (3A.10).
String? voiceStepNote(VoiceLevel l) => switch (l) {
      VoiceLevel.copilot => 'Road notes come from map data and can be wrong or missing. Watch the road and the signs.',
      VoiceLevel.rally => kRallyLine,
      _ => null,
    };

/// The one-time notice for Rally, as approved (design 3A.8). Shown in the off-road vehicle modes only, where Rally is offered.
const String kRallyNotice = 'Pace notes come from map data and can be wrong or missing. Drive to the road you can see.';

/// The line under the Rally step in the list (design 3A.10).
const String kRallyLine = "Pace notes describe the road's shape from map data. They never say how fast to go.";
