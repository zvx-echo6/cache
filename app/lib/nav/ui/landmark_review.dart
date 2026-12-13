import 'package:flutter/material.dart';

import '../../theme.dart';
import '../nav_state.dart';
import '../voice_guidance/voice_icons.dart';
import '../voice_guidance/voice_note.dart';
import '../voice_guidance/voice_wording.dart';

/// The landmarks the voice named on the drive that has just finished, one line each, with "Landmark was wrong": a tap hides that
/// place on this phone until the places are next updated (kept on the phone only, never synced) and the core leaves it out of the
/// next routes' landmarks.
Future<void> showLandmarkReview(BuildContext context, NavState nav) => showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => LandmarkReview(nav: nav),
    );

class LandmarkReview extends StatelessWidget {
  const LandmarkReview({super.key, required this.nav});

  final NavState nav;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return ListenableBuilder(
      listenable: nav,
      builder: (context, _) {
        final spoken = nav.spokenLandmarks;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Column(
              key: const ValueKey('landmark-review'),
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Landmarks said on this drive', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: k.text)),
                const SizedBox(height: 4),
                Text('If one was not where it was said to be, tap Landmark was wrong. That place is not used again on this phone until the places are updated.',
                    style: TextStyle(fontSize: 13, color: k.secondary)),
                const SizedBox(height: 8),
                if (spoken.isEmpty) Text('None.', style: TextStyle(color: k.secondary)),
                for (final n in spoken) _row(context, n),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _row(BuildContext context, VoiceNote n) {
    final k = context.t;
    final hidden = nav.isHiddenLandmark(n);
    return Padding(
      key: ValueKey('landmark-${n.id}'),
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Icon(landmarkIcon(n.place?.kindId ?? ''), size: 20, color: k.secondary),
          const SizedBox(width: 8),
          Expanded(child: Text(landmarkBannerText(n), style: TextStyle(fontSize: 15, color: k.text))),
          if (hidden)
            Text('Hidden', key: ValueKey('landmark-hidden-${n.id}'), style: TextStyle(color: k.secondary))
          else
            TextButton(key: ValueKey('landmark-wrong-${n.id}'), onPressed: () => nav.wrongLandmark(n), child: const Text('Landmark was wrong')),
        ],
      ),
    );
  }
}
