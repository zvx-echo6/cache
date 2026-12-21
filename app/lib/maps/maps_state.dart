import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../app_fs.dart';
import '../notebook/map_icons.dart' show RecentIcons;
import '../notebook/pin_image.dart' show PinStyle;
import '../platform/app_log.dart';
import 'geo.dart';
import 'layers/layer_def.dart';
import 'layers/layer_engine.dart';
import '../nav/voice_guidance/voice_level.dart';
import 'network_access.dart';
import 'palette/map_palette.dart';
import 'style/protomaps_layout.dart';
import 'style/style_generator.dart';

/// The first sentence of a credit, without its final full stop, and at most 80 characters.
String shortAttribution(String credit) {
  final end = credit.indexOf(RegExp(r'[.;] '));
  var t = (end < 0 ? credit : credit.substring(0, end)).trim();
  if (t.endsWith('.')) t = t.substring(0, t.length - 1);
  return t.length > 80 ? '${t.substring(0, 79).trimRight()}…' : t;
}

/// The credit for the Protomaps base map's land cover (its `landcover` layer is Daylight's landcover, made from
/// ESA WorldCover 2020, CC BY 4.0). Wording from Overture's attribution guideline.
const List<String> kWorldCoverCredit = [
  '© ESA WorldCover project 2020 / Contains modified Copernicus Sentinel data (2020) processed by ESA WorldCover consortium. CC BY 4.0.',
  'Data from the Daylight Map Distribution',
];

/// The lines at the end of the full map credits (the sheet the credit line on the map opens), after each layer's
/// own credit and licence. The WorldCover credit is there only while a Protomaps-layout base map is drawn.
List<String> mapCreditNotes(List<StyleLayerUse> uses) {
  final protomaps = uses.any((u) => u.def.isBase && MapLayout.parse(u.def.raw['layout']) == MapLayout.protomapsV4);
  return [
    'Map data © OpenStreetMap contributors, ODbL 1.0 (openstreetmap.org/copyright).',
    if (protomaps) ...[
      'Base map: Protomaps basemap tiles and the @protomaps/basemaps style layers (BSD-3-Clause). '
          'Map fonts: Noto Sans, SIL Open Font License 1.1.',
      ...kWorldCoverCredit,
    ] else
      'Map style derived from OpenFreeMap Liberty, OSM Bright and Mapbox Open Styles (BSD-3-Clause code, CC BY 4.0 design). '
          'Map fonts: Noto Sans, SIL Open Font License 1.1.',
  ];
}

/// How the camera follows the phone.
enum FollowMode {
  /// The map stays where the user put it.
  free,

  /// The map keeps the phone's position in the middle, north up.
  follow,

  /// The same, and the map turns so the way the phone is heading points up.
  headingUp,
}

/// Where the map was left, to open it there next time.
class SavedCamera {
  const SavedCamera(this.lat, this.lon, this.zoom);
  final double lat;
  final double lon;
  final double zoom;
}

/// The Maps tab's state: which layers are on and how opaque, the camera, the offline notice. The layer
/// engine owns the catalogue and the tiles; this owns what the user chose to look at.
class MapsState extends ChangeNotifier {
  MapsState({required this.engine, this.settingsDirOverride, NetworkAccess? network, this.deleteReachesOtherDevices})
      : _network = network ?? PlatformNetworkAccess();

  final LayerEngine engine;
  final NetworkAccess _network;

  /// Whether deleting a downloaded area also deletes it from linked devices sharing Maps.
  final bool Function()? deleteReachesOtherDevices;

  /// True while the app lacks network access and has not been allowed to ask yet or was refused: the map
  /// screen shows why and a button, because nothing on the Maps tab works without it.
  bool needsNetworkAccess = false;

  /// The user said no to the system prompt (so the way back is the phone's settings).
  bool networkRefused = false;

  /// Test hook.
  final Directory? settingsDirOverride;

  final Set<String> _enabled = {};
  final Map<String, double> _opacity = {};
  bool _hadSettings = false;

  /// Layers whose own default (on or off) has been applied once. A layer the catalogue brings later (the first start
  /// shows the map before the published catalogue has arrived) gets its default when it arrives; a layer the user
  /// switched off stays off.
  final Set<String> _seen = {};
  SavedCamera? savedCamera;
  FollowMode follow = FollowMode.free;

  /// How pins draw (Maps settings > Pin style). Per device, not synced.
  PinStyle pinStyle = PinStyle.icon;

  /// The map icons last chosen, newest first (the icon picker's Recent). Per device, not synced.
  RecentIcons recentIcons = const RecentIcons();

  /// The Voice guidance step the person chose for each group of ways of travel (the [VoiceTravelGroup] key to the [VoiceLevel] name);
  /// a group with none uses its default. Synced with the other Maps settings.
  final Map<String, String> _voiceLevels = {};

  /// The Rally notice was shown and confirmed on this phone (shown once, the first time Rally is chosen; design 3A.8). Per device, not synced.
  bool rallyNoticeSeen = false;

  void markRallyNoticeSeen() {
    if (rallyNoticeSeen) return;
    rallyNoticeSeen = true;
    _save();
    notifyListeners();
  }

  /// What was chosen, by group key, sorted (what a linked device takes).
  Map<String, String> get voiceLevelsChosen => {for (final k in (_voiceLevels.keys.toList()..sort())) k: _voiceLevels[k]!};

  /// The step in force for [g]: the one chosen, else the default, brought down to the highest step that is offered and built.
  VoiceLevel voiceLevelFor(VoiceTravelGroup g) => g.effective(VoiceLevel.parse(_voiceLevels[g.key]));

  /// The step in force for a way of travel by the engine's id (drive, walk, offroad_moto...).
  VoiceLevel voiceLevelForMode(String mode) => voiceLevelFor(VoiceTravelGroup.of(mode));

  void setVoiceLevel(VoiceTravelGroup g, VoiceLevel l) {
    if (_voiceLevels[g.key] == l.key) return;
    _voiceLevels[g.key] = l.key;
    _save();
    notifyListeners();
  }

  /// Takes exactly the choices in [v] (a map of group key to level name), as a linked device has them; names not known are left out.
  void setVoiceLevels(Object? v) {
    final next = _voiceLevelsFrom(v);
    if (next.length == _voiceLevels.length && next.entries.every((e) => _voiceLevels[e.key] == e.value)) return;
    _voiceLevels
      ..clear()
      ..addAll(next);
    _save();
    notifyListeners();
  }

  static Map<String, String> _voiceLevelsFrom(Object? v) {
    final groups = {for (final g in VoiceTravelGroup.values) g.key};
    return {
      if (v is Map)
        for (final e in v.entries)
          if (e.key is String && groups.contains(e.key) && VoiceLevel.parse(e.value) != null) e.key as String: e.value as String,
    };
  }

  void setPinStyle(PinStyle s) {
    if (s == pinStyle) return;
    pinStyle = s;
    _save();
    notifyListeners();
  }

  /// A map icon was chosen: it goes to the top of Recent.
  void iconUsed(String id) {
    recentIcons = recentIcons.used(id);
    _save();
  }

  /// What the map shows right now (set by the map screen), for "This region" downloads.
  GeoBounds? viewBounds;

  /// Set by the Regions sheet ("Draw your own area instead") to ask the map screen for a drawn area to download as a region; the
  /// screen clears it.
  bool drawRequest = false;

  /// Set when the catalogue has no base map to draw (the first start, before the catalogue was ever fetched, with no
  /// connection). The map screen says so instead of showing a blank map.
  String? get baseProblem {
    if (!engine.ready) return null;
    if (activeDefinitions.any((d) => d.isBase)) return null;
    return 'No base map yet. Connect once to get the catalog.';
  }

  /// The small line about layers that cannot draw here and now, or null.
  String? notice;
  AppFs? _fs;
  Future<Map<String, dynamic>>? _template;
  Future<Map<String, dynamic>>? _protomapsTemplate;
  String? _preparedStyleKey;
  final _preparedStyles = <(MapPalette, String, bool), Future<String>>{};
  bool _inventoryRequested = false;
  bool _checkedSavedBase = false;
  Timer? _saveTimer;
  int _coverageSeq = 0;

  static const String _name = 'maps.json';

  Future<void> init() async {
    final fs = createAppFs(supportOverride: settingsDirOverride);
    await fs.mkdir(AppRoot.support, '');
    _fs = fs;
    try {
      final text = await fs.readString(AppRoot.support, _name);
      if (text != null) {
        final j = jsonDecode(text) as Map<String, dynamic>;
        _hadSettings = true;
        _enabled
          ..clear()
          ..addAll((j['enabled'] as List).cast<String>());
        _opacity
          ..clear()
          ..addAll({for (final e in (j['opacity'] as Map).entries) e.key as String: (e.value as num).toDouble()});
        final seen = j['seen'];
        if (seen is List) _seen.addAll(seen.cast<String>());
        final defs = j['definitions'];
        if (defs is Map) _definitions..clear()..addAll({for (final e in defs.entries) e.key as String: e.value == true});
        pinStyle = PinStyle.byName(j['pin_style']);
        _voiceLevels
          ..clear()
          ..addAll(_voiceLevelsFrom(j['voice_guidance']));
        rallyNoticeSeen = j['rally_notice_seen'] == true;
        final ri = j['recent_icons'];
        if (ri is List) recentIcons = RecentIcons([for (final x in ri) if (x is String) x].take(12).toList());
        final c = j['camera'];
        if (c is Map) {
          savedCamera = SavedCamera((c['lat'] as num).toDouble(), (c['lon'] as num).toDouble(), (c['zoom'] as num).toDouble());
        }
      }
    } catch (_) {}
    engine.addListener(_onEngine);
    await _startEngine();
  }

  /// Takes the layers that are on from maps.json again (a change from a linked device was applied to the file on the server) and
  /// tells listeners, without saving. Only the layers and the Voice guidance choices are read: the camera, the opacities and the rest stay as they are in memory.
  /// Async only for the file read; a file that is missing or unreadable changes nothing.
  Future<void> reload() async {
    final fs = _fs;
    if (fs == null) return;
    try {
      final text = await fs.readString(AppRoot.support, _name);
      if (text == null) return;
      final file = jsonDecode(text) as Map<String, dynamic>;
      final on = (file['enabled'] as List).cast<String>();
      _enabled
        ..clear()
        ..addAll(on);
      _voiceLevels
        ..clear()
        ..addAll(_voiceLevelsFrom(file['voice_guidance']));
    } catch (_) {
      return;
    }
    notifyListeners();
  }

  Future<void> _startEngine() async {
    await engine.start();
    // The system refuses the layers' server socket: network access is off for the app.
    needsNetworkAccess = engine.blockedByPermission;
    if (needsNetworkAccess) {
      notifyListeners();
      return;
    }
    _applySavedBase();
    _applyDefaults();
    notifyListeners();
  }

  void _applySavedBase() {
    if (_checkedSavedBase || !engine.ready) return;
    _checkedSavedBase = true;
    if (_hadSettings) {
      // A base map that was saved as on but whose definition is now off (the default base map changed): fall back
      // to the default one rather than opening on no map.
      final gone = [for (final id in _enabled) if (engine.layer(id) case final d? when d.isBase && !isDefinitionEnabled(d)) id];
      if (gone.isNotEmpty) {
        _enabled.removeAll(gone);
        _enabled.addAll([for (final l in activeDefinitions) if (l.isBase && l.defaultOn) l.id]);
      }
    }
  }

  /// Switches on the layers that are on by default the first time each one is in the catalogue (only one base map,
  /// and none when a base map is already on).
  void _applyDefaults() {
    if (!engine.ready) return;
    var changed = false;
    for (final l in activeDefinitions) {
      if (!_seen.add(l.id)) continue;
      changed = true;
      if (!l.defaultOn) continue;
      if (l.isBase && activeDefinitions.any((b) => b.isBase && _enabled.contains(b.id))) continue;
      _enabled.add(l.id);
    }
    if (changed) _save();
  }

  void _onEngine() {
    _applySavedBase();
    _applyDefaults();
    if (_inventoryRequested && engine.ready) {
      _inventoryRequested = false;
      unawaited(loadInventory());
    }
    notifyListeners();
  }

  Future<void> loadInventory() async {
    if (!engine.ready) {
      _inventoryRequested = true;
      return;
    }
    try {
      await engine.loadInventory();
    } catch (e) {
      logError('Maps inventory', error: e);
    }
  }

  /// Called when the app comes back to the screen (for example from the phone's settings).
  Future<void> recheckNetwork() async {
    if (!needsNetworkAccess) return;
    await _startEngine();
    if (!needsNetworkAccess) networkRefused = false;
  }

  /// The button on the map screen: asks the system for network access, then starts the layers again.
  Future<void> allowNetwork() async {
    await _network.request();
    await _startEngine();
    networkRefused = needsNetworkAccess;
    notifyListeners();
  }

  // ---- definitions and region downloads -------------------------------------------------------------------

  /// Definitions the user switched on or off (Advanced); the rest follow the definition's own default.
  final Map<String, bool> _definitions = {};

  bool isDefinitionEnabled(LayerDef d) => _definitions[d.id] ?? d.enabledByDefault;

  /// Advanced: a definition that is off stays in the catalogue but is not offered or drawn.
  void setDefinitionEnabled(String id, bool on) {
    _definitions[id] = on;
    if (!on) _enabled.remove(id);
    _save();
    notifyListeners();
  }

  /// The definitions in use, in the catalogue's order.
  List<LayerDef> get activeDefinitions => [for (final l in engine.layers) if (isDefinitionEnabled(l)) l];

  /// The layers the catalogue and the layer sheet show: one per layer, however many region cuts the catalogue
  /// holds of it. The card is the broadest cut; a download takes the most specific cut that covers the area.
  List<LayerDef> get catalogueLayers {
    final cards = <String, LayerDef>{};
    for (final l in activeDefinitions) {
      if (l.kind == LayerKind.elevation) continue; // feeds hillshade and contours, never listed or drawn
      final known = cards[l.groupKey];
      if (known == null || l.coverageSize > known.coverageSize) cards[l.groupKey] = l;
    }
    return cards.values.toList();
  }

  /// The card's layer and the region cuts of it.
  List<LayerDef> groupOf(LayerDef card) => [for (final l in activeDefinitions) if (l.groupKey == card.groupKey) l];

  /// The definition a download of [card] for [area] uses: the most specific cut whose coverage holds the whole
  /// area (for example an Idaho extract), else the card itself.
  LayerDef downloadDefFor(LayerDef card, GeoBounds area) {
    LayerDef best = card;
    for (final l in groupOf(card)) {
      if (l.covers(area) && l.coverageSize < best.coverageSize) best = l;
    }
    return best;
  }

  List<DownloadedArea> areasOfCard(LayerDef card) => [for (final l in groupOf(card)) ...engine.areasOf(l.id)];

  int storageOfCard(LayerDef card) {
    final stores = {for (final l in groupOf(card)) engine.downloadLayerOf(l.id): l.id};
    return stores.values.fold(0, (s, id) => s + engine.storageOf(id));
  }

  // ---- layers -------------------------------------------------------------------------------------------

  bool isOn(String id) => _enabled.contains(id);

  double opacityOf(String id) => _opacity[id] ?? 1;

  void setOn(String id, bool on) {
    final def = engine.layer(id);
    if (def == null || !isDefinitionEnabled(def)) return;
    if (on) {
      // One base map at a time.
      if (def.isBase) {
        for (final l in engine.layers) {
          if (l.isBase) _enabled.remove(l.id);
        }
      }
      _enabled.add(id);
    } else {
      _enabled.remove(id);
    }
    _save();
    notifyListeners();
  }

  /// The layers switched on, sorted (what a linked device takes, Settings > Sharing and sync).
  List<String> get layersOn => _enabled.toList()..sort();

  /// Switches on exactly [ids], as a linked device has them. A layer not here yet stays listed and draws once it arrives.
  void setLayersOn(Iterable<String> ids) {
    final next = ids.toSet();
    if (next.length == _enabled.length && next.containsAll(_enabled)) return;
    _enabled
      ..clear()
      ..addAll(next);
    _save();
    notifyListeners();
  }

  void setOpacity(String id, double v) {
    _opacity[id] = v.clamp(0.1, 1.0);
    _save();
    notifyListeners();
  }

  /// The layers to draw, bottom first (the catalogue's order).
  List<StyleLayerUse> get uses => [
        for (final l in activeDefinitions)
          if (_enabled.contains(l.id)) StyleLayerUse(l, opacityOf(l.id)),
      ];

  /// Credit lines of what is on screen, short enough for the strip on the map (the credits sheet has the full
  /// text and the licences). A long credit is cut after its first sentence.
  List<String> get attributions {
    final seen = <String>{};
    String credit(LayerDef d) {
      final a = shortAttribution(d.attribution);
      // The Protomaps layout is credited whatever the catalogue's own line says.
      return d.isBase && d.layout == 'protomaps-v4' && !a.contains('Protomaps') ? '$a · Protomaps' : a;
    }

    return [
      for (final u in uses)
        if (u.def.attribution.isNotEmpty && seen.add(credit(u.def))) credit(u.def),
    ];
  }

  /// A key that changes whenever the style has to be built again.
  String get styleKey => [
        for (final u in uses) '${u.def.id}:${u.opacity}',
        engine.ready ? 'ready' : 'wait',
        'pins-${pinStyle.name}',
        // The connection came back: the style is applied again with new source addresses, so blank tiles are asked for again.
        'net${engine.sourcesGeneration}',
        // The tile server was started again on a new port (iOS took the old one away while the app was in the back).
        'port${engine.port}',
        for (final l in engine.layers) l.styleSignature,
      ].join(',');

  /// The style JSON for the visible layers in [palette].
  Future<String> styleJson(MapPalette palette, String glyphsUrl, {Map<String, dynamic>? template, bool baseOnly = false}) {
    if (template != null) return _buildStyle(palette, glyphsUrl, template, baseOnly: baseOnly);
    final key = styleKey;
    if (_preparedStyleKey != key) {
      _preparedStyleKey = key;
      _preparedStyles.clear();
    }
    final variant = (palette, glyphsUrl, baseOnly);
    return _preparedStyles[variant] ??= _buildStyle(palette, glyphsUrl, null, baseOnly: baseOnly).catchError((Object error, StackTrace stack) {
      if (_preparedStyleKey == key) _preparedStyles.remove(variant);
      Error.throwWithStackTrace(error, stack);
    });
  }

  Future<String> _buildStyle(MapPalette palette, String glyphsUrl, Map<String, dynamic>? template, {required bool baseOnly}) async {
    final layers = baseOnly ? uses.where((u) => u.def.isBase).toList() : uses;
    final pins = pinStyle;
    final urls = {for (final u in layers) u.def.id: engine.tilesUrl(u.def.id)};
    final needsProtomaps = layers.any((u) => u.def.isBase && MapLayout.parse(u.def.raw['layout']) == MapLayout.protomapsV4);
    final templates = await Future.wait([
      template == null ? (_template ??= loadOmtTemplate().catchError((Object e, StackTrace stack) {
        _template = null;
        Error.throwWithStackTrace(e, stack);
      })) : Future.value(template),
      if (needsProtomaps) _protomapsTemplate ??= loadProtomapsTemplate().catchError((Object e, StackTrace stack) {
        _protomapsTemplate = null;
        Error.throwWithStackTrace(e, stack);
      }),
    ]);
    final style = buildMapStyle(
      palette: palette,
      omtTemplate: templates.first,
      protomapsTemplate: needsProtomaps ? templates.last : null,
      layers: layers,
      tilesUrl: (d) => urls[d.id]!,
      glyphsUrl: glyphsUrl,
      pinStyle: pins,
    );
    return jsonEncode(style);
  }

  // ---- camera and follow --------------------------------------------------------------------------------

  void setFollow(FollowMode m) {
    if (follow == m) return;
    follow = m;
    notifyListeners();
  }

  void requestDraw() {
    drawRequest = true;
    notifyListeners();
  }

  void clearDrawRequest() => drawRequest = false;

  // ---- asked for from off the map --------------------------------------------------------------------------

  /// An area asked to be shown on the map from off it (a region's Show on map, a layer's downloaded area): the shell brings the
  /// Maps tab ([asks]) and the map screen fits the map to it once its map is ready ([takeAreaAsk]). Null: none.
  GeoBounds? get areaAsk => _areaAsk;
  GeoBounds? _areaAsk;

  /// A layer of "Get more layers" tapped: the shell brings the Maps tab ([asks]) and the map screen opens the layer sheet at that
  /// layer's switch ([takeLayerAsk]). Null: none.
  String? get layerAsk => _layerAsk;
  String? _layerAsk;

  /// Counts the asks above, so the shell answers each one once.
  int get asks => _asks;
  int _asks = 0;

  /// The Maps tab with the map fitted to [area].
  void showAreaOnMap(GeoBounds area) {
    _areaAsk = area;
    _asks++;
    notifyListeners();
  }

  /// The Maps tab with the layer sheet open at layer [id].
  void showLayerOnMap(String id) {
    _layerAsk = id;
    _asks++;
    notifyListeners();
  }

  GeoBounds? takeAreaAsk() {
    final a = _areaAsk;
    _areaAsk = null;
    return a;
  }

  String? takeLayerAsk() {
    final l = _layerAsk;
    _layerAsk = null;
    return l;
  }

  void rememberCamera(double lat, double lon, double zoom) {
    savedCamera = SavedCamera(lat, lon, zoom);
    _save();
  }

  // ---- offline notice -----------------------------------------------------------------------------------

  /// Looks at what the map is showing and sets [notice] when a visible layer has no tiles here and there is
  /// no connection. Never a broken blank: the base colour stays and this says why.
  Future<void> checkCoverage(GeoBounds view, int zoom) async {
    final seq = ++_coverageSeq;
    await engine.refreshOnline();
    String? text;
    if (!engine.online) {
      final missing = <LayerDef>[];
      for (final u in uses) {
        if (u.def.kind == LayerKind.basemap || await engine.hasTiles(u.def.id, view, zoom)) continue;
        missing.add(u.def);
      }
      // The base map first: without it nothing else matters.
      if (uses.any((u) => u.def.kind == LayerKind.basemap) && !await _hasBase(view, zoom)) {
        text = uses.firstWhere((u) => u.def.isBase).def.missingNotice;
      } else if (missing.isNotEmpty) {
        text = _join(missing);
      }
    }
    if (seq != _coverageSeq) return;
    if (text != notice) {
      notice = text;
      notifyListeners();
    }
  }

  Future<bool> _hasBase(GeoBounds view, int zoom) async {
    for (final u in uses) {
      if (u.def.isBase) return engine.hasTiles(u.def.id, view, zoom);
    }
    return true;
  }

  static String _join(List<LayerDef> m) {
    if (m.length == 1) return m.first.missingNotice;
    final names = m.map((l) => l.title).toList();
    final list = names.length == 2 ? '${names[0]} and ${names[1]}' : '${names.sublist(0, names.length - 1).join(', ')} and ${names.last}';
    return '$list need a connection or a download here';
  }

  // ---- saving -------------------------------------------------------------------------------------------

  void _save() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 500), _write);
  }

  /// Writes the choices now (they are otherwise written a moment after the last change).
  Future<void> flush() async {
    _saveTimer?.cancel();
    await _write();
  }

  Future<void> _write() async {
    try {
      final fs = _fs;
      if (fs == null) return;
      await fs.writeStringAtomic(AppRoot.support, _name, jsonEncode({
        'enabled': _enabled.toList(),
        'opacity': _opacity,
        'definitions': _definitions,
        'seen': _seen.toList(),
        'pin_style': pinStyle.name,
        if (_voiceLevels.isNotEmpty) 'voice_guidance': voiceLevelsChosen,
        if (rallyNoticeSeen) 'rally_notice_seen': true,
        'recent_icons': recentIcons.ids,
        if (savedCamera != null)
          'camera': {'lat': savedCamera!.lat, 'lon': savedCamera!.lon, 'zoom': savedCamera!.zoom},
      }));
    } catch (_) {}
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    engine.removeListener(_onEngine);
    engine.dispose();
    super.dispose();
  }
}
