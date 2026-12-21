import 'dart:math' as math;
import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;

import '../../notebook/notebook_map.dart' show repeaterPinName;
import '../../notebook/pin_image.dart' show PinStyle, iconSizeByZoom, kIconZoomCurve, pinIconSize;
import '../../groups/groups_map_layers.dart';
import '../../roads/road_map_layers.dart';
import '../../theme.dart' show CacheThemeId, isFlatIconTheme;
import '../layers/layer_def.dart';
import '../palette/map_palette.dart';
import 'protomaps_layout.dart';

/// The map style generator. One generator and four palettes make every style the map shows:
///
///  * the base map is the OpenMapTiles-layout template (assets/map/omt_template.json, derived from
///    OpenFreeMap's Liberty style by tool/make_omt_template.py) whose colours are "@role" and are filled
///    from the palette;
///  * overlays (hillshade, contours with labels in feet, rasters, public lands, trails, MVUM) are built here
///    from their layer definition, with their colours from the same palette;
///  * the phone's position (accuracy circle, dot, heading marker) is a GeoJSON source the screen updates.
///
/// A base-map definition says which layout its tiles use (`layout`): OpenMapTiles (OpenFreeMap, the default)
/// or Protomaps v4 (protomaps_layout.dart). Both are filled from the same palette roles.

/// The source id the screen updates with the phone's position.
const String kPositionSource = 'cache-position';
const String kPositionAccuracyFill = 'position-accuracy-fill';
const String kPositionAccuracyLine = 'position-accuracy-line';
const String kPositionDot = 'position-dot';
const String kPositionHeading = 'position-heading';

/// The sources the screen updates with the route being looked at or followed, and with the chosen place and the search results.
const String kRouteSource = 'cache-route';
const String kPinSource = 'cache-pin';

/// The entries with a place of the notebooks shown on the map ("My layers"), one point each, with `entry` and `notebook` ids.
const String kNotebookSource = 'cache-notebook';
const String kRouteAlt = 'route-alt';
const String kRouteCasing = 'route-casing';
const String kRouteRoad = 'route-road';

/// The time labels of the routes (a small rounded label per route, its own map image: see route_time_image.dart).
const String kRouteTime = 'route-time';
const String kRouteFollow = 'route-follow';
const String kRouteOffroad = 'route-offroad';
const String kNotebookPins = 'notebook-pins';

/// The user's own map data that is not a notebook pin: repeater lists' repeaters and the lines and areas of files imported into
/// Places notebooks.
const String kUserSource = 'cache-user';

/// The outline of a tapped town or county (area_tap.dart): its fill, its white casing and its red line, drawn under the labels.
const String kAreaSource = 'cache-area';
const String kAreaFill = 'area-fill';
const String kAreaCasing = 'area-casing';
const String kAreaLine = 'area-line';
const String kUserAreas = 'user-areas';
const String kUserLines = 'user-lines';
const String kUserRepeaters = 'user-repeaters';

/// The markers of grouped icons (a disc with a count badge): one point per group, naming its picture (`img`) and its number (`gid`).
const String kStackSource = 'cache-stack';
const String kStackMarkers = 'stack-markers';

/// A distance being measured (the ring's Measure): its line and its points.
const String kLiveTrackSource = 'cache-track-live';
const String kSavedTrackSource = 'cache-tracks';
const String kLiveTrackLine = 'track-live-line';
const String kSavedTrackLine = 'track-saved-line';
const String kMeasureSource = 'cache-measure';
const String kMeasureLine = 'measure-line';
const String kMeasurePoints = 'measure-points';
const String kPinResults = 'pin-results';
const String kPinSelected = 'pin-selected';

/// The chosen place's pin and the search results' pins where the place is a notebook entry: its icon in the person's pin style
/// (the feature's `pin` names the image, as a notebook pin's does), in place of the plain dot of [kPinSelected] and [kPinResults],
/// which draw the features without one.
const String kPinSelectedIcon = 'pin-selected-icon';
const String kPinResultsIcon = 'pin-results-icon';

/// The name of the vehicle arrow's image (the car's arrow, VehicleArrow) the screen adds to the style.
const String kHeadingImage = 'position-heading';

/// The other routes' line while a route is chosen: the route colour at this opacity and width (points).
const double kRouteAltOpacity = 0.4;
const double kRouteAltWidth = 4;

/// The chosen place's pin (a route's destination while it is shown): its circle's radius and the edge around it, in points.
/// Whole numbers, so the style is written as it was.
const int kPinSelectedRadius = 11;
const int kPinSelectedEdge = 4;

/// The position dot: its circle's radius and the ring around it, in points.
const int kPositionDotRadius = 8;
const int kPositionDotEdge = 3;

/// How far the chosen place's pin and the position dot reach from their middle, in points, whatever the zoom.
const double kPinSelectedReach = kPinSelectedRadius + kPinSelectedEdge + 0.0;
const double kPositionDotReach = kPositionDotRadius + kPositionDotEdge + 0.0;

/// A visible layer and how opaque it is drawn.
class StyleLayerUse {
  const StyleLayerUse(this.def, [this.opacity = 1]);
  final LayerDef def;
  final double opacity;
}

/// The base-map template, from the app's assets.
Future<Map<String, dynamic>> loadOmtTemplate() async =>
    jsonDecode(await rootBundle.loadString('assets/map/omt_template.json')) as Map<String, dynamic>;

/// The layer ids an overlay adds to the style, in drawing order.
List<String> overlayLayerIds(LayerDef d) {
  switch (d.kind) {
    case LayerKind.basemap || LayerKind.elevation:
      return const [];
    // Ids carry a suffix so an overlay can never collide with a layer of the base map ("landcover").
    case LayerKind.hillshade:
      return ['${d.id}-shade'];
    case LayerKind.raster:
      return ['${d.id}-raster'];
    case LayerKind.contours:
      return ['${d.id}-minor', '${d.id}-index', '${d.id}-label'];
    case LayerKind.vector:
      return [
        for (final t in _vectorTags(d)) ...['$t-fill', '$t-casing', '$t-line'],
      ];
  }
}

/// One id prefix per vector tile layer of a definition (the definition's own id when it has just one).
List<String> _vectorTags(LayerDef d) {
  final sls = d.sourceLayers;
  if (sls.length <= 1) return [d.id];
  return [for (final sl in sls) '${d.id}-$sl'];
}

String sourceIdOf(LayerDef d) => 'src-${d.id}';

/// Builds the MapLibre style JSON for [palette] with the given visible [layers] (bottom first).
///
/// [tilesUrl] gives each layer's tile address (the local tile server's), [glyphsUrl] the folder of map
/// fonts shipped with the app (`.../{fontstack}/{range}.pbf`).
Map<String, dynamic> buildMapStyle({
  required MapPalette palette,
  required Map<String, dynamic> omtTemplate,
  Map<String, dynamic>? protomapsTemplate,
  required List<StyleLayerUse> layers,
  required String Function(LayerDef) tilesUrl,
  required String glyphsUrl,
  PinStyle? pinStyle,
}) {
  final sources = <String, dynamic>{};
  final basemap = layers.where((u) => u.def.kind == LayerKind.basemap).firstOrNull;
  final overlays = [for (final u in layers) if (u.def.kind != LayerKind.basemap) u];

  List<Map<String, dynamic>> base;
  var groundPrefix = 'tunnel_';
  var labelsId = 'waterway_line_label';
  if (basemap != null) {
    final src = sourceIdOf(basemap.def);
    sources[src] = _source(basemap.def, 'vector', tilesUrl(basemap.def), tileSize: null);
    if (MapLayout.parse(basemap.def.raw['layout']) == MapLayout.protomapsV4) {
      if (protomapsTemplate == null) throw ArgumentError('A Protomaps base map needs the Protomaps template');
      base = protomapsLayers(palette, protomapsTemplate, src, poiIconScale: pinIconSize());
      groundPrefix = protomapsGroundAt;
      labelsId = protomapsLabelsAt;
    } else {
      base = _baseLayers(palette, omtTemplate, src);
    }
  } else {
    base = [
      {
        'id': 'background',
        'type': 'background',
        'paint': {'background-color': palette.css('land')},
      }
    ];
  }

  final ground = <Map<String, dynamic>>[]; // under roads
  final above = <Map<String, dynamic>>[]; // over roads, under labels
  final top = <Map<String, dynamic>>[]; // over everything (contour labels)

  // Land areas first, then lines, so a trail is never hidden by a land fill.
  bool isArea(StyleLayerUse u) => u.def.kind == LayerKind.vector && u.def.styleRole == 'public_lands';
  final ordered = [...overlays.where(isArea), ...overlays.where((u) => !isArea(u))];
  for (final u in ordered) {
    final d = u.def;
    final src = sourceIdOf(d);
    switch (d.kind) {
      case LayerKind.basemap || LayerKind.elevation:
        break;
      case LayerKind.hillshade:
        sources[src] = _source(d, 'raster-dem', tilesUrl(d),
            tileSize: d.tileSize, encoding: d.encoding.isNotEmpty ? d.encoding : (d.raw['encoding'] as String? ?? 'terrarium'));
        ground.add(_hillshade(palette, d, src, u.opacity));
      case LayerKind.raster:
        sources[src] = _source(d, 'raster', tilesUrl(d), tileSize: d.tileSize);
        ground.add({
          'id': '${d.id}-raster',
          'type': 'raster',
          'source': src,
          'paint': {'raster-opacity': u.opacity},
        });
      case LayerKind.contours:
        sources[src] = _source(d, 'vector', tilesUrl(d), tileSize: null);
        final c = _contours(palette, d, src, u.opacity);
        above.addAll(c.take(2));
        top.add(c.last);
      case LayerKind.vector:
        sources[src] = _source(d, 'vector', tilesUrl(d), tileSize: null);
        above.addAll(_vectorOverlay(palette, d, src, u.opacity));
    }
  }

  // The tapped area's outline: above the roads and buildings, under the labels ("Twin Falls" stays readable).
  sources[kAreaSource] = {
    'type': 'geojson',
    'data': {'type': 'FeatureCollection', 'features': <Object>[]},
  };
  above.addAll(_areaLayers(palette));

  final groundAt = base.indexWhere((l) => (l['id'] as String).startsWith(groundPrefix));
  final labelAt = base.indexWhere((l) => l['id'] == labelsId);
  final List<Map<String, dynamic>> all;
  if (basemap == null) {
    all = [...base, ...ground, ...above, ...top];
  } else {
    final g = groundAt < 0 ? base.length : groundAt;
    final l = labelAt < 0 ? base.length : labelAt;
    all = [...base.sublist(0, g), ...ground, ...base.sublist(g, l), ...above, ...base.sublist(l), ...top];
  }

  sources[kPositionSource] = {
    'type': 'geojson',
    'data': {'type': 'FeatureCollection', 'features': <Object>[]},
  };
  sources[kRouteSource] = {
    'type': 'geojson',
    'data': {'type': 'FeatureCollection', 'features': <Object>[]},
  };
  sources[kPinSource] = {
    'type': 'geojson',
    'data': {'type': 'FeatureCollection', 'features': <Object>[]},
  };
  sources[kNotebookSource] = {
    'type': 'geojson',
    'data': {'type': 'FeatureCollection', 'features': <Object>[]},
  };
  sources[kUserSource] = {
    'type': 'geojson',
    'data': {'type': 'FeatureCollection', 'features': <Object>[]},
  };
  for (final source in [kSavedTrackSource, kLiveTrackSource]) {
    sources[source] = {'type': 'geojson', 'data': {'type': 'FeatureCollection', 'features': <Object>[]} };
  }
  sources[kMeasureSource] = {
    'type': 'geojson',
    'data': {'type': 'FeatureCollection', 'features': <Object>[]},
  };
  // Road events (closures, crashes, work zones) from what the sources stored: above every base-map layer, under the route and the pins.
  sources[kRoadEventSource] = {
    'type': 'geojson',
    'data': {'type': 'FeatureCollection', 'features': <Object>[]},
  };
  sources[kGroupMembersSource] = {
    'type': 'geojson',
    'data': {'type': 'FeatureCollection', 'features': <Object>[]},
  };
  sources[kStackSource] = {
    'type': 'geojson',
    'data': {'type': 'FeatureCollection', 'features': <Object>[]},
  };
  // Road-event icons and a repeater list's icons take part in symbol collision with the place names, and a name wins: they are put just
  // under the first place-name layer (MapLibre places the layers from the top of the style down, so a layer above gets its place first),
  // above the public places' chips. The order, first placed first: place names, repeaters, road events, public places. Everything else
  // (the person's own pins, the route, the destination, the position) stays on top and is always drawn.
  final routeLayers = _routeLayers(palette, pinStyle);
  // The markers of grouped icons go with them, above the repeaters (they stand in for the members, which are filtered out), always drawn.
  final under = [
    ...roadEventLayers(palette).where((l) => l['id'] == kRoadEventChips),
    ...routeLayers.where((l) => l['id'] == kUserRepeaters && l['type'] == 'symbol'),
    _stackLayer(),
  ];
  final nameAt = all.indexWhere((l) => _placeNameLayers.contains(l['id']));
  if (nameAt >= 0) {
    all.insertAll(nameAt, under);
    all.addAll([...roadEventLayers(palette).where((l) => l['id'] != kRoadEventChips), ...routeLayers.where((l) => !under.contains(l))]);
  } else {
    all.addAll(roadEventLayers(palette));
    all.addAll(routeLayers);
  }
  all.addAll(groupMemberLayers(dark: palette.id == CacheThemeId.dark || palette.id == CacheThemeId.tactical));
  all.addAll(_positionLayers(palette));

  return {
    'version': 8,
    'name': 'Cache ${palette.id.name}',
    'glyphs': glyphsUrl,
    // No fades. The phone's arrow is a symbol, and the position source changes many times a second while guiding: on Android each
    // change can make it a new symbol, which MapLibre fades in over its transition (300 ms by default; placement.cpp,
    // symbolFadeChange), so the arrow was drawn faint most of the time. Labels then appear at once instead of fading in.
    'transition': {'duration': 0, 'delay': 0},
    'sources': sources,
    'layers': all,
  };
}

Map<String, dynamic> _source(LayerDef d, String type, String tiles, {int? tileSize, String? encoding}) => {
      'type': type,
      'tiles': [tiles],
      'minzoom': d.minZoom,
      'maxzoom': d.maxZoom,
      'tileSize': ?tileSize,
      'encoding': ?encoding,
      if (d.attribution.isNotEmpty) 'attribution': d.attribution,
    };

/// The template with every "@role" replaced by the palette's colour and its source set to [src].
List<Map<String, dynamic>> _baseLayers(MapPalette p, Map<String, dynamic> template, String src) {
  Object? fill(Object? v) {
    if (v is String && v.startsWith('@')) return p.css(v.substring(1));
    if (v is List) return [for (final e in v) fill(e)];
    if (v is Map) return <String, dynamic>{for (final e in v.entries) e.key as String: fill(e.value)};
    return v;
  }

  return [
    for (final l in template['layers'] as List)
      () {
        final m = fill(l) as Map<String, dynamic>;
        if (m.containsKey('source')) m['source'] = src;
        return m;
      }()
  ];
}

Map<String, dynamic> _hillshade(MapPalette p, LayerDef d, String src, double o) => {
      'id': '${d.id}-shade',
      'type': 'hillshade',
      'source': src,
      'paint': {
        'hillshade-shadow-color': p.css('hillshadeShadow', opacity: o),
        'hillshade-highlight-color': p.css('hillshadeHighlight', opacity: o),
        'hillshade-accent-color': p.css('hillshadeAccent', opacity: o),
        'hillshade-exaggeration': 0.5,
        'hillshade-illumination-direction': 335,
      },
    };

/// Minor lines, index lines, and the index lines' labels in feet. Returns [minor, index, label].
List<Map<String, dynamic>> _contours(MapPalette p, LayerDef d, String src, double o) {
  final sl = d.sourceLayers.isEmpty ? 'contours' : d.sourceLayers.first;
  return [
    {
      'id': '${d.id}-minor',
      'type': 'line',
      'source': src,
      'source-layer': sl,
      'minzoom': 11,
      'filter': ['<', ['to-number', ['get', 'level'], 0], 1],
      'layout': {'line-join': 'round'},
      'paint': {
        'line-color': p.css('contour'),
        'line-opacity': o,
        'line-width': ['interpolate', ['linear'], ['zoom'], 11, 0.4, 16, 1.0],
      },
    },
    {
      'id': '${d.id}-index',
      'type': 'line',
      'source': src,
      'source-layer': sl,
      'minzoom': 9,
      'filter': ['>=', ['to-number', ['get', 'level'], 0], 1],
      'layout': {'line-join': 'round'},
      'paint': {
        'line-color': p.css('contourIndex'),
        'line-opacity': o,
        'line-width': ['interpolate', ['linear'], ['zoom'], 9, 0.5, 16, 1.8],
      },
    },
    {
      'id': '${d.id}-label',
      'type': 'symbol',
      'source': src,
      'source-layer': sl,
      'minzoom': 12,
      'filter': ['>=', ['to-number', ['get', 'level'], 0], 1],
      'layout': {
        'symbol-placement': 'line',
        'symbol-spacing': 320,
        // The core's contour tiles carry `ele` in feet already.
        'text-field': [
          'concat',
          ['to-string', ['round', ['to-number', ['get', 'ele'], 0]]],
          ' ft'
        ],
        'text-font': ['NotoSans-Regular'],
        'text-size': 11,
        'text-max-angle': 30,
      },
      'paint': {
        'text-color': p.css('contourLabel'),
        'text-halo-color': p.css('labelHalo'),
        'text-halo-width': 1.5,
        'text-opacity': o,
      },
    },
  ];
}

/// Which palette roles a vector layer uses, by its style role (see kStyleRoles).
({String fill, String line}) _roleColors(String styleRole) => switch (styleRole) {
      'mvum' => (fill: 'publicLandsFill', line: 'mvum'),
      'blm_routes' => (fill: 'publicLandsFill', line: 'blm'),
      'trails' => (fill: 'publicLandsFill', line: 'trail'),
      _ => (fill: 'publicLandsFill', line: 'publicLandsLine'),
    };

List<Map<String, dynamic>> _vectorOverlay(MapPalette p, LayerDef d, String src, double o) {
  final colors = _roleColors(d.styleRole);
  final dash = switch (d.styleRole) {
    'trails' => [2.0, 1.2],
    'blm_routes' => [4.0, 2.0],
    _ => null,
  };
  final sls = d.sourceLayers.isEmpty ? [''] : d.sourceLayers;
  final tags = _vectorTags(d);
  const polygon = ['==', ['geometry-type'], 'Polygon'];
  const line = ['==', ['geometry-type'], 'LineString'];
  return [
    for (var i = 0; i < sls.length; i++) ...[
      () {
        final base = {'source': src, if (sls[i].isNotEmpty) 'source-layer': sls[i]};
        return <Map<String, dynamic>>[
          // Areas (public lands): a tint and an outline.
          {
            'id': '${tags[i]}-fill',
            'type': 'fill',
            ...base,
            'filter': polygon,
            'paint': {'fill-color': p.css(colors.fill), 'fill-opacity': o},
          },
          // Routes: a pale casing under the line so it reads on any ground.
          {
            'id': '${tags[i]}-casing',
            'type': 'line',
            ...base,
            'minzoom': 8,
            'filter': line,
            'layout': {'line-cap': 'round', 'line-join': 'round'},
            'paint': {
              'line-color': p.css('labelHalo'),
              'line-opacity': o,
              'line-width': ['interpolate', ['linear'], ['zoom'], 8, 1.2, 16, 4.5],
            },
          },
          // The line itself (and the outline of an area).
          {
            'id': '${tags[i]}-line',
            'type': 'line',
            ...base,
            'layout': {'line-cap': dash == null ? 'round' : 'butt', 'line-join': 'round'},
            'paint': {
              'line-color': p.css(colors.line),
              'line-opacity': o,
              'line-width': ['interpolate', ['linear'], ['zoom'], 4, 0.4, 8, 0.8, 16, 2.6],
              'line-dasharray': ?dash,
            },
          },
        ];
      }()
    ].expand((l) => l),
  ];
}

/// The route: the other routes in grey, then the chosen one with an outline, drawn solid on roads, dashed over open ground
/// and dotted along a trail; and the pins (search results small, the chosen place large).
/// The outline of a tapped area: the selection red (role `pin`) with a white casing (role `routeCasing`) under it, and a light fill of
/// the same red. The fill's fade (gone once you are zoomed well inside the area) is set per tap, from the area's size.
List<Map<String, dynamic>> _areaLayers(MapPalette p) => [
      {
        'id': kAreaFill,
        'type': 'fill',
        'source': kAreaSource,
        'paint': {'fill-color': p.css('pin'), 'fill-opacity': p.id == CacheThemeId.tactical ? 0.10 : 0.08},
      },
      {
        'id': kAreaCasing,
        'type': 'line',
        'source': kAreaSource,
        'layout': {'line-join': 'round'},
        'paint': {'line-color': p.css('routeCasing'), 'line-width': 6, 'line-opacity': 0.9},
      },
      {
        'id': kAreaLine,
        'type': 'line',
        'source': kAreaSource,
        'layout': {'line-join': 'round'},
        'paint': {'line-color': p.css('pin'), 'line-width': 3},
      },
    ];

/// The filter of the repeaters layer: the points, without the repeaters in [grouped] (their `key` values): a group marker stands for those.
List<Object> userRepeatersFilter([Iterable<String> grouped = const []]) => [
      'all',
      ['==', ['geometry-type'], 'Point'],
      if (grouped.isNotEmpty) ['!', ['in', ['get', 'key'], ['literal', grouped.toList()]]],
    ];

/// The filter of the notebook pins' symbol layer: the pins that have an image, without the entries in [grouped] (their `entry` values):
/// a group marker stands for those (only a repeater notebook's pins are ever grouped).
List<Object> notebookPinsFilter([Iterable<String> grouped = const []]) => [
      'all',
      ['has', 'pin'],
      if (grouped.isNotEmpty) ['!', ['in', ['get', 'entry'], ['literal', grouped.toList()]]],
    ];

/// The markers of grouped icons: the picture the group names, never smaller than 0.75 of full size so the badge can be read.
Map<String, dynamic> _stackLayer() => {
      'id': kStackMarkers,
      'type': 'symbol',
      'source': kStackSource,
      'layout': {
        'icon-image': ['get', 'img'],
        'icon-size': [
          'interpolate',
          ['linear'],
          ['zoom'],
          for (final (z, m) in kIconZoomCurve) ...[z, math.max(0.75, m) * pinIconSize()],
        ],
        'icon-anchor': 'center',
        'icon-allow-overlap': true,
        'icon-ignore-placement': true,
      },
    };

/// The first place-name layer of each base map layout (Protomaps, OpenMapTiles).
const Set<String> _placeNameLayers = {'places_subplace', 'label_other'};

List<Map<String, dynamic>> _routeLayers(MapPalette p, PinStyle? pinStyle) => [
      for (final (source, id, live) in [
        (kSavedTrackSource, kSavedTrackLine, false),
        (kLiveTrackSource, kLiveTrackLine, true),
      ]) ...[
        {
          'id': '$id-casing',
          'type': 'line',
          'source': source,
          'layout': {'line-cap': 'round', 'line-join': 'round'},
          'paint': {'line-color': p.css('routeCasing'), 'line-width': live ? 7 : 5.5},
        },
        {
          'id': id,
          'type': 'line',
          'source': source,
          'layout': {'line-cap': 'round', 'line-join': 'round'},
          'paint': {'line-color': live ? '#e45749' : '#7964ce', 'line-width': live ? 4.5 : 3.5},
        },
      ],
      {
        'id': kRouteAlt,
        'type': 'line',
        'source': kRouteSource,
        'filter': ['==', ['get', 'alt'], true],
        'layout': {'line-cap': 'round', 'line-join': 'round'},
        // The other routes: the route colour, faded and thinner, under the chosen route's casing and line.
        'paint': {'line-color': p.css('route'), 'line-width': kRouteAltWidth, 'line-opacity': kRouteAltOpacity},
      },
      {
        'id': kRouteCasing,
        'type': 'line',
        'source': kRouteSource,
        'filter': ['==', ['get', 'alt'], false],
        'layout': {'line-cap': 'round', 'line-join': 'round'},
        'paint': {'line-color': p.css('routeCasing'), 'line-width': 10},
      },
      {
        'id': kRouteRoad,
        'type': 'line',
        'source': kRouteSource,
        'filter': ['all', ['==', ['get', 'alt'], false], ['==', ['get', 'kind'], 'road']],
        'layout': {'line-cap': 'round', 'line-join': 'round'},
        'paint': {'line-color': p.css('route'), 'line-width': 6},
      },
      {
        'id': kRouteFollow,
        'type': 'line',
        'source': kRouteSource,
        'filter': ['all', ['==', ['get', 'alt'], false], ['==', ['get', 'kind'], 'follow']],
        'layout': {'line-cap': 'butt', 'line-join': 'round'},
        'paint': {'line-color': p.css('routeOffroad'), 'line-width': 6, 'line-dasharray': [1, 1]},
      },
      {
        'id': kRouteOffroad,
        'type': 'line',
        'source': kRouteSource,
        'filter': ['all', ['==', ['get', 'alt'], false], ['==', ['get', 'kind'], 'offroad']],
        'layout': {'line-cap': 'butt', 'line-join': 'round'},
        'paint': {'line-color': p.css('routeOffroad'), 'line-width': 6, 'line-dasharray': [2, 1.2]},
      },
      {
        'id': kRouteTime,
        'type': 'symbol',
        'source': kRouteSource,
        'filter': ['all', ['==', ['geometry-type'], 'Point'], ['has', 'img']],
        'layout': {
          'icon-image': ['get', 'img'],
          'icon-size': pinIconSize(),
          'icon-anchor': 'center',
          'icon-allow-overlap': true,
          'icon-ignore-placement': true,
          // The chosen route's label is drawn last, on top.
          'symbol-sort-key': ['case', ['get', 'sel'], 1, 0],
        },
      },
      {
        'id': kUserAreas,
        'type': 'fill',
        'source': kUserSource,
        'filter': ['==', ['geometry-type'], 'Polygon'],
        'paint': {'fill-color': p.css('routeOffroad'), 'fill-opacity': 0.18, 'fill-outline-color': p.css('routeOffroad')},
      },
      {
        'id': kUserLines,
        'type': 'line',
        'source': kUserSource,
        'filter': ['==', ['geometry-type'], 'LineString'],
        'layout': {'line-cap': 'round', 'line-join': 'round'},
        'paint': {'line-color': p.css('routeOffroad'), 'line-width': 3, 'line-dasharray': [2, 1]},
      },
      if (pinStyle == null)
        {
          'id': kUserRepeaters,
          'type': 'circle',
          'source': kUserSource,
          'filter': ['==', ['geometry-type'], 'Point'],
          'paint': {'circle-radius': 5, 'circle-color': p.css('routeCasing'), 'circle-stroke-width': 2, 'circle-stroke-color': p.css('route')},
        }
      else
        // A repeater list's repeaters: the radio tower in the person's pin style.
        {
          'id': kUserRepeaters,
          'type': 'symbol',
          'source': kUserSource,
          'filter': userRepeatersFilter(),
          'layout': {
            'icon-image': repeaterPinName(pinStyle, tactical: p.id == CacheThemeId.tactical, flat: isFlatIconTheme(p.id)),
            'icon-size': iconSizeByZoom(pinIconSize()),
            'icon-anchor': pinStyle == PinStyle.teardrop ? 'bottom' : 'center',
            // Takes part in collision and gives way to a town's name (see [_underPlaceNames]); a notebook's own pins below do not.
            'icon-allow-overlap': false,
            'icon-ignore-placement': false,
            'icon-padding': 2,
          },
        },
      if (pinStyle == null)
        {
          'id': kNotebookPins,
          'type': 'circle',
          'source': kNotebookSource,
          'paint': {
            'circle-radius': 6,
            'circle-color': p.css('routeCasing'),
            'circle-stroke-width': 3,
            // A place's own marker colour (Places notebooks), else the pin colour.
            'circle-stroke-color': ['to-color', ['get', 'color'], p.css('pin')],
          },
        }
      else
        // A notebook's places with their icon: one image per style, icon and colour (named in the feature's `pin`, see
        // notebook_map.dart), drawn at the size that makes it its points on this kind of map (pinIconSize, pin_image.dart). The
        // teardrop's point is the bottom of its image.
        {
          'id': kNotebookPins,
          'type': 'symbol',
          'source': kNotebookSource,
          'filter': notebookPinsFilter(),
          'layout': {
            'icon-image': ['get', 'pin'],
            'icon-size': iconSizeByZoom(pinIconSize()),
            'icon-anchor': pinStyle == PinStyle.teardrop ? 'bottom' : 'center',
            'icon-allow-overlap': true,
            'icon-ignore-placement': true,
          },
        },
      {
        'id': kMeasureLine,
        'type': 'line',
        'source': kMeasureSource,
        'filter': ['==', ['geometry-type'], 'LineString'],
        'layout': {'line-cap': 'round', 'line-join': 'round'},
        'paint': {'line-color': p.css('route'), 'line-width': 3, 'line-dasharray': [3, 1.5]},
      },
      {
        'id': kMeasurePoints,
        'type': 'circle',
        'source': kMeasureSource,
        'filter': ['==', ['geometry-type'], 'Point'],
        'paint': {'circle-radius': 5, 'circle-color': p.css('route'), 'circle-stroke-width': 2, 'circle-stroke-color': p.css('routeCasing')},
      },
      {
        'id': kPinResults,
        'type': 'circle',
        'source': kPinSource,
        'filter': ['all', ['==', ['get', 'role'], 'result'], ['!', ['has', 'pin']]],
        'paint': {
          'circle-radius': 7,
          'circle-color': p.css('pin'),
          'circle-stroke-width': 2,
          'circle-stroke-color': p.css('routeCasing'),
        },
      },
      {
        'id': kPinSelected,
        'type': 'circle',
        'source': kPinSource,
        'filter': ['all', ['==', ['get', 'role'], 'selected'], ['!', ['has', 'pin']]],
        'paint': {
          'circle-radius': kPinSelectedRadius,
          'circle-color': p.css('pin'),
          'circle-stroke-width': kPinSelectedEdge,
          'circle-stroke-color': p.css('routeCasing'),
        },
      },
      if (pinStyle != null)
        for (final (id, role) in [(kPinResultsIcon, 'result'), (kPinSelectedIcon, 'selected')])
          {
            'id': id,
            'type': 'symbol',
            'source': kPinSource,
            'filter': ['all', ['==', ['get', 'role'], role], ['has', 'pin']],
            'layout': {
              'icon-image': ['get', 'pin'],
              'icon-size': iconSizeByZoom(pinIconSize()),
              'icon-anchor': pinStyle == PinStyle.teardrop ? 'bottom' : 'center',
              'icon-allow-overlap': true,
              'icon-ignore-placement': true,
            },
          },
    ];

List<Map<String, dynamic>> _positionLayers(MapPalette p) => [
      {
        'id': kPositionAccuracyFill,
        'type': 'fill',
        'source': kPositionSource,
        'filter': ['==', ['geometry-type'], 'Polygon'],
        'paint': {'fill-color': p.css('positionAccuracy')},
      },
      {
        'id': kPositionAccuracyLine,
        'type': 'line',
        'source': kPositionSource,
        'filter': ['==', ['geometry-type'], 'Polygon'],
        'paint': {'line-color': p.css('position'), 'line-opacity': 0.5, 'line-width': 1},
      },
      {
        'id': kPositionDot,
        'type': 'circle',
        'source': kPositionSource,
        // The dot only while no heading was ever known: once there is one, the arrow (kPositionHeading) is the marker, as the car's.
        'filter': ['all', ['==', ['geometry-type'], 'Point'], ['!', ['has', 'heading']]],
        'paint': {
          'circle-radius': kPositionDotRadius,
          'circle-color': p.css('position'),
          'circle-stroke-width': kPositionDotEdge,
          'circle-stroke-color': p.css('positionRing'),
          'circle-pitch-alignment': 'map',
        },
      },
      {
        'id': kPositionHeading,
        'type': 'symbol',
        'source': kPositionSource,
        'filter': ['all', ['==', ['geometry-type'], 'Point'], ['has', 'heading']],
        'layout': {
          'icon-image': kHeadingImage,
          'icon-rotate': ['get', 'heading'],
          'icon-rotation-alignment': 'map',
          'icon-allow-overlap': true,
          'icon-ignore-placement': true,
        },
      },
    ];

/// All layer ids [buildMapStyle] produces for these inputs (for tests and for the screen's opacity changes).
List<String> expectedLayerIds(Map<String, dynamic> omtTemplate, List<StyleLayerUse> layers,
    {Map<String, dynamic>? protomapsTemplate}) {
  final base = layers.where((u) => u.def.kind == LayerKind.basemap).firstOrNull;
  final template =
      base != null && MapLayout.parse(base.def.raw['layout']) == MapLayout.protomapsV4 ? protomapsTemplate! : omtTemplate;
  return [
    if (base != null) for (final l in template['layers'] as List) (l as Map)['id'] as String else 'background',
    if (base != null && protomapsTemplate != null && identical(template, protomapsTemplate)) ...poiLayerIds,
    for (final u in layers) ...overlayLayerIds(u.def),
    kRoadEventCasing,
    kRoadEventClosure,
    kRoadEventWork,
    kRoadEventDetour,
    kRoadEventSelected,
    kRoadEventChips,
    '$kSavedTrackLine-casing',
    kSavedTrackLine,
    '$kLiveTrackLine-casing',
    kLiveTrackLine,
    kRouteAlt,
    kRouteCasing,
    kRouteRoad,
    kRouteFollow,
    kRouteOffroad,
    kRouteTime,
    kAreaFill,
    kAreaCasing,
    kAreaLine,
    kUserAreas,
    kUserLines,
    kUserRepeaters,
    kStackMarkers,
    kNotebookPins,
    kMeasureLine,
    kMeasurePoints,
    kPinResults,
    kPinSelected,
    kGroupAreaFill,
    kGroupAreaLine,
    kGroupDots,
    kGroupInitials,
    kGroupLabels,
    kPositionAccuracyFill,
    kPositionAccuracyLine,
    kPositionDot,
    kPositionHeading,
  ];
}
