import 'package:flutter/material.dart';

import '../layout/adaptive.dart' show showFittedSheet;
import '../nav/units.dart' show Fmt;
import '../notebook/places.dart' show distanceM;
import '../theme.dart';
import 'groups_map_state.dart';
import 'groups_text.dart';

/// "Sharing with Family": the chip on the map while this device shares its location with a group (or has paused). Tapping it opens the
/// sharing sheet.
class GroupSharingChip extends StatelessWidget {
  const GroupSharingChip({super.key, required this.state, required this.onTap});

  final GroupsMapState state;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final text = state.chipText;
        if (text == null) return const SizedBox.shrink();
        final k = context.t;
        final paused = !state.groups.anySharing;
        final tint = paused ? k.warning : k.accent;
        return Semantics(
          button: true,
          label: text,
          child: Material(
            color: k.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(kControlRadius), side: BorderSide(color: tint.withValues(alpha: 0.6))),
            child: InkWell(
              key: const ValueKey('group-chip'),
              customBorder: RoundedRectangleBorder(borderRadius: BorderRadius.circular(kControlRadius)),
              onTap: onTap,
              child: Container(
                height: 44,
                padding: const EdgeInsets.only(left: 12, right: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(paused ? Icons.pause_circle_outline : Icons.my_location, size: 18, color: tint),
                    const SizedBox(width: 8),
                    Flexible(child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: k.text, fontSize: 14))),
                    Icon(Icons.arrow_drop_down, color: k.secondary),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// The sheet the chip opens: what this device is doing now, Pause for 1 hour, Until tomorrow, Stop sharing, and Pause all my groups.
Future<void> showGroupSharingSheet(BuildContext context, GroupsMapState state) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (c) => _SharingSheet(state: state),
  );
}

class _SharingSheet extends StatelessWidget {
  const _SharingSheet({required this.state});

  final GroupsMapState state;

  Future<void> _each(BuildContext context, Future<void> Function(String id) f) async {
    final nav = Navigator.of(context);
    final ids = [for (final g in state.mine) g.id];
    nav.pop();
    for (final id in ids) {
      try {
        await f(id);
      } catch (_) {}
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final mine = state.mine;
        final names = [for (final g in mine) g.name];
        final now = state.now;
        final sharing = mine.any((g) => g.sharing.isSharing);
        final exact = mine.any((g) => g.sharing.isSharing && g.sharing.precision.name == 'exact');
        final paused = mine.where((g) => g.sharing.isPaused).map((g) => g.sharing.pausedUntil).whereType<DateTime>().fold<DateTime?>(null, (a, b) => a == null || b.isAfter(a) ? b : a);
        final status = sharing ? 'Right now: sharing your ${exact ? 'exact' : 'approximate'} location' : (paused != null ? 'Paused until ${untilText(paused, now)}' : 'Sharing is paused');
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(names.isEmpty ? 'Sharing' : 'Sharing with ${names.join(' and ')}', key: const ValueKey('sharing-sheet-title'), style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Icon(Icons.circle, size: 10, color: sharing ? k.accent : k.warning),
                    const SizedBox(width: 8),
                    Expanded(child: Text(status, style: TextStyle(color: k.secondary, fontSize: 15))),
                  ],
                ),
                const SizedBox(height: 8),
                ListTile(key: const ValueKey('sheet-pause-hour'), contentPadding: EdgeInsets.zero, minTileHeight: 56, leading: const Icon(Icons.pause_circle_outline), title: const Text('Pause for 1 hour'), onTap: () => _each(context, (id) => state.groups.pause(id, now.add(const Duration(hours: 1))))),
                ListTile(key: const ValueKey('sheet-pause-tomorrow'), contentPadding: EdgeInsets.zero, minTileHeight: 56, leading: const Icon(Icons.bedtime_outlined), title: const Text('Until tomorrow'), onTap: () => _each(context, (id) => state.groups.pause(id, now.toLocalTomorrow()))),
                ListTile(key: const ValueKey('sheet-stop'), contentPadding: EdgeInsets.zero, minTileHeight: 56, leading: const Icon(Icons.location_off_outlined), title: const Text('Stop sharing'), onTap: () => _each(context, state.groups.stop)),
                const Divider(height: 16),
                ListTile(
                  key: const ValueKey('sheet-pause-all'),
                  contentPadding: EdgeInsets.zero,
                  minTileHeight: 56,
                  leading: const Icon(Icons.groups_outlined),
                  title: const Text('Pause all my groups'),
                  subtitle: const Text('For 1 hour'),
                  onTap: () async {
                    final nav = Navigator.of(context);
                    final until = now.add(const Duration(hours: 1));
                    nav.pop();
                    try {
                      await state.groups.pauseAll(until);
                    } catch (_) {}
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

extension on DateTime {
  DateTime toLocalTomorrow() => DateTime(toLocal().year, toLocal().month, toLocal().day + 1, 8);
}

/// The GROUPS section of the layers sheet: each group with how many are sharing, and a switch to show or hide its members on the map.
class GroupsLayerSection extends StatelessWidget {
  const GroupsLayerSection({super.key, required this.state});

  final GroupsMapState state;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final groups = state.groups.groups;
        if (groups.isEmpty) return const SizedBox.shrink();
        final k = context.t;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Divider(height: 24),
            Text('GROUPS', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, letterSpacing: 0.6, color: k.secondary)),
            if (state.hiddenMemberCount > 0)
              ListTile(
                key: const ValueKey('show-hidden-members'),
                contentPadding: EdgeInsets.zero,
                title: Text('Show ${state.hiddenMemberCount} hidden ${state.hiddenMemberCount == 1 ? 'member' : 'members'}', style: const TextStyle(fontSize: 17)),
                onTap: state.showAllMembers,
              ),
            for (final g in groups)
              SwitchListTile(
                key: ValueKey('group-layer-${g.id}'),
                contentPadding: EdgeInsets.zero,
                title: Text(g.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 17)),
                subtitle: Text('${state.sharingCount(g.id)} sharing', style: TextStyle(fontSize: 14, color: k.secondary)),
                value: state.groupShown(g.id),
                onChanged: (v) => state.setGroupShown(g.id, v),
              ),
          ],
        );
      },
    );
  }
}

/// A member tapped on the map: their name and group, what their place is doing, how far away, Directions and Hide on map.
Future<void> showMemberSheet(
  BuildContext context, {
  required GroupsMapState state,
  required MapMember member,
  required Fmt fmt,
  ({double lat, double lon})? from,
  void Function(MapMember m)? onDirections,
}) {
  final k = context.t;
  final p = member.position;
  final now = state.now;
  final away = from == null || !p.hasPlace ? null : fmt.distance(distanceM(from.lat, from.lon, p.lat!, p.lon!));
  return showFittedSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (c) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(radius: 16, backgroundColor: member.color, child: Text(member.initial, style: const TextStyle(color: Color(0xFF101010), fontWeight: FontWeight.w600))),
                const SizedBox(width: 12),
                Expanded(child: Text(member.name, key: const ValueKey('member-sheet-name'), style: Theme.of(c).textTheme.titleLarge)),
              ],
            ),
            const SizedBox(height: 2),
            Text(member.groupName, style: TextStyle(color: k.secondary)),
            const SizedBox(height: 10),
            Text(memberStatusText(p, now), key: const ValueKey('member-sheet-status')),
            if (away != null) ...[
              const SizedBox(height: 2),
              Text(member.approximate ? '$away away · approximate' : '$away away', key: const ValueKey('member-sheet-away')),
            ],
            const SizedBox(height: 18),
            Row(
              children: [
                if (onDirections != null) ...[
                  Expanded(child: FilledButton.icon(key: const ValueKey('member-directions'), onPressed: () { Navigator.pop(c); onDirections(member); }, icon: const Icon(Icons.directions), label: const Text('Directions'))),
                  const SizedBox(width: 12),
                ],
                Expanded(child: OutlinedButton(key: const ValueKey('member-hide'), onPressed: () { state.setMemberShown(member.group, member.dev, false); Navigator.pop(c); }, child: const Text('Hide on map'))),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
