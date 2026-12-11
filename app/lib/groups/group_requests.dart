import 'dart:async';

import 'package:flutter/material.dart';

import '../screens/settings/widgets.dart';
import '../sharing/groups_models.dart';
import '../theme.dart';
import 'groups_controller.dart';
import 'groups_text.dart';

/// Someone asks to join a group: "Let Bob's Pixel join Family?" with Approve and Reject while it is open; once any member answered,
/// the line that says who did ("Mom let Bob's Pixel in"). Any member can answer, and the first answer wins.
class JoinRequestCard extends StatefulWidget {
  const JoinRequestCard({super.key, required this.request, required this.groups, this.showGroup = false});

  final JoinRequest request;
  final GroupsController groups;

  /// Name the group in the question (the Groups screen); on the group's own page it is left out.
  final bool showGroup;

  @override
  State<JoinRequestCard> createState() => _JoinRequestCardState();
}

class _JoinRequestCardState extends State<JoinRequestCard> {
  bool _busy = false;

  Future<void> _answer(bool approve) async {
    setState(() => _busy = true);
    try {
      await widget.groups.answerRequest(widget.request.id, approve: approve);
    } catch (e) {
      if (mounted) say(context, e is Exception ? 'That did not go through. Try again.' : 'That did not work. Try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final r = widget.request;
    final open = r.state == JoinRequestState.pending;
    final title = open ? joinQuestion(r.name, r.groupName) : joinAnswered(r);
    return Container(
      key: ValueKey('join-request-${r.id}'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(20)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          if (open) ...[
            const SizedBox(height: 4),
            Text('Anyone in the group can answer. The first answer counts.', style: TextStyle(color: k.secondary)),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(child: OutlinedButton(key: const ValueKey('request-reject'), onPressed: _busy ? null : () => _answer(false), child: const Text('Reject'))),
                const SizedBox(width: 12),
                Expanded(child: FilledButton(key: const ValueKey('request-approve'), onPressed: _busy ? null : () => _answer(true), child: const Text('Approve'))),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// What happened in a group, newest first, with the time of each. It lists any kind of entry (see [activityText]).
class ActivityPage extends StatefulWidget {
  const ActivityPage({super.key, required this.groups, required this.groupId, required this.groupName});

  final GroupsController groups;
  final String groupId;
  final String groupName;

  @override
  State<ActivityPage> createState() => _ActivityPageState();
}

class _ActivityPageState extends State<ActivityPage> {
  List<ActivityEntry>? _rows;
  String? _problem;

  @override
  void initState() {
    super.initState();
    widget.groups.addListener(_load);
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.groups.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final r = await widget.groups.activity(widget.groupId);
      if (mounted) {
        setState(() {
          _rows = r;
          _problem = null;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _problem = 'The activity is not available right now.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final rows = _rows;
    final now = widget.groups.now;
    return SettingsPage(
      title: 'Activity',
      children: [
        if (_problem != null) NoteText(_problem!),
        if (rows != null && rows.isEmpty && _problem == null) const NoteText('Nothing has happened in this group yet.'),
        if (rows != null && rows.isNotEmpty)
          SettingsGroup(
            rows: [
              for (final e in rows)
                SettingsRow(
                  key: ValueKey('activity-${e.n}'),
                  icon: Icons.history,
                  titleLines: 3,
                  title: activityText(e),
                  status: [Part('${_dayText(e.at, now)} ${clockText(e.at)}')],
                  chevron: false,
                ),
            ],
          ),
      ],
    );
  }

  static String _dayText(DateTime t, DateTime now) {
    final l = t.toLocal(), n = now.toLocal();
    final days = DateTime(n.year, n.month, n.day).difference(DateTime(l.year, l.month, l.day)).inDays;
    if (days <= 0) return 'Today';
    if (days == 1) return 'Yesterday';
    return '${l.year}-${l.month.toString().padLeft(2, '0')}-${l.day.toString().padLeft(2, '0')}';
  }
}
