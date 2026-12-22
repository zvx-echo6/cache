import 'dart:async';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';

import '../../groups/groups_map_state.dart';
import '../../groups/groups_map_ui.dart';
import '../../location/location_service.dart';
import '../../notebook/notebook_map.dart';
import '../../notebook/media.dart';
import '../../notebook/notebook_state.dart';
import '../../notebook/notebook_model.dart';
import '../../notebook/notebook_text.dart' show isoLocal;
import '../../screens/notebooks/places_screen.dart' show importPlacesInto;
import '../../regions/regions_state.dart';
import '../../regions/ui/regions_list_sheet.dart';
import '../../regions/ui/regions_screen.dart';
import '../../theme.dart';
import '../layers/layer_def.dart';
import '../maps_state.dart';
import '../user_layers.dart';
import 'catalogue_screen.dart';
import '../../layout/adaptive.dart' show isShort, showFittedSheet;

/// The layer button's sheet: every layer on or off, opacity for overlays, and "Get more layers".
Future<void> showLayerSheet(BuildContext context, MapsState maps, LocationService location,
    {ValueChanged<NbEntry>? onOpenTrack, RegionsState? regions, NotebookState? notebooks, UserLayersState? userLayers, GroupsMapState? groupsMap, void Function(String notebookId)? onOpenNotebook, void Function(String listId)? onOpenList, String? focusLayer}) {
  unawaited(maps.loadInventory());
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    // 560 wide at most, as every sheet; most of the window's height (all of a short window's, a phone held sideways).
    constraints: BoxConstraints(maxWidth: 560, maxHeight: isShort(context) ? double.infinity : MediaQuery.sizeOf(context).height * 0.8),
    builder: (ctx) => LayerSheet(onOpenTrack: onOpenTrack, maps: maps, location: location, regions: regions, notebooks: notebooks, userLayers: userLayers, groupsMap: groupsMap, onOpenNotebook: onOpenNotebook, onOpenList: onOpenList, focusLayer: focusLayer),
  );
}

class LayerSheet extends StatelessWidget {
  const LayerSheet({super.key, required this.maps, required this.location, this.regions, this.notebooks, this.userLayers, this.groupsMap, this.onOpenNotebook, this.onOpenList, this.pickRepeaters, this.focusLayer, this.onOpenTrack});

  final MapsState maps;
  final LocationService location;

  /// Regions and downloads; the sheet offers "Download a region" when it is there.
  final RegionsState? regions;

  /// The notebooks with places, listed under "My layers" by their own names, each with its map switch.
  final NotebookState? notebooks;

  /// The repeater lists, also under "My layers", and "Add from a file".
  final UserLayersState? userLayers;

  /// The groups' members: a GROUPS section with a show switch for each group; null where there are none (tests).
  final GroupsMapState? groupsMap;

  /// A notebook under "My layers" (a tap on its name; the switch still shows or hides it), and Show on "Added N repeaters" after
  /// Add from a file: that notebook. Null: the rows only switch.
  final void Function(String notebookId)? onOpenNotebook;
  final ValueChanged<NbEntry>? onOpenTrack;

  /// A repeater list under "My layers" (a tap on its name): the list. Null: the rows only switch.
  final void Function(String listId)? onOpenList;

  /// The layer whose row is brought into view when the sheet opens (a layer tapped in "Get more layers"); null: none.
  final String? focusLayer;

  /// The file picker of Add from a file's repeater list (tests give their own); null: the phone's.
  @visibleForTesting
  final Future<RepeaterUpdate?> Function(Future<RepeaterUpdate> Function(List<String> paths) use)? pickRepeaters;

  /// Closes this sheet when it is still open, then opens what was asked for (a notebook or a list over the map).
  static void _go<T>(BuildContext context, void Function(T id) open, T id) {
    if (context.mounted) {
      final route = ModalRoute.of(context);
      if (route is ModalBottomSheetRoute && route.isActive) Navigator.of(context).removeRoute(route);
    }
    open(id);
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return ListenableBuilder(
      listenable: Listenable.merge([maps, location, ?notebooks, ?userLayers, ?groupsMap]),
      builder: (context, _) {
        final base = [for (final l in maps.catalogueLayers) if (l.isBase) l];
        final overlays = [for (final l in maps.catalogueLayers) if (!l.isBase) l];
        return SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            shrinkWrap: true,
            children: [
              Text('Layers', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 8),
              for (final l in base) _row(context, l),
              if (overlays.isNotEmpty) const Divider(height: 24),
              for (final l in overlays) _row(context, l),
              if (notebooks != null || userLayers != null) ...[
                const Divider(height: 24),
                Text('MY LAYERS', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, letterSpacing: 0.6, color: k.secondary)),
                if (notebooks case final nb?)
                  for (final n in myLayers(nb.notebooks))
                    if (onOpenNotebook case final open?)
                      ListTile(
                        key: ValueKey('my-layer-${n.id}'),
                        contentPadding: EdgeInsets.zero,
                        title: Text(n.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 17)),
                        trailing: Switch(key: ValueKey('my-layer-switch-${n.id}'), value: n.map, onChanged: (v) => nb.setOnMap(n, v)),
                        onTap: () => _go(context, open, n.id),
                      )
                    else
                      SwitchListTile(
                        key: ValueKey('my-layer-${n.id}'),
                        contentPadding: EdgeInsets.zero,
                        title: Text(n.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 17)),
                        value: n.map,
                        onChanged: (v) => nb.setOnMap(n, v),
                      ),
                if (userLayers case final u?)
                  for (final l in u.repeaterLists)
                    if (onOpenList case final open?)
                      ListTile(
                        key: ValueKey('my-layer-${l.id}'),
                        contentPadding: EdgeInsets.zero,
                        leading: IconButton(
                          key: ValueKey('remove-${l.id}'),
                          tooltip: 'Delete ${l.name}',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () => _deleteList(context, u, l),
                        ),
                        title: Text(l.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 17)),
                        subtitle: Text(l.count == 1 ? '1 repeater' : '${l.count} repeaters', style: TextStyle(fontSize: 14, color: k.secondary)),
                        trailing: Switch(key: ValueKey('my-layer-switch-${l.id}'), value: l.visible, onChanged: (v) => u.setVisible(l, v)),
                        onTap: () => _go(context, open, l.id),
                      )
                    else
                      SwitchListTile(
                        key: ValueKey('my-layer-${l.id}'),
                        contentPadding: EdgeInsets.zero,
                        title: Text(l.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 17)),
                        subtitle: Text(l.count == 1 ? '1 repeater' : '${l.count} repeaters', style: TextStyle(fontSize: 14, color: k.secondary)),
                        secondary: IconButton(
                          key: ValueKey('remove-${l.id}'),
                          tooltip: 'Delete ${l.name}',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () => _deleteList(context, u, l),
                        ),
                        value: l.visible,
                        onChanged: (v) => u.setVisible(l, v),
                      ),
                if (userLayers case final u?)
                  for (final l in u.shapeLayers)
                    SwitchListTile(
                      key: ValueKey('my-layer-${l.id}'),
                      contentPadding: EdgeInsets.zero,
                      title: Text(l.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 17)),
                      subtitle: Text(l.shapes == 1 ? '1 line or area' : '${l.shapes} lines and areas', style: TextStyle(fontSize: 14, color: k.secondary)),
                      secondary: IconButton(
                        key: ValueKey('remove-${l.id}'),
                        tooltip: 'Delete ${l.name}',
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () => _deleteList(context, u, l),
                      ),
                      value: l.visible,
                      onChanged: (v) => u.setVisible(l, v),
                    ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    key: const ValueKey('my-layers-add'),
                    // Show on "Added N repeaters" opens what the file went into: the new Repeaters notebook (or, with no notebooks,
                    // the new list).
                    onPressed: () => addMapFile(
                      context,
                      notebooks: notebooks,
                      userLayers: userLayers,
                      onShowList: switch ((notebooks, onOpenNotebook, onOpenList)) {
                        (_?, final open?, _) => (id) => _go(context, open, id),
                        (null, _, final open?) => (id) => _go(context, open, id),
                        _ => null,
                      },
                      onOpenTrack: onOpenTrack == null ? null : (entry) => _go(context, onOpenTrack!, entry),
                      pickRepeaters: pickRepeaters,
                    ),
                    icon: const Icon(Icons.add),
                    label: const Text('Add from a file'),
                  ),
                ),
              ],
              if (groupsMap != null) GroupsLayerSection(state: groupsMap!),
              const Divider(height: 24),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Show my position', style: TextStyle(fontSize: 17)),
                value: location.enabled,
                onChanged: (v) => location.setEnabled(v),
              ),
              const SizedBox(height: 8),
              if (regions != null) ...[
                FilledButton.icon(
                  key: const ValueKey('download-region'),
                  onPressed: () {
                    // The regions at the middle of the map, in the Regions sheet; with no map view yet, the list to search.
                    final v = maps.viewBounds;
                    if (v == null) {
                      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => RegionsScreen(regions: regions!)));
                    } else {
                      Navigator.pop(context);
                      showRegionsSheet(context, regions!, lat: (v.south + v.north) / 2, lon: (v.west + v.east) / 2);
                    }
                  },
                  icon: const Icon(Icons.download),
                  label: const Text('Download a region'),
                ),
                const SizedBox(height: 8),
              ],
              OutlinedButton.icon(
                onPressed: () {
                  Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => CatalogueScreen(maps: maps)));
                },
                icon: const Icon(Icons.add),
                label: const Text('Get more layers'),
              ),
              if (maps.engine.problem != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(maps.engine.problem!, style: TextStyle(fontSize: 15, color: k.emergency)),
                ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _deleteList(BuildContext context, UserLayersState u, UserLayer l) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete ${l.name}?'),
        content: Text(l.isRepeaters ? 'Its repeaters are taken off the map and Cache no longer knows them. You can add the file again later.' : 'Its lines and areas are taken off the map and Cache no longer knows them. You can add the file again later.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(key: const ValueKey('confirm-delete-list'), onPressed: () => Navigator.pop(ctx, true), child: Text('Delete', style: TextStyle(color: ctx.t.emergency))),
        ],
      ),
    );
    if (yes == true) await u.delete(l);
  }

  Widget _row(BuildContext context, LayerDef l) {
    final k = context.t;
    final on = maps.isOn(l.id);
    final status = _downloadStatus(l);
    final row = Column(
      key: ValueKey('layer-row-${l.id}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SwitchListTile(
          key: ValueKey('layer-switch-${l.id}'),
          contentPadding: EdgeInsets.zero,
          title: Text(l.title, style: const TextStyle(fontSize: 17)),
          subtitle: Text(status, style: TextStyle(fontSize: 14, color: k.secondary)),
          value: on,
          onChanged: (v) => maps.setOn(l.id, v),
        ),
        if (on && !l.isBase)
          Padding(
            padding: const EdgeInsets.only(left: 4, right: 4, bottom: 4),
            child: Row(
              children: [
                Text('Opacity', style: TextStyle(fontSize: 14, color: k.secondary)),
                Expanded(
                  child: Slider(
                    value: maps.opacityOf(l.id),
                    min: 0.1,
                    max: 1,
                    label: '${(maps.opacityOf(l.id) * 100).round()}%',
                    semanticFormatterCallback: (v) => '${(v * 100).round()} percent',
                    onChanged: (v) => maps.setOpacity(l.id, v),
                  ),
                ),
                SizedBox(
                  width: 44,
                  child: Text('${(maps.opacityOf(l.id) * 100).round()}%',
                      textAlign: TextAlign.end, style: TextStyle(fontSize: 14, color: k.secondary)),
                ),
              ],
            ),
          ),
      ],
    );
    return l.id == focusLayer ? _BringIntoView(child: row) : row;
  }

  String _downloadStatus(LayerDef layer) {
    if (layer.onlineOnly) return 'Needs a connection';
    final complete = maps.areasOfCard(layer).where((a) => a.phase == AreaPhase.done);
    if (layer.kind != LayerKind.hillshade && layer.kind != LayerKind.contours) {
      return complete.isNotEmpty ? 'Downloaded for offline' : 'Streams when online';
    }
    final terrain = maps.engine.layer(maps.engine.downloadLayerOf(layer.id)) ?? layer;
    final usable = complete.where((a) => a.doneTiles > 0 && a.bytes > 0);
    if (usable.any((a) => a.tileRing && a.minZoom <= terrain.minZoom && a.maxZoom >= terrain.maxZoom)) {
      return 'Downloaded for offline';
    }
    return usable.isNotEmpty ? 'Some terrain downloaded' : 'Streams when online';
  }
}

/// Brings its child into view in the list around it once, when it is first laid out (the layer tapped in "Get more layers").
class _BringIntoView extends StatefulWidget {
  const _BringIntoView({required this.child});

  final Widget child;

  @override
  State<_BringIntoView> createState() => _BringIntoViewState();
}

class _BringIntoViewState extends State<_BringIntoView> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Scrollable.ensureVisible(context, duration: const Duration(milliseconds: 300), alignment: 0.3);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// "Add from a file", the same sheet from Notebooks (its + menu) and Maps > Layers > My layers: places (a KML, KMZ, GPX or GeoJSON
/// file, into your Places notebook) or a repeater list (a RepeaterBook KML and/or a CHIRP CSV of the same export), then the phone's
/// file picker. Reading a file shows "Reading file…" with a bar until it is done; the end says how many came in, with Show when
/// [onShowList] is given (the list notebook).
Future<void> addMapFile(
  BuildContext context, {
  NotebookState? notebooks,
  UserLayersState? userLayers,
  void Function(String listId)? onShowList,
  ValueChanged<NbEntry>? onOpenTrack,
  @visibleForTesting Future<RepeaterUpdate?> Function(Future<RepeaterUpdate> Function(List<String> paths) use)? pickRepeaters,
}) async {
  final kind = await showFittedSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text('Add from a file', key: const ValueKey('add-file-title'), style: Theme.of(ctx).textTheme.titleLarge),
          ),
          if (notebooks != null)
            ListTile(
              key: const ValueKey('add-file-places'),
              minTileHeight: 56,
              leading: const Icon(Icons.place_outlined),
              title: const Text('Places'),
              subtitle: const Text('KML, KMZ, GPX or GeoJSON. GPX tracks go to Tracks and waypoints go to Places.'),
              onTap: () => Navigator.pop(ctx, 'places'),
            ),
          if (notebooks != null || userLayers != null)
            ListTile(
              key: const ValueKey('add-file-repeaters'),
              minTileHeight: 56,
              leading: const Icon(Icons.cell_tower),
              title: const Text('Repeater list'),
              subtitle: const Text('A RepeaterBook KML, a CHIRP CSV, or both from the same export.'),
              onTap: () => Navigator.pop(ctx, 'repeaters'),
            ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
  if (kind == null || !context.mounted) return;
  if (kind == 'places') {
    final nb = notebooks!;
    final mine = nb.notebooks.where((n) => n.savedPlaces).firstOrNull;
    await importPlacesInto(context, nb, notebookId: mine?.id, now: DateTime.now, onOpen: onShowList, onOpenTrack: onOpenTrack);
    return;
  }
  if (notebooks != null) {
    await importRepeatersIntoNotebook(ScaffoldMessenger.of(context), notebooks, onShow: onShowList, pick: pickRepeaters);
    return;
  }
  await importRepeaterFile(ScaffoldMessenger.of(context), userLayers!, onShowList: onShowList);
}

/// The long action's line while a file is read: "Reading file…" over a thin bar, until the result replaces it.
SnackBar readingFileBar() => const SnackBar(
  key: ValueKey('reading-file'),
  duration: Duration(minutes: 5),
  content: Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text('Reading file…'),
      SizedBox(height: 8),
      LinearProgressIndicator(minHeight: 3),
    ],
  ),
);

/// Picks a repeater file and reads it into a new list ([name] keeps a list's name when it is updated). Returns the new list's id,
/// or null when nothing came in. Says what happened: "Added 214 repeaters to Notebooks." (with Show), or why not with Choose another
/// file.
Future<String?> importRepeaterFile(
  ScaffoldMessengerState m,
  UserLayersState u, {
  String? name,
  void Function(String listId)? onShowList,
  Future<Map<String, dynamic>?> Function(Future<Map<String, dynamic>> Function(List<String> paths) use)? pick,
}) async {
  void tellAgain(String text) {
    m.hideCurrentSnackBar();
    m.showSnackBar(SnackBar(
      content: Text(text),
      action: SnackBarAction(label: 'Choose another file', onPressed: () => importRepeaterFile(m, u, name: name, onShowList: onShowList, pick: pick)),
    ));
  }

  try {
    final r = await (pick ?? withPickedFiles<Map<String, dynamic>>)((paths) {
      m.hideCurrentSnackBar();
      m.showSnackBar(readingFileBar());
      return u.importRepeaters(paths, name: name);
    });
    if (r == null) return null;
    final n = (r['repeaters'] as num?)?.toInt() ?? 0;
    final id = r['id'] as String?;
    if (n == 0) {
      if (id != null) {
        final empty = u.repeaterLists.where((l) => l.id == id).firstOrNull;
        if (empty != null) await u.delete(empty);
      }
      tellAgain('No repeaters found in that file.');
      return null;
    }
    final noPos = (r['without_position'] as num?)?.toInt() ?? 0;
    m.hideCurrentSnackBar();
    m.showSnackBar(SnackBar(
      key: const ValueKey('repeaters-added'),
      content: Text('Added ${n == 1 ? '1 repeater' : '$n repeaters'} to Notebooks.${noPos > 0 ? ' $noPos have no position and are not on the map.' : ''}'),
      action: onShowList == null || id == null ? null : SnackBarAction(label: 'Show', onPressed: () => onShowList(id)),
    ));
    return id;
  } catch (e) {
    tellAgain('Could not read that file. It needs to be a RepeaterBook KML or a CHIRP CSV.');
    return null;
  }
}

/// "Update from a file" in a repeater list's menu: the same steps as Add from a file; the new list keeps the name and replaces the
/// old one. Returns the new list's id.
Future<String?> updateRepeaterList(BuildContext context, UserLayersState u, UserLayer list) async {
  final id = await importRepeaterFile(ScaffoldMessenger.of(context), u, name: list.name);
  if (id != null && id != list.id) await u.delete(list);
  return id;
}

String _repeatersWord(int n) => n == 1 ? '1 repeater' : '$n repeaters';

/// Picks a repeater file (a KML and/or a CSV) and reads it into a Repeaters notebook: a new one, or [notebookId] as an update. Says
/// what happened: "Added 214 repeaters to Notebooks." (with Show), or for an update what changed, what stayed as the person had it and,
/// when they had deleted some the file still lists, "Add them back". Returns the notebook's id, or null when nothing came in.
Future<String?> importRepeatersIntoNotebook(
  ScaffoldMessengerState m,
  NotebookState nb, {
  String? notebookId,
  void Function(String notebookId)? onShow,
  DateTime Function() now = DateTime.now,
  Future<RepeaterUpdate?> Function(Future<RepeaterUpdate> Function(List<String> paths) use)? pick,
}) async {
  void tellAgain(String text) {
    m.hideCurrentSnackBar();
    m.showSnackBar(SnackBar(
      key: const ValueKey('repeaters-failed'),
      content: Text(text),
      action: SnackBarAction(label: 'Choose another file', onPressed: () => importRepeatersIntoNotebook(m, nb, notebookId: notebookId, onShow: onShow, now: now, pick: pick)),
    ));
  }

  try {
    final r = await (pick ?? withPickedFiles<RepeaterUpdate>)((paths) {
      m.hideCurrentSnackBar();
      m.showSnackBar(readingFileBar());
      return nb.importRepeaters(paths, notebookId: notebookId, now: isoLocal(now()));
    });
    if (r == null) return null;
    m.hideCurrentSnackBar();
    if (notebookId == null) {
      m.showSnackBar(SnackBar(
        key: const ValueKey('repeaters-added'),
        content: Text('Added ${_repeatersWord(r.added)} to Notebooks.${r.withoutPosition > 0 ? ' ${r.withoutPosition} have no position and are not on the map.' : ''}'),
        action: onShow == null ? null : SnackBarAction(label: 'Show', onPressed: () => onShow(r.notebookId)),
      ));
      return r.notebookId;
    }
    final parts = [
      if (r.added > 0) '${r.added} added',
      if (r.updated > 0) '${r.updated} changed',
      if (r.keptEdits > 0) 'your edits kept on ${r.keptEdits}',
      if (r.notInFile > 0) '${r.notInFile} not in the latest file',
    ];
    m.showSnackBar(SnackBar(
      key: const ValueKey('repeaters-updated'),
      duration: const Duration(seconds: 10),
      content: Text([
        parts.isEmpty ? 'Nothing changed: the file matches your list.' : 'Updated: ${parts.join(', ')}.',
        if (r.deleted.isNotEmpty) '${_repeatersWord(r.deleted.length)} you deleted ${r.deleted.length == 1 ? 'is still in the file and stays' : 'are still in the file and stay'} deleted.',
      ].join(' ')),
      action: r.deleted.isEmpty
          ? null
          : SnackBarAction(label: 'Add them back', onPressed: () => nb.addBackRepeaters(r.notebookId, now: isoLocal(now()))),
    ));
    return r.notebookId;
  } catch (e) {
    final empty = e is CacheSearchException && e.message.contains('no repeaters');
    tellAgain(empty ? 'No repeaters found in that file.' : 'Could not read that file. It needs to be a RepeaterBook KML or a CHIRP CSV.');
    return null;
  }
}
