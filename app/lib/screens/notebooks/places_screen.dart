import 'package:flutter/material.dart';

import '../../layout/adaptive.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException, MapPlace;
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../../chat/answer_markdown.dart' show answerStyle;
import '../../layout/layout_state.dart';
import '../../notebook/markdown_text.dart';
import '../../notebook/export_item.dart';
import '../../notebook/map_icons.dart';
import '../../notebook/media.dart';
import '../../notebook/notebook_map.dart' show PinLook;
import '../../notebook/notebook_model.dart';
import '../../notebook/notebook_state.dart';
import '../../notebook/notebook_text.dart';
import '../../notebook/pin_image.dart' show PinStyle;
import '../../notebook/place_style.dart';
import '../../notebook/places.dart';
import '../../nav/units.dart';
import '../../theme.dart';
import '../../tracks/track_export.dart';
import '../../tracks/track_map.dart';
import '../../tracks/track_model.dart';
import '../../tracks/track_strip.dart';
import '../../weather/place_alerts.dart';
import '../../platform/app_log.dart' show logError;
import '../../sharing/imported_bar.dart';
import '../delete_feedback.dart';
import 'field_inputs.dart';
import 'icon_picker.dart';
import '../../maps/ui/place_map.dart' show PlaceFixScope;
import '../../nav/nav_state.dart' show NavPhase, NavState;
import 'map_spot_picker.dart';
import 'photo_viewer.dart';
import 'notebook_editor.dart';
import 'notebook_screen.dart' show NotebookDeps;
import 'place_alert_sheet.dart';

/// A map that shows [pin] and, when [onPick] is given, moves it to where it is tapped (the place screen's map).
typedef PlaceMapBuilder = Widget Function(BuildContext context, NbPlace? pin, ValueChanged<NbPlace>? onPick, PinLook look);

/// What the Places notebooks need besides the store: the weather and alert switches of the saved places, the place map and
/// directions. Weather and alerts are kept for saved places only (the saved-places notebook): a watched place's id is
/// `place:<key>`, and "Where I am" is `here`.
class PlaceNotebookDeps {
  const PlaceNotebookDeps({
    required this.watched,
    required this.setWatched,
    required this.alerts,
    this.placesChanged,
    this.alertSetting,
    this.alertKinds,
    this.map,
    this.pickerMap,
    this.directions,
    this.showOnMap,
    this.openUrl,
    this.regions,
    this.hereOnMap,
    this.setHereOnMap,
    this.readTrack,
    this.recordTrack,
  });

  final bool Function(String placeId) watched;
  final void Function(String placeId, bool on) setWatched;
  final PlaceAlerts alerts;

  /// After a saved place is made, changed or deleted: Weather reads the saved places again (a new one is noted before its
  /// switch is set) and the assistant's place list is published again.
  final Future<void> Function()? placesChanged;

  /// The alert setting in words ("Serious only, from Notifications"), for "Same as your alert setting".
  final String Function()? alertSetting;

  /// The kinds of alerts the sources that are on give (catalogue categories).
  final List<String> Function()? alertKinds;
  final PlaceMapBuilder? map;

  /// The map of the full-screen "Choose on map" picker.
  final SpotMapBuilder? pickerMap;

  /// Directions on the map to a place. False when they were not opened because a route is being followed: the place's screen
  /// then says so, as the rest of the app does.
  final bool Function(NbPlace place, String name)? directions;

  /// Maps, focused on the place (its card selected): the same path Directions takes, without the route. Null leaves it out.
  final void Function(NbPlace place, String name)? showOnMap;

  /// Opens a web address (a link in a place's notes) in the system browser; null leaves links unopened.
  final Future<void> Function(String url)? openUrl;

  /// The downloaded regions weather can be kept for (watched-place id `region:<name>`). No longer listed in the Places notebook
  /// (1.0.29); kept for the Weather and alerts screen that lists the watched areas.
  final Future<List<({String id, String name})>> Function()? regions;

  /// "Where I am" on the map (the position dot), and its marker's toggle (for the same screen).
  final bool Function()? hereOnMap;
  final void Function(bool on)? setHereOnMap;
  final Future<TrackGeometry> Function(String id)? readTrack;

  /// "Record a track" in the Tracks notebook: starts recording the way the map's red button does (with the location explanation)
  /// and returns to Maps with the strip showing. Null (no recorder on this device) leaves the action out.
  final Future<void> Function(BuildContext context)? recordTrack;
}

/// Directions to a notebook place (the place screen's Directions): the route preview for the place, with Start, and the Maps
/// tab over whatever screen asked ([NavState.requestMap]; the shell closes the screens above its tabs). The car shows the same
/// preview, as for any directions opened on the phone; guidance starts only with Start. False while a route is being followed:
/// it is not replaced from a place's screen, which says to finish or end the route first. Directions again to the place whose
/// preview is already shown (a second tap while the screen closes) shows that preview: the route is asked for once.
bool placeDirections(NavState nav, NbPlace p, String name) {
  if (nav.guiding) return false;
  final id = 'place:${p.lat},${p.lon}';
  if (!(nav.phase == NavPhase.previewing && nav.selected?.id == id)) {
    nav.openDirections(MapPlace(id: id, type: 'place', name: name, kind: '', address: p.label ?? '', lat: p.lat, lon: p.lon, matched: '', formats: const {}));
  }
  nav.requestMap();
  return true;
}

/// The watched-place id of a saved place's entry.
String? watchId(NbEntry e) => e.place?.key == null ? null : 'place:${e.place!.key}';

Future<bool> _deletePlace(
  ScaffoldMessengerState messenger, NotebookState notebook, PlaceNotebookDeps? places, NbEntry entry, {VoidCallback? onDeleted}
) {
  final id = watchId(entry);
  final fallback = !notebook.managesRecoveryEffects && id != null && places != null;
  final watched = fallback && places.watched(id);
  final rule = fallback ? places.alerts.ruleFor(id) : null;
  final book = notebook.notebook(entry.notebookId);
  return deleteWithUndo(
    messenger,
    kind: entry.track == null ? 'Saved place' : 'Track',
    linked: book != null && (notebook.sharedDelete?.call(book, entry) ?? false),
    delete: () => notebook.deleteEntryToBatch(entry.id),
    restore: (batch) async {
      await notebook.restoreDeletedBatch(batch.id);
      if (fallback) {
        places.setWatched(id, watched);
        if (rule != null) await places.alerts.set(id, rule);
      }
      await places?.placesChanged?.call();
    },
    onDeleted: () {
      if (fallback) {
        places.setWatched(id, false);
        places.alerts.forget(id);
      }
      places?.placesChanged?.call();
      onDeleted?.call();
    },
  );
}

/// A Places notebook: each place with its own marker colour (tap the marker to show or hide it on the map; a hidden place
/// shows an outlined marker with a slash), tap to open, press and hold to edit, and "+ Add place". It holds only the person's own
/// places (1.0.29): "Where I am" and the downloaded regions are Weather and alerts' watched areas (WeatherState.watchAreas).
class PlacesNotebookScreen extends StatefulWidget {
  const PlacesNotebookScreen({super.key, required this.deps, required this.notebookId});

  final NotebookDeps deps;
  final String notebookId;

  @override
  State<PlacesNotebookScreen> createState() => _PlacesNotebookScreenState();
}

class _PlacesNotebookScreenState extends State<PlacesNotebookScreen> {
  NotebookState get nb => widget.deps.notebook;
  PlaceNotebookDeps? get pd => widget.deps.placesDeps;
  List<NbEntry>? _entries;
  final _deleting = <String>{};
  int _readAt = -1;
  ({double lat, double lon})? _here;

  @override
  void initState() {
    super.initState();
    nb.addListener(_onChange);
    pd?.alerts.addListener(_onChange);
    pd?.alerts.load();
    _read();
    if (nb.notebook(widget.notebookId)?.tracksBook != true) {
      widget.deps.places.here().then((h) {
        if (mounted && h != null) setState(() => _here = h);
      }).catchError((_) {});
    }
  }

  @override
  void dispose() {
    nb.removeListener(_onChange);
    pd?.alerts.removeListener(_onChange);
    super.dispose();
  }

  void _onChange() {
    if (nb.revision != _readAt) _read();
    if (mounted) setState(() {});
  }

  Future<void> _read() async {
    final revision = _readAt = nb.revision;
    try {
      final list = await nb.entries(widget.notebookId);
      if (mounted && revision == _readAt) setState(() => _entries = [for (final e in list) if (!e.draft) e]);
    } catch (_) {
      if (mounted && revision == _readAt) setState(() => _entries = const []);
    }
  }

  Future<void> _toggleMap(Notebook book, NbEntry e) async {
    HapticFeedback.selectionClick();
    await nb.saveEntry(
      id: e.id,
      notebookId: e.notebookId,
      occurredAt: e.occurredAt,
      title: e.title,
      body: e.body,
      values: e.values,
      place: e.place,
      photos: e.photos,
      files: e.files,
      private: e.private,
      props: {...e.props, 'on_map': !e.onMap},
    );
  }

  void _open(Notebook book, NbEntry e) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => PlaceView(deps: widget.deps, book: book, entryId: e.id)));

  void _edit(Notebook book, NbEntry? e, {NbPlace? at}) {
    if (e != null) HapticFeedback.mediumImpact();
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => PlaceForm(deps: widget.deps, book: book, entry: e, at: at)));
  }

  Future<void> _menu(Notebook book, String choice) async {
    switch (choice) {
      case 'import':
        await importPlacesInto(context, nb, notebookId: book.tracksBook ? null : book.id, now: widget.deps.now,
          onOpenTrack: (entry) {
            final destination = nb.notebook(entry.notebookId);
            if (mounted && destination != null) _open(destination, entry);
          },
        );
      case 'edit':
        await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => NotebookEditor(notebook: nb, existing: book, icons: widget.deps.icons, sharing: widget.deps.sharing)));
      case 'map':
        await nb.setOnMap(book, !book.map);
      case 'home':
        final added = widget.deps.layout?.addShortcut(Shortcut.notebook(id: book.id, name: book.name, log: false)) ?? false;
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(added ? 'Added to Home' : 'Already on Home')));
      case 'delete':
        final n = book.entryCount;
        await confirmAndDeleteNotebook(context, nb, book, '$n ${n == 1 ? 'place' : 'places'}', widget.deps.layout);
    }
  }

  @override
  Widget build(BuildContext context) {
    final book = nb.notebook(widget.notebookId);
    if (book == null) return Scaffold(appBar: AppBar(), body: const Center(child: Text('This notebook is gone')));
    final k = context.t;
    final h = _here;
    final all = _entries ?? const <NbEntry>[];
    double d(NbEntry e) => h == null || e.place == null ? double.infinity : distanceM(h.lat, h.lon, e.place!.lat, e.place!.lon);
    final list = [for (final entry in all) if (!_deleting.contains(entry.id)) entry];
    if (!book.tracksBook) {
      list.sort((a, b) {
        final c = d(a).compareTo(d(b));
        return c != 0 ? c : entryTitle(a).toLowerCase().compareTo(entryTitle(b).toLowerCase());
      });
    }
    return Scaffold(
      appBar: AppBar(leading: paneShowButton(context), 
        title: Text(book.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          PopupMenuButton<String>(
            key: const ValueKey('places-menu'),
            onSelected: (c) => _menu(book, c),
            itemBuilder: (_) => [
              PopupMenuItem(value: 'import', child: Text(book.tracksBook ? 'Add from a file' : 'Add places from a file')),
              if (!book.savedPlaces) const PopupMenuItem(value: 'edit', child: Text('Rename notebook')),
              if (book.placeCount > 0 || book.tracksBook) PopupMenuItem(value: 'map', child: Text(book.map ? 'Hide all on map' : 'Show all on map')),
              if (widget.deps.layout != null) const PopupMenuItem(value: 'home', child: Text('Add to Home')),
              if (!book.savedPlaces) const PopupMenuItem(value: 'delete', child: Text('Delete notebook')),
            ],
          ),
        ],
      ),
      body: _entries == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              children: [
                for (final e in list) _row(book, e, k),
                if (list.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 8),
                    child: Column(
                      children: [
                        Text(
                          book.tracksBook ? 'A track is the path you walked, saved with its distance and time.' :
                            'No places yet. Save the places that matter: home, a rally point, a water source.',
                          key: const ValueKey('places-empty'),
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 16, color: k.secondary),
                        ),
                        if (book.tracksBook && pd?.recordTrack != null) ...[
                          const SizedBox(height: 16),
                          _recordButton('record-track-empty'),
                        ],
                      ],
                    ),
                  )
                else if (!book.tracksBook)
                  Container(
                    margin: const EdgeInsets.only(top: 8),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(12)),
                    child: Text('Tap the marker to show or hide a place on the map. Tap a place to open it; press and hold to edit.',
                        style: TextStyle(fontSize: 14, color: k.secondary)),
                  ),
                if (!book.tracksBook) ...[
                  const SizedBox(height: 16),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton.icon(key: const ValueKey('add-place'), onPressed: () => _edit(book, null), icon: const Icon(Icons.add), label: const Text('Add place')),
                  ),
                ] else if (list.isNotEmpty && pd?.recordTrack != null) ...[
                  const SizedBox(height: 16),
                  Align(alignment: Alignment.centerLeft, child: _recordButton('record-track-notebook')),
                ],
              ],
            ),
    );
  }

  Widget _recordButton(String key) => FilledButton.icon(
    key: ValueKey(key),
    onPressed: () => pd!.recordTrack!(context),
    icon: const Icon(Icons.fiber_manual_record),
    label: const Text('Record a track'),
  );

  Widget _row(Notebook book, NbEntry e, CacheTokens k) {
    final color = markerColor(e.color ?? book.def.color);
    final h = _here;
    final id = watchId(e);
    final track = e.track;
    final fmt = Fmt(unitsForLocale(Localizations.localeOf(context)));
    final detail = [
      if (track != null) trackDistance(fmt, track),
      if (track != null) trackTime(track.active),
      if (e.place?.label != null && e.place!.label!.trim().isNotEmpty && e.place!.label != e.title) e.place!.label!,
      if (h != null && e.place != null) distanceText(distanceM(h.lat, h.lon, e.place!.lat, e.place!.lon)),
      if (book.savedPlaces && pd != null && id != null) 'weather ${pd!.watched(id) ? 'on' : 'off'}',
      if (e.photos.isNotEmpty) e.photos.length == 1 ? '1 photo' : '${e.photos.length} photos',
    ];
    final name = entryTitle(e);
    return Dismissible(
      key: ValueKey('place-${e.id}'),
      direction: DismissDirection.endToStart,
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        color: k.emergency,
        child: const Text('Delete', style: TextStyle(color: Colors.white, fontSize: 16)),
      ),
      confirmDismiss: (_) async {
        if (!_deleting.add(e.id)) return false;
        setState(() {});
        var deleted = false;
        try {
          deleted = await _deletePlace(ScaffoldMessenger.of(context), nb, pd, e);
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
      child: _Card(
        leading: Semantics(
          button: true,
          toggled: e.onMap,
          label: track != null ? (e.onMap ? 'Track shown on the map' : 'Track hidden on the map') : '${color.spoken} marker, ${e.onMap ? 'shown on the map' : 'hidden on the map'}',
          onTapHint: e.onMap ? 'Hide on the map' : 'Show on the map',
          onTap: () => _toggleMap(book, e),
          excludeSemantics: true,
          child: InkResponse(
            key: ValueKey('marker-${e.id}'),
            radius: 24,
            onTap: () => _toggleMap(book, e),
            child: SizedBox(
              width: 44,
              height: 44,
              child: Center(
                child: track != null ? Icon(e.onMap ? Icons.timeline : Icons.visibility_off_outlined) : PlaceMarker(
                  color: color,
                  hidden: !e.onMap,
                  icon: widget.deps.icons == null ? null : iconForPlace(e, book).icon,
                  pinStyle: widget.deps.icons?.pinStyle(),
                ),
              ),
            ),
          ),
        ),
        title: name,
        detail: detail.join(' · '),
        onTap: () => _open(book, e),
        onLongPress: () => _edit(book, e),
        actions: {const CustomSemanticsAction(label: 'Edit'): () => _edit(book, e)},
      ),
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({required this.leading, required this.title, required this.detail, required this.onTap, required this.onLongPress, this.actions});

  final Widget leading;
  final String title;
  final String detail;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final Map<CustomSemanticsAction, VoidCallback>? actions;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Semantics(
      customSemanticsActions: actions,
      child: Card(
        margin: const EdgeInsets.symmetric(vertical: 4),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(6, 6, 14, 6),
            child: Row(
              children: [
                leading,
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: k.text)),
                      if (detail.isNotEmpty) Text(detail, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: k.secondary)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The "Weather and alerts" switch and gear of a place that is not being edited ("Where I am").
Future<void> showWeatherSheet(BuildContext context, PlaceNotebookDeps p, {required String placeId, required String name}) =>
    showFittedSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: ctx.t.text)),
                const SizedBox(height: 8),
                WeatherRow(
                  deps: p,
                  name: name,
                  on: p.watched(placeId),
                  rule: p.alerts.ruleFor(placeId),
                  onChanged: (on) => setState(() => p.setWatched(placeId, on)),
                  onRule: (r) async {
                    await p.alerts.set(placeId, r);
                    setState(() {});
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );

/// The one "Weather and alerts" row: a switch, and a gear (the place's alert sheet) only when it is on.
class WeatherRow extends StatelessWidget {
  const WeatherRow({super.key, required this.deps, required this.name, required this.on, required this.rule, required this.onChanged, required this.onRule});

  final PlaceNotebookDeps deps;
  final String name;
  final bool on;
  final PlaceAlertRule rule;
  final ValueChanged<bool> onChanged;
  final ValueChanged<PlaceAlertRule> onRule;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Container(
      key: const ValueKey('weather-row'),
      decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(12)),
      padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
      child: Row(
        children: [
          Icon(Icons.wb_cloudy_outlined, color: k.secondary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Weather and alerts', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 16, color: k.text)),
                if (on) Text(placeAlertLine(rule, deps.alertSetting?.call()), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: k.secondary)),
              ],
            ),
          ),
          if (on)
            IconButton(
              key: const ValueKey('weather-gear'),
              tooltip: 'Alerts for $name',
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
              icon: Icon(Icons.settings_outlined, color: k.accent),
              onPressed: () async {
                final r = await showPlaceAlertSheet(context, placeName: name, rule: rule, alertSetting: deps.alertSetting?.call(), kinds: deps.alertKinds?.call() ?? const ['alerts', 'fire']);
                if (r != null) onRule(r);
              },
            ),
          Switch(key: const ValueKey('weather-switch'), value: on, onChanged: onChanged),
        ],
      ),
    );
  }
}

/// One place, opened: its map, name, where it is, its notes (Markdown, formatted), photos, and Directions. Edit is in the bar
/// (the list's press and hold does the same).
class PlaceView extends StatelessWidget {
  const PlaceView({super.key, required this.deps, required this.book, required this.entryId});

  final NotebookDeps deps;
  final Notebook book;
  final String entryId;

  /// The place's own icon was changed here (null: use the notebook's): saved at once, and it goes to the top of Recent.
  Future<void> _setIcon(NotebookState nb, NbEntry e, String? icon, MapIconSetup icons) async {
    if (icon != null) icons.used?.call(icon);
    await nb.saveEntry(
      id: e.id,
      notebookId: e.notebookId,
      occurredAt: e.occurredAt,
      title: e.title,
      body: e.body,
      values: e.values,
      place: e.place,
      photos: e.photos,
      files: e.files,
      draft: e.draft,
      private: e.private,
      props: {...e.props, 'icon': ?icon}..removeWhere((k, v) => k == 'icon' && icon == null),
    );
  }

  @override
  Widget build(BuildContext context) {
    final nb = deps.notebook;
    return ListenableBuilder(
      listenable: nb,
      builder: (context, _) => FutureBuilder<NbEntry?>(
        key: ValueKey(nb.revision),
        future: nb.entry(entryId),
        builder: (context, snap) {
          final e = snap.data;
          if (e == null) {
            return Scaffold(appBar: AppBar(), body: Center(child: snap.connectionState == ConnectionState.done ? const Text('This place is gone') : const CircularProgressIndicator()));
          }
          final k = context.t;
          final name = entryTitle(e);
          if (e.track != null) return _TrackPlaceView(deps: deps, book: book, entry: e);
          final p = e.place;
          final pd = deps.placesDeps;
          final id = watchId(e);
          final icons = deps.icons;
          final showOnMap = pd?.showOnMap;
          final openUrl = pd?.openUrl;
          return Scaffold(
            appBar: AppBar(
              title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
              actions: [
                IconButton(
                  key: const ValueKey('place-edit'),
                  tooltip: 'Edit place',
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: () async {
                    final r = await Navigator.of(context).push(MaterialPageRoute<String>(builder: (_) => PlaceForm(deps: deps, book: book, entry: e)));
                    if (r == 'deleted' && context.mounted) Navigator.of(context).pop();
                  },
                ),
                if (p != null)
                  PopupMenuButton<String>(
                    key: const ValueKey('place-menu'),
                    onSelected: (_) {
                      final messenger = ScaffoldMessenger.of(context);
                      runExport(context, () => exportPlace(e), onFail: (m) => messenger.showSnackBar(SnackBar(content: Text(m))));
                    },
                    itemBuilder: (_) => const [PopupMenuItem(key: ValueKey('place-export'), value: 'export', child: Text('Export'))],
                  ),
              ],
            ),
            body: LayoutBuilder(builder: (context, cts) => ListView(
              padding: ContentWidth.padFor(cts.maxWidth, min: 16).copyWith(top: 8, bottom: 24),
              children: [
                if (pd?.map != null && p != null)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: SizedBox(
                      height: (MediaQuery.sizeOf(context).height * 0.35).clamp(120.0, 200.0),
                      child: Stack(
                        children: [
                          Positioned.fill(child: pd!.map!(context, p, null, PinLook.of(e, nb.notebook(e.notebookId), tactical: isTactical(context)))),
                          // a tap on the small map opens Maps on this place
                          if (showOnMap != null)
                            Positioned.fill(
                              child: Semantics(
                                button: true,
                                label: 'Show on map',
                                child: GestureDetector(key: const ValueKey('place-map-open'), behavior: HitTestBehavior.opaque, onTap: () => showOnMap(p, name)),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    if (icons == null)
                      PlaceMarker(color: markerColor(e.color ?? book.def.color), hidden: !e.onMap)
                    else
                      PlaceIconButton(
                        overrideId: e.icon,
                        notebookIconId: book.def.icon ?? defaultNotebookIcon(book),
                        notebookName: book.name,
                        tint: iconTint(context, markerColor(e.color ?? book.def.color).color),
                        recent: icons.recent(),
                        pinStyle: icons.pinStyle(),
                        onChanged: (id) => _setIcon(nb, e, id, icons),
                      ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          InkWell(
                            key: const ValueKey('place-coords'),
                            onTap: p == null || showOnMap == null ? null : () => showOnMap(p, name),
                            child: Text([if (p != null) p.coords, if (p?.label != null && p!.label != e.title) p.label!].join(' · '), style: TextStyle(fontSize: 14, color: k.secondary)),
                          ),
                          if (icons != null)
                            Text(e.icon == null ? 'Icon: ${iconForPlace(e, book).label} (notebook icon)' : 'Icon: ${iconForPlace(e, book).label} (this place)', style: TextStyle(fontSize: 14, color: k.secondary)),
                        ],
                      ),
                    ),
                  ],
                ),
                if (book.savedPlaces && pd != null && id != null) ...[
                  const SizedBox(height: 10),
                  StatefulBuilder(
                    builder: (context, setState) => WeatherRow(
                      deps: pd,
                      name: name,
                      on: pd.watched(id),
                      rule: pd.alerts.ruleFor(id),
                      onChanged: (on) => setState(() => pd.setWatched(id, on)),
                      onRule: (r) async {
                        await pd.alerts.set(id, r);
                        setState(() {});
                      },
                    ),
                  ),
                ],
                if ((e.body ?? '').trim().isNotEmpty) ...[
                  const SizedBox(height: 14),
                  MarkdownBody(key: const ValueKey('place-notes'), data: e.body!, styleSheet: answerStyle(k), onTapLink: (text, href, title) {
                    final u = href == null ? null : Uri.tryParse(href);
                    if (openUrl != null && u != null && (u.scheme == 'http' || u.scheme == 'https')) openUrl(href!).ignore();
                  }),
                ],
                if (e.photos.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    for (var i = 0; i < e.photos.length; i++)
                      GestureDetector(key: ValueKey('photo-${e.photos[i].id}'), onTap: () => openPhotoViewer(context, nb, [for (final p in e.photos) p.id], i), child: NbThumb(notebook: nb, id: e.photos[i].id, size: 96)),
                  ]),
                ],
                if (pd?.directions != null && p != null) ...[
                  const SizedBox(height: 16),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton.icon(
                      key: const ValueKey('place-directions'),
                      onPressed: () {
                        if (pd!.directions!(p, name)) return;
                        final m = ScaffoldMessenger.of(context);
                        m.hideCurrentSnackBar();
                        m.showSnackBar(const SnackBar(content: Text('Finish or end the route first')));
                      },
                      icon: const Icon(Icons.directions),
                      label: const Text('Directions'),
                    ),
                  ),
                ],
              ],
            )),
          );
        },
      ),
    );
  }
}

class _TrackPlaceView extends StatelessWidget {
  const _TrackPlaceView({required this.deps, required this.book, required this.entry});

  final NotebookDeps deps;
  final Notebook book;
  final NbEntry entry;

  @override
  Widget build(BuildContext context) {
    final track = entry.track!;
    final read = deps.placesDeps?.readTrack;
    final fmt = Fmt(unitsForLocale(Localizations.localeOf(context)));
    final k = context.t;
    return Scaffold(
      appBar: AppBar(
        title: Text(entryTitle(entry), maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            key: const ValueKey('track-edit'),
            tooltip: 'Edit track',
            icon: const Icon(Icons.edit_outlined),
            onPressed: () async {
              final result = await Navigator.of(context).push(MaterialPageRoute<String>(
                builder: (_) => PlaceForm(deps: deps, book: book, entry: entry),
              ));
              if (result == 'deleted' && context.mounted) Navigator.of(context).pop();
            },
          ),
        ],
      ),
      body: LayoutBuilder(builder: (context, c) => ListView(
        padding: ContentWidth.padFor(c.maxWidth, min: 16).copyWith(top: 8, bottom: 24),
        children: [
          if (track.hasLine)
            Align(
              alignment: Alignment.centerLeft,
              child: Tooltip(
                message: track.timedCount == track.count
                    ? 'Includes the route and point times'
                    : 'Includes the route and any recorded times',
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.ios_share),
                  label: const Text('Export GPX'),
                  onPressed: () async {
                    final messenger = ScaffoldMessenger.of(context);
                    try {
                      await exportTrackFile(context, deps.notebook.backend, entry.id);
                    } catch (_) {
                      messenger.showSnackBar(const SnackBar(content: Text('The GPX file could not be exported.')));
                    }
                  },
                ),
              ),
            ),
          if (read != null)
            FutureBuilder<TrackGeometry>(
              future: read(entry.id),
              builder: (context, snap) {
                if (snap.hasError) return const Text('Track preview could not be loaded.');
                final geometry = snap.data;
                if (geometry == null) return const SizedBox(height: 176, child: Center(child: CircularProgressIndicator()));
                final gaps = geometry.segments.skip(1).where((s) => s.reason == 'gap').length;
                final pauses = geometry.segments.length - 1 - gaps;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TrackPreview(geometry: geometry),
                    if (!track.hasLine) const Text('No path recorded'),
                    if (gaps > 0 || pauses > 0)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text([
                          if (gaps > 0) gaps == 1 ? '1 GPS gap' : '$gaps GPS gaps',
                          if (pauses > 0) pauses == 1 ? '1 segment break' : '$pauses segment breaks',
                        ].join(' · '), style: TextStyle(color: k.secondary)),
                      ),
                  ],
                );
              },
            ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 20, runSpacing: 10,
            children: [
              _stat('Distance', trackDistance(fmt, track)),
              _stat('Active time', track.timing == 'unknown' ? '—' :
                track.timeEstimated ? '≈ ${trackTime(track.active)}' : trackTime(track.active)),
              _stat('Elapsed time', track.timing == 'unknown' ? '—' : trackTime(track.elapsed)),
              _stat('Average pace', trackPace(fmt, track)),
              _stat('Climb', track.ascent == null ? '—' : fmt.height(track.ascent!)),
              _stat('Descent', track.descent == null ? '—' : fmt.height(track.descent!)),
            ],
          ),
          if (track.heightPartial) const Text('Elevation coverage is partial.'),
          if (track.timedCount != track.count)
            const Text('Some points have no time. Strava activity uploads require a time on every point.'),
          if (!entry.onMap || !book.map) const Text('Hidden on Maps'),
          if ((entry.body ?? '').trim().isNotEmpty) ...[
            const SizedBox(height: 16),
            MarkdownBody(key: const ValueKey('place-notes'), data: entry.body!, styleSheet: answerStyle(k)),
          ],
        ],
      )),
    );
  }

  Widget _stat(String name, String value) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [Text(name), Text(value, style: const TextStyle(fontWeight: FontWeight.w600))],
  );
}

/// Add place and Edit place, one full screen: the map with a search (an address, a place or coordinates; tap the map to move
/// the pin), the name, the marker colour, Show on the map, one "Weather and alerts" row (saved places), notes (Markdown),
/// photos, Save, and Delete place when editing.
class PlaceForm extends StatefulWidget {
  const PlaceForm({super.key, required this.deps, required this.book, this.entry, this.at});

  final NotebookDeps deps;
  final Notebook book;

  /// The place to edit; null adds one.
  final NbEntry? entry;

  /// Where a new place starts (a spot held on the map); null starts at Here.
  final NbPlace? at;


  @override
  State<PlaceForm> createState() => _PlaceFormState();
}

class _PlaceFormState extends State<PlaceForm> {
  NotebookState get nb => widget.deps.notebook;
  PlaceNotebookDeps? get pd => widget.deps.placesDeps;
  late final TextEditingController _name = TextEditingController(text: widget.entry?.title ?? widget.at?.label ?? '');
  late final MarkdownController _notes = MarkdownController(text: widget.entry?.body ?? '');
  final TextEditingController _search = TextEditingController();
  late NbPlace? _pin = widget.entry?.place ?? widget.at;
  /// The colour the person gave this place, or null: a place with none follows its notebook's colour (or the default).
  late MarkerColor? _picked = widget.entry?.color != null ? markerColor(widget.entry!.color) : null;
  MarkerColor get _color => _picked ?? markerColor(widget.book.def.color);
  late bool _onMap = widget.entry?.onMap ?? true;
  late String? _icon = widget.entry?.icon;
  MapIconSetup? get _icons => widget.deps.icons;
  late bool _weather = _id == null ? true : pd?.watched(_id!) ?? false;
  late PlaceAlertRule _rule = _id == null ? PlaceAlertRule.same : pd?.alerts.ruleFor(_id!) ?? PlaceAlertRule.same;
  late List<NbPhoto> _photos = [...?widget.entry?.photos];
  final List<NbPhoto> _added = [];
  List<NbPlace> _found = const [];
  bool _searching = false;
  bool _saving = false;
  String? _error;

  /// The person has touched the form's map: a position that arrives later leaves it where they put it.
  bool _touched = false;

  /// A position fix is still being read (false once it answered that there is none).
  bool _fixComing = true;

  String? get _id => widget.entry == null ? null : watchId(widget.entry!);
  bool get _isNew => widget.entry == null;
  bool get _isTrack => widget.entry?.track != null;
  bool get _weatherApplies => widget.book.savedPlaces && pd != null;

  @override
  void initState() {
    super.initState();
    if (_pin == null && !_isTrack) {
      widget.deps.places.herePlace().then((p) {
        if (!mounted) return;
        if (p == null) {
          setState(() => _fixComing = false);
        } else if (_pin == null && !_touched) {
          setState(() => _pin = NbPlace(lat: p.lat, lon: p.lon));
        }
      }).catchError((_) {
        if (mounted) setState(() => _fixComing = false);
      });
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _notes.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _find(String q) async {
    q = q.trim();
    if (q.isEmpty) return;
    final coords = parseLatLon(q);
    if (coords != null) {
      setState(() {
        _pin = coords;
        _found = const [];
      });
      return;
    }
    final s = widget.deps.places.search;
    if (s == null) return;
    setState(() => _searching = true);
    try {
      final r = await s(q);
      if (mounted) setState(() => _found = r);
    } catch (_) {
      if (mounted) setState(() => _found = const []);
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  void _pick(NbPlace p) {
    setState(() {
      _pin = NbPlace(lat: p.lat, lon: p.lon, label: p.label);
      _found = const [];
      if (_name.text.trim().isEmpty && p.label != null) _name.text = p.label!;
    });
  }

  /// The place's pin as it is now: its own icon, else its notebook's, else the template's; its colour (the notebook's, else the
  /// default, is already in [_color]); red in Tactical.
  PinLook _look(BuildContext context) => PinLook(icon: mapIconOrTemplate(_icon ?? widget.book.def.icon ?? defaultNotebookIcon(widget.book)), tint: pinTint(context, _color.color));

  ButtonStyle get _tight => TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6), iconSize: 18, textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(fontSize: 13));

  /// "Current location": the pin goes to where the phone is now, and a position fix that arrives later leaves it there.
  Future<void> _useCurrentLocation() async {
    NbPlace? p;
    try {
      p = await widget.deps.places.herePlace();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      if (p == null) {
        _error = "Your position isn't known yet";
      } else {
        _touched = true;
        _error = null;
        _pin = NbPlace(lat: p.lat, lon: p.lon);
      }
    });
  }

  /// "Choose on map": the full-screen picker; Cancel (null) keeps the pin the place has.
  Future<void> _chooseOnMap() async {
    final pm = pd?.pickerMap;
    if (pm == null) return;
    final look = _look(context);
    final got = await Navigator.of(context).push<NbPlace>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (ctx) => MapSpotPicker(
        map: pm,
        places: widget.deps.places,
        start: _pin,
        icon: look.glyph,
        tint: look.tint,
        pinStyle: _icons?.pinStyle() ?? PinStyle.icon,
      ),
    ));
    if (got != null && mounted) setState(() => _pin = got);
  }

  Future<void> _save() async {
    final pin = _pin;
    final name = _name.text.trim();
    if (pin == null && !_isTrack || name.isEmpty || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final e = widget.entry;
      final saved = await nb.saveEntry(
        id: e?.id,
        notebookId: widget.book.id,
        occurredAt: e?.occurredAt ?? isoLocal(widget.deps.now()),
        title: name,
        body: _notes.text.trim().isEmpty ? null : _notes.text.trim(),
        values: e?.values ?? const {},
        place: pin == null ? null : NbPlace(lat: pin.lat, lon: pin.lon, label: pin.label, key: e?.place?.key),
        photos: _photos,
        files: e?.files ?? const [],
        private: e?.private ?? false,
        props: {
          ...?e?.props,
          // A place has its own colour only when the person picked one that differs from its notebook's.
          if (_picked != null && _picked!.id != widget.book.def.color) 'color': _picked!.id,
          'on_map': _onMap,
          if (_icons != null && _icon != null) 'icon': _icon,
        }..removeWhere((k, _) => (k == 'icon' && _icons != null && _icon == null) || (k == 'color' && (_picked == null || _picked!.id == widget.book.def.color))),
      );
      _added.clear();
      final id = watchId(saved);
      if (_weatherApplies && id != null) {
        await pd!.placesChanged?.call();
        pd!.setWatched(id, _weather);
        await pd!.alerts.set(id, _rule);
      }
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Not saved. Your device may be out of space.';
        });
      }
    }
  }

  Future<void> _delete() async {
    final e = widget.entry;
    if (e == null || _saving) return;
    setState(() => _saving = true);
    final messenger = ScaffoldMessenger.of(context);
    final store = nb;
    final deleted = await _deletePlace(messenger, store, pd, e, onDeleted: () {
      if (mounted) Navigator.pop(context, 'deleted');
    });
    if (deleted) await discardUnsaved(store, photos: _added);
    if (!deleted && mounted) setState(() => _saving = false);
  }

  Future<void> _cancel() async {
    await discardUnsaved(nb, photos: _added);
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final pin = _pin;
    final canSave = (pin != null || _isTrack) && _name.text.trim().isNotEmpty && !_saving;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _cancel();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(key: const ValueKey('place-close'), tooltip: 'Close', icon: const Icon(Icons.close), onPressed: _cancel),
          title: Text(_isTrack ? 'Edit track' : _isNew ? 'Add place' : 'Edit place'),
        ),
        body: LayoutBuilder(builder: (context, cts) => ListView(
          padding: ContentWidth.padFor(cts.maxWidth, min: 16).copyWith(top: 8, bottom: 32),
          children: [
            if (!_isTrack) ...[
            TextField(
              key: const ValueKey('place-search'),
              controller: _search,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: 'Search an address, place or coordinates',
                prefixIcon: const Icon(Icons.search),
                suffix: _searching ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)) : null,
              ),
              onSubmitted: _find,
            ),
            for (final p in _found)
              ListTile(
                minTileHeight: 48,
                leading: Icon(Icons.place_outlined, color: k.secondary),
                title: Text(p.display, maxLines: 1, overflow: TextOverflow.ellipsis),
                onTap: () => _pick(p),
              ),
            if (pd?.map != null) ...[
              const SizedBox(height: 8),
              // 220 high, less on a short window (a phone held sideways), so the name and the switches show under it.
              ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: SizedBox(height: (MediaQuery.sizeOf(context).height * 0.35).clamp(120.0, 220.0), child: PlaceFixScope(coming: _fixComing, child: Listener(behavior: HitTestBehavior.translucent, onPointerDown: (_) => _touched = true, child: pd!.map!(context, pin, (p) => setState(() => _pin = p), _look(context))))),
              ),
              Align(
                alignment: Alignment.centerLeft,
                // Tighter side padding so both fit one line at 320; a Wrap is the fallback where they still do not.
                child: Wrap(
                  spacing: 4,
                  children: [
                    if (pd?.pickerMap != null) TextButton.icon(style: _tight, key: const ValueKey('place-choose-on-map'), onPressed: _chooseOnMap, icon: const Icon(Icons.fullscreen), label: const Text('Choose on map')),
                    TextButton.icon(style: _tight, key: const ValueKey('place-current-location'), onPressed: _useCurrentLocation, icon: const Icon(Icons.my_location), label: const Text('Current location')),
                  ],
                ),
              ),
            ],
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(
                pin == null
                    ? 'No position yet. Search for the place${pd?.map != null ? ' or tap the map' : ''}.'
                    : [pin.coords, if (pin.label != null) pin.label!, if (pd?.map != null) 'drag the map or tap it to move the pin'].join(' · '),
                key: const ValueKey('place-where'),
                style: TextStyle(fontSize: 13, color: k.secondary),
              ),
            ),
            ],
            TextField(
              key: const ValueKey('place-name'),
              controller: _name,
              textCapitalization: TextCapitalization.words,
              maxLength: 200,
              decoration: const InputDecoration(labelText: 'Name', counterText: ''),
              onChanged: (_) => setState(() {}),
            ),
            if (!_isTrack && _icons != null) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  PlaceIconButton(
                    overrideId: _icon,
                    notebookIconId: widget.book.def.icon ?? defaultNotebookIcon(widget.book),
                    notebookName: widget.book.name,
                    tint: iconTint(context, _color.color),
                    recent: _icons!.recent(),
                    pinStyle: _icons!.pinStyle(),
                    onChanged: (id) {
                      if (id != null) _icons!.used?.call(id);
                      setState(() => _icon = id);
                    },
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Map icon', style: TextStyle(fontSize: 14, color: k.secondary)),
                        Text(
                          _icon == null ? '${mapIconOrTemplate(widget.book.def.icon ?? defaultNotebookIcon(widget.book)).label} (notebook icon)' : '${mapIconOrTemplate(_icon).label} (this place)',
                          style: TextStyle(fontSize: 16, color: k.text),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            Text('Marker color', style: TextStyle(fontSize: 14, color: k.secondary)),
            Wrap(
              children: [
                for (final c in kMarkerColors)
                  Semantics(
                    button: true,
                    selected: c.id == _color.id,
                    label: c.spoken,
                    onTap: () => setState(() => _picked = c),
                    excludeSemantics: true,
                    child: InkResponse(
                      key: ValueKey('swatch-${c.id}'),
                      radius: 22,
                      onTap: () => setState(() => _picked = c),
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: Center(
                          child: Container(
                            width: 26,
                            height: 26,
                            decoration: BoxDecoration(
                              color: c.color,
                              shape: BoxShape.circle,
                              border: Border.all(color: c.id == _color.id ? k.text : Colors.transparent, width: 2.5),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            SwitchListTile(
              key: const ValueKey('place-on-map'),
              contentPadding: EdgeInsets.zero,
              secondary: _isTrack ? const Icon(Icons.timeline) : PlaceMarker(
                color: _color,
                hidden: !_onMap,
                icon: _icons == null ? null : mapIconOrTemplate(_icon ?? widget.book.def.icon ?? defaultNotebookIcon(widget.book)).icon,
                pinStyle: _icons?.pinStyle(),
              ),
              title: const Text('Show on the map'),
              value: _onMap,
              onChanged: (v) => setState(() => _onMap = v),
            ),
            if (_weatherApplies)
              WeatherRow(
                deps: pd!,
                name: _name.text.trim().isEmpty ? 'this place' : _name.text.trim(),
                on: _weather,
                rule: _rule,
                onChanged: (v) => setState(() => _weather = v),
                onRule: (r) => setState(() => _rule = r),
              ),
            const SizedBox(height: 12),
            Row(
              children: [
                Text('Notes', style: TextStyle(fontSize: 14, color: k.secondary)),
                const MarkdownHelpButton(),
              ],
            ),
            TextField(
              key: const ValueKey('place-notes-field'),
              controller: _notes,
              minLines: 3,
              maxLines: null,
              textCapitalization: TextCapitalization.sentences,
              decoration: InputDecoration(hintText: _isTrack ? 'Notes about this track' : 'Gate codes, what is there, how to find it'),
            ),
            if (!_isTrack) ...[
            const SizedBox(height: 12),
            Text('Photos', style: TextStyle(fontSize: 14, color: k.secondary)),
            const SizedBox(height: 6),
            PhotoStrip(
              notebook: nb,
              ids: [for (final p in _photos) p.id],
              onAdded: _added.add,
              onChanged: (ids) {
                final known = {for (final p in [..._photos, ..._added]) p.id: p};
                final gone = [for (final p in _added) if (!ids.contains(p.id)) p];
                discardUnsaved(nb, photos: gone);
                _added.removeWhere(gone.contains);
                setState(() => _photos = [for (final id in ids) ?known[id]]);
              },
            ),
            ],
            if (_error != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(_error!, style: TextStyle(color: k.emergency))),
            const SizedBox(height: 20),
            FilledButton(key: const ValueKey('place-save'), onPressed: canSave ? _save : null, child: const Text('Save')),
            if (!_isNew) ...[
              const SizedBox(height: 8),
              TextButton(
                key: const ValueKey('place-delete'),
                onPressed: _delete,
                child: Text(_isTrack ? 'Delete track' : 'Delete place', style: TextStyle(color: k.emergency)),
              ),
            ],
          ],
        )),
      ),
    );
  }
}

/// "43.615, -116.202" (or with a space instead of the comma) as a place; null for anything else. A machine format, not words.
NbPlace? parseLatLon(String s) {
  final m = RegExp(r'^\s*(-?\d{1,2}(?:\.\d+)?)\s*[, ]\s*(-?\d{1,3}(?:\.\d+)?)\s*$').firstMatch(s);
  if (m == null) return null;
  final lat = double.parse(m.group(1)!), lon = double.parse(m.group(2)!);
  if (lat.abs() > 90 || lon.abs() > 180) return null;
  return NbPlace(lat: lat, lon: lon);
}

/// What the snackbar says after a file was added: a points-only file says how many places went into the notebook; a file with lines
/// and areas, when they became a map layer ([layer] is its name), says so; when the notebook keeps the lines itself ([layer] null) it
/// says they went into the notebook. "1 place" / "N places", "1 line or area" / "N lines or areas".
String placesImportMessage({required int places, required int shapes, String? notebook, String? layer}) {
  final p = places == 1 ? '1 place' : '$places places';
  final nb = notebook ?? 'the notebook';
  if (shapes == 0) return '$p added to $nb';
  final s = shapes == 1 ? '1 line or area' : '$shapes lines or areas';
  if (layer == null) return places == 0 ? 'Added $s to $nb.' : 'Added $p and $s to $nb.';
  if (places == 0) return 'Added $s as the map layer "$layer".';
  return 'Added $p to $nb and $s as the map layer "$layer".';
}

/// "Add places from a file": a KML, KMZ, GPX or GeoJSON file read into the notebook [notebookId] (or a new Places notebook);
/// says how many places came in.
Future<void> importPlacesInto(BuildContext context, NotebookState nb, {
  String? notebookId, required DateTime Function() now, void Function(String notebookId)? onOpen,
  ValueChanged<NbEntry>? onOpenTrack,
  Future<Map<String, dynamic>?> Function(Future<Map<String, dynamic>> Function(String path, String name) use)? pick,
  Future<Future<void> Function()?> Function(Map<String, dynamic> result)? undoFor,
  String? failText,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  try {
    final r = await (pick ?? withPickedFile<Map<String, dynamic>>)((path, _) => nb.importPlaces(path, notebookId: notebookId, now: isoLocal(now())));
    if (r == null) return;
    final n = (r['places'] as num?)?.toInt() ?? 0;
    final shapes = ((r['lines'] as num?)?.toInt() ?? 0) + ((r['areas'] as num?)?.toInt() ?? 0);
    final updated = (r['updated'] as num?)?.toInt() ?? 0;
    final tracks = (r['tracks'] as num?)?.toInt() ?? 0;
    final empty = (r['empty_tracks'] as num?)?.toInt() ?? 0;
    final trackIds = (r['track_ids'] as List?)?.whereType<String>().toList() ?? const [];
    // No notebook when the file had only lines and areas: they became a layer under Maps > Layers > My layers.
    final notebookName = (r['notebook'] as Map?)?['def']?['name'] as String?;
    final nbId = ((r['notebook'] as Map?)?['id'] ?? notebookId) as String?;
    final tracksId = r['tracks_notebook_id'] as String?;
    final trackOnly = tracks > 0 && n + updated + shapes == 0;
    final tracksName = tracksId == null ? 'Tracks' : nb.notebook(tracksId)?.name ?? 'Tracks';
    final message = [
      if (n + shapes > 0 || tracks + empty + updated == 0)
        placesImportMessage(places: n, shapes: shapes, notebook: notebookName, layer: r['layer'] as String?),
      if (updated > 0) updated == 1 ? 'Updated 1 place.' : 'Updated $updated places.',
      if (tracks > 0) tracks == 1 ? 'Added 1 track to $tracksName.' : 'Added $tracks tracks to $tracksName.',
      if (empty > 0) empty == 1 ? 'Skipped 1 track with no points.' : 'Skipped $empty tracks with no points.',
    ].join(' ');
    void Function()? open;
    if (trackOnly && onOpenTrack != null && trackIds.isNotEmpty) {
      open = () async {
        final entry = await nb.entry(trackIds.first);
        if (entry != null) onOpenTrack(entry);
      };
    } else {
      final target = trackOnly ? tracksId : n + updated + shapes > 0 ? nbId : null;
      if (target != null && onOpen != null) open = () => onOpen(target);
    }
    // A file opened in Cache from another app: Show and Undo (what exactly came in is the caller's to know).
    final undo = undoFor == null ? null : await undoFor(r);
    // The screen that began the import may be gone by now; the line goes to a messenger that is live (null: none, nothing to show on).
    final live = liveMessenger(messenger);
    if (live == null) return;
    if (undo != null) {
      live.showSnackBar(importedBar(context.mounted ? context : live.context, live, message: message, onShow: open, onUndo: undo));
      return;
    }
    live.showSnackBar(SnackBar(
      content: Text(message),
      action: open == null ? null : SnackBarAction(label: 'Open', onPressed: open),
    ));
  } catch (e, s) {
    logError('Add from a file failed', error: e, stack: s);
    liveMessenger(messenger)?.showSnackBar(SnackBar(content: Text(failText ?? 'Could not read the file: ${e is CacheSearchException ? e.message : e}')));
  }
}
