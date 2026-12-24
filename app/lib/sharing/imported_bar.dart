import 'package:flutter/material.dart';

/// The line shown after a file was opened in Cache: what came in, with "Show" (opens it) and "Undo" (removes exactly what came in).
/// A snackbar holds one action, so the two buttons sit in its content. Either button closes the bar first.
SnackBar importedBar(
  BuildContext context,
  ScaffoldMessengerState messenger, {
  required String message,
  VoidCallback? onShow,
  required Future<void> Function() onUndo,
}) {
  final color = Theme.of(context).snackBarTheme.actionTextColor ?? Theme.of(context).colorScheme.inversePrimary;
  final style = TextButton.styleFrom(foregroundColor: color);
  return SnackBar(
    key: const ValueKey('imported-bar'),
    duration: const Duration(seconds: 10),
    content: Row(
      children: [
        Expanded(child: Text(message)),
        if (onShow != null)
          TextButton(
            key: const ValueKey('imported-show'),
            style: style,
            onPressed: () {
              messenger.hideCurrentSnackBar();
              onShow();
            },
            child: const Text('Show'),
          ),
        TextButton(
          key: const ValueKey('imported-undo'),
          style: style,
          onPressed: () async {
            messenger.hideCurrentSnackBar();
            try {
              await onUndo();
              messenger.showSnackBar(const SnackBar(content: Text('Removed what was added.')));
            } catch (_) {
              messenger.showSnackBar(const SnackBar(content: Text("Couldn't remove it.")));
            }
          },
          child: const Text('Undo'),
        ),
      ],
    ),
  );
}
