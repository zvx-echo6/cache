import 'dart:async';

import 'package:flutter/material.dart';

import '../../layout/adaptive.dart';

import '../../maps/ui/format.dart';
import 'region_download.dart';
import '../../groups/group_sync_status_lines.dart';
import '../../sharing/groups_models.dart';
import '../../sharing/sharing_state.dart';
import '../../maps/ui/area_page.dart';
import '../../maps/layers/layer_def.dart' show AreaPhase;
import '../../screens/settings/widgets.dart';
import '../../settings/data_policy.dart';
import '../problem_words.dart';
import '../../theme.dart';
import '../region_catalogue.dart';
import '../regions_state.dart';
import 'region_actions.dart';
import 'region_page.dart';

/// Regions and downloads, like OsmAnd's Maps & Resources: Downloads (the catalogue as a tree, with search), Local (what is on
/// this phone, largest first, with update and delete) and Updates (by part, with Update all).
class RegionsScreen extends StatefulWidget {
  const RegionsScreen({super.key, required this.regions, this.initialTab = 0, this.sharing});

  final RegionsState regions;
  final int initialTab;
  final SharingState? sharing;

  @override
  State<RegionsScreen> createState() => _RegionsScreenState();
}

class _RegionsScreenState extends State<RegionsScreen> {
  @override
  void initState() {
    super.initState();
    unawaited(widget.regions.maps.loadInventory());
    widget.regions.init();
  }

  @override
  Widget build(BuildContext context) {
    // A tablet shows a region's page beside the list.
    // A tablet shows the tabs across the page until a region is opened beside them (no empty pane).
    return TwoPane(id: 'regions', listName: 'Regions', listAloneUntilChosen: true, list: Builder(builder: _tabs));
  }

  Widget _tabs(BuildContext context) {
    return DefaultTabController(
      length: 3,
      initialIndex: widget.initialTab,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Regions'),
          actions: [?paneHideButton(context)],
          // Close-set labels, so the three fit a narrow list pane.
          bottom: const TabBar(labelPadding: EdgeInsets.symmetric(horizontal: 8), tabs: [Tab(text: 'Downloads'), Tab(text: 'Local'), Tab(text: 'Updates')]),
        ),
        body: SafeArea(
          top: false,
          child: TabBarView(
            children: [
              DownloadsTab(regions: widget.regions),
              LocalTab(regions: widget.regions, sharing: widget.sharing),
              UpdatesTab(regions: widget.regions),
            ],
          ),
        ),
      ),
    );
  }
}

/// The padding and spacing of a Settings page, for a tab's list.
Widget _list(List<Widget> children) => LayoutBuilder(builder: (context, cts) => ListView(
  padding: ContentWidth.padFor(cts.maxWidth, min: 12).copyWith(top: 12, bottom: 24),
  children: [
    for (var i = 0; i < children.length; i++) ...[
      if (i > 0) const SizedBox(height: 14),
      children[i],
    ],
  ],
));

/// The small line under a region's name: what of it is on the phone, or nothing.
List<Part> localParts(RegionsState regions, LocalRegion? l) => l == null ? const [] : regionStatusParts(regions, l);

/// The packages a region has on the phone.
String partsWords(LocalRegion l) {
  final parts = [if (l.hasRouting) 'directions', if (l.hasMap) 'map', if (l.hasPlaces && !l.hasRouting) 'places', if (l.hasOffroad) 'off-road'];
  if (parts.isEmpty) return '';
  final words = parts.length == 1 ? parts.single : '${parts.sublist(0, parts.length - 1).join(', ')} and ${parts.last}';
  return words[0].toUpperCase() + words.substring(1);
}

// ---- Downloads -------------------------------------------------------------------------------------------

class DownloadsTab extends StatefulWidget {
  const DownloadsTab({super.key, required this.regions});

  final RegionsState regions;

  @override
  State<DownloadsTab> createState() => _DownloadsTabState();
}

class _DownloadsTabState extends State<DownloadsTab> with AutomaticKeepAliveClientMixin {
  RegionsState get r => widget.regions;
  final _text = TextEditingController();
  late Future<RegionIndex> _index = r.catalogue.index();
  String _query = '';
  List<RegionHit>? _hits;
  String? _searchError;

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _search(String q) async {
    setState(() {
      _query = q.trim();
      _searchError = null;
      if (_query.isEmpty) _hits = null;
    });
    if (_query.isEmpty) return;
    final asked = _query;
    try {
      final rows = await r.searchRows();
      if (!mounted || asked != _query) return;
      setState(() => _hits = searchRegions(asked, rows));
    } catch (_) {
      if (mounted && asked == _query) setState(() => _searchError = 'Search needs a connection the first time.');
    }
  }

  Future<void> _openCountry(RegionCountry c) async {
    // Coming back here must not give the search field the focus (and the keyboard) again.
    FocusManager.instance.primaryFocus?.unfocus();
    if (c.count <= 1) {
      await openRegionOffer(context, r, c.record);
      return;
    }
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => RegionNodePage(regions: r, shardId: c.shard, nodeId: c.record.id, title: c.record.name)));
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final k = context.t;
    return Column(
      children: [
        LayoutBuilder(builder: (context, cts) => Padding(
          padding: ContentWidth.padFor(cts.maxWidth, min: 12).copyWith(top: 12),
          child: TextField(
            key: const ValueKey('region-search'),
            controller: _text,
            onChanged: _search,
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: 'Search regions',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      tooltip: 'Clear',
                      icon: const Icon(Icons.close),
                      onPressed: () {
                        _text.clear();
                        _search('');
                      },
                    ),
              filled: true,
              fillColor: k.surface,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
            ),
          ),
        )),
        Expanded(child: _query.isEmpty ? _countries() : _results()),
      ],
    );
  }

  Widget _results() {
    if (_searchError != null) return _list([NoteText(_searchError!)]);
    final hits = _hits;
    if (hits == null) return const Center(child: CircularProgressIndicator());
    if (hits.isEmpty) return _list([NoteText('No region called "$_query".')]);
    return ListenableBuilder(
      listenable: r,
      builder: (context, _) => _list([
        SettingsGroup(
          rows: [
            for (final h in hits)
              _noPackDim(
                r.offroadMissingNoPack(h.id),
                SettingsRow(
                  key: ValueKey('hit-${h.id}'),
                  title: h.name,
                  status: joinParts([
                    [Part(regionKindLabel(h.kind, country: h.shardId.toUpperCase()))],
                    if (h.inside.isNotEmpty) [Part(h.inside)],
                    r.offroadMissingNoPack(h.id) ? [const Part(kNoOffroadLine, Tone.quiet)] : localParts(r, r.regionOf(h.id)),
                  ]),
                  onTap: r.offroadMissingNoPack(h.id) ? null : () => openRegionHit(context, r, h),
                ),
              ),
          ],
        ),
      ]),
    );
  }

  Widget _countries() {
    return FutureBuilder<RegionIndex>(
      future: _index,
      builder: (context, snap) {
        if (snap.hasError) {
          return _list([
            const NoteText('The list of regions needs a connection the first time. After that it works offline.'),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton(onPressed: () => setState(() => _index = r.catalogue.index()), child: const Text('Try again')),
            ),
          ]);
        }
        final ix = snap.data;
        if (ix == null) return const Center(child: CircularProgressIndicator());
        return ListenableBuilder(
          listenable: r,
          builder: (context, _) => _list([
            SettingsGroup(
              label: 'Countries',
              rows: [
                for (final c in ix.countries)
                  _noPackDim(
                    r.offroadMissingNoPack(c.record.id),
                    SettingsRow(
                      key: ValueKey('country-${c.record.id}'),
                      title: c.record.name,
                      status: r.offroadMissingNoPack(c.record.id) ? [const Part(kNoOffroadLine, Tone.quiet)] : localParts(r, r.regionOf(c.record.id)),
                      onTap: r.offroadMissingNoPack(c.record.id) ? null : () => _openCountry(c),
                    ),
                  ),
              ],
            ),
          ]),
        );
      },
    );
  }
}

/// One place in the tree: the region itself (to download it) and what is inside it, grouped by kind. A region inside several
/// others (Idaho is in the Pacific Northwest and in the Intermountain West) is under each of them.
class RegionNodePage extends StatefulWidget {
  const RegionNodePage({super.key, required this.regions, required this.shardId, required this.nodeId, required this.title, this.node});

  final RegionsState regions;
  final String shardId;
  final String nodeId;
  final String title;

  /// The node when the parent page already has it.
  final RegionNode? node;

  @override
  State<RegionNodePage> createState() => _RegionNodePageState();
}

RegionNode? _find(List<RegionNode> nodes, String id) {
  for (final n in nodes) {
    if (n.id == id) return n;
    final f = _find(n.children, id);
    if (f != null) return f;
  }
  return null;
}

class _RegionNodePageState extends State<RegionNodePage> {
  late Future<RegionShard> _shard = widget.regions.catalogue.shard(widget.shardId);

  RegionsState get r => widget.regions;

  Future<void> _open(RegionShard s, RegionNode n) async {
    if (n.children.isNotEmpty) {
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => RegionNodePage(regions: r, shardId: widget.shardId, nodeId: n.id, title: n.name, node: n),
      ));
      return;
    }
    final rec = s[n.id];
    if (rec != null) await openRegionOffer(context, r, rec);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: SafeArea(
        top: false,
        child: FutureBuilder<RegionShard>(
          future: _shard,
          builder: (context, snap) {
            if (snap.hasError) {
              return _list([
                const NoteText('This country\'s regions need a connection the first time.'),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton(
                    onPressed: () => setState(() => _shard = r.catalogue.shard(widget.shardId)),
                    child: const Text('Try again'),
                  ),
                ),
              ]);
            }
            final s = snap.data;
            if (s == null) return const Center(child: CircularProgressIndicator());
            final node = widget.node ?? _find(s.tree, widget.nodeId);
            final self = s[widget.nodeId];
            final groups = <String, List<RegionNode>>{};
            for (final c in node?.children ?? const <RegionNode>[]) {
              (groups[c.kind] ??= []).add(c);
            }
            return ListenableBuilder(
              listenable: r,
              builder: (context, _) => _list([
                if (self != null)
                  SettingsGroup(
                    rows: [
                      _noPackDim(
                        r.offroadMissingNoPack(self.id),
                        SettingsRow(
                          key: ValueKey('self-${self.id}'),
                          icon: Icons.download_outlined,
                          title: 'Download ${self.name}',
                          status: joinParts([
                            [Part(regionKindLabel(self.kind, country: self.country))],
                            r.offroadMissingNoPack(self.id) ? [const Part(kNoOffroadLine, Tone.quiet)] : localParts(r, r.regionOf(self.id)),
                          ]),
                          onTap: r.offroadMissingNoPack(self.id) ? null : () => openRegionOffer(context, r, self),
                        ),
                      ),
                    ],
                  ),
                for (final g in groups.entries)
                  SettingsGroup(
                    label: regionKindHeading(g.key, country: self?.country ?? s.id.toUpperCase()),
                    rows: [
                      for (final n in g.value)
                        _noPackDim(
                          r.offroadMissingNoPack(n.id),
                          SettingsRow(
                            key: ValueKey('node-${n.id}'),
                            title: n.name,
                            status: r.offroadMissingNoPack(n.id) ? [const Part(kNoOffroadLine, Tone.quiet)] : localParts(r, r.regionOf(n.id)),
                            chevron: true,
                            onTap: r.offroadMissingNoPack(n.id) ? null : () => _open(s, n),
                          ),
                        ),
                    ],
                  ),
              ]),
            );
          },
        ),
      ),
    );
  }
}

// ---- Local -----------------------------------------------------------------------------------------------

class LocalTab extends StatefulWidget {
  const LocalTab({super.key, required this.regions, this.sharing});

  final RegionsState regions;
  final SharingState? sharing;

  @override
  State<LocalTab> createState() => _LocalTabState();
}

class _LocalTabState extends State<LocalTab> {
  RegionsState get regions => widget.regions;

  @override
  void initState() {
    super.initState();
    regions.addListener(_note);
    WidgetsBinding.instance.addPostFrameCallback((_) => _note());
  }

  @override
  void dispose() {
    regions.removeListener(_note);
    super.dispose();
  }

  /// The one-time note after old map downloads were tidied up.
  void _note() {
    final n = regions.tidyNote;
    if (n == null || !mounted) return;
    regions.tidyNote = null;
    say(context, n);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: regions,
      builder: (context, _) {
        final local = regions.local;
        final areas = regions.unassignedMapAreas;
        return _list([
          SettingsGroup(
            rows: [
              if (!regions.initialized)
                const SettingsRow(title: 'Checking downloaded maps', status: [Part('Loading…')], chevron: false),
              if (regions.initialized && local.isEmpty && areas.isEmpty)
                const SettingsRow(title: 'Nothing downloaded yet', status: [Part('Pick a region under Downloads')]),
              for (final (index, l) in local.indexed)
                RegionRow(
                  regions: regions,
                  region: l,
                  statusExtra: widget.sharing == null
                      ? null
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (final layer in l.areas.map((a) => a.layerId).toSet())
                              GroupSyncStatusLine(
                                sharing: widget.sharing!, kind: GroupSyncKind.maps, folder: 'maps', name: layer,
                                higherPriorityStatus: regionDl(regions, l).active,
                              ),
                            if (index == 0 && (l.hasRouting || l.hasPlaces || l.hasOffroad))
                              GroupSyncStatusLine(
                                sharing: widget.sharing!, kind: GroupSyncKind.maps, folder: 'regions', name: 'regions',
                                higherPriorityStatus: regionDl(regions, l).active,
                              ),
                          ],
                        ),
                ),
              for (final a in areas)
                SettingsRow(
                  key: ValueKey('area-${a.id}'),
                  title: a.label,
                  status: switch (a.phase) {
                    AreaPhase.running => [Part('Downloading ${(a.fraction * 100).toStringAsFixed(0)}%')],
                    AreaPhase.failed => [Part(a.error ?? 'Stopped', Tone.danger)],
                    AreaPhase.done => [Part('${formatBytes(a.bytes)}${a.fetchedAt == null ? '' : ' · ${formatDate(a.fetchedAt!)}'}')],
                  },
                  onTap: () => openAreaPage(context, regions.maps, a.id),
                ),
            ],
          ),
          if (local.isNotEmpty) const NoteText('Tap a region to open it. Press and hold for Carry on, Check for update and Delete.'),
          if (regions.offroadPacks case final packs when packs.isNotEmpty)
            SettingsGroup(
              label: 'Off-road data',
              rows: [
                for (final p in packs)
                  SettingsRow(
                    key: ValueKey('offroad-pack-${p.name}'),
                    title: p.name,
                    status: [Part('${p.done ? formatBytes(p.bytes) : (p.bytes == 0 ? 'Waiting' : 'Downloading')} · used by ${p.usedBy.join(', ')}')],
                    chevron: true,
                    onTap: () => openPackRegions(context, regions, p.usedByIds),
                  ),
              ],
            ),
          if (regions.offroadPacks.isNotEmpty) const NoteText('Each state\'s off-road data is downloaded once and kept while a region that uses it is on this device.'),
        ]);
      },
    );
  }
}

/// The regions that use an off-road pack ([ids]): one opens its page; several are listed as the Local tab lists regions (each row
/// opens its page).
Future<void> openPackRegions(BuildContext context, RegionsState regions, List<String> ids) async {
  final here = [for (final id in ids) ?regions.regionOf(id)];
  if (here.isEmpty) return;
  if (here.length == 1) return openRegionPage(context, regions, here.single.id);
  await showFittedSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: SettingsGroup(rows: [for (final l in here) RegionRow(regions: regions, region: l)]),
      ),
    ),
  );
}

// ---- Updates ---------------------------------------------------------------------------------------------

class UpdatesTab extends StatefulWidget {
  const UpdatesTab({super.key, required this.regions});

  final RegionsState regions;

  @override
  State<UpdatesTab> createState() => _UpdatesTabState();
}

class _UpdatesTabState extends State<UpdatesTab> {
  RegionsState get r => widget.regions;
  bool _busy = false;

  List<Part> _directionsStatus(LocalRegion region) {
    final directions = region.parts.firstWhere((p) => p.kind == RegionPartKind.directions);
    if (directions.state == PartState.failed || directions.state == PartState.stopped) {
      return [Part(partStateWords(directions), Tone.warn)];
    }
    final pending = r.directionsUpdatePending(region);
    final reason = r.paused;
    if (pending && reason != null) {
      return [Part(reason, Tone.warn)];
    }
    if (r.directionsUpdateInProgress(region)) {
      return [const Part('Updating')];
    }
    if (pending) {
      final bytes = r.directionsUpdateBytes(region);
      return [Part(bytes == null ? 'Update available' : 'About ${formatBytes(bytes)} to download')];
    }
    return [Part(directions.ready ? 'Installed · ${formatBytes(directions.bytes)}' : partStateWords(directions))];
  }

  Future<void> _run(Future<void> Function() f, {Future<void> Function()? anyway}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await f();
    } on MobileDataBlocked catch (e) {
      if (mounted) {
        say(context, e.message, action: anyway == null ? null : SnackBarAction(label: 'Download anyway', onPressed: () => _run(anyway)));
      }
    } catch (e) {
      if (mounted) say(context, downloadProblemWords(e, what: 'update'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: r,
      builder: (context, _) {
        final k = context.t;
        final directions = r.localDirections;
        final hasStandalonePlaces = r.local.any((l) => l.hasPlaces && !l.hasRouting);
        final placesUp = r.placesUpdate;
        final maps = r.withMap;
        final looseMaps = r.unassignedMapAreas;
        final any = directions.any(r.directionsUpdatePending) ||
            (hasStandalonePlaces && placesUp != null && placesUp['downloading'] != true) ||
            maps.isNotEmpty;
        return _list([
          SettingsGroup(
            label: 'Directions',
            rows: [
              if (directions.isEmpty && r.initialized)
                SettingsRow(
                  title: 'No region directions downloaded',
                  status: r.routingUnavailable == null ? null : [Part(r.routingUnavailable!, Tone.warn)],
                ),
              for (final l in directions)
                SettingsRow(
                  key: ValueKey('directions-${l.id}'),
                  title: l.name,
                  status: _directionsStatus(l),
                  onTap: () => openRegionPage(context, r, l.id),
                ),
            ],
          ),
          if (hasStandalonePlaces)
            SettingsGroup(
              label: 'Places',
              rows: [
                if (placesUp == null)
                  const SettingsRow(title: 'Places', status: [Part('Up to date', Tone.ok)])
                else
                  SettingsRow(
                    key: const ValueKey('places-update'),
                    title: 'New places',
                    status: [
                      Part(placesUp['downloading'] == true
                          ? 'Downloading ${placesUp['build']}'
                          : '${placesUp['build']} · About ${formatBytes((placesUp['download_bytes'] as num?)?.toInt() ?? 0)} to download'),
                    ],
                  ),
              ],
            ),
          SettingsGroup(
            label: 'Map',
            rows: [
              if (!r.initialized) const SettingsRow(title: 'Checking downloaded maps', status: [Part('Loading…')], chevron: false),
              if (r.initialized && maps.isEmpty && looseMaps.isEmpty) const SettingsRow(title: 'No region maps downloaded'),
              for (final l in maps)
                SettingsRow(
                  key: ValueKey('map-${l.id}'),
                  title: l.name,
                  onTap: () => openRegionPage(context, r, l.id),
                  status: [
                    Part(l.fetchedAt == null ? 'Downloading' : 'Downloaded ${formatDate(l.fetchedAt!)} · ${formatBytes(l.mapBytes)}'),
                  ],
                  trailing: IconButton(
                    tooltip: 'Update ${l.name}',
                    icon: Icon(Icons.refresh, color: k.secondary),
                    onPressed: _busy || l.phase != RegionPhase.ready
                        ? null
                        : () => _run(() => r.updateMap(l.id), anyway: () => r.updateMap(l.id, anyway: true)),
                  ),
                ),
              for (final a in looseMaps)
                SettingsRow(
                  key: ValueKey('area-${a.id}'),
                  title: a.label,
                  status: switch (a.phase) {
                    AreaPhase.running => [Part('Downloading ${(a.fraction * 100).toStringAsFixed(0)}%')],
                    AreaPhase.failed => [Part(a.error ?? 'Stopped', Tone.danger)],
                    AreaPhase.done => [Part('${formatBytes(a.bytes)}${a.fetchedAt == null ? '' : ' · ${formatDate(a.fetchedAt!)}'}')],
                  },
                  onTap: () => openAreaPage(context, r.maps, a.id),
                ),
            ],
          ),
          // Stacked: side by side they do not fit a phone's width.
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FilledButton(
                key: const ValueKey('update-all'),
                onPressed: _busy || !any ? null : () => _run(r.updateAll, anyway: () => r.updateAll(anyway: true)),
                child: const Text('Update all'),
              ),
              const SizedBox(height: 8),
              TextButton.icon(
                icon: const Icon(Icons.sync),
                label: const Text('Check for updates'),
                onPressed: _busy || !r.routingAvailable ? null : () => _run(r.checkUpdates),
              ),
            ],
          ),
        ]);
      },
    );
  }
}

/// A row greyed where its region on the phone can only be added off-road to and no pack covers it (the owner's rule).
Widget _noPackDim(bool none, Widget row) => none ? Opacity(opacity: 0.55, child: row) : row;
