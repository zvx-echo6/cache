import 'dart:math' as math;

import 'package:cache_search/cache_search.dart';
import 'package:flutter/material.dart';

import '../../maps/ui/map_widgets.dart';
import '../../theme.dart';
import '../guidance.dart';
import '../nav_state.dart';
import '../route_choices.dart';
import '../street_names.dart';
import '../units.dart';
import '../voice_guidance/voice_icons.dart';
import '../voice_guidance/voice_scheduler.dart' show VoiceCard, VoiceDisplay, VoiceSectionChip;
import 'lane_strip.dart';
import 'landmark_review.dart';

/// The one action for the currently offered route, shared by both phone guidance views.
class RouteChoiceRow extends StatelessWidget {
  const RouteChoiceRow({super.key, required this.nav, this.onApplied});

  final NavState nav;
  final VoidCallback? onApplied;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: nav,
    builder: (context, _) {
      final offer = nav.routeChoice;
      if (!nav.supportsLiveNavigation || offer == null) return const SizedBox.shrink();
      final revision = nav.routePlanRevision;
      final k = context.t;
      Future<void> accept() async {
        final status = await nav.acceptRouteChoice(offer.token, revision: revision);
        if (status == RouteChoiceAcceptance.applied && context.mounted) onApplied?.call();
      }

      return Material(
        color: Color.alphaBlend(k.accent.withValues(alpha: 0.10), k.surface),
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: Semantics(
          container: true,
          button: true,
          label: '${offer.actionLabel}. ${offer.subtitle}',
          excludeSemantics: true,
          onTap: accept,
          child: InkWell(
            key: const ValueKey('route-choice-row'),
            onTap: accept,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 56),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                child: Row(
                  children: [
                    Icon(Icons.alt_route, color: k.accent),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(offer.actionLabel, style: TextStyle(color: k.text, fontSize: 16, height: 1.18, fontWeight: FontWeight.w700)),
                          const SizedBox(height: 2),
                          Text(offer.subtitle, style: TextStyle(color: k.secondary, fontSize: 14, height: 1.18)),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    Icon(Icons.chevron_right, color: k.accent),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

IconData iconForTurn(TurnIcon t) => switch (t) {
      TurnIcon.start => Icons.navigation,
      TurnIcon.straight => Icons.arrow_upward,
      TurnIcon.slightLeft => Icons.turn_slight_left,
      TurnIcon.left => Icons.turn_left,
      TurnIcon.sharpLeft => Icons.turn_sharp_left,
      TurnIcon.slightRight => Icons.turn_slight_right,
      TurnIcon.right => Icons.turn_right,
      TurnIcon.sharpRight => Icons.turn_sharp_right,
      TurnIcon.uTurn => Icons.u_turn_left,
      TurnIcon.roundabout => Icons.roundabout_left,
      TurnIcon.merge => Icons.merge,
      TurnIcon.ramp => Icons.ramp_right,
      TurnIcon.exit => Icons.exit_to_app,
      TurnIcon.ferry => Icons.directions_boat,
      TurnIcon.via => Icons.flag_outlined,
      TurnIcon.arrive => Icons.flag,
      TurnIcon.offroad => Icons.terrain,
    };

/// "Head north for 0.4 mi, up 120 ft" (or "Follow the trail north for ..."): an off-road leg in words.
String offroadHint(ProgressManeuver m, Fmt fmt) {
  final dir = cardinalWord(m.cardinal);
  final climb = (m.elevGainM ?? 0) >= 10 ? ', up ${fmt.height(m.elevGainM!)}' : ((m.elevLossM ?? 0) >= 10 ? ', down ${fmt.height(m.elevLossM!)}' : '');
  if (m.kind == 'offroad_follow') return 'Follow ${m.followName ?? 'the trail'} $dir for ${fmt.distance(m.lengthM)}$climb'.replaceAll('  ', ' ');
  return 'Head $dir for ${fmt.distance(m.lengthM)}$climb'.replaceAll('  ', ' ');
}

/// The strip at the top while guiding: the next turn and how far, then the one after. On an off-road leg it is the bearing to
/// the next point, how far, and the climb.
class GuidanceBanner extends StatelessWidget {
  const GuidanceBanner({super.key, required this.nav, required this.fmt, this.showThen = true});

  final NavState nav;
  final Fmt fmt;

  /// The small "Then ..." line under the turn. The drive screen turns it off: the turn after is the first row of its list.
  final bool showThen;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final p = nav.progress;
    Widget body;
    List<Lane> lanes = const [];
    if (nav.arrived) {
      body = _row(context, icon: Icons.flag, big: 'You have arrived', small: nav.route?.destinationName ?? '');
    } else if (nav.rerouting) {
      body = _row(context, icon: Icons.alt_route, big: 'Rerouting', small: 'Working out a new way from here');
    } else if (p == null) {
      body = _row(context, icon: Icons.navigation, big: 'Getting your position', small: 'Guidance starts with the first GPS fix');
    } else if (p.leg != null && !((p.next?.isArrival ?? false) && p.next!.distanceM < 30)) {
      body = _offroad(context, p);
    } else {
      final next = p.next;
      if (next == null) {
        body = _row(context, icon: Icons.flag, big: 'Arriving', small: nav.route?.destinationName ?? '');
      } else {
        final icon = turnIconFor(next.type, offroad: next.isOffroad);
        // The lanes show once the turn is as close as the first voice prompt (800 m by car), read from the engine for the way of travel.
        lanes = nav.lanesFor(next);
        body = _row(
          context,
          icon: iconForTurn(icon),
          big: fmt.distance(next.distanceM),
          small: next.isOffroad ? offroadHint(next, fmt) : next.shownInstruction,
          landmark: next.isOffroad ? null : nav.landmark,
          then: !showThen || p.then == null || p.then!.isArrival && next.isArrival ? null : 'Then ${_thenText(p.then!)}',
        );
      }
    }
    // The section chip (while in a hairpin or winding-road section) and the card for a scenery, town or speed-limit line that was
    // just said: everything shown is what the scheduler said (voice_scheduler.dart), so a screen never shows a note that was not said.
    final chip = nav.rerouting || nav.arrived ? null : nav.sectionChip;
    final card = nav.rerouting || nav.arrived ? null : nav.callout;
    final extras = <Widget>[
      if (chip != null) _SectionChip(chip: chip),
      if (card != null) _CalloutCard(card: card),
    ];
    return Container(
      key: const ValueKey('guidance-banner'),
      decoration: BoxDecoration(
        color: k.surface,
        borderRadius: BorderRadius.circular(18),
        boxShadow: const [BoxShadow(color: Color(0x55000000), blurRadius: 8, offset: Offset(0, 2))],
      ),
      // Compact, so more of the map shows: how far and the turn on one line. The type stays large enough to read from the
      // dashboard and grows with the phone's text size. Solid surface and text colours, so it holds its contrast in sunlight.
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
      child: extras.isEmpty && lanes.isEmpty
          ? body
          : Column(mainAxisSize: MainAxisSize.min, children: [
              body,
              if (lanes.isNotEmpty) ...[const SizedBox(height: 6), LaneStrip(lanes: lanes)],
              ...extras,
            ]),
    );
  }

  String _thenText(ProgressManeuver m) {
    if (m.isOffroad) return offroadHint(m, fmt).toLowerCase();
    var t = m.shownInstruction.trim();
    if (t.endsWith('.')) t = t.substring(0, t.length - 1);
    return t.isEmpty ? t : t[0].toLowerCase() + t.substring(1);
  }

  Widget _row(BuildContext context, {required IconData icon, required String big, required String small, String? then, VoiceDisplay? landmark}) {
    final k = context.t;
    return _layout(
      context,
      icon: Icon(icon, size: 26, color: k.accent),
      tint: k.accent,
      big: big,
      small: small,
      then: then,
      landmark: landmark,
    );
  }

  /// The icon, then "0.4 mi · Turn left onto Road 1" on one line (on two only when the street's name is long), then the small
  /// "Then ..." line.
  Widget _layout(BuildContext context, {required Widget icon, required Color tint, required String big, required String small, String? then, VoiceDisplay? landmark, Key? key}) {
    final k = context.t;
    final text = small.endsWith('.') ? small.substring(0, small.length - 1) : small;
    return Row(
      key: key,
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(color: tint.withValues(alpha: 0.18), borderRadius: BorderRadius.circular(12)),
          child: icon,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text.rich(
                TextSpan(children: [
                  TextSpan(text: big, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
                  if (text.isNotEmpty) TextSpan(text: ' · $text', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w400)),
                ]),
                key: const ValueKey('banner-distance'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(height: 1.15, color: k.text),
              ),
              // The landmark of the turn, from the near prompt on (it is shown only when it was said): the place's map icon, then its words.
              if (landmark != null)
                Row(
                  key: const ValueKey('banner-landmark'),
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(landmarkIcon(landmark.kindId), size: 15, color: k.secondary),
                    const SizedBox(width: 4),
                    Flexible(child: Text(landmark.text, key: const ValueKey('banner-landmark-text'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, height: 1.2, color: k.secondary))),
                  ],
                ),
              if (then != null && then.isNotEmpty)
                Text(then, key: const ValueKey('banner-then'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, height: 1.2, color: k.secondary)),
            ],
          ),
        ),
      ],
    );
  }

  /// Off-road: an arrow that points at the next point, how far, the compass word, and the climb.
  Widget _offroad(BuildContext context, MapProgress p) {
    final k = context.t;
    final leg = p.leg!;
    final heading = nav.lastFix?.heading;
    // Relative to the way the phone is moving when that is known, else to north.
    final angle = (leg.bearingDeg - (heading ?? 0)) * math.pi / 180;
    final climb = leg.climbM != null && leg.climbM! >= 5
        ? 'Climb ${fmt.height(leg.climbM!)}'
        : (leg.descentM != null && leg.descentM! >= 5 ? 'Descent ${fmt.height(leg.descentM!)}' : null);
    final info = <String>[
      ?climb,
      if (leg.gradeClass != null && leg.gradeClass != 'flat') leg.gradeClass!.replaceAll('_', ' '),
    ];
    return _layout(
      context,
      key: const ValueKey('banner-offroad'),
      icon: Transform.rotate(angle: angle, child: Icon(Icons.navigation, size: 26, color: k.warning)),
      tint: k.warning,
      big: fmt.distance(leg.distanceM),
      small: 'Head ${leg.cardinal} · ${leg.bearingDeg}°',
      then: info.isEmpty ? null : info.join(' · '),
    );
  }
}

/// The strip at the bottom while guiding: arrival time, time and distance left, the voice switch, and End.
class GuidanceBar extends StatelessWidget {
  const GuidanceBar({super.key, required this.nav, required this.fmt, this.bare = false});

  final NavState nav;
  final Fmt fmt;

  /// Inside the guidance card (GuidanceDock in elevation_dock.dart), which draws the card: no background of its own and no top
  /// padding (the elevation handle is above it).
  final bool bare;

  /// Under this width (the card's own, in points: a 360-point phone's card is 336) the bar is drawn in its narrow form: see [_bar].
  static const double narrowBelow = 360;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) => _bar(context, narrow: box.maxWidth < narrowBelow));

  Widget _bar(BuildContext context, {required bool narrow}) {
    final k = context.t;
    final p = nav.progress;
    final r = nav.route;
    // The arrival clock that goes with the minutes shown (shownArrival), as the car's.
    final eta = p == null ? null : shownArrival(p.eta, p.remainingS, leftS: nav.leftS);
    final remainingM = p?.remainingM ?? r?.distanceM ?? 0;
    // The time left with the drive's pace in it (NavState.leftS), as the car's.
    final remainingS = nav.leftS ?? r?.durationS ?? 0;
    Widget column(String big, String small, {Key? key, double bigSize = 20, double smallSize = 13}) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(big, key: key, style: TextStyle(fontSize: bigSize, fontWeight: FontWeight.w700, color: k.text)),
            Text(small, style: TextStyle(fontSize: smallSize, color: k.secondary)),
          ],
        );
    Widget stat(String big, String small, {Key? key}) => Expanded(child: FittedBox(fit: BoxFit.scaleDown, child: column(big, small, key: key)));
    // Narrow (a 320 or 360 point phone): three equal cells left each long value only a sliver, and each was shrunk to fill its own
    // cell, so the three ran together ("7:02 PM23 min17 mi"). Here the three sit in one run with a fixed gap between them, shrunk
    // together by one scale, so the gaps stay; the voice switch and End take less room.
    Widget narrowStats() => Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  column(eta == null ? '--' : clockTime(eta), 'arrive', key: const ValueKey('bar-eta'), bigSize: 18, smallSize: 12),
                  const SizedBox(width: 12),
                  column(fmt.duration(remainingS), 'left', key: const ValueKey('bar-time'), bigSize: 18, smallSize: 12),
                  const SizedBox(width: 12),
                  column(fmt.distance(remainingM), 'to go', key: const ValueKey('bar-distance'), bigSize: 18, smallSize: 12),
                ],
              ),
            ),
          ),
        );
    return Container(
      key: const ValueKey('guidance-bar'),
      decoration: bare ? null : mapPanel(context, radius: 20),
      // The screen's bottom inset (the home indicator) is kept below the card by the Maps screen, not inside it as an empty strip.
      // Inside the guidance card the elevation handle is above, so no top padding.
      padding: EdgeInsets.fromLTRB(8, bare ? 0 : 4, 8, 4),
      child: nav.arrived
            ? Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      const SizedBox(width: 8),
                      Expanded(child: Text('You have arrived', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: k.text))),
                      FilledButton(key: const ValueKey('guidance-done'), onPressed: nav.finish, child: const Text('Done')),
                    ],
                  ),
                  // The drive summary: the landmarks the voice named, each with "Landmark was wrong".
                  if (nav.spokenLandmarks.isNotEmpty)
                    TextButton(
                      key: const ValueKey('landmark-review-open'),
                      onPressed: () => showLandmarkReview(context, nav),
                      child: Text(nav.spokenLandmarks.length == 1 ? '1 landmark said on this drive' : '${nav.spokenLandmarks.length} landmarks said on this drive'),
                    ),
                ],
              )
            : Row(
                children: [
                  IconButton(
                    key: const ValueKey('guidance-voice'),
                    tooltip: nav.voiceOn ? 'Turn the voice off' : 'Turn the voice on',
                    icon: Icon(nav.voiceOn ? Icons.volume_up : Icons.volume_off, color: nav.voiceOn ? k.accent : k.secondary, size: narrow ? 24 : 28),
                    padding: narrow ? EdgeInsets.zero : null,
                    constraints: narrow ? const BoxConstraints(minWidth: 36, minHeight: 48) : null,
                    onPressed: nav.toggleVoice,
                  ),
                  if (narrow)
                    narrowStats()
                  else
                    Expanded(
                      child: Row(
                        children: [
                          stat(eta == null ? '--' : clockTime(eta), 'arrive', key: const ValueKey('bar-eta')),
                          stat(fmt.duration(remainingS), 'left', key: const ValueKey('bar-time')),
                          stat(fmt.distance(remainingM), 'to go', key: const ValueKey('bar-distance')),
                        ],
                      ),
                    ),
                  FilledButton(
                    key: const ValueKey('guidance-end'),
                    style: FilledButton.styleFrom(backgroundColor: k.emergency, foregroundColor: k.background, minimumSize: Size(narrow ? 56 : 72, 52), padding: narrow ? const EdgeInsets.symmetric(horizontal: 12) : null),
                    onPressed: nav.end,
                    child: const Text('End'),
                  ),
                ],
              ),
    );
  }
}

/// The small chip under the banner while in a hairpin or winding-road section: "Hairpins · 4 mi".
class _SectionChip extends StatelessWidget {
  const _SectionChip({required this.chip});
  final VoiceSectionChip chip;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Container(
          key: const ValueKey('banner-section-chip'),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(color: k.accent.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(12)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.turn_slight_right, size: 14, color: k.accent),
            const SizedBox(width: 4),
            Text(chip.text, key: const ValueKey('banner-section-chip-text'), style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: k.text)),
          ]),
        ),
      ),
    );
  }
}

/// The card for a scenery, town or speed-limit line, for about ten seconds after it is said.
class _CalloutCard extends StatelessWidget {
  const _CalloutCard({required this.card});
  final VoiceCard card;

  static IconData icon(VoiceCard c) => switch (c.kind) {
        'hazard' => Icons.warning_amber_rounded,
        'speed_drop' => Icons.speed,
        'town' => Icons.location_city,
        _ => switch (c.subtype) { 'peak' => Icons.terrain, 'water' => Icons.water, _ => Icons.landscape },
      };

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final text = card.text.endsWith('.') ? card.text.substring(0, card.text.length - 1) : card.text;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        key: const ValueKey('banner-callout-card'),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(color: k.background, borderRadius: BorderRadius.circular(10)),
        child: Row(children: [
          Icon(icon(card), size: 18, color: k.accent),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                // A hazard in the road-event card's words: the kind and road, what was said, the source and its age.
                if (card.title != null) Text(card.title!, key: const ValueKey('banner-hazard-title'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, height: 1.2, color: k.warning)),
                Text(text, key: const ValueKey('banner-callout-text'), maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 15, height: 1.2, color: k.text)),
                if (card.detail != null && card.detail!.isNotEmpty) Text(card.detail!, key: const ValueKey('banner-hazard-source'), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, height: 1.2, color: k.secondary)),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}
