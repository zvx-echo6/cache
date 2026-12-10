import 'package:flutter/material.dart';

import '../layout/adaptive.dart' show showFittedSheet;
import '../sharing/groups_models.dart';
import '../theme.dart';
import 'groups_text.dart';

const _sheetPad = EdgeInsets.fromLTRB(20, 4, 20, 16);

/// "Share your location with Family?" over the group page right after joining. Exact, Approximate, or null for Not now.
Future<GroupPrecision?> showSharePrompt(BuildContext context, String groupName) {
  return showFittedSheet<GroupPrecision>(
    context: context,
    showDragHandle: true,
    builder: (c) => SafeArea(
      child: Padding(
        padding: _sheetPad,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Share your location with $groupName?', key: const ValueKey('share-prompt-title'), style: Theme.of(c).textTheme.titleLarge),
            const SizedBox(height: 8),
            Text('Only devices in $groupName see it. You can pause or stop at any time.', style: TextStyle(color: c.t.secondary)),
            const SizedBox(height: 16),
            FilledButton.tonal(
              key: const ValueKey('share-exact'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: () => Navigator.pop(c, GroupPrecision.exact),
              child: const Text('Exact'),
            ),
            const SizedBox(height: 8),
            FilledButton.tonal(
              key: const ValueKey('share-approx'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: () => Navigator.pop(c, GroupPrecision.approx),
              child: const Text('Approximate (about 1 mile)'),
            ),
            const SizedBox(height: 4),
            TextButton(key: const ValueKey('share-not-now'), onPressed: () => Navigator.pop(c), child: const Text('Not now')),
          ],
        ),
      ),
    ),
  );
}

/// "Remove Kids' tablet from Family?": true to remove (the screen lock is asked by the caller after this).
Future<bool> confirmRemoveSheet(BuildContext context, {required String deviceName, required String groupName}) async {
  final ok = await showFittedSheet<bool>(
    context: context,
    showDragHandle: true,
    builder: (c) => SafeArea(
      child: Padding(
        padding: _sheetPad,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Remove $deviceName from $groupName?', key: const ValueKey('remove-title'), style: Theme.of(c).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text('It keeps what it already has, but gets nothing new from this group.', style: TextStyle(color: c.t.secondary)),
            const SizedBox(height: 14),
            Row(
              children: [
                Icon(Icons.lock_outline, size: 18, color: c.t.secondary),
                const SizedBox(width: 8),
                Expanded(child: Text('Confirm with your screen lock', style: TextStyle(color: c.t.secondary))),
              ],
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: FilledButton(key: const ValueKey('remove-confirm'), style: FilledButton.styleFrom(backgroundColor: c.t.emergency), onPressed: () => Navigator.pop(c, true), child: const Text('Remove')),
            ),
            const SizedBox(height: 8),
            SizedBox(width: double.infinity, child: TextButton(key: const ValueKey('remove-cancel'), onPressed: () => Navigator.pop(c, false), child: const Text('Cancel'))),
          ],
        ),
      ),
    ),
  );
  return ok ?? false;
}

/// What the only admin chose on the way out.
class OnlyAdminChoice {
  const OnlyAdminChoice.makeAdmin(this.dev) : leaveAnyway = false;
  const OnlyAdminChoice.leaveAnyway() : dev = null, leaveAnyway = true;

  /// The device to make admin before leaving, or null.
  final String? dev;
  final bool leaveAnyway;
}

/// "You're the only admin. Make another device admin before you leave?" Null when the person backs out.
Future<OnlyAdminChoice?> showOnlyAdminSheet(BuildContext context, {required List<GroupMember> others}) {
  return showModalBottomSheet<OnlyAdminChoice>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (c) => _OnlyAdmin(others: others),
  );
}

class _OnlyAdmin extends StatefulWidget {
  const _OnlyAdmin({required this.others});

  final List<GroupMember> others;

  @override
  State<_OnlyAdmin> createState() => _OnlyAdminState();
}

class _OnlyAdminState extends State<_OnlyAdmin> {
  late String _chosen = widget.others.first.dev;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final chosen = widget.others.firstWhere((m) => m.dev == _chosen);
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('You\'re the only admin.', key: const ValueKey('only-admin-title'), style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 4),
            Text('Make another device admin before you leave?', style: TextStyle(color: k.secondary, fontSize: 16)),
            const SizedBox(height: 8),
            for (final m in widget.others)
              ListTile(
                key: ValueKey('admin-pick-${m.dev}'),
                contentPadding: EdgeInsets.zero,
                minTileHeight: 52,
                leading: const Icon(Icons.smartphone),
                title: Text(memberName(m.name)),
                trailing: Icon(m.dev == _chosen ? Icons.radio_button_checked : Icons.radio_button_unchecked, color: m.dev == _chosen ? k.accent : k.secondary),
                onTap: () => setState(() => _chosen = m.dev),
              ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                key: const ValueKey('make-admin-leave'),
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                onPressed: () => Navigator.pop(context, OnlyAdminChoice.makeAdmin(_chosen)),
                child: Text('Make ${memberName(chosen.name)} admin'),
              ),
            ),
            const SizedBox(height: 4),
            SizedBox(
              width: double.infinity,
              child: TextButton(key: const ValueKey('leave-anyway'), onPressed: () => Navigator.pop(context, const OnlyAdminChoice.leaveAnyway()), child: Text('Leave anyway', style: TextStyle(color: k.secondary))),
            ),
          ],
        ),
      ),
    );
  }
}

/// The words question for a Nearby invite, in the style of the app's own linking question: a title, "Check that ... shows the same
/// three words", the three words large, two text buttons. [onOk] and [onCancel] run when a button is tapped (the dialog closes after).
class WordsDialog extends StatelessWidget {
  const WordsDialog({super.key, required this.title, required this.text, required this.words, required this.ok, required this.cancel, this.waiting = false, this.onOk, this.onCancel});

  final String title, text, ok, cancel;
  final List<String> words;

  /// After the person said yes, while the other device is still to answer: a bar instead of the buttons.
  final bool waiting;
  final VoidCallback? onOk, onCancel;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, style: TextStyle(color: context.t.secondary, fontSize: 16, height: 1.4)),
          const SizedBox(height: 16),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(words.join(' · '), key: const ValueKey('group-words'), style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w600)),
          ),
          if (waiting) ...[const SizedBox(height: 16), const LinearProgressIndicator()],
        ],
      ),
      actions: [
        TextButton(key: const ValueKey('words-cancel'), onPressed: onCancel, child: Text(cancel)),
        if (!waiting) TextButton(key: const ValueKey('words-ok'), onPressed: onOk, child: Text(ok)),
      ],
    );
  }
}

/// What the person picked in the location explainer.
enum ExplainerChoice { continueOn, whileOpen }

/// "Keep sharing when Cache is closed?" before the phone's location permission is asked for. Android and iPhone word it differently.
Future<ExplainerChoice?> showLocationExplainer(BuildContext context, {required String groupName, required bool ios}) {
  return showDialog<ExplainerChoice>(
    context: context,
    builder: (c) => AlertDialog(
      icon: Icon(Icons.my_location, color: c.t.accent),
      title: const Text('Keep sharing when Cache is closed?', textAlign: TextAlign.center),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              ios
                  ? 'iPhone first asks "While Using". Later it offers "Change to Always Allow". Choose that, so $groupName can see where you are when Cache is closed.'
                  : 'Android will open a settings page. Choose "Allow all the time" there, so $groupName can see where you are when Cache is closed.',
              key: const ValueKey('explainer-text'),
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.battery_charging_full, size: 20, color: c.t.secondary),
                const SizedBox(width: 8),
                Expanded(child: Text('Cache checks your location only when you\'ve moved, so it uses little battery.', style: TextStyle(color: c.t.secondary))),
              ],
            ),
            const SizedBox(height: 12),
            Text('You can turn sharing off for each group at any time.', style: TextStyle(color: c.t.secondary)),
          ],
        ),
      ),
      actionsOverflowDirection: VerticalDirection.down,
      actions: [
        TextButton(key: const ValueKey('explainer-while-open'), onPressed: () => Navigator.pop(c, ExplainerChoice.whileOpen), child: const Text('Only while Cache is open')),
        FilledButton(key: const ValueKey('explainer-continue'), onPressed: () => Navigator.pop(c, ExplainerChoice.continueOn), child: const Text('Continue')),
      ],
    ),
  );
}
