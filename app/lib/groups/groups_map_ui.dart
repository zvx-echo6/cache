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

/// The sheet the chip opens: each group this device shares with and what it is doing there, then Pause for 1 hour, Until 8 AM tomorrow
/// and Stop sharing for all of them while any is sharing, and Share again now (Resume all groups when there are several) while any is
/// paused. The sheet stays open until the action went through; a group where it did not is named, with Try again.
Future<void> showGroupSharingSheet(BuildContext context, GroupsMapState state) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (c) => _SharingSheet(state: state),
  );
}

class _SharingSheet extends StatefulWidget {
  const _SharingSheet({required this.state});

  final GroupsMapState state;

  @override
  State<_SharingSheet> createState() => _SharingSheetState();
}

class _SharingSheetState extends State<_SharingSheet> {
  bool _busy = false;
  /// The groups the last action did not go through for, and the action, to try again.
  List<String> _failed = const [];
  Future<void> Function(String id)? _last;

  GroupsMapState get state => widget.state;

  /// "Share again now" on the one paused group ended its own pause, and the pause over every group still holds it: the sheet stays open
  /// and offers Resume all groups.
  bool _stay = false;

  Future<void> _resumeOne(String id) async {
    if (!await state.groups.resume(id)) _stay = true;
  }

  /// "Resume all groups" (the one action here that ends the pause over every group): once, however many groups it frees.
  Future<void> _resumeAll(List<String> ids) async {
    var done = false;
    await _each(ids, (_) async {
      if (done) return;
      await state.groups.resumeAll();
      done = true;
    });
  }

  Future<void> _each(List<String> ids, Future<void> Function(String id) f) async {
    setState(() {
      _busy = true;
      _failed = const [];
      _stay = false;
    });
    final failed = <String>[];
    for (final id in ids) {
      try {
        await f(id);
      } catch (_) {
        failed.add(id);
      }
    }
    if (!mounted) return;
    if (failed.isEmpty && !_stay) {
      Navigator.of(context).pop();
      return;
    }
    if (failed.isEmpty) {
      setState(() => _busy = false);
      return;
    }
    setState(() {
      _busy = false;
      _failed = failed;
      _last = f;
    });
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final mine = state.mine;
        final now = state.now;
        final names = [for (final g in mine) g.name];
        final sharingIds = [for (final g in mine) if (g.sharing.isSharing) g.id];
        final pausedIds = [for (final g in mine) if (g.sharing.isPaused) g.id];
        final heldAll = pausedIds.any(state.groups.heldByAll);
        final byId = {for (final g in state.groups.groups) g.id: g.name};
        final failedNames = [for (final id in _failed) byId[id] ?? 'a group'];
        Widget action(String key, IconData icon, String title, List<String> ids, Future<void> Function(String id) f) => ListTile(
          key: ValueKey(key),
          contentPadding: EdgeInsets.zero,
          minTileHeight: 56,
          enabled: !_busy,
          leading: Icon(icon),
          title: Text(title),
          onTap: () => _each(ids, f),
        );
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(names.isEmpty ? 'Sharing' : 'Sharing with ${names.join(' and ')}', key: const ValueKey('sharing-sheet-title'), style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 6),
                for (final g in mine)
                  Padding(
                    key: ValueKey('sheet-group-${g.id}'),
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      children: [
                        Icon(Icons.circle, size: 10, color: g.sharing.isSharing ? k.accent : k.warning),
                        const SizedBox(width: 8),
                        Expanded(child: Text('${g.name}: ${yourSharingText(g.sharing, now)}', style: TextStyle(color: k.secondary, fontSize: 15))),
                      ],
                    ),
                  ),
                if (_failed.isNotEmpty)
                  Padding(
                    key: const ValueKey('sheet-failed'),
                    padding: const EdgeInsets.only(top: 8),
                    child: Row(
                      children: [
                        Icon(Icons.error_outline, color: k.warning, size: 20),
                        const SizedBox(width: 8),
                        Expanded(child: Text(sheetFailedText(failedNames, stillSharing: _failed.any(sharingIds.contains)), style: TextStyle(color: k.text))),
                        TextButton(key: const ValueKey('sheet-try-again'), onPressed: _busy || _last == null ? null : () => _each(_failed, _last!), child: const Text('Try again')),
                      ],
                    ),
                  ),
                const SizedBox(height: 8),
                if (sharingIds.isNotEmpty) ...[
                  action('sheet-pause-hour', Icons.pause_circle_outline, 'Pause for 1 hour', sharingIds, (id) => state.groups.pause(id, now.add(const Duration(hours: 1)))),
                  action('sheet-pause-tomorrow', Icons.bedtime_outlined, 'Until 8 AM tomorrow', sharingIds, (id) => state.groups.pause(id, now.toLocalTomorrow())),
                ],
                if (heldAll)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(allPausedLine(state.groups.allPaused?.until, now), key: const ValueKey('sheet-all-paused'), style: TextStyle(color: k.secondary)),
                  ),
                if (pausedIds.length > 1 || heldAll)
                  ListTile(
                    key: const ValueKey('sheet-resume'),
                    contentPadding: EdgeInsets.zero,
                    minTileHeight: 56,
                    enabled: !_busy,
                    leading: const Icon(Icons.play_circle_outline),
                    title: const Text('Resume all groups'),
                    onTap: () => _resumeAll(pausedIds),
                  )
                else if (pausedIds.isNotEmpty)
                  action('sheet-resume', Icons.play_circle_outline, 'Share again now', pausedIds, _resumeOne),
                action('sheet-stop', Icons.location_off_outlined, 'Stop sharing', [for (final g in mine) g.id], state.groups.stop),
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

/// A member tapped on the map: their name and group, what their place is doing, how far away, Directions and Hide on map. For a member
/// sharing an approximate place, Directions would lead to a made-up point, so the action is Show approximate area ([onShowArea]).
Future<void> showMemberSheet(
  BuildContext context, {
  required GroupsMapState state,
  required MapMember member,
  required Fmt fmt,
  ({double lat, double lon})? from,
  void Function(MapMember m)? onDirections,
  void Function(MapMember m)? onShowArea,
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
                if (member.approximate && onShowArea != null) ...[
                  Expanded(child: FilledButton.icon(key: const ValueKey('member-show-area'), onPressed: () { Navigator.pop(c); onShowArea(member); }, icon: const Icon(Icons.blur_circular), label: const Text('Show approximate area'))),
                  const SizedBox(width: 12),
                ] else if (!member.approximate && onDirections != null) ...[
                  Expanded(child: FilledButton.icon(key: const ValueKey('member-directions'), onPressed: () { Navigator.pop(c); onDirections(member); }, icon: const Icon(Icons.directions), label: const Text('Directions'))),
                  const SizedBox(width: 12),
                ],
                Expanded(child: OutlinedButton(key: const ValueKey('member-hide'), onPressed: () { state.setMemberShownForGroups(member.contributingGroups, member.dev, false); Navigator.pop(c); }, child: const Text('Hide on map'))),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
