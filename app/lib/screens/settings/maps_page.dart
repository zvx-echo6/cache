import 'dart:async';

import 'package:flutter/material.dart';

import '../../car/car_voice_access.dart';

import '../../maps/layers/layer_def.dart';
import '../../maps/ui/area_page.dart';
import '../../maps/ui/catalogue_screen.dart';
import '../../maps/ui/format.dart';
import '../../notebook/map_icons.dart';
import '../../notebook/pin_image.dart';
import '../../notebook/place_style.dart';
import '../../regions/regions_state.dart';
import '../../regions/directions_elevation.dart';
import '../../theme.dart';
import '../../tracks/pace_controls.dart';
import '../../regions/ui/region_page.dart';
import '../../regions/ui/regions_screen.dart';
import 'deps.dart';
import 'road_pages.dart';
import 'voice_guidance_rows.dart';
import 'widgets.dart';

/// Settings > Maps: one line per region on the phone (map downloads from before regions are part of their region, or one line per
/// area), the layers, and (Advanced) the layer definitions with their source addresses. Without the region engine, the map areas
/// list on their own.
class MapsPage extends StatefulWidget {
  const MapsPage({super.key, required this.deps});

  final SettingsDeps deps;

  @override
  State<MapsPage> createState() => _MapsPageState();
}

class _MapsPageState extends State<MapsPage> {
  RegionsState? get _regions => widget.deps.hub.regions;

  @override
  void initState() {
    super.initState();
    _regions?.addListener(_note);
    unawaited(widget.deps.maps.loadInventory());
    unawaited(_regions?.init());
    WidgetsBinding.instance.addPostFrameCallback((_) => _note());
  }

  @override
  void dispose() {
    _regions?.removeListener(_note);
    super.dispose();
  }

  /// The one-time note after old map downloads were tidied up.
  void _note() {
    final r = _regions;
    final n = r?.tidyNote;
    if (r == null || n == null || !mounted) return;
    r.tidyNote = null;
    say(context, n);
  }

  @override
  Widget build(BuildContext context) {
    final maps = widget.deps.maps;
    final regions = _regions;
    void openLayers() => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => CatalogueScreen(maps: maps)));
    void openRegions({int tab = 0}) => regions == null
        ? openLayers()
        : Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => RegionsScreen(regions: regions, initialTab: tab, sharing: widget.deps.hub.sharing)));
    return ListenableBuilder(
      listenable: Listenable.merge([maps, ?regions, ?widget.deps.carVoice, if (widget.deps.hub.weather.roads != null) widget.deps.hub.weather]),
      builder: (context, _) {
        final inventoryReady = maps.engine.inventoryReady || maps.engine.inventoryFailed;
        final layers = maps.catalogueLayers;
        final on = layers.where((l) => maps.isOn(l.id)).length;
        final local = regions?.local ?? const <LocalRegion>[];
        final areas = regions == null
            ? maps.engine.allAreas.where((a) => !DirectionsElevation.owns(a))
            : regions.unassignedMapAreas;
        return SettingsPage(
          title: 'Maps settings',
          children: [
            if (widget.deps.paces case final paces?)
              SettingsGroup(label: 'Track recording', rows: [PaceControls(counter: paces, settings: true)]),
            SettingsGroup(
              label: 'Regions',
              rows: [
                // The engine serves tiles before it has read which areas are downloaded: until then the list is empty, which is not "none".
                if (regions != null && (!regions.initialized || !inventoryReady))
                  const SettingsRow(
                    key: ValueKey('regions-loading'),
                    title: 'Checking downloaded maps',
                    status: [Part('Loading…')],
                    chevron: false,
                  ),
                if (regions != null) ...[
                  for (final l in local) RegionRow(regions: regions, region: l),
                  for (final a in areas)
                    SettingsRow(
                      key: ValueKey('area-${a.id}'),
                      title: a.label,
                      status: switch (a.phase) {
                        AreaPhase.running => [Part('Downloading ${(a.fraction * 100).toStringAsFixed(0)}%')],
                        AreaPhase.failed => [Part(a.error ?? 'Stopped', Tone.danger)],
                        AreaPhase.done => [Part('${formatBytes(a.bytes)}${a.fetchedAt == null ? '' : ' · ${formatDate(a.fetchedAt!)}'}')],
                      },
                      onTap: () => openAreaPage(context, maps, a.id),
                    ),
                  if (regions.initialized && inventoryReady)
                    SettingsRow(
                      key: const ValueKey('regions-row'),
                      icon: Icons.add_location_alt_outlined,
                      title: local.isEmpty ? 'Download a region' : 'Download another region',
                      status: const [Part('Map and directions, with off-road data where available')],
                      onTap: openRegions,
                    ),
                ] else ...[
                  if (areas.isEmpty)
                    SettingsRow(title: 'Nothing downloaded', status: const [Part('Download an area so the map works without a connection')], onTap: openLayers),
                  for (final a in areas)
                    SettingsRow(
                      key: ValueKey('area-${a.id}'),
                      title: a.label,
                      status: switch (a.phase) {
                        AreaPhase.running => [Part('Downloading ${(a.fraction * 100).toStringAsFixed(0)}%')],
                        AreaPhase.failed => [Part(a.error ?? 'Stopped', Tone.danger)],
                        AreaPhase.done => [Part('${formatBytes(a.bytes)}${a.fetchedAt == null ? '' : ' · ${formatDate(a.fetchedAt!)}'}')],
                      },
                      // The area's own page (its map, size, date, what is in it, Update and Delete).
                      onTap: () => openAreaPage(context, maps, a.id),
                    ),
                ],
              ],
            ),
            if (local.isNotEmpty) const NoteText('Tap a region to open it. Press and hold for Carry on, Check for update and Delete.'),
            SettingsGroup(
              label: 'Pin style',
              rows: [
                for (final s in PinStyle.values)
                  SettingsRow(
                    key: ValueKey('pin-style-${s.name}'),
                    leading: SizedBox(
                      width: 40,
                      height: 40,
                      child: Center(child: PinGlyph(icon: mapIcon('water').icon, tint: pinTint(context, markerColor('teal').color), style: s, size: 36)),
                    ),
                    title: s.label,
                    status: [Part(s.hint)],
                    trailing: s == maps.pinStyle ? Icon(Icons.check, color: context.t.accent) : null,
                    chevron: false,
                    onTap: () => maps.setPinStyle(s),
                  ),
              ],
            ),
            const NoteText('On the map, in places and in the long-press ring. Kept on this device.'),
            ...voiceGuidanceSection(context, maps),
            ...roadEventsSection(context, widget.deps),
            ...mapKeyRows(context, widget.deps),
            SettingsGroup(
              label: 'Layers',
              rows: [
                SettingsRow(
                  icon: Icons.layers_outlined,
                  title: 'Layers',
                  status: [
                    Part(
                      maps.engine.problem ??
                          '${layers.length} ${layers.length == 1 ? 'layer' : 'layers'} · $on on the map'
                          '${maps.engine.inventoryReady ? ' · ${formatBytes(maps.engine.storageTotal)} on this device' : ''}',
                      maps.engine.problem == null ? Tone.normal : Tone.warn,
                    ),
                  ],
                  onTap: openLayers,
                ),
                SettingsRow(
                  key: const ValueKey('maps-advanced'),
                  icon: Icons.tune,
                  title: 'Advanced',
                  status: const [Part('Layer definitions and source addresses')],
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ListenableBuilder(
                        listenable: maps,
                        builder: (context, _) => SettingsPage(title: 'Advanced', children: [LayerDefinitions(maps: maps)]),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            // Voice search from the car: iPhone with the car screen only. Tapping asks iOS for the microphone and speech recognition; when
            // one was refused before, it opens iOS's Settings for Cache.
            if (widget.deps.carVoice case final v? when v.available) ...[
              SettingsGroup(
                label: 'Car',
                rows: [
                  SettingsRow(
                    key: const ValueKey('settings-car-voice'),
                    icon: Icons.mic_none,
                    title: 'Search by voice from the car',
                    status: _carVoice(v),
                    onTap: () => unawaited(v.rowTapped()),
                  ),
                ],
              ),
              const NoteText('iPhone with CarPlay only. Car screens show Maps by themselves when the phone is connected.'),
            ],
          ],
        );
      },
    );
  }
}

/// "Off" (not yet asked), "Blocked in the device's settings" (refused before), "On" (both granted).
List<Part> _carVoice(CarVoiceAccess v) {
  if (v.granted) return const [Part('On', Tone.ok)];
  if (v.blocked) return const [Part("Blocked in the device's settings", Tone.warn)];
  return const [Part('Off')];
}
