import 'dart:async';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';

import '../../browse/web/file_drop_zone.dart';
import '../../browse/web/local_files.dart' show LocalFile;
import '../../layout/adaptive.dart' show ReadingWidth;
import '../../notebook/export_item.dart';
import '../../notebook/markdown_text.dart';
import '../../notebook/media.dart';
import '../../notebook/open_attached.dart';
import '../../notebook/notebook_model.dart';
import '../../notebook/notebook_state.dart';
import '../../notebook/notebook_text.dart';
import '../../notebook/places.dart';
import '../../notebook/sync/connections.dart';
import '../../platform/owner_check.dart';
import '../../sharing/sharing_state.dart';
import '../../theme.dart';
import 'field_inputs.dart';
import '../delete_feedback.dart';

/// The entry editor, the same for every notebook (UX 2.2): [x] the date (tap to change) [Done]; a title; the text (Markdown,
/// formatted as it is typed; a checklist is `- [ ]` lines in it); then only what applies: the notebook's fields when it has
/// some, photos, the documents once something is attached, the place, Private. Saves as you type: a new entry is an unfinished draft until Done; [x] keeps it.
class EntryEditor extends StatefulWidget {
  const EntryEditor({super.key, required this.notebook, required this.book, required this.places, this.entry, this.at, this.now = DateTime.now, this.connections, this.deviceImportSource, this.onShowOnMap, this.dropListener, this.sharing});

  /// The tests' stand-in for the browser's drop listener; null listens to the page.
  final DropListenerMaker? dropListener;

  /// Obsidian and Logseq: an entry imported from a note by its tag offers "Stop syncing this note"; one that stopped shows the
  /// sync-off icon. Null leaves both out.
  final NotebookConnections? connections;
  final FutureOr<String?> Function(String)? deviceImportSource;

  /// "Show on map" in the entry's menu (a repeater's page); null leaves it out. Called with the entry's place.
  final void Function(NbPlace place)? onShowOnMap;

  final NotebookState notebook;
  final Notebook book;
  final PlaceChoices places;
  final SharingState? sharing;

  /// The entry to edit (a draft is continued); null makes a new one.
  final NbEntry? entry;

  /// A new entry's place (a spot held on the map); null starts at Here where the notebook is on the map.
  final NbPlace? at;
  final DateTime Function() now;

  @override
  State<EntryEditor> createState() => _EntryEditorState();
}

class _EntryEditorState extends State<EntryEditor> {
  late String? _id = widget.entry?.id;
  late bool _draft = widget.entry?.draft ?? true;
  late DateTime _when = widget.entry?.when ?? widget.now();
  late String? _occurredAt = widget.entry?.occurredAt;
  late final TextEditingController _title = TextEditingController(text: widget.entry?.title ?? '');
  late final MarkdownController _text = MarkdownController(text: widget.entry?.body ?? '');
  late final Map<String, Object?> _values = {...?widget.entry?.values};
  late List<NbPhoto> _photos = [...?widget.entry?.photos];
  late List<NbFile> _files = [...?widget.entry?.files];
  late NbPlace? _place = widget.entry?.place ?? widget.at;
  late bool _private = widget.entry?.private ?? false;
  late bool _savedPrivate = widget.entry?.private ?? false;
  bool _placePending = false;
  final List<NbPhoto> _addedPhotos = [];
  final List<NbFile> _addedFiles = [];
  Timer? _debounce;
  Future<void>? _saving;
  bool _deleting = false;
  bool _failed = false;
  bool _dirty = false;

  bool get _isNew => widget.entry == null;

  @override
  void initState() {
    super.initState();
    if (_isNew && widget.book.map && widget.at == null) {
      _placePending = true;
      widget.places.herePlace().then((p) {
        if (!mounted) return;
        setState(() {
          _placePending = false;
          if (_place == null && p != null) _place = p;
        });
      }).catchError((_) {
        if (mounted) setState(() => _placePending = false);
      });
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _title.dispose();
    _text.dispose();
    super.dispose();
  }

  bool get _empty => _title.text.trim().isEmpty && _text.text.trim().isEmpty && _photos.isEmpty && _files.isEmpty && _values.values.every((v) => v == null);

  void _changed() {
    _dirty = true;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 700), () => _save());
    setState(() {});
  }

  /// Saves what is on screen; [done] finishes a draft.
  Future<void> _save({bool done = false}) async {
    _debounce?.cancel();
    await _saving;
    if (_deleting) return;
    if (_empty && _id == null) return;
    final run = () async {
      try {
        final body = _text.text.trim();
        Future<NbEntry> write({String? fresh}) => widget.notebook.saveEntry(
          id: _id,
          notebookId: widget.book.id,
          occurredAt: _occurredAt ?? isoLocal(_when),
          title: _title.text.trim().isEmpty ? null : _title.text.trim(),
          body: body.isEmpty ? null : body,
          values: {for (final e in _values.entries) if (e.value != null) e.key: e.value},
          place: _place,
          photos: _photos,
          files: _files,
          draft: _draft && !done,
          private: _private,
          fresh: fresh,
          // the entry's own icon, colour and map switch are not the editor's to drop
          props: widget.entry?.props ?? const {},
        );
        NbEntry saved;
        try {
          saved = await write();
        } on CacheSearchException catch (error) {
          if (!mounted || error.code != 'proof_required' || !_savedPrivate || _private ||
              widget.sharing?.onServer != true) {
            rethrow;
          }
          final proof = await confirmSharingOwner(context, browser: true, title: 'Share this entry',
            action: 'share this entry with your groups');
          if (!mounted) return;
          if (proof?.fresh == null) {
            setState(() {
              _private = true;
              _failed = true;
            });
            return;
          }
          saved = await write(fresh: proof!.fresh);
        }
        _savedPrivate = saved.private;
        _id = saved.id;
        _occurredAt = saved.occurredAt;
        if (done) _draft = false;
        _dirty = false;
        _addedPhotos.clear();
        _addedFiles.clear();
        if (_failed && mounted) setState(() => _failed = false);
      } catch (e) {
        if (mounted) setState(() => _failed = true);
      }
    }();
    _saving = run;
    await run;
  }

  Future<void> _close({required bool done}) async {
    if (_deleting) return;
    if (_dirty || done) await _save(done: done);
    if (_failed) return;
    if (mounted) Navigator.pop(context);
  }

  Future<void> _pickWhen() async {
    final d = await showDatePicker(context: context, initialDate: _when, firstDate: DateTime(1900), lastDate: DateTime(2200));
    if (d == null || !mounted) return;
    final t = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(_when));
    if (!mounted) return;
    _when = DateTime(d.year, d.month, d.day, t?.hour ?? _when.hour, t?.minute ?? _when.minute);
    _occurredAt = null;
    _changed();
  }

  Future<void> _delete() async {
    if (_deleting) return;
    final id = _id;
    _deleting = true;
    if (!await confirmImportedEntryDelete(context, id == null ? null : _importSource(id)) || !mounted) {
      _deleting = false;
      return;
    }
    _debounce?.cancel();
    final messenger = ScaffoldMessenger.of(context);
    await _saving;
    if (!mounted) return;
    if (id == null) {
      await discardUnsaved(widget.notebook, photos: _addedPhotos, files: _addedFiles);
      if (mounted) Navigator.pop(context);
      return;
    }
    final notebook = widget.notebook;
    final deleted = await deleteWithUndo(
      messenger,
      kind: 'Entry',
      linked: notebook.sharedDelete?.call(widget.book, widget.entry) ?? false,
      delete: () => notebook.deleteEntryToBatch(id),
      restore: (batch) async { await notebook.restoreDeletedBatch(batch.id); },
      onDeleted: () {
        if (mounted) Navigator.pop(context);
      },
    );
    if (deleted) await discardUnsaved(notebook, photos: _addedPhotos, files: _addedFiles);
    _deleting = false;
  }

  Future<String?> _importSource(String id) async {
    final local = widget.connections?.importedFrom(id);
    if (local != null) return Future<String?>.value(local).timeout(const Duration(seconds: 30));
    final device = widget.deviceImportSource?.call(id);
    if (device == null) return null;
    return Future<String?>.value(device).timeout(const Duration(seconds: 30));
  }

  Future<void> _stopSyncing() async {
    final id = _id;
    final c = widget.connections;
    final from = id == null ? null : c?.importedFrom(id);
    if (id == null || c == null || from == null) return;
    final messenger = ScaffoldMessenger.of(context);
    final done = await showDialog<bool>(context: context, builder: (_) => StopSyncingDialog(app: from, stop: () => c.stopSyncing(id)));
    if (done != true || !mounted) return;
    setState(() {});
    messenger.showSnackBar(const SnackBar(content: Text('Stopped syncing. The note stays in both.')));
  }

  Future<void> _attach() async {
    try {
      final f = await addFile(widget.notebook);
      if (f == null) return;
      _addedFiles.add(f);
      _files = [..._files, f];
      _changed();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not attach the file: $e')));
    }
  }

  /// Files dropped on the page are attached as the Attach file chooser attaches them (a folder dropped brings its files).
  Future<void> _dropped(List<LocalFile> files) async {
    try {
      for (final file in files) {
        final f = await attachLocalFile(widget.notebook, file);
        if (!mounted) return;
        _addedFiles.add(f);
        _files = [..._files, f];
        _changed();
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not attach the file: $e')));
    }
  }

  /// Export: the entry as it is on screen, as a file (a vCard for a contact, a GPX waypoint for a saved place, else Markdown),
  /// handed to the share sheet.
  void _export() {
    final messenger = ScaffoldMessenger.of(context);
    final base = widget.entry!;
    final entry = NbEntry(
      id: base.id,
      notebookId: base.notebookId,
      occurredAt: _occurredAt ?? base.occurredAt,
      title: _title.text.trim().isEmpty ? null : _title.text.trim(),
      body: _text.text,
      values: {..._values},
      place: _place,
      private: _private,
    );
    runExport(context, () => exportEntry(entry, widget.book), onFail: (m) => messenger.showSnackBar(SnackBar(content: Text(m))));
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final fields = [for (final f in widget.book.def.visible) if (f.fid != null) f];
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close(done: false);
      },
      child: FileDropZone(
        label: 'Drop to attach to this entry',
        onFiles: _dropped,
        makeListener: widget.dropListener ?? realDropListener,
        child: Scaffold(
        appBar: AppBar(
          leading: IconButton(key: const ValueKey('editor-close'), tooltip: 'Close', icon: const Icon(Icons.close), onPressed: () => _close(done: false)),
          title: InkWell(
            key: const ValueKey('editor-when'),
            onTap: _pickWhen,
            child: Text(dayTimeText(_when, now: widget.now()), style: const TextStyle(fontSize: 17)),
          ),
          actions: [
            TextButton(key: const ValueKey('editor-done'), onPressed: () => _close(done: true), child: const Text('Done', style: TextStyle(fontSize: 17))),
            if (!_isNew)
              PopupMenuButton<String>(
                key: const ValueKey('editor-menu'),
                onSelected: (v) => switch (v) {
                  'stop' => _stopSyncing(),
                  'map' => _place == null ? null : widget.onShowOnMap?.call(_place!),
                  'export' => _export(),
                  _ => _delete(),
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(key: ValueKey('editor-export'), value: 'export', child: Text('Export')),
                  if (widget.onShowOnMap != null && _place != null) const PopupMenuItem(key: ValueKey('editor-show-on-map'), value: 'map', child: Text('Show on map')),
                  if (_id != null && widget.connections?.importedFrom(_id!) != null)
                    const PopupMenuItem(key: ValueKey('editor-stop-sync'), value: 'stop', child: Text('Stop syncing this note')),
                  const PopupMenuItem(value: 'delete', child: Text('Delete')),
                ],
              ),
          ],
        ),
        // A desktop window keeps the entry to a reading width.
        body: LayoutBuilder(
          builder: (context, c) => ListView(
          padding: ReadingWidth.padFor(context, c.maxWidth, style: const TextStyle(fontSize: 17)).copyWith(top: 8, bottom: 32),
          children: [
            if (_failed)
              MaterialBanner(
                content: const Text('Not saved. Your device may be out of space.'),
                actions: [TextButton(onPressed: () => _save(), child: const Text('Try again'))],
              ),
            TextField(
              key: const ValueKey('editor-title'),
              controller: _title,
              textCapitalization: TextCapitalization.sentences,
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600, color: k.text),
              decoration: InputDecoration(
                hintText: 'Title (optional)',
                border: InputBorder.none,
                suffixIcon: switch (_id == null ? null : widget.connections?.stoppedWith(_id!)) {
                  final app? => SyncOffIcon(app: app, size: 20),
                  null => null,
                },
              ),
              onChanged: (_) => _changed(),
            ),
            Align(alignment: Alignment.centerRight, child: const MarkdownHelpButton()),
            TextField(
              key: const ValueKey('editor-text'),
              controller: _text,
              autofocus: _isNew && (widget.book.template == 'journal' || fields.isEmpty),
              minLines: 4,
              maxLines: null,
              textCapitalization: TextCapitalization.sentences,
              style: TextStyle(fontSize: 17, height: 1.4, color: k.text),
              decoration: const InputDecoration(hintText: 'What happened? Where is it? What did you do?', border: InputBorder.none),
              onChanged: (_) => _changed(),
            ),
            for (final f in fields)
              FieldInput(
                key: ValueKey('field-input-${f.fid ?? f.label}'),
                field: f,
                value: _values[f.fid],
                notebook: widget.notebook,
                places: widget.places,
                onChanged: (v) {
                  _values[f.fid!] = v;
                  _changed();
                },
              ),
            if (_photos.isNotEmpty) ...[
              const SizedBox(height: 12),
              PhotoStrip(
                notebook: widget.notebook,
                ids: [for (final p in _photos) p.id],
                onAdded: _addedPhotos.add,
                onChanged: (ids) {
                  final known = {for (final p in [..._photos, ..._addedPhotos]) p.id: p};
                  final gone = [for (final p in _addedPhotos) if (!ids.contains(p.id)) p];
                  discardUnsaved(widget.notebook, photos: gone);
                  _addedPhotos.removeWhere(gone.contains);
                  _photos = [for (final id in ids) ?known[id]];
                  _changed();
                },
              ),
            ],
            if (_files.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('Documents', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: k.text)),
              for (final f in _files)
                ListTile(
                  key: ValueKey('file-${f.id}'),
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.description_outlined, color: k.secondary),
                  title: Text(f.name),
                  onTap: () => openAttached(context, widget.notebook, f),
                  trailing: IconButton(
                    tooltip: 'Remove',
                    icon: const Icon(Icons.close),
                    onPressed: () {
                      if (_addedFiles.remove(f)) discardUnsaved(widget.notebook, files: [f]);
                      _files = [for (final x in _files) if (x.id != f.id) x];
                      _changed();
                    },
                  ),
                ),
            ],
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (_photos.isEmpty)
                  OutlinedButton.icon(
                    key: const ValueKey('add-photo'),
                    onPressed: () async {
                      final p = await choosePhoto(context, widget.notebook);
                      if (p == null) return;
                      _addedPhotos.add(p);
                      _photos = [..._photos, p];
                      _changed();
                    },
                    icon: const Icon(Icons.add_a_photo_outlined),
                    label: const Text('Add photo'),
                  ),
                OutlinedButton.icon(key: const ValueKey('attach-file'), onPressed: _attach, icon: const Icon(Icons.attach_file), label: const Text('Attach file')),
              ],
            ),
            const SizedBox(height: 12),
            PlaceRow(
              place: _place,
              onShowOnMap: widget.onShowOnMap == null || _place == null ? null : () => widget.onShowOnMap!(_place!),
              pending: _placePending,
              places: widget.places,
              onChanged: (p) {
                _place = p;
                _placePending = false;
                _changed();
              },
            ),
            if (!widget.book.private)
              SwitchListTile(
                key: const ValueKey('editor-private'),
                contentPadding: EdgeInsets.zero,
                title: const Text('Private', style: TextStyle(fontSize: 17)),
                subtitle: Text('Left out of sharing and sync unless you choose to include it.', style: TextStyle(fontSize: 14, color: k.secondary)),
                value: _private,
                onChanged: (v) {
                  _private = v;
                  _changed();
                },
              ),
          ],
        ),
        ),
      ),
        ),
    );
  }
}

/// The small sync-off mark of an entry that stopped syncing with Obsidian or Logseq (kept in Cache, unsynced).
class SyncOffIcon extends StatelessWidget {
  const SyncOffIcon({super.key, required this.app, this.size = 16});

  final String app;
  final double size;

  @override
  Widget build(BuildContext context) => Semantics(
        label: 'Not syncing with $app',
        excludeSemantics: true,
        child: Tooltip(message: 'Not syncing with $app', child: Icon(Icons.sync_disabled, key: const ValueKey('sync-off'), size: size, color: context.t.secondary)),
      );
}

/// "Stop syncing this note?": what happens, then [Stop syncing]; when the folder cannot be reached it says so and offers only
/// Cancel (never half done). Pops true when done.
class StopSyncingDialog extends StatefulWidget {
  const StopSyncingDialog({super.key, required this.app, required this.stop, this.unreachable});

  final String app;

  /// Stops it: null when done, else what is wrong.
  final Future<String?> Function() stop;

  /// Starts in the unreachable state with this message (renders).
  final String? unreachable;

  @override
  State<StopSyncingDialog> createState() => _StopSyncingDialogState();
}

class _StopSyncingDialogState extends State<StopSyncingDialog> {
  late String? _error = widget.unreachable;
  bool _busy = false;

  Future<void> _go() async {
    setState(() => _busy = true);
    final err = await widget.stop();
    if (!mounted) return;
    if (err == null) {
      Navigator.pop(context, true);
    } else {
      setState(() {
        _busy = false;
        _error = err;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return AlertDialog(
      key: const ValueKey('stop-sync-dialog'),
      title: const Text('Stop syncing this note?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('The entry stays in Cache. The Cache ID is removed from the note in ${widget.app}, which stays where it is. '
              'They will no longer change each other.'),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, key: const ValueKey('stop-sync-error'), style: TextStyle(color: k.emergency)),
          ],
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
        if (_error == null) TextButton(key: const ValueKey('stop-sync-confirm'), onPressed: _busy ? null : _go, child: const Text('Stop syncing')),
      ],
    );
  }
}
