import 'package:flutter/material.dart';

import '../../theme.dart';
import 'local_files.dart';

/// Makes a [DropListener] (tests give their own).
typedef DropListenerMaker = DropListener Function({required void Function(bool active) onActive, required void Function(List<LocalFile> files) onDrop});

DropListener realDropListener({required void Function(bool active) onActive, required void Function(List<LocalFile> files) onDrop}) =>
    DropListener(onActive: onActive, onDrop: onDrop);

/// Files dropped anywhere on the page, for a page that takes files the way its own chooser does (a browser only; nothing is dropped
/// elsewhere). While a file is dragged over it shows [label]; a drop is handed to [onFiles] (every file, and the files inside a
/// folder dropped). The drop is the same as choosing: [onFiles] does what the page's chooser button does with them.
class FileDropZone extends StatefulWidget {
  const FileDropZone({super.key, required this.child, required this.label, required this.onFiles, this.enabled = true, this.makeListener = realDropListener});

  final Widget child;
  final String label;
  final void Function(List<LocalFile> files) onFiles;
  final bool enabled;
  final DropListenerMaker makeListener;

  @override
  State<FileDropZone> createState() => _FileDropZoneState();
}

class _FileDropZoneState extends State<FileDropZone> {
  DropListener? _listener;
  bool _active = false;

  @override
  void initState() {
    super.initState();
    _listener = widget.makeListener(
      onActive: (a) {
        if (mounted && widget.enabled) setState(() => _active = a);
      },
      onDrop: (files) {
        if (mounted && widget.enabled && files.isNotEmpty) widget.onFiles(files);
      },
    );
  }

  @override
  void dispose() {
    _listener?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Stack(
      children: [
        widget.child,
        if (_active)
          Positioned.fill(
            child: IgnorePointer(
              child: ColoredBox(
                key: const ValueKey('file-drop-overlay'),
                color: k.background.withValues(alpha: 0.82),
                child: Center(
                  child: Container(
                    margin: const EdgeInsets.all(24),
                    padding: const EdgeInsets.all(28),
                    decoration: BoxDecoration(border: Border.all(color: k.accent, width: 2), borderRadius: BorderRadius.circular(20)),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.upload_file, size: 56, color: k.accent),
                        const SizedBox(height: 10),
                        Text(widget.label, textAlign: TextAlign.center, style: TextStyle(fontSize: 20, fontWeight: FontWeight.w500, color: k.text)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
