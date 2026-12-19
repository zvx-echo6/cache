import 'package:flutter/material.dart';
import '../delete_feedback.dart';

import '../../layout/adaptive.dart';

import '../../desktop/desktop.dart';
import '../../layout/layout_state.dart';
import '../../maps/ui/layer_sheet.dart' show importRepeatersIntoNotebook;
import '../../maps/user_layers.dart';
import '../../nav/units.dart';
import '../../notebook/sync/connections.dart';
import '../../settings/app_pin.dart';
import '../../sharing/sharing_state.dart';
import '../../notebook/notebook_model.dart';
import '../../notebook/notebook_state.dart';
import '../../notebook/notebook_text.dart';
import '../../notebook/places.dart';
import '../../theme.dart';
import 'entry_editor.dart';
import 'field_inputs.dart';
import 'icon_picker.dart' show MapIconSetup;
import 'notebook_editor.dart';
import 'notebook_search_screen.dart';
import 'places_screen.dart';
import 'quick_add_sheet.dart';

/// What the Notebooks screens need besides the store: places, Home shortcuts and the map.
class NotebookDeps {
  const NotebookDeps({
    required this.notebook,
    required this.places,
    this.layout,
    this.placesDeps,
    this.userLayers,
    this.connections,
    this.deviceConnections,
    this.pin,
    this.shareAvailable,
    this.sharing,
    this.now = DateTime.now,
    this.onShowRepeater,
    this.onRepeaterDirections,
    this.onShowEntry,
    this.fmt,
    this.icons,
  });

  /// The same deps with the repeater lists' map actions (the shell's: they switch to Maps).
  NotebookDeps withRepeaterActions({void Function(Repeater)? onShow, void Function(Repeater)? onDirections, void Function(NbEntry, Notebook)? onShowEntry, Fmt? fmt}) => NotebookDeps(
    notebook: notebook,
    places: places,
    layout: layout,
    placesDeps: placesDeps,
    userLayers: userLayers,
    connections: connections,
    deviceConnections: deviceConnections,
    pin: pin,
    shareAvailable: shareAvailable,
    sharing: sharing,
    now: now,
    onShowRepeater: onShow,
    onRepeaterDirections: onDirections,
    onShowEntry: onShowEntry,
    fmt: fmt,
    icons: icons,
  );

  /// A repeater list's row tapped: Maps opens on the repeater with its card; null: rows do nothing.
  final void Function(Repeater repeater)? onShowRepeater;

  /// Directions to a repeater (a row's press-and-hold menu); null leaves it out.
  final void Function(Repeater repeater)? onRepeaterDirections;

  /// "Show on map" on a repeater's page (the shell's: it switches to Maps on that repeater); null leaves it out.
  final void Function(NbEntry entry, Notebook book)? onShowEntry;

  /// Distances in the person's units (the map's).
  final Fmt? fmt;

  /// Map icons: the icon picker's Recent and the pin style. Null leaves the icon controls out (tests).
  final MapIconSetup? icons;

  final NotebookState notebook;
  final PlaceChoices places;

  /// Home's shortcuts ("Add to Home"); null leaves it out.
  final LayoutState? layout;

  /// The Places notebooks' weather and alert switches, map and directions; null leaves them out.
  final PlaceNotebookDeps? placesDeps;

  /// The user's repeater lists and the lines and areas kept with Places notebooks (the same store as the places); null leaves
  /// them out.
  final UserLayersState? userLayers;

  /// Obsidian, Logseq and notebook sync (the Notebooks menu's Connections); null leaves them out.
  final NotebookConnections? connections;

  /// In a browser: the Obsidian and Logseq folders of the computer Cache runs on (Notebooks > Connections). Null on a phone, where
  /// [connections] are the folders of the phone.
  final SyncConnections? deviceConnections;

  /// The optional app PIN (the Notebooks menu's App PIN); null leaves it out.
  final AppPin? pin;

  /// Sharing and sync is set up (notebook sync can run).
  final bool Function()? shareAvailable;
  final SharingState? sharing;

  final DateTime Function() now;

  Future<String?> importSource(String id) async =>
      connections?.importedFrom(id) ?? await deviceConnections?.importedFrom(id);
}

/// "Show on map" for an ordinary entry's place: Maps, focused on it. Null where the app has no map to go to.
void Function(NbPlace place)? _showPlaceOnMap(NotebookDeps deps, NbEntry e) {
  final show = deps.placesDeps?.showOnMap;
  return show == null ? null : (p) => show(p, entryTitle(e));
}

/// Opens one entry where it is edited: a log's in its quick add sheet, a place on its place screen, any other in the entry
/// editor.
void openNotebookEntry(BuildContext context, NotebookDeps deps, Notebook book, NbEntry e) {
  if (book.isLog && !e.draft) {
    showQuickAdd(context, notebook: deps.notebook, log: book, places: deps.places, entry: e, now: deps.now, importSource: deps.importSource);
  } else if (book.isPlaces) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => PlaceView(deps: deps, book: book, entryId: e.id)));
  } else {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => EntryEditor(
        notebook: deps.notebook,
        book: book,
        places: deps.places,
        entry: e,
        sharing: deps.sharing,
        now: deps.now,
        connections: deps.connections,
        deviceImportSource: deps.deviceConnections?.importedFrom,
        onShowOnMap: book.isRepeaters && deps.onShowEntry != null ? (_) => deps.onShowEntry!(e, book) : _showPlaceOnMap(deps, e),
      ),
    ));
  }
}

/// The map's ring menu picked [book] at [at]: that notebook's full entry form at that spot (a place on the place screen, any
/// other entry, a log's too, in the entry editor).
void newNotebookEntryAt(BuildContext context, NotebookDeps deps, Notebook book, [NbPlace? at]) {
  Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => book.isPlaces
        ? PlaceForm(deps: deps, book: book, at: at)
        : EntryEditor(notebook: deps.notebook, book: book, places: deps.places, at: at, now: deps.now, connections: deps.connections),
  ));
}

/// One notebook, whatever its template: its entries listed the way its shape says (by date, last changed, or nearest first).
/// A Log notebook (shape quick_add) shows "Last done" and, when set, "Due again" on top, and makes entries in the quick add
/// sheet; the others open the entry editor.
class NotebookScreen extends StatefulWidget {
  const NotebookScreen({super.key, required this.deps, required this.notebookId});

  final NotebookDeps deps;
  final String notebookId;

  @override
  State<NotebookScreen> createState() => _NotebookScreenState();
}

class _NotebookScreenState extends State<NotebookScreen> {
  NotebookState get nb => widget.deps.notebook;
  List<NbEntry>? _entries;
  final _deleting = <String>{};
  int _readAt = -1;
  ({double lat, double lon})? _here;

  /// A repeater list's entries the latest file no longer lists (kept on this device).
  Set<String> _gone = const {};

  @override
  void initState() {
    super.initState();
    nb.addListener(_onChange);
    widget.deps.connections?.addListener(_onLinks);
    _read();
    widget.deps.places.here().then((h) {
      if (mounted && h != null) setState(() => _here = h);
    }).catchError((_) {});
  }

  @override
  void dispose() {
    nb.removeListener(_onChange);
    widget.deps.connections?.removeListener(_onLinks);
    super.dispose();
  }

  void _onLinks() {
    if (mounted) setState(() {});
  }

  void _onChange() {
    if (nb.revision != _readAt) _read();
    if (mounted) setState(() {});
  }

  Future<void> _read() async {
    final revision = _readAt = nb.revision;
    try {
      final list = await nb.entries(widget.notebookId);
      final gone = nb.notebook(widget.notebookId)?.isRepeaters == true ? await nb.notInLatestFile(widget.notebookId) : const <String>{};
      if (mounted && revision == _readAt) {
        setState(() {
          _entries = list;
          _gone = gone;
        });
      }
    } catch (_) {
      if (mounted && revision == _readAt) setState(() => _entries = const []);
    }
  }

  void _open(Notebook book, NbEntry? e) {
    if (book.isLog && (e == null || !e.draft)) {
      showQuickAdd(context, notebook: nb, log: book, places: widget.deps.places, entry: e, now: widget.deps.now, importSource: widget.deps.importSource);
      return;
    }
    final show = widget.deps.onShowEntry;
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => EntryEditor(
        notebook: nb,
        book: book,
        places: widget.deps.places,
        entry: e,
        sharing: widget.deps.sharing,
        now: widget.deps.now,
        connections: widget.deps.connections,
        deviceImportSource: widget.deps.deviceConnections?.importedFrom,
        onShowOnMap: book.isRepeaters && e != null && show != null ? (_) => show(e, book) : (e == null ? null : _showPlaceOnMap(widget.deps, e)),
      ),
    ));
  }

  Future<void> _menu(Notebook book, String choice) async {
    switch (choice) {
      case 'edit':
        await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => NotebookEditor(notebook: nb, existing: book, icons: widget.deps.icons, sharing: widget.deps.sharing)));
      case 'map':
        await nb.setOnMap(book, !book.map);
      case 'update':
        await importRepeatersIntoNotebook(ScaffoldMessenger.of(context), nb, notebookId: book.id, now: widget.deps.now);
      case 'home':
      case 'new-entry':
        final l = widget.deps.layout;
        if (l == null) return;
        final added = l.addShortcut(choice == 'new-entry'
            ? Shortcut.journalEntry(id: book.id, name: book.name)
            : Shortcut.notebook(id: book.id, name: book.name, log: book.isLog));
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(added ? 'Added to Home' : 'Already on Home')));
      case 'delete':
        final n = book.entryCount;
        await confirmAndDeleteNotebook(context, nb, book, '$n ${n == 1 ? 'entry' : 'entries'}', widget.deps.layout);
    }
  }

  @override
  Widget build(BuildContext context) {
    final book = nb.notebook(widget.notebookId);
    if (book == null) return Scaffold(appBar: AppBar(), body: const Center(child: Text('This notebook is gone')));
    if (book.isPlaces) return PlacesNotebookScreen(deps: widget.deps, notebookId: book.id);
    final k = context.t;
    final now = widget.deps.now();
    final all = _entries ?? const <NbEntry>[];
    final draft = book.isLog ? null : all.where((e) => e.draft).firstOrNull;
    final entries = [for (final e in all) if (!e.draft && !_deleting.contains(e.id)) e];
    // The Linux desktop has no floating button. A Log has "Add entry" in its page; another notebook has it in the page bar.
    final desktop = isLinuxDesktop(context);
    return Scaffold(
      appBar: AppBar(leading: paneShowButton(context), 
        title: Text(book.name),
        actions: [
          if (desktop && !book.isLog)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: SizedBox(
                height: 36,
                child: FilledButton(key: const ValueKey('notebook-add'), onPressed: () => _open(book, null), child: const Text('New entry')),
              ),
            ),
          IconButton(
            key: const ValueKey('notebook-search'),
            tooltip: 'Search',
            icon: const Icon(Icons.search),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => NotebookSearchScreen(deps: widget.deps, notebookId: book.id),
            )),
          ),
          PopupMenuButton<String>(
            key: const ValueKey('notebook-menu'),
            onSelected: (c) => _menu(book, c),
            itemBuilder: (_) => [
              const PopupMenuItem(value: 'edit', child: Text('Edit notebook')),
              if (book.isRepeaters) const PopupMenuItem(key: ValueKey('repeaters-update'), value: 'update', child: Text('Update from a file')),
              if (book.placeCount > 0) PopupMenuItem(value: 'map', child: Text(book.map ? 'Hide on map' : 'Show on map')),
              if (widget.deps.layout != null) const PopupMenuItem(value: 'home', child: Text('Add to Home')),
              if (widget.deps.layout != null && book.template == 'journal')
                const PopupMenuItem(value: 'new-entry', child: Text('Add new entry shortcut to Home')),
              const PopupMenuItem(value: 'delete', child: Text('Delete notebook')),
            ],
          ),
        ],
      ),
      floatingActionButton: desktop ? null : FloatingActionButton(
        key: const ValueKey('notebook-add'),
        tooltip: book.isLog ? 'Add entry' : 'New entry',
        onPressed: () => _open(book, null),
        child: const Icon(Icons.add),
      ),
      body: _entries == null
          ? const Center(child: CircularProgressIndicator())
          : LayoutBuilder(builder: (context, cts) => ListView(
              // The Linux desktop: left-aligned under the page bar's title, on the page gutter, at most 760 wide (settingsDetailPad).
              padding: settingsDetailPad(context, cts.maxWidth).copyWith(top: 8, bottom: 96),
              children: [
                if (book.isLog) _lastDone(book, now, k),
                if (draft != null)
                  Card(
                    key: const ValueKey('draft-card'),
                    child: ListTile(
                      title: Text('Unfinished entry · ${weekdayTimeText(draft.when)}'),
                      trailing: TextButton(onPressed: () => _open(book, draft), child: const Text('Continue')),
                    ),
                  ),
                if (entries.isEmpty && draft == null) _empty(book, k),
                ..._rows(book, entries, now, k),
              ],
            )),
    );
  }

  Widget _empty(Notebook book, CacheTokens k) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 40),
        child: Column(
          children: [
            Text(
              book.isLog ? 'No entries yet.' : 'Nothing here yet.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 18, color: k.text),
            ),
            const SizedBox(height: 12),
            FilledButton(
              key: const ValueKey('empty-add'),
              onPressed: () => _open(book, null),
              child: Text(book.isLog ? 'Add the first entry' : 'Write an entry'),
            ),
          ],
        ),
      );

  /// The top block of a Log notebook: "Last done / 4 days ago / Sun 25 Oct · 20 min · Under load: Yes / Due again in 26 days
  /// (every month) / [Add entry]".
  Widget _lastDone(Notebook book, DateTime now, CacheTokens k) {
    final e = book.lastEntry;
    if (e == null) return const SizedBox.shrink();
    final due = dueAgainText(book, now);
    final cue = dueCue(book, now);
    return Container(
      key: const ValueKey('last-done'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('LAST DONE', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: k.secondary)),
          const SizedBox(height: 4),
          Text(agoText(e.when, now).replaceFirstMapped(RegExp('^.'), (m) => m[0]!.toUpperCase()),
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: k.text)),
          Text([dayText(e.when, now: now), ...entryValues(book.def, e)].join(' · '), style: TextStyle(fontSize: 15, color: k.secondary)),
          if (due != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(due, key: const ValueKey('due-again'), style: TextStyle(fontSize: 15, color: cue?.overdue == true ? k.warning : k.text)),
            ),
          const SizedBox(height: 10),
          FilledButton(key: const ValueKey('add-entry'), onPressed: () => _open(book, null), child: const Text('Add entry')),
        ],
      ),
    );
  }

  List<Widget> _rows(Notebook book, List<NbEntry> entries, DateTime now, CacheTokens k) {
    final out = <Widget>[];
    var list = entries;
    String? Function(NbEntry) heading = (_) => null;
    if (book.isLog) {
      heading = (e) => monthLabel(e.when, now);
    } else if (book.def.sort == NotebookSort.recent) {
      list = [...entries]..sort((a, b) => b.updated.compareTo(a.updated));
    } else if (book.def.sort == NotebookSort.distance && _here != null) {
      final h = _here!;
      double d(NbEntry e) => e.place == null ? double.infinity : distanceM(h.lat, h.lon, e.place!.lat, e.place!.lon);
      list = [...entries]..sort((a, b) => d(a).compareTo(d(b)));
    } else if (book.def.sort == NotebookSort.date) {
      heading = (e) => groupLabel(e.when, now);
    }
    String? last;
    for (final e in list) {
      final h = heading(e);
      if (h != null && h != last) {
        last = h;
        out.add(Padding(
          padding: const EdgeInsets.fromLTRB(4, 16, 4, 6),
          child: Text(h, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, letterSpacing: 0.6, color: k.secondary)),
        ));
      }
      out.add(Dismissible(
        key: ValueKey('entry-${e.id}'),
        direction: DismissDirection.endToStart,
        background: Container(
          alignment: Alignment.centerRight,
          padding: const EdgeInsets.only(right: 20),
          color: k.emergency,
          child: const Text('Delete', style: TextStyle(color: Colors.white, fontSize: 16)),
        ),
        confirmDismiss: (_) async {
          final store = nb;
          if (!_deleting.add(e.id)) return false;
          setState(() {});
          var deleted = false;
          try {
            if (!await confirmImportedEntryDelete(context, widget.deps.importSource(e.id).timeout(const Duration(seconds: 30))) || !mounted) return false;
            deleted = await deleteWithUndo(
              ScaffoldMessenger.of(context),
              kind: 'Entry',
              linked: store.sharedDelete?.call(book, e) ?? false,
              delete: () => store.deleteEntryToBatch(e.id),
              restore: (batch) async { await store.restoreDeletedBatch(batch.id); },
            );
          } finally {
            if (mounted) {
              setState(() {
                if (deleted) _entries = _entries?.where((entry) => entry.id != e.id).toList();
                _deleting.remove(e.id);
              });
            }
          }
          return false;
        },
        child: book.isLog ? _logRow(book, e, now, k) : book.isRepeaters ? _repeaterRow(book, e, k) : _entryRow(book, e, now, k),
      ));
    }
    return out;
  }

  /// A repeater: "146.880 MHz · Idaho Falls", the callsign under it, how far away it is, and "Not in the latest file" when the file
  /// that was loaded last no longer lists it.
  Widget _repeaterRow(Notebook book, NbEntry e, CacheTokens k) {
    String? value(String label) {
      for (final f in book.def.visible) {
        if (f.label == label && f.fid != null) {
          final v = e.values[f.fid];
          if (v is String && v.trim().isNotEmpty) return v.trim();
        }
      }
      return null;
    }

    final h = _here;
    final dist = h == null || e.place == null ? null : distanceText(distanceM(h.lat, h.lon, e.place!.lat, e.place!.lon));
    final first = [?value('Frequency'), ?value('Town')].join(' · ');
    final callsign = entryTitle(e);
    final gone = _gone.contains(e.id);
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        key: ValueKey('repeater-row-${e.id}'),
        borderRadius: BorderRadius.circular(16),
        onTap: () => _open(book, e),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(first.isEmpty ? callsign : first, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: k.text)),
                    Text(first.isEmpty ? '' : callsign, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, color: k.secondary)),
                    if (gone) Text('Not in the latest file', key: const ValueKey('not-in-latest-file'), style: TextStyle(fontSize: 13, color: k.warning)),
                  ],
                ),
              ),
              if (dist != null) Text(dist, style: TextStyle(fontSize: 13, color: k.secondary)),
              if (e.photos.isNotEmpty) ...[const SizedBox(width: 10), NbThumb(notebook: nb, id: e.photos.first.id, size: 44)],
            ],
          ),
        ),
      ),
    );
  }

  Widget _logRow(Notebook book, NbEntry e, DateTime now, CacheTokens k) {
    final values = entryValues(book.def, e);
    final notes = (e.body ?? '').trim();
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      title: Text(dayTimeText(e.when, now: now), style: TextStyle(fontSize: 16, color: k.text)),
      subtitle: values.isEmpty && notes.isEmpty ? null : Text([...values, if (notes.isNotEmpty) notes].join(' · '), maxLines: 2, overflow: TextOverflow.ellipsis),
      onTap: () => _open(book, e),
    );
  }

  Widget _entryRow(Notebook book, NbEntry e, DateTime now, CacheTokens k) {
    final (text, checks) = splitChecklist(e.body);
    final shown = NbEntry(id: e.id, notebookId: e.notebookId, occurredAt: e.occurredAt, title: e.title, body: text);
    final preview = entryPreview(shown);
    final h = _here;
    final meta = [
      if (book.def.sort == NotebookSort.distance && h != null && e.place != null) distanceText(distanceM(h.lat, h.lon, e.place!.lat, e.place!.lon)) else dayText(e.when, now: now),
      if (e.place != null) e.place!.display,
      if (checks.isNotEmpty) '${checks.where((c) => c.done).length} of ${checks.length} done',
      if (e.files.isNotEmpty) e.files.length == 1 ? '1 document' : '${e.files.length} documents',
      if (e.private) 'Private',
    ];
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _open(book, e),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(child: Text(entryTitle(shown), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: k.text))),
                        if (widget.deps.connections?.stoppedWith(e.id) case final app?) ...[const SizedBox(width: 6), SyncOffIcon(app: app)],
                      ],
                    ),
                    if (preview.isNotEmpty) Text(preview, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 15, color: k.secondary)),
                    const SizedBox(height: 2),
                    Text(meta.join(' · '), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, color: k.secondary)),
                  ],
                ),
              ),
              if (e.photos.isNotEmpty) ...[const SizedBox(width: 10), NbThumb(notebook: nb, id: e.photos.first.id, size: 56)],
            ],
          ),
        ),
      ),
    );
  }
}
