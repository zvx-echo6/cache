import 'package:flutter/material.dart';

import '../screens/settings/widgets.dart' show say;
import 'device_lock.dart';
import 'fresh_auth.dart';

/// Proof that the owner is at the screen. [fresh] is Cache Server's one-use token (a browser);
/// null on a phone, where the screen lock was the proof.
class OwnerProof {
  const OwnerProof({this.fresh});

  final String? fresh;
}

typedef AskOwner = Future<OwnerProof?> Function();

const kSharingScreenLockRequired = 'Set a screen lock to widen sharing.';

/// Uses the same platform owner check for sharing, pairing and notebook edits.
Future<OwnerProof?> confirmSharingOwner(
  BuildContext context, {
  required bool browser,
  required String title,
  required String action,
  Future<DeviceLockResult> Function(String, String)? lock,
  Future<FreshAuthAnswer> Function(String)? serverPassword,
  VoidCallback? onNoLock,
}) => confirmOwner(
  context,
  title: title,
  description: browser ? 'Type the Cache Server password to $action.' : "Confirm it's you to $action.",
  noLock: 'Set a screen lock to $action.',
  noPassword: 'Set a Cache Server sign-in password to $action.',
  lock: lock,
  serverPassword: browser ? (serverPassword ?? (password) => confirmServerPassword(password)) : null,
  onNoLock: onNoLock,
);

/// Said when the browser's sign-in ran out while the password was asked for again.
const String kSignedOutFresh = 'Your sign-in to Cache Server ran out. Sign in again, then try again.';

/// Asks for proof that it is the owner before something that must not be done by whoever picks the phone up. Only a positive answer
/// counts:
///  - a phone: its screen lock must say yes. With no screen lock set (or none to ask), [noLock] is said and nothing happens;
///  - a browser ([serverPassword] given): the server's sign-in password is typed again. When sign-in uses no password, [noPassword] is
///    said and nothing happens.
/// Null when it did not go through (backed out, or no way to prove it); [onCancelled] runs when the person backed out.
Future<OwnerProof?> confirmOwner(
  BuildContext context, {
  required String title,
  required String description,
  required String noLock,
  required String noPassword,
  Future<DeviceLockResult> Function(String title, String description)? lock,
  Future<FreshAuthAnswer> Function(String password)? serverPassword,
  VoidCallback? onCancelled,
  VoidCallback? onNoLock,
}) async {
  if (serverPassword != null) {
    return _askPassword(context, title: title, description: description, noPassword: noPassword, check: serverPassword, onCancelled: onCancelled);
  }
  final r = await (lock ?? (t, d) => DeviceLock.confirm(title: t, description: d))(title, description);
  if (!context.mounted) return null;
  switch (r) {
    case DeviceLockResult.ok:
      return const OwnerProof();
    case DeviceLockResult.none:
      onNoLock?.call();
      say(context, noLock);
      return null;
    case DeviceLockResult.cancelled:
      onCancelled?.call();
      return null;
  }
}

Future<OwnerProof?> _askPassword(BuildContext context, {required String title, required String description, required String noPassword, required Future<FreshAuthAnswer> Function(String password) check, VoidCallback? onCancelled}) async {
  final answer = await showDialog<FreshAuthAnswer>(
    context: context,
    builder: (_) => _PasswordDialog(title: title, description: description, check: check),
  );
  if (!context.mounted) return null;
  if (answer == null) {
    onCancelled?.call();
    return null;
  }
  switch (answer.outcome) {
    case FreshAuthOutcome.ok:
      return OwnerProof(fresh: answer.token);
    case FreshAuthOutcome.noPassword:
      say(context, noPassword);
      return null;
    case FreshAuthOutcome.signedOut:
      say(context, kSignedOutFresh);
      return null;
    case FreshAuthOutcome.wrong || FreshAuthOutcome.failed:
      return null;
  }
}

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({required this.title, required this.description, required this.check});

  final String title, description;
  final Future<FreshAuthAnswer> Function(String password) check;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _field = TextEditingController();
  bool _busy = false;
  String? _problem;

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  Future<void> _go() async {
    if (_busy || _field.text.isEmpty) return;
    setState(() {
      _busy = true;
      _problem = null;
    });
    final a = await widget.check(_field.text);
    if (!mounted) return;
    switch (a.outcome) {
      case FreshAuthOutcome.ok || FreshAuthOutcome.noPassword || FreshAuthOutcome.signedOut:
        Navigator.pop(context, a);
      case FreshAuthOutcome.wrong:
        setState(() {
          _busy = false;
          _problem = 'That password is not right.';
        });
      case FreshAuthOutcome.failed:
        setState(() {
          _busy = false;
          _problem = 'Cache Server did not answer. Try again.';
        });
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(widget.description),
        const SizedBox(height: 12),
        TextField(
          key: const ValueKey('owner-password'),
          controller: _field,
          obscureText: true,
          autofocus: true,
          enabled: !_busy,
          onChanged: (_) => setState(() => _problem = null),
          onSubmitted: (_) => _go(),
          decoration: InputDecoration(labelText: 'Cache Server password', border: const OutlineInputBorder(), errorText: _problem),
        ),
      ],
    ),
    actions: [
      TextButton(key: const ValueKey('owner-cancel'), onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(key: const ValueKey('owner-confirm'), onPressed: _busy || _field.text.isEmpty ? null : _go, child: const Text('Confirm')),
    ],
  );
}
