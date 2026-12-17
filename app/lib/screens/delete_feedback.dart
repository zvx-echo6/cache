import 'dart:async';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';

import '../layout/layout_state.dart';
import '../notebook/notebook_model.dart';
import '../notebook/notebook_state.dart';

Future<bool> confirmImportedEntryDelete(BuildContext context, FutureOr<String?> source) async {
  final String? from;
  try {
    from = await source;
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Could not check where this entry was imported from. Try again.'),
      ));
    }
    return false;
  }
  if (from == null) return true;
  if (!context.mounted) return false;
  return await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      key: const ValueKey('delete-imported'),
      title: const Text('Delete this entry?'),
      content: Text('Deleting this entry removes the Cache ID from the note in $from. '
          'Restore it from Storage in Settings to reconnect the original note. If the original is gone, Cache writes a new one.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
        TextButton(key: const ValueKey('delete-imported-confirm'), onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
      ],
    ),
  ) ?? false;
}

Future<void> confirmAndDeleteNotebook(
  BuildContext context, NotebookState store, Notebook book, String contents, LayoutState? layout,
) async {
  final days = await store.retentionDays();
  if (!context.mounted) return;
  final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text('Delete ${book.name} and its $contents? You can restore it from Settings → Storage for $days days.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          TextButton(key: const ValueKey('confirm-delete'), onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
        ],
      ),
  );
  if (confirmed != true || !context.mounted) return;
  final shortcuts = store.managesRecoveryEffects ? null : layout?.recoveryShortcuts(book.id);
  await deleteWithUndo(
    ScaffoldMessenger.of(context),
    kind: 'Notebook',
    linked: store.sharedDelete?.call(book, null) ?? false,
    delete: () => store.deleteNotebookToBatch(book.id),
    restore: (batch) async {
      await store.restoreDeletedBatch(batch.id);
      if (shortcuts?['shortcuts'] is List) layout?.applyRecoveryShortcuts(shortcuts!, restore: true);
    },
    onDeleted: () {
      if (shortcuts?['shortcuts'] is List) layout?.applyRecoveryShortcuts(shortcuts!, restore: false);
      if (context.mounted) Navigator.of(context).pop();
    },
  );
}

/// Save the recovery record before showing feedback, and bind Undo to that
/// exact deletion even if the person deletes several items in quick succession.
Future<bool> deleteWithUndo<T extends Object>(
  ScaffoldMessengerState? messenger, {
  required String kind,
  required Future<T?> Function() delete,
  required Future<void> Function(T) restore,
  VoidCallback? onDeleted,
  bool linked = false,
}) async {
  void show(SnackBar bar) {
    if (messenger?.mounted != true) return;
    messenger!
      ..clearSnackBars()
      ..showSnackBar(bar);
  }

  void sayError(String verb, Object error) {
    final reason = error is CacheSearchException ? ' (${error.message})' : '';
    show(SnackBar(content: Text('Could not $verb ${kind.toLowerCase()}$reason')));
  }

  final T held;
  try {
    held = await delete() ?? (throw StateError('The item is no longer available'));
  } catch (error) {
    sayError('delete', error);
    return false;
  }
  onDeleted?.call();
  show(SnackBar(
      content: Text('$kind deleted${linked ? '\nThis also deletes it from your linked devices that share this notebook.' : ''}'),
      persist: false,
      duration: const Duration(seconds: 6),
      action: SnackBarAction(
        label: 'Undo',
        onPressed: () async {
          try {
            await restore(held);
          } catch (error) {
            sayError('restore', error);
          }
        },
      ),
  ));
  return true;
}
