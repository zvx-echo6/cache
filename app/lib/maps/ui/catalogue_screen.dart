import 'dart:async';

import 'package:flutter/material.dart';

import '../../downloads/download_row.dart';
import '../../regions/directions_elevation.dart';

import '../../settings/data_policy.dart';
import '../../theme.dart';
import '../layers/layer_def.dart';
import '../layers/layer_engine.dart';
import '../maps_state.dart';
import 'area_page.dart' show openAreaPage;
import 'format.dart';

/// "Get more layers": every layer in the catalogue with what it is, its licence, where it covers, and a
/// Download button. Downloads show progress, can be cancelled, updated and deleted, and the screen says how
/// much space layers use. An Advanced section (closed) edits layer definitions and source addresses.
class CatalogueScreen extends StatefulWidget {
  const CatalogueScreen({super.key, required this.maps});

  final MapsState maps;

  @override
  State<CatalogueScreen> createState() => _CatalogueScreenState();
}

class _CatalogueScreenState extends State<CatalogueScreen> {
  MapsState get maps => widget.maps;

  @override
  void initState() {
    super.initState();
    unawaited(maps.loadInventory());
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final engine = maps.engine;
    return Scaffold(
      appBar: AppBar(title: const Text('Layers')),
      body: ListenableBuilder(
        listenable: maps,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            if (engine.inventoryReady) Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                'Layers use ${formatBytes(engine.storageTotal)} on this device.',
                style: TextStyle(fontSize: 15, color: k.secondary),
              ),
            ),
            for (final l in maps.catalogueLayers) _LayerCard(key: ValueKey(l.id), maps: maps, def: l),
            const SizedBox(height: 8),
            _Advanced(key: const ValueKey('advanced'), maps: maps),
          ],
        ),
      ),
    );
  }
}

class _LayerCard extends StatelessWidget {
  const _LayerCard({super.key, required this.maps, required this.def});

  final MapsState maps;
  final LayerDef def;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final areas = maps.areasOfCard(def).where((a) => !DirectionsElevation.owns(a));
    final stored = maps.storageOfCard(def);
    // A tap on the card: the Maps tab, with the layer sheet open at this layer's switch.
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Material(
        color: k.surface,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('layer-card-${def.id}'),
          onTap: () => maps.showLayerOnMap(def.id),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(def.title, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: k.text)),
                const SizedBox(height: 4),
                Text(def.description, style: TextStyle(fontSize: 15, color: k.text, height: 1.35)),
                const SizedBox(height: 8),
                _fact(context, Icons.public, def.coverage),
                _fact(context, Icons.gavel, def.licence),
                if (def.onlineOnly) _fact(context, Icons.cloud_outlined, 'Online only'),
                if (stored > 0) _fact(context, Icons.sd_storage_outlined, '${formatBytes(stored)} on this device'),
                // A layer is kept offline by downloading a region (every region has its map); areas from before are still listed here.
                for (final a in areas) _AreaRow(maps: maps, area: a),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _fact(BuildContext context, IconData icon, String text) {
    final k = context.t;
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(padding: const EdgeInsets.only(top: 2), child: Icon(icon, size: 16, color: k.secondary)),
          const SizedBox(width: 6),
          Expanded(child: Text(text, style: TextStyle(fontSize: 14, color: k.secondary))),
        ],
      ),
    );
  }
}

class _AreaRow extends StatelessWidget {
  const _AreaRow({required this.maps, required this.area});

  final MapsState maps;
  final DownloadedArea area;

  LayerEngine get engine => maps.engine;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final running = area.phase == AreaPhase.running;
    final updating = running && area.fetchedAt != null;
    final String status;
    Color color = k.secondary;
    switch (area.phase) {
      case AreaPhase.running:
        status = '${updating ? 'Updating' : 'Downloading'} ${(area.fraction * 100).toStringAsFixed(0)}%';
      case AreaPhase.done:
        status = '${formatBytes(area.bytes)} · ${area.fetchedAt == null ? '' : formatDate(area.fetchedAt!)}';
      case AreaPhase.failed:
        status = area.error ?? 'Could not be downloaded';
        color = k.emergency;
    }
    if (area.phase != AreaPhase.done) {
      // On its way, paused or stopped: the download pattern, with Pause, Resume and Remove.
      final s = areaDl(area);
      final a = areaDlActions(context, engine, area);
      // A tap opens the area's page, as a downloaded area's row does.
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: InkWell(
          key: ValueKey('area-row-${area.id}'),
          borderRadius: BorderRadius.circular(12),
          onTap: () => openAreaPage(context, maps, area.id),
          child: Container(
            padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
            decoration: BoxDecoration(border: Border.all(color: k.secondary.withValues(alpha: 0.4)), borderRadius: BorderRadius.circular(12)),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(area.label, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: k.text)),
                      DlStatus(state: s, actions: a, keyBase: 'area-${area.id}'),
                    ],
                  ),
                ),
                dlControl(context, s, a, keyBase: 'area-${area.id}'),
              ],
            ),
          ),
        ),
      );
    }
    // A tap on a downloaded area opens its page (its map, size, date, what is in it, and Show on map); Update and Delete stay the
    // row's buttons.
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: InkWell(
        key: ValueKey('area-row-${area.id}'),
        borderRadius: BorderRadius.circular(12),
        onTap: () => openAreaPage(context, maps, area.id),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
          decoration: BoxDecoration(border: Border.all(color: k.secondary.withValues(alpha: 0.4)), borderRadius: BorderRadius.circular(12)),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(area.label, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: k.text)),
                    Text(status, style: TextStyle(fontSize: 14, color: color)),
                    if (area.error != null && area.phase == AreaPhase.done)
                      Text(area.error!, style: TextStyle(fontSize: 14, color: k.warning)),
                    if (running) ...[
                      const SizedBox(height: 6),
                      LinearProgressIndicator(value: area.fraction),
                    ],
                  ],
                ),
              ),
              if (running)
                TextButton(onPressed: () => engine.cancel(area.id), child: const Text('Cancel'))
              else ...[
                IconButton(
                  tooltip: 'Update',
                  icon: Icon(Icons.refresh, color: k.secondary),
                  onPressed: () => updateArea(context, engine, area),
                ),
                IconButton(
                  tooltip: 'Delete',
                  icon: Icon(Icons.delete_outline, color: k.secondary),
                  onPressed: () => askDeleteArea(context, engine, area, synced: maps.deleteReachesOtherDevices?.call() ?? false),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Closed by default: the few levers stay out of the way. Layer definitions are data; editing one changes
/// where the layer comes from (its source address) and how it is described.
class _Advanced extends StatelessWidget {
  const _Advanced({super.key, required this.maps});

  final MapsState maps;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Container(
      decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(16)),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          shape: const Border(),
          collapsedShape: const Border(),
          title: const Text('Advanced', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
          children: [LayerDefinitions(maps: maps)],
        ),
      ),
    );
  }
}

/// The layer definitions: a switch and an edit button for each, and a way to add one. The Advanced section of the layers screen and
/// Settings > Maps > Advanced both show it.
class LayerDefinitions extends StatelessWidget {
  const LayerDefinitions({super.key, required this.maps});

  final MapsState maps;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Each layer is a definition: what it is, its license, and the address of its original source. '
          'Switch one off to leave it out, edit one to point Cache at your own server, or add a new one.',
          style: TextStyle(fontSize: 14, color: k.secondary),
        ),
        const SizedBox(height: 8),
        for (final l in maps.engine.layers)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(l.title),
            subtitle: Text(
              '${l.id} · ${l.sourceUrl.isEmpty ? 'no source address' : l.sourceUrl}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            secondary: IconButton(
              tooltip: 'Edit the definition of ${l.title}',
              icon: const Icon(Icons.edit_outlined),
              onPressed: () => _edit(context, l),
            ),
            value: maps.isDefinitionEnabled(l),
            onChanged: (v) => maps.setDefinitionEnabled(l.id, v),
          ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: () => _edit(context, null),
          icon: const Icon(Icons.add),
          label: const Text('Add a layer definition'),
        ),
      ],
    );
  }

  void _edit(BuildContext context, LayerDef? def) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => DefinitionEditor(maps: maps, def: def)));
  }
}

/// Edits one layer definition as JSON. Saved only when it parses as a layer.
class DefinitionEditor extends StatefulWidget {
  const DefinitionEditor({super.key, required this.maps, this.def});

  final MapsState maps;
  final LayerDef? def;

  @override
  State<DefinitionEditor> createState() => _DefinitionEditorState();
}

const String _newDefinition = '''{
  "id": "my_layer",
  "title": "My layer",
  "description": "What this layer shows.",
  "licence": "",
  "attribution": "",
  "coverage": "Worldwide",
  "kind": "raster",
  "min_zoom": 0,
  "max_zoom": 14,
  "source": { "url": "https://example.com/tiles/{z}/{x}/{y}.png" }
}''';

class _DefinitionEditorState extends State<DefinitionEditor> {
  late final TextEditingController _text = TextEditingController(text: widget.def?.prettyJson() ?? _newDefinition);
  String? _error;

  Future<void> _save() async {
    try {
      await widget.maps.engine.saveDefinition(_text.text);
      if (mounted) Navigator.pop(context);
    } on FormatException catch (e) {
      setState(() => _error = e.message);
    } catch (e) {
      setState(() => _error = e.toString().replaceFirst('Bad state: ', ''));
    }
  }

  Future<void> _remove() async {
    await widget.maps.engine.removeDefinition(widget.def!.id);
    if (mounted) Navigator.pop(context);
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.def?.title ?? 'New layer'),
        actions: [
          if (widget.def != null && widget.maps.engine.canRemove(widget.def!.id))
            IconButton(tooltip: 'Remove my version of this definition', icon: const Icon(Icons.delete_outline), onPressed: _remove),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: TextField(
                  controller: _text,
                  expands: true,
                  maxLines: null,
                  minLines: null,
                  textAlignVertical: TextAlignVertical.top,
                  keyboardType: TextInputType.multiline,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 14),
                  decoration: InputDecoration(
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
                    enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
                  ),
                ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(_error!, style: TextStyle(fontSize: 15, color: k.emergency)),
                ),
              const SizedBox(height: 12),
              FilledButton(onPressed: _save, child: const Text('Save')),
            ],
          ),
        ),
      ),
    );
  }
}

/// Asks before deleting a downloaded map area ("Delete Home?", Keep or Delete) and deletes it on Delete; true when it was deleted.
/// The layers screen's area rows and the area's page both ask this way.
Future<bool> askDeleteArea(BuildContext context, LayerEngine engine, DownloadedArea area, {bool synced = false}) async {
  final yes = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('Delete ${area.label}?'),
      content: Text(synced
          ? 'The downloaded tiles are removed from this device and your linked devices that share Maps.'
          : 'The downloaded tiles are removed from this device.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep')),
        TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete')),
      ],
    ),
  );
  if (yes != true) return false;
  try {
    await engine.deleteConfirmed(area);
    return true;
  } catch (e) {
    if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not delete the area: $e')));
    return false;
  }
}

/// Fetches a downloaded map area again; on mobile data with downloads on mobile data off, says so with "Download anyway".
Future<void> updateArea(BuildContext context, LayerEngine engine, DownloadedArea area, {bool anyway = false}) async {
  try {
    await engine.update(area.id, anyway: anyway);
  } on MobileDataBlocked catch (e) {
    if (!context.mounted) return;
    final m = ScaffoldMessenger.of(context);
    m.hideCurrentSnackBar();
    m.showSnackBar(SnackBar(
      content: Text(e.message),
      action: SnackBarAction(label: 'Download anyway', onPressed: () => updateArea(context, engine, area, anyway: true)),
    ));
  }
}

/// Pause, Resume and Remove of a map area on its way, paused or stopped (Pause only for a first download, not an update).
DlActions areaDlActions(BuildContext context, LayerEngine engine, DownloadedArea area) {
  final updating = area.phase == AreaPhase.running && area.fetchedAt != null;
  return DlActions(
    pause: updating ? null : () => engine.pause(area.id),
    resume: () => updateArea(context, engine, area),
    remove: () => area.fetchedAt == null ? engine.delete(area.id) : engine.deleteConfirmed(area),
  );
}

/// A map layer area on its way, paused or stopped, as its row shows it. The core counts tiles, not bytes: the size in all is worked
/// out from the share of tiles done once there is enough of it.
DlState areaDl(DownloadedArea a) {
  final done = a.bytes;
  final total = a.totalTiles > 0 && a.doneTiles >= a.totalTiles / 20 && a.doneTiles > 0 ? (done * a.totalTiles / a.doneTiles).round() : 0;
  return switch (a.phase) {
    AreaPhase.running => a.doneTiles == 0
        ? DlState(DlPhase.starting, total: total)
        : DlState(DlPhase.running, done: done, total: total, speed: DlMeter.speed('area:${a.id}', done)),
    // Paused (a person's Pause, or the phone cutting a background app off the network) reads Paused, whatever words the core's
    // unfinished list gave it after a reload: it is not a failure, and Resume carries it on.
    AreaPhase.failed when a.paused || a.error == null => DlState(DlPhase.paused, done: done, total: total),
    AreaPhase.failed => DlState(DlPhase.failed, done: done, total: total, reason: DlReason.of(a.error)),
    AreaPhase.done => DlState(DlPhase.done, done: done, total: done),
  };
}
