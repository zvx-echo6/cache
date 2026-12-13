import 'package:flutter/material.dart';

import '../layout/adaptive.dart' show showFittedSheet;
import '../sharing/groups_models.dart';
import '../nav/notification_access.dart' show NotificationPermission;
import '../theme.dart';
import 'groups_env.dart';
import 'groups_text.dart' show kNotificationsWhy, nameProblem, removeNote;

const _sheetPad = EdgeInsets.fromLTRB(20, 4, 20, 16);

/// "Your name in groups": what the other members see this device called (on Create a group and on every way of joining). It is the
/// same device name Sharing and sync shows; a group keeps the name a member had when they joined.
class YourGroupNameField extends StatelessWidget {
  const YourGroupNameField({super.key, required this.controller, this.onChanged, this.onSubmitted, this.enabled = true, this.autofocus = false});

  final TextEditingController controller;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final bool enabled, autofocus;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<TextEditingValue>(
    valueListenable: controller,
    builder: (context, v, _) => TextField(
    key: const ValueKey('your-name'),
    controller: controller,
    enabled: enabled,
    autofocus: autofocus,
    textCapitalization: TextCapitalization.words,
    textInputAction: TextInputAction.done,
    onChanged: onChanged,
    onSubmitted: onSubmitted,
    decoration: InputDecoration(
      labelText: 'Your name in groups',
      hintText: "Mom, Dad's truck, Sam",
      helperText: 'Everyone in the group sees this name.',
      errorText: nameProblem(v.text),
      border: const OutlineInputBorder(),
    ),
  ),
  );
}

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
Future<bool> confirmRemoveSheet(BuildContext context, {required String deviceName, required String groupName, bool needsApproval = false, bool onlyTwo = false, bool browser = false}) async {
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
            Text(removeNote(deviceName, groupName, needsApproval: needsApproval, onlyTwo: onlyTwo, browser: browser), key: const ValueKey('remove-note'), style: TextStyle(color: c.t.secondary)),
            const SizedBox(height: 14),
            Row(
              children: [
                Icon(Icons.lock_outline, size: 18, color: c.t.secondary),
                const SizedBox(width: 8),
                Expanded(child: Text(browser ? 'Confirm with the Cache Server password' : 'Confirm with your screen lock', style: TextStyle(color: c.t.secondary))),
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

/// The words question for a Nearby invite, in the style of the app's own linking question: a title, "Check that ... shows the same
/// three words", the three words large, two text buttons. [onOk] and [onCancel] run when a button is tapped (the dialog closes after).
class WordsDialog extends StatelessWidget {
  const WordsDialog({super.key, required this.title, required this.text, required this.words, required this.ok, required this.cancel, this.waiting = false, this.onOk, this.onCancel, this.extra});

  final String title, text, ok, cancel;
  final List<String> words;

  /// After the person said yes, while the other device is still to answer: a bar instead of the buttons.
  final bool waiting;
  final VoidCallback? onOk, onCancel;

  /// Shown under the words (the "Your name in groups" field of an invite).
  final Widget? extra;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, style: TextStyle(color: context.t.secondary, fontSize: 16, height: 1.4)),
          if (words.isNotEmpty) ...[
            const SizedBox(height: 16),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(words.join(' · '), key: const ValueKey('group-words'), style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w600)),
            ),
          ],
          if (extra != null) ...[const SizedBox(height: 16), extra!],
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
/// [needsPermission]: the phone has not given "all the time" yet, so the text says which choice to make in the system's question; when it
/// has, the question is only this group's choice (each group is asked for itself).
Future<ExplainerChoice?> showLocationExplainer(BuildContext context, {required String groupName, required bool ios, bool needsPermission = true}) {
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
              !needsPermission
                  ? 'Choose whether $groupName can see where you are when Cache is closed, or only while it is open.'
                  : ios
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
        FilledButton(key: const ValueKey('explainer-continue'), onPressed: () => Navigator.pop(c, ExplainerChoice.continueOn), child: const Text('Yes, keep sharing')),
      ],
    ),
  );
}

/// Right after a create or a join (and the first time a group is opened in a run): one line on what Groups tells about, then the
/// phone's own notification question. Only when the phone would still ask ([GroupsEnv.notificationStatus] says not asked yet); [force]
/// offers it again even if "Not now" was tapped earlier in this run.
Future<void> offerGroupNotifications(BuildContext context, GroupsEnv env, {bool force = false}) async {
  final status = env.notificationStatus, ask = env.askNotifications;
  if (status == null || ask == null) return;
  final g = env.groups;
  if (!force && g.notificationsOffered) return;
  NotificationPermission? now;
  try {
    now = await status();
  } catch (_) {
    return;
  }
  if (now != NotificationPermission.notAsked || !context.mounted) return;
  g.notificationsOffered = true;
  final yes = await showFittedSheet<bool>(
    context: context,
    showDragHandle: true,
    builder: (c) => SafeArea(
      child: Padding(
        padding: _sheetPad,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Allow notifications?', key: const ValueKey('notify-title'), style: Theme.of(c).textTheme.titleLarge),
            const SizedBox(height: 8),
            Text(kNotificationsWhy, style: TextStyle(color: c.t.secondary)),
            const SizedBox(height: 16),
            FilledButton(key: const ValueKey('notify-allow'), style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)), onPressed: () => Navigator.pop(c, true), child: const Text('Allow notifications')),
            const SizedBox(height: 4),
            TextButton(key: const ValueKey('notify-not-now'), onPressed: () => Navigator.pop(c, false), child: const Text('Not now')),
          ],
        ),
      ),
    ),
  );
  if (yes == true) {
    try {
      await ask();
    } catch (_) {}
  }
}
