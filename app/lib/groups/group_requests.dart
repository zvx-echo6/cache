import 'dart:async';

import 'package:flutter/material.dart';

import '../screens/settings/storage_page.dart' show openRecentlyDeleted;
import '../screens/settings/widgets.dart';
import '../sharing/groups_models.dart';
import '../theme.dart';
import 'groups_controller.dart';
import 'groups_env.dart';
import 'group_place_events.dart';
import 'groups_pages.dart' show GroupPage;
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
    if (_busy) return;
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
    final mine = open && !r.canAnswer;
    // This device answered and the member that holds the request has not had it yet: the answer goes when that member is back.
    final queued = open && r.answered != null && !r.hostIsMe;
    final title = mine ? requestWaiting(r) : (open ? requestQuestion(r) : requestAnswered(r));
    // Locked from the first tap until the answer is recorded (and after): one answer per request from this device.
    final locked = _busy || widget.groups.answeredHere(r.id);
    return Container(
      key: ValueKey('join-request-${r.id}'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(20)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          if (queued) ...[
            const SizedBox(height: 4),
            Text(queuedAnswerText(r), key: const ValueKey('answer-queued'), style: TextStyle(color: k.secondary)),
          ],
          if (open && r.canAnswer && !queued) ...[
            // A phone that kept the name Cache gave it ("iPhone") cannot be told from the others: approve only an expected join.
            if ((r.kind == 'join' || r.kind == 'add') && isDefaultName(r.name)) ...[
              const SizedBox(height: 4),
              Text(kUnnamedRequestNote, key: const ValueKey('unnamed-note'), style: TextStyle(color: k.warning)),
            ],
            if (widget.groups.othersCanAnswer(r)) ...[
              const SizedBox(height: 4),
              Text('Anyone else in the group can answer. The first answer counts.', style: TextStyle(color: k.secondary)),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(child: OutlinedButton(key: const ValueKey('request-reject'), onPressed: locked ? null : () => _answer(false), child: const Text('Reject'))),
                const SizedBox(width: 12),
                Expanded(child: FilledButton(key: const ValueKey('request-approve'), onPressed: locked ? null : () => _answer(true), child: const Text('Approve'))),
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
  const ActivityPage({super.key, required this.groups, required this.groupId, required this.groupName, this.openPlace});

  final GroupsController groups;
  final String groupId;
  final String groupName;

  /// Opens a place event on the Maps tab (a tap on its row); null: its rows do not open.
  final void Function(GroupPlaceEvent event)? openPlace;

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
              for (final e in rows) _activityRow(e, now),
            ],
          ),
      ],
    );
  }

  Widget _activityRow(ActivityEntry entry, DateTime now) {
    final place = placeEventOf(entry);
    final key = entry.recentlyDeletedKey;
    final openRecovery = openRecentlyDeleted;
    final VoidCallback? onTap = switch ((place, key)) {
      (final place?, _) when widget.openPlace != null => () => _open(place),
      (_, final key?) when openRecovery != null => () => openRecovery(context, key),
      _ => null,
    };
    return SettingsRow(
      key: ValueKey('activity-${entry.n}'),
      titleLines: 3,
      title: activityText(entry),
      status: [Part('${_dayText(entry.at, now)} ${clockText(entry.at)}')],
      icon: place == null ? Icons.history : Icons.place_outlined,
      chevron: onTap != null,
      onTap: onTap,
    );
  }

  void _open(GroupPlaceEvent p) {
    Navigator.of(context).popUntil((r) => r.isFirst);
    widget.openPlace?.call(p);
  }

  static String _dayText(DateTime t, DateTime now) {
    final l = t.toLocal(), n = now.toLocal();
    final days = DateTime(n.year, n.month, n.day).difference(DateTime(l.year, l.month, l.day)).inDays;
    if (days <= 0) return 'Today';
    if (days == 1) return 'Yesterday';
    return '${l.year}-${l.month.toString().padLeft(2, '0')}-${l.day.toString().padLeft(2, '0')}';
  }
}

/// A device that asked to join (a code, or a Nearby invite another member's yes is needed for) waits here: it asks the engine how the
/// request stands every few seconds, and says so when it is answered or has run out.
class JoinWaitingCard extends StatefulWidget {
  const JoinWaitingCard({super.key, required this.env, required this.request, required this.groupName, required this.onJoined, required this.onBack, this.initial = JoinWait.waiting, this.expires});

  /// When the request stops waiting (null: the engine did not say).
  final DateTime? expires;

  /// How the request stood when the card was made (after a restart it may already be refused or have run out).
  final JoinWait initial;

  final GroupsEnv env;
  final String request;
  final String groupName;

  /// The group's id once the members said yes.
  final Future<void> Function(String group) onJoined;

  /// "Back", on the rejected and expired screens.
  final VoidCallback onBack;

  static const kPollEvery = Duration(seconds: 3);

  @override
  State<JoinWaitingCard> createState() => _JoinWaitingCardState();
}

class _JoinWaitingCardState extends State<JoinWaitingCard> {
  late JoinWait _wait = widget.initial == JoinWait.joined ? JoinWait.waiting : widget.initial;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    if (_wait != JoinWait.waiting) return;
    _poll = Timer.periodic(JoinWaitingCard.kPollEvery, (_) => unawaited(_check()));
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  /// Cancels the request (the engine withdraws it at the group in the background, so nobody can still let this device in) and leaves
  /// the card. One the engine would not take is said, and the card keeps waiting.
  Future<void> _cancel() async {
    _poll?.cancel();
    try {
      await widget.env.groups.dismissJoining(widget.request);
    } catch (_) {
      if (!mounted) return;
      say(context, kJoinCancelFailed);
      _poll = Timer.periodic(JoinWaitingCard.kPollEvery, (_) => unawaited(_check()));
      return;
    }
    widget.onBack();
  }

  Future<void> _check() async {
    try {
      final s = await widget.env.groups.joinStatus(widget.request);
      if (!mounted) return;
      if (s.state == JoinWait.joined && s.group != null) {
        _poll?.cancel();
        await widget.onJoined(s.group!);
      } else if (s.state != JoinWait.waiting) {
        _poll?.cancel();
        setState(() => _wait = s.state);
      }
    } catch (_) {
      // The engine did not answer this time; the next look asks again.
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final asked = widget.groupName.isEmpty ? 'the group' : widget.groupName;
    final String title, body;
    switch (_wait) {
      case JoinWait.rejected:
        title = 'Not accepted';
        body = 'A member of $asked said no, so you were not added.';
      case JoinWait.cancelling:
        title = 'Request cancelled';
        body = 'You cancelled your request to join $asked. Nobody can let this device in with it now.';
      case JoinWait.expired:
        title = 'Nobody answered';
        body = 'Nobody in $asked said yes in time. Ask a member to try again.';
      default:
        title = 'Waiting for a yes';
        body = waitingText(asked, widget.expires, widget.env.groups.now);
    }
    final open = _wait == JoinWait.waiting;
    return Container(
      key: ValueKey('join-${_wait.name}'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(20)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 6),
          Text(body, style: TextStyle(color: k.secondary)),
          const SizedBox(height: 14),
          if (open) ...[
            const LinearProgressIndicator(),
            const SizedBox(height: 8),
            TextButton(key: const ValueKey('join-cancel'), onPressed: _cancel, child: const Text('Cancel')),
          ] else
            FilledButton(key: const ValueKey('join-again'), onPressed: widget.onBack, child: const Text('Back')),
        ],
      ),
    );
  }
}

/// The page a Nearby invite's Join leads to when another member has to say yes first.
class JoinWaitingPage extends StatelessWidget {
  const JoinWaitingPage({super.key, required this.env, required this.request, required this.groupName, this.expires});

  final GroupsEnv env;
  final String request;
  final String groupName;
  final DateTime? expires;

  @override
  Widget build(BuildContext context) => SettingsPage(
    title: 'Join a group',
    children: [
      JoinWaitingCard(
        env: env,
        request: request,
        groupName: groupName,
        expires: expires,
        onBack: () => Navigator.of(context).pop(),
        onJoined: (id) async {
          await env.groups.refresh();
          if (context.mounted) await Navigator.of(context).pushReplacement(MaterialPageRoute<void>(builder: (_) => GroupPage(env: env, groupId: id, justJoined: true)));
        },
      ),
    ],
  );
}

/// Which request cards a page shows: every open one, and an answered one only in the first visit that shows it (the answer then lives
/// in Activity). Made when the page opens.
class AnsweredCards {
  AnsweredCards(this.groups) : _before = {...groups.answeredShown};

  final GroupsController groups;
  final Set<String> _before;

  bool shows(JoinRequest r) {
    if (r.state == JoinRequestState.pending) return true;
    if (_before.contains(r.id)) return false;
    groups.answeredShown.add(r.id);
    return true;
  }
}
