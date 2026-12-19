import 'package:flutter/material.dart';

import '../sharing/groups_models.dart';
import '../sharing/sharing_state.dart';

/// Resolves the engine's row identity to its group selection and renders the reserve status in the existing row.
/// An existing route or transfer label takes precedence, so callers suppress this line while one is present.
class GroupSyncStatusLine extends StatefulWidget {
  const GroupSyncStatusLine({
    super.key,
    required this.sharing,
    required this.kind,
    this.path,
    this.folder,
    this.name,
    this.itemTitle,
    this.resolvePath,
    this.higherPriorityStatus = false,
  });

  final SharingState sharing;
  final GroupSyncKind kind;
  final String? path;
  final String? folder;
  final String? name;
  final String? itemTitle;
  final Future<String?> Function()? resolvePath;
  final bool higherPriorityStatus;

  @override
  State<GroupSyncStatusLine> createState() => _GroupSyncStatusLineState();
}

class _GroupSyncStatusLineState extends State<GroupSyncStatusLine> {
  String? _itemId;
  bool _lookedUp = false;

  @override
  void initState() {
    super.initState();
    widget.sharing.addListener(_changed);
    _lookup();
  }

  @override
  void didUpdateWidget(covariant GroupSyncStatusLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sharing != widget.sharing) {
      oldWidget.sharing.removeListener(_changed);
      widget.sharing.addListener(_changed);
    }
    if (oldWidget.path != widget.path || oldWidget.folder != widget.folder || oldWidget.name != widget.name || oldWidget.itemTitle != widget.itemTitle || oldWidget.resolvePath != widget.resolvePath ||
        oldWidget.kind != widget.kind || oldWidget.sharing != widget.sharing) {
      _itemId = null;
      _lookedUp = false;
      _lookup();
    } else if (oldWidget.higherPriorityStatus && !widget.higherPriorityStatus) {
      _lookup();
    }
  }

  void _changed() {
    if (!mounted) return;
    setState(() {});
    if (_itemId == null) {
      _lookedUp = false;
      _lookup();
    }
  }

  Future<void> _lookup() async {
    if (_lookedUp || widget.higherPriorityStatus || widget.itemTitle != null) return;
    _lookedUp = true;
    try {
      final path = widget.path ?? await widget.resolvePath?.call();
      final reply = await widget.sharing.callQuiet('group_item_for_path', {
        if (path case final value?) 'path': value
        else if (widget.folder != null && widget.name != null)
          'unit': {'folder': widget.folder, 'name': widget.name},
      });
      final item = reply['enabled'] == true ? reply['item'] as Map? : null;
      final id = item?['id'];
      if (!mounted) return;
      if (id is String && id.isNotEmpty) {
        setState(() => _itemId = id);
      } else {
        _lookedUp = false;
      }
    } catch (_) {
      // A missing or unreadable catalogue match is unknown; leave the ordinary row alone.
      _lookedUp = false;
    }
  }

  String? _message() {
    if (widget.higherPriorityStatus || _itemId == null) return null;
    final snapshot = widget.sharing.groupSync;
    if (snapshot == null || !snapshot.available) return null;
    for (final group in snapshot.groups.values) {
      if (!group.on) continue;
      final state = group.kinds[widget.kind];
      if (state == null || !state.on) continue;
      if (state.selections.any((item) =>
          item.status == GroupSyncStatus.waitingForSpace &&
          (widget.itemTitle != null ? item.title == widget.itemTitle : item.id == _itemId))) {
        return 'Waiting for space';
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final message = _message();
    if (message == null) return const SizedBox.shrink();
    return Text(message, key: const ValueKey('group-sync-waiting-for-space'), style: TextStyle(color: Theme.of(context).colorScheme.secondary));
  }

  @override
  void dispose() {
    widget.sharing.removeListener(_changed);
    super.dispose();
  }
}
