import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:cache_search/cache_search.dart' show GeoPoint, MapPlace, MapRoute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:maplibre_gl/maplibre_gl.dart';

import '../desktop/desktop.dart' show isLinuxDesktop;
import '../groups/groups_map_layers.dart';
import '../groups/groups_map_state.dart';
import '../groups/groups_map_ui.dart';
import '../location/coords.dart';
import '../linux_ui.dart';
import '../location/location_service.dart';
import '../tracks/track_map.dart';
import '../tracks/track_model.dart';
import '../tracks/track_recorder.dart';
import '../tracks/pace_counter.dart';
import '../tracks/pace_controls.dart';
import '../tracks/track_strip.dart';
import '../location/location_web_ui.dart';
import '../location/position_source.dart';
import '../maps/geo.dart';
import '../maps/maps_state.dart';
import '../maps/area_tap.dart';
import '../maps/map_hover.dart';
import '../maps/map_tap.dart';
import '../maps/layers/layer_def.dart' show LayerKind;
import '../maps/palette/map_palette.dart';
import '../maps/poi_chips.dart';
import '../maps/style/protomaps_layout.dart' show poiFilterAfterChips, poiLayerIds;
import '../maps/style/style_generator.dart';
import '../maps/ui/area_draw.dart';
import '../maps/stack/icon_groups.dart';
import '../maps/stack/stack_fan.dart';
import '../maps/stack/stack_images.dart';
import '../regions/area_lookup.dart' show AreaFetcher, AreaHit, AreaSource, pointInGeometry;
import '../regions/region_catalogue.dart';
import '../regions/ui/region_actions.dart';
import '../regions/ui/first_area_offer.dart';
import '../maps/ui/layer_sheet.dart';
import '../maps/web/map_mouse.dart' show listenMapHover, setMapCursor;
import '../maps/ui/map_assets.dart';
import '../maps/ui/map_mouse_ring.dart';
import '../maps/ui/map_pointer_gate.dart';
import '../maps/ui/vehicle_arrow.dart';
import '../platform.dart' as plat;
import '../maps/ui/map_widgets.dart';
import '../platform/app_log.dart' show LogLevel, appLog, logError, logInfo;
import '../platform/phone_window.dart';
import '../maps/measure.dart';
import '../maps/ui/ring_menu.dart';
import '../maps/user_layers.dart';
import '../notebook/places.dart' show distanceM;
import '../roads/road_chips.dart';
import '../roads/road_event.dart' show RoadEventKind;
import '../roads/road_event_card.dart';
import '../roads/road_events_state.dart';
import '../roads/road_map_layers.dart';
import '../nav/elevation/route_elevation.dart';
import '../nav/point_facts/point_facts.dart';
import '../nav/guidance_camera.dart';
import '../nav/overview/overview_camera.dart';
import '../nav/overview/route_overview.dart';
import '../nav/overview/route_snapshotter.dart';
import '../car/phone_drive.dart';
import '../nav/ui/drive_screen.dart';
import '../nav/ui/elevation_dock.dart';
import '../nav/ui/elevation_panel.dart';
import '../nav/nav_geojson.dart';
import '../maps/ui/route_time_image.dart';
import '../notebook/map_icons.dart';
import '../notebook/notebook_map.dart';
import '../notebook/pin_image.dart';
import '../notebook/place_style.dart';
import '../notebook/notebook_model.dart';
import '../notebook/notebook_state.dart';
import '../notebook/notebook_text.dart';
import '../nav/nav_state.dart';
import '../nav/route_choices.dart' show RouteChoiceSurface;
import '../nav/ui/guidance_panels.dart';
import '../browse/place_about.dart';
import '../layout/adaptive.dart' show kMapSideWidth, kSideCardWidth, showFittedSheet;
import '../nav/ui/place_card.dart';
import '../maps/ui/repeater_card.dart';
import '../nav/ui/route_panel.dart';
import '../nav/ui/route_steps.dart';
import '../nav/ui/search_panel.dart';
import '../maps/ui/map_overlay.dart';
import '../regions/regions_state.dart';
import '../theme.dart';

/// The room left above a route fitted into view (the search bar or the directions header, and the position under it).
const double kRouteFitTop = 120;

/// The room left between a fitted route and an edge of the map that nothing covers.
const double kRouteFitSide = 48;

/// The room left between a fitted route and what covers the map's foot or one of its sides.
const double kRouteFitGap = 16;

/// The room left between a fitted route and a bare edge of the map on a phone (an edge with nothing over the map beside it):
/// wider than beside a cover, so the dots at the route's ends are not hard against the edge of the screen.
const double kRouteFitBareEdge = 32;

/// The least height or width a fitted route is given: a larger cover would leave the map no room (it then does not move at
/// all), so the route's end goes under the cover instead.
const double kRouteFitLeast = 48;

/// The room to leave around a route fitted into view on a map of [map] points from [kSideCardWidth] wide, where the panel is
/// in a column on the left (a phone has two free rectangles to choose from: [routeFitRect]), so that the route ends clear of
/// what covers the map, as laid out:
/// - [coveredFoot]: what the scale, the credits and, on a phone, the panel cover of the map's foot (with Off-road chosen the
///   panel is taller than with Drive). Null (they are not shown, or not laid out yet): half the [screen], at most 420.
/// - [coveredLeft]: how far the column on the left reaches (from [kSideCardWidth] wide the panel is there, not at the foot).
///   Null: there is no such column.
/// - [coveredRight]: how far in from the right the map's buttons reach (Layers, Find me). Null: they are not shown.
/// The top is [kRouteFitTop] whatever is there.
EdgeInsets routeFitPadding({required Size screen, required Size map, double? coveredFoot, double? coveredLeft, double? coveredRight}) {
  final right = coveredRight == null ? kRouteFitSide : math.max(kRouteFitSide, math.min(coveredRight + kRouteFitGap, map.width - kRouteFitSide - kRouteFitLeast));
  final left = coveredLeft == null ? kRouteFitSide : math.max(kRouteFitSide, math.min(coveredLeft + kRouteFitGap, map.width - right - kRouteFitLeast));
  final bottom = coveredFoot == null ? math.min(screen.height * 0.5, 420.0) : math.max(0.0, math.min(coveredFoot + kRouteFitGap, map.height - kRouteFitTop - kRouteFitLeast));
  return EdgeInsets.fromLTRB(left, kRouteFitTop, right, bottom);
}

/// What is laid out over the map on a phone, each as its box in the map's own points, or null when it is not shown: the
/// [header] (the directions header), the position [chip] under it on the left, the map's [buttons] under it on the right, and
/// at the foot the [scale], the [credits] under it and the [panel] under them.
class MapCovers {
  const MapCovers({this.header, this.chip, this.buttons, this.scale, this.credits, this.panel});

  final Rect? header;
  final Rect? chip;
  final Rect? buttons;
  final Rect? scale;
  final Rect? credits;
  final Rect? panel;

  /// Nothing is laid out over the map (or nothing has been laid out yet).
  bool get isEmpty => header == null && chip == null && buttons == null && scale == null && credits == null && panel == null;
}

/// The two free rectangles of a [map] on a phone with [covers] over it, each less [kRouteFitGap] on a side where something is
/// over the map and [kRouteFitBareEdge] on a side that is the map's own bare edge:
/// - the strip: the map's whole width, below the position chip and the buttons (below the header when neither is shown) and
///   above the scale, the credits and the panel;
/// - the column: between the chip's right edge and the buttons' left edge, from the header's lower edge down to what is at the
///   foot there: the credits, or the panel when the credits do not reach that far across (the scale is beside the column).
/// A piece that is not shown takes no room, so its rectangle grows. A rectangle with no room comes out with no width or height
/// (or less): see [routeFitRect].
(Rect strip, Rect column) freeMapRects(Size map, MapCovers covers) {
  final headerFoot = covers.header?.bottom ?? 0.0;
  double? lowest(List<Rect?> boxes) {
    double? y;
    for (final b in boxes) {
      if (b != null && (y == null || b.bottom > y)) y = b.bottom;
    }
    return y;
  }

  // The top of what is at the map's foot, among the pieces [reaches] says are in the way.
  double footTop(bool Function(Rect box) reaches) {
    var y = map.height;
    for (final b in [covers.scale, covers.credits, covers.panel]) {
      if (b != null && reaches(b) && b.top < y) y = b.top;
    }
    return y;
  }

  // A rectangle less the room kept on each side: the gap beside a cover, more at the map's own edge.
  Rect within(Rect r) => Rect.fromLTRB(
        r.left + (r.left > 0 ? kRouteFitGap : kRouteFitBareEdge),
        r.top + (r.top > 0 ? kRouteFitGap : kRouteFitBareEdge),
        r.right - (r.right < map.width ? kRouteFitGap : kRouteFitBareEdge),
        r.bottom - (r.bottom < map.height ? kRouteFitGap : kRouteFitBareEdge),
      );

  final strip = Rect.fromLTRB(0, lowest([covers.chip, covers.buttons]) ?? headerFoot, map.width, footTop((_) => true));
  final left = covers.chip?.right ?? 0.0, right = covers.buttons?.left ?? map.width;
  final column = Rect.fromLTRB(left, headerFoot, right, footTop((b) => b.right + kRouteFitGap > left && b.left - kRouteFitGap < right));
  return (within(strip), within(column));
}

/// The rectangle of a [map] on a phone that a route is fitted into: the one of the two free rectangles ([freeMapRects]) that
/// shows the route larger, where [spanX] and [spanY] are the width and height of the route's bounding box in web mercator (in
/// any one unit). A tall route takes the column, a wide one the strip. Nothing of the route is then under the header, the
/// position chip, the buttons, the scale, the credits or the panel.
///
/// With no room in either (a panel that leaves the map next to nothing), the better one is grown to [kRouteFitLeast] each
/// way, down and to the right: the map must have some room to fit a route into or it does not move at all, so the route's end
/// goes under what is there.
Rect routeFitRect({required Size map, required MapCovers covers, required double spanX, required double spanY}) {
  final (strip, column) = freeMapRects(map, covers);
  // How large a rectangle shows the route: points for each unit of its bounding box (none, with no room).
  double shown(Rect r) => r.width <= 0 || r.height <= 0 ? 0 : math.min(r.width / math.max(spanX, 1e-12), r.height / math.max(spanY, 1e-12));
  final best = shown(column) > shown(strip) ? column : strip;
  final left = math.max(0.0, math.min(best.left, map.width - kRouteFitLeast));
  final top = math.max(0.0, math.min(best.top, map.height - kRouteFitLeast));
  return Rect.fromLTRB(left, top, math.min(map.width, math.max(best.right, left + kRouteFitLeast)), math.min(map.height, math.max(best.bottom, top + kRouteFitLeast)));
}

/// Where on a [map] with [covers] over it a spot brought into view goes: the middle of the larger free rectangle ([routeFitRect] with
/// no span to fit), so the header, the buttons and the panel are never over it. The map's middle with nothing over the map.
Offset spotAnchor(Size map, MapCovers? covers) {
  if (covers == null || covers.isEmpty) return map.center(Offset.zero);
  return routeFitRect(map: map, covers: covers, spanX: 1, spanY: 1).center;
}

/// Something drawn at an end of a route shown before starting, as a disc on the screen: where its middle is, and how far it
/// reaches from there in points, whatever the zoom (the chosen place's pin; the position dot, or the arrow once a heading is known).
class RouteEndMark {
  const RouteEndMark({required this.lat, required this.lon, required this.reach});

  final double lat;
  final double lon;
  final double reach;
}

/// What the map is asked to fit so that a route with [bounds] (south, west, north, east) and the [marks] drawn at its ends
/// are wholly inside the free rectangle of a [map], which is the map less [room] on each side: the box to fit (the route's,
/// grown to hold the middle of each mark) and the room to leave around it ([room], and on each side as much more as a mark
/// reaches past that side of the box). The map fits the box itself, so with [room] alone a mark at an end of the route is half
/// outside the rectangle, under what is over the map there.
///
/// A mark counts when the route's own fit shows its middle on the map. One that is not there (a position far from the route,
/// a place far from where its route ends) is left out: the route is not made smaller to bring it in.
///
/// In a rectangle with too little room for the marks (as the least a panel leaves: [kRouteFitLeast]) they give way: the box
/// keeps half of [kRouteFitLeast] each way, so the map has something to fit, and what does not fit of a mark goes under what
/// is there, as the route's end does then.
///
/// How far a mark reaches past a side depends on the scale the fit comes to, and that scale on the room. The room is worked
/// out at the smallest scale the fit can come to (each way the rectangle less the widest mark twice, or what the box always
/// keeps), where a mark reaches furthest, so no mark is cut short. A mark on the box's edge, as one at an end of a route
/// mostly is, gets exactly its reach.
({List<double> bounds, EdgeInsets padding}) routeFitWithMarks({required Size map, required EdgeInsets room, required List<double> bounds, required List<RouteEndMark> marks}) {
  final wide = math.max(0.0, map.width - room.horizontal), high = math.max(0.0, map.height - room.vertical);
  // Web mercator, the world one unit wide and one high.
  double mx(double lon) => lon / 360;
  final rx0 = mx(bounds[1]), rx1 = mx(bounds[3]), ry0 = _mercatorY(bounds[2]), ry1 = _mercatorY(bounds[0]);
  // The route's own fit: its box as large as the free rectangle shows it, in the rectangle's middle.
  final own = math.min(wide / math.max(rx1 - rx0, 1e-12), high / math.max(ry1 - ry0, 1e-12));
  bool shown(RouteEndMark m) {
    final x = room.left + wide / 2 + (mx(m.lon) - (rx0 + rx1) / 2) * own, y = room.top + high / 2 + (_mercatorY(m.lat) - (ry0 + ry1) / 2) * own;
    return x >= 0 && x <= map.width && y >= 0 && y <= map.height;
  }

  final counted = [for (final m in marks) if (shown(m)) m];
  if (counted.isEmpty) return (bounds: bounds, padding: room);
  var south = bounds[0], west = bounds[1], north = bounds[2], east = bounds[3];
  for (final m in counted) {
    south = math.min(south, m.lat);
    north = math.max(north, m.lat);
    west = math.min(west, m.lon);
    east = math.max(east, m.lon);
  }
  final x0 = mx(west), x1 = mx(east), y0 = _mercatorY(north), y1 = _mercatorY(south);
  final most = counted.map((m) => m.reach).reduce(math.max);
  // The least the box is given each way, whatever the marks take.
  double kept(double length) => math.max(length - 2 * most, math.min(length, kRouteFitLeast / 2));
  final least = math.min(kept(wide) / math.max(x1 - x0, 1e-12), kept(high) / math.max(y1 - y0, 1e-12));
  var left = 0.0, top = 0.0, right = 0.0, bottom = 0.0;
  for (final m in counted) {
    final x = mx(m.lon), y = _mercatorY(m.lat);
    left = math.max(left, m.reach - (x - x0) * least);
    right = math.max(right, m.reach - (x1 - x) * least);
    top = math.max(top, m.reach - (y - y0) * least);
    bottom = math.max(bottom, m.reach - (y1 - y) * least);
  }
  final across = wide - kept(wide), down = high - kept(high);
  if (left + right > across) {
    final part = across / (left + right);
    left *= part;
    right *= part;
  }
  if (top + bottom > down) {
    final part = down / (top + bottom);
    top *= part;
    bottom *= part;
  }
  return (bounds: [south, west, north, east], padding: EdgeInsets.fromLTRB(room.left + left, room.top + top, room.right + right, room.bottom + bottom));
}

/// Where [lat] falls between the top of the world (0) and its foot (1) in web mercator.
double _mercatorY(double lat) {
  final l = math.max(-85.0511287798, math.min(85.0511287798, lat)) * math.pi / 180;
  return (1 - math.log(math.tan(l) + 1 / math.cos(l)) / math.pi) / 2;
}

/// The Places notebook entry a place card's [place] is, among the notebook pins on the map ([pins]): the entry a notebook pin's
/// place was made from (`notebook:<entry>`), the entry of the saved place with [savedKey], or an entry of the same name at the same
/// spot. Null when it is none of them (or its entry is not on the map).
NbEntry? notebookEntryFor(MapPlace place, List<NbEntry> pins, {String? savedKey}) {
  if (place.isNotebookPlace) {
    final id = place.id.substring('notebook:'.length);
    return pins.where((e) => e.id == id).firstOrNull;
  }
  if (savedKey != null && savedKey.isNotEmpty) {
    final e = pins.where((e) => e.place?.key == savedKey).firstOrNull;
    if (e != null) return e;
  }
  return pins
      .where((e) => e.place != null && (e.place!.lat - place.lat).abs() < 1e-6 && (e.place!.lon - place.lon).abs() < 1e-6 && entryTitle(e) == place.name)
      .firstOrNull;
}

/// How far from a route's line, in points on the screen, a tap still counts as on it (the line is a few points wide).
const double kRouteTapReach = 16;

/// The metres one point of the map covers at [lat] and [zoom] (the map's world is 512 points wide at zoom 0).
double metresPerPoint(double lat, double zoom) => 40075016.686 * math.cos(lat * math.pi / 180) / (512 * math.pow(2, zoom));

/// The route whose grey line a tap at ([lat], [lon]) is on in the route preview: the nearest of the routes other than the
/// [selected] one, within [kRouteTapReach] points, and nearer than the selected route's own line (where the lines run together a
/// tap keeps the route chosen). Null when the tap is on none.
int? altRouteAt(List<MapRoute> routes, int selected, double lat, double lon, {required double metresPerPoint}) {
  final reach = kRouteTapReach * metresPerPoint;
  final own = selected >= 0 && selected < routes.length ? metresToLine(routes[selected].points, lat, lon) : double.infinity;
  int? best;
  var bestM = double.infinity;
  for (var i = 0; i < routes.length; i++) {
    if (i == selected) continue;
    final d = metresToLine(routes[i].points, lat, lon);
    if (d <= reach && d < own && d < bestM) {
      best = i;
      bestM = d;
    }
  }
  return best;
}

/// How many times a route is fitted again by itself as what covers the map changes under it (its elevation chart arriving, the
/// position chip appearing), before the view is left as it is.
const int kRouteRefits = 4;

/// The Maps tab: a full-screen map with the phone's position, follow and north-up controls, a scale bar,
/// credits, and a layer button; one search bar; a place card; directions and turn-by-turn guidance. The style comes from the
/// one style generator and the active theme's palette.
/// How long the card is given to settle before an area's outline is fitted above it (tests set it to zero).
Duration areaFitSettle = const Duration(milliseconds: 300);

/// The credit line is shown once per app launch (this lives as long as the process): when the map first opens. It folds to the
/// small (i) on the first pan, zoom or tap, or after [kCreditsFoldAfter]; a screen opened later in the same launch starts folded.
bool _creditsShownThisLaunch = false;
const Duration kCreditsFoldAfter = Duration(seconds: 5);

/// For tests: the next Maps screen is the first of a launch again.
@visibleForTesting
void resetCreditsLaunch() => _creditsShownThisLaunch = false;

class MapsScreen extends StatefulWidget {
  const MapsScreen({super.key, required this.location, required this.maps, required this.nav, required this.themeId, this.offerFirstArea = false, this.glyphsLoader, this.regions, this.notebooks, this.onOpenEntry, this.onNewEntryAt, this.userLayers, this.onOpenRepeaterList, this.onOpenNotebook, this.onOpenList, this.about, this.elevation, this.snapshotter, this.imagePixelRatio, this.drive, this.active = true, this.onBackToJump, this.areas, this.roadEvents, this.groupsMap, this.onOpenSettings, this.tracks, this.paces});

  /// The screen's pixels per point, for the images drawn for the map (the pins: pinImageRatio); null: this screen's own. The
  /// guide's map pictures stand for another screen than the one their test draws on, and give that screen's.
  @visibleForTesting
  final double? imagePixelRatio;

  /// The car link of the drive screen: while a car screen is connected and guiding, this tab shows the drive screen (the list of
  /// turns, the route mini map and the elevation) instead of the map, and tells the car so ([PhoneDriveSignal]). Null: no car
  /// screen on this platform, the tab is always the map.
  final PhoneDrive? drive;

  /// This tab is the one on screen (the app's Maps tab is selected). The drive screen counts as showing only then.
  final bool active;

  /// The route's elevation profile; null: worked out from the layer engine's elevation tiles (tests give their own).
  final RouteElevation? elevation;

  /// Renders the whole-route picture; null: the app's native snapshotter (tests give their own).
  final RouteSnapshotter? snapshotter;

  /// "Open in notebook" on a repeater's card: its list notebook at its row; null leaves the button out.
  final void Function(Repeater repeater)? onOpenRepeaterList;

  /// A notebook under the layer sheet's "My layers", and Show after its Add from a file: that notebook; null: the rows only switch.
  final void Function(String notebookId)? onOpenNotebook;

  /// A repeater list under "My layers": the list; null: the row only switches.
  final void Function(String listId)? onOpenList;

  /// "Read about it" on a place card (the place's Wikipedia article); null leaves it out.
  final PlaceAbout? about;

  /// Set while a jump here from another screen is remembered ([Shell]): Back, with nothing of the map's own to close, calls it
  /// (it returns to that screen) instead of leaving. Null: Back is as before.
  final VoidCallback? onBackToJump;

  /// The road events (closures, crashes, work zones) the sources stored, and the one a tap chose; null leaves them off the map.
  final RoadEventsState? roadEvents;

  /// Where the groups' members are: drawn as dots and areas, with the sharing chip and the member sheet; null leaves them off the map.
  final GroupsMapState? groupsMap;
  final TrackRecorder? tracks;
  final PaceCounter? paces;

  /// Opens Maps settings: the gear, the top round button above Layers (left out when null: the browser and the tests that have no Settings).
  final VoidCallback? onOpenSettings;

  /// Notebooks whose entries have places: drawn as pins and listed under "My layers"; null leaves them out.
  final NotebookState? notebooks;

  /// A notebook pin's Open.
  final void Function(NbEntry entry)? onOpenEntry;

  /// Repeater lists and the lines and areas of imported files: drawn, and listed under "My layers"; null leaves them out.
  final UserLayersState? userLayers;

  /// The ring menu's Save: a new entry of [book] at [at], in that notebook's full entry form.
  final void Function(Notebook book, NbPlace at)? onNewEntryAt;

  final LocationService location;
  final MapsState maps;

  /// Regions and downloads, offered from the layer sheet; null in tests that do not need it.
  final RegionsState? regions;
  final bool offerFirstArea;

  /// Where a tap finds the town and county of a point and their kept outlines; null: the region catalogue of [regions] (none: a tap on
  /// empty ground opens nothing).
  @visibleForTesting
  final AreaSource? areas;
  final NavState nav;
  final CacheThemeId themeId;

  /// Tests can avoid filesystem font setup; production uses the existing shipped fonts.
  @visibleForTesting
  final Future<String> Function()? glyphsLoader;

  @override
  State<MapsScreen> createState() => _MapsScreenState();
}

class _MapsScreenState extends State<MapsScreen> with SingleTickerProviderStateMixin {
  MapLibreMapController? _controller;
  String? _initialStyle;
  String? _glyphs;
  String? _appliedKey;
  bool _styleReady = false;
  Timer? _restyleTimer;

  /// The credit line is folded to the (i) ([_creditsShownThisLaunch]); the timer folds it after five seconds.
  bool _creditsFolded = false;
  Timer? _creditsTimer;

  void _foldCredits() {
    _creditsTimer?.cancel();
    if (_creditsFolded || !mounted) return;
    setState(() => _creditsFolded = true);
  }
  Timer? _idleTimer;

  double _lat = 39.8;
  double _lon = -98.6;
  double _zoom = 3;
  double _bearing = 0;
  double? _lastHeading;
  Offset? _downAt;

  /// The map's size on the screen (for where the position sits while guiding).
  Size _mapSize = Size.zero;

  // ---- the camera while guiding (lib/nav/guidance_camera.dart) ----

  /// The padding (content insets) the map was last given; null when not known: a route fitted into view gives the map that
  /// fit's padding on Android, and it stays until changed. Every camera move that works out its own centre sets it to none first.
  EdgeInsets? _camPad;

  /// The glide from one fix to the next while guiding ([GuideGlide]), driven by [_glideTicker]; where the map shows the phone
  /// now ([_shownPose]); when the last fix came; the zoom of the glide; a camera move still on its way to the map.
  /// Made at the first glide (never in [dispose], where the screen can no longer look up the ticker mode above it).
  Ticker? _glideTicker;
  GuideGlide? _glide;
  Duration _glideStart = Duration.zero;
  Duration _glideClock = Duration.zero;
  GuidePose? _shownPose;
  DateTime? _lastFixAt;
  double _glideZoom = 16;
  bool _glideBusy = false;

  /// The lowest the turn banner has reached during this guidance at this map size: the banner grows and shrinks with the turn
  /// it shows (a second line, lane arrows), and the position must not move with it at each turn.
  double? _bannerFoot;
  Size? _bannerFootFor;

  /// Guidance was on at the last change of the navigation state (Start is the change that turns it on).
  bool _wasGuiding = false;

  // ---- guidance: the elevation panel and the route mini map ----

  late final PointFacts _pointFacts = PointFacts.fromEngine(maps.engine);
  late final RouteElevation _elevation = widget.elevation ?? RouteElevation(start: tileServerElevationJobs(maps.engine));
  RouteSnapshotter get _snapshotter => widget.snapshotter ?? platformRouteSnapshotter();

  /// The style the live map has (the whole-route picture is rendered from it).
  String? _styleJson;

  /// Swapped: the whole-route picture fills the screen and the live map is the small one in the corner.
  bool _swapped = false;

  /// The whole-route pictures: the corner's, and the full screen's (made the first time it is swapped), with what they were made
  /// for (route, theme and style, size, pixel ratio).
  OverviewPicture? _insetPicture;
  OverviewPicture? _fullPicture;
  String? _insetFor;
  String? _fullFor;
  (int, String?, String?)? _pictureRoute;
  (int, String?, String?) get _overviewRoute => (nav.routePlanRevision, nav.route?.routeId, nav.routeChoice?.token);
  OverviewPicture? get _currentInset => _pictureRoute == _overviewRoute ? _insetPicture : null;
  OverviewPicture? get _currentFull => _pictureRoute == _overviewRoute ? _fullPicture ?? _insetPicture : null;

  /// The position for the dot on the picture; it follows every fix, and the picture draws it by the distance rule.
  final ValueNotifier<({double lat, double lon, double? heading})?> _overviewPosition = ValueNotifier(null);

  final GlobalKey _stackKey = GlobalKey();
  final GlobalKey _insetKey = GlobalKey();

  /// The scale and the credits over the map's foot, with the panel under them on a phone (see [_coveredFoot]); the column on
  /// the left from [kSideCardWidth] wide (see [_coveredLeft]); and the map's buttons on the right (see [_coveredRight]).
  final GlobalKey _bottomKey = GlobalKey();
  final GlobalKey _sideKey = GlobalKey();
  final GlobalKey _controlsKey = GlobalKey();

  /// On a phone, the pieces over the map one by one ([MapCovers]): the header, the position chip, and at the foot the scale,
  /// the credits and the panel (the buttons are [_controlsKey]).
  final GlobalKey _headerKey = GlobalKey();
  final GlobalKey _chipKey = GlobalKey();
  final GlobalKey _scaleKey = GlobalKey();
  final GlobalKey _creditsKey = GlobalKey();
  final GlobalKey _panelKey = GlobalKey();

  /// The room left around the route when it was last fitted into view (null: not fitted yet, or a fit is on its way), how
  /// many times it has been fitted again by itself since, and whether a finger has been on the map since (the view is then the
  /// person's, and is left alone).
  EdgeInsets? _fitPad;
  int _refits = 0;
  bool _fitTouched = false;

  /// Stepping through the route's turns before Start: the turn the step card shows (null: the card is closed and the panel
  /// shows the routes), and the route it was opened on ([_stepKey]); another route, way of travel or a new set of routes closes it.
  int? _step;
  String? _stepFor;

  /// Where the corner inset is in the screen's stack (the live map goes there while swapped), and the stack's size.
  Rect? _insetRect;
  Size _stackSize = Size.zero;

  /// Drawing an area to download as a region.
  bool _drawing = false;
  late final AppLifecycleListener _lifecycle = AppLifecycleListener(onResume: () => maps.recheckNetwork(), onStateChange: _onLifecycle);

  // ---- the drive screen (a car screen is connected and guiding) ----

  /// Cache is in front and the phone is unlocked (the app is resumed; a locked or backgrounded phone is not).
  bool _inFront = (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) == AppLifecycleState.resumed;

  /// The last build drew the drive screen, and this screen is in front of the route it is on.
  bool _driveBuilt = false;
  bool _routeCurrent = true;

  /// The drive screen replaces the map while a car screen is connected and guiding.
  bool get _driveOn => widget.drive != null && widget.drive!.carConnected.value && nav.guiding;

  /// A row or the route mini map of the drive screen asked to show something on the map ([NavState.showOnMap]): the map is on the
  /// tab instead of the drive screen until Back, until the Maps tab is left, or until the drive screen would go anyway (the car
  /// leaves, guidance ends). [_followBeforePeek]: how the map followed the position before (it comes back with the drive screen).
  bool _peek = false;
  FollowMode? _followBeforePeek;

  /// The drive screen is what the tab shows.
  bool get _driveShown => _driveOn && !_peek;

  void _onLifecycle(AppLifecycleState s) {
    _inFront = s == AppLifecycleState.resumed;
    _reportDrive();
  }

  void _onCarLink() {
    if (!mounted) return;
    if (!_driveOn) _peek = false;
    if (!_driveShown) _driveBuilt = false;
    _reportDrive();
    setState(() {});
  }

  /// Back on the map shown from the drive screen, or the Maps tab left: the drive screen again, following as it was.
  void _endPeek() {
    if (!_peek) return;
    nav.closeRouteChoiceOverview(RouteChoiceSurface.phone);
    setState(() {
      _peek = false;
      _spot = null;
    });
    _pushNav();
    final was = _followBeforePeek;
    _followBeforePeek = null;
    // The next fix brings the camera back to the position (the map is not drawn behind the drive screen until then anyway).
    if (was != null && was != FollowMode.free) maps.setFollow(was);
  }

  // ---- a spot shown on the map from elsewhere ([NavState.showOnMap]) -------------------------------------------

  /// The spot last shown, marked on the map as the step card marks a turn (null: none). It goes when the phase changes.
  GeoPoint? _spot;
  NavPhase? _spotPhase;
  int _mapInteraction = 0;

  /// Shows what [NavState.mapShow] asks for, or an area [MapsState.showAreaOnMap] asks for, once the map is ready: from the drive
  /// screen the map comes on first ([_peek]); the camera moves after the frame that lays the map out.
  void _takeShow() {
    final c = _controller;
    if (c == null || !_styleReady) return;
    final MapShow s;
    if (nav.mapShow != null) {
      s = nav.takeMapShow()!;
    } else if (maps.areaAsk != null) {
      s = MapShow(area: maps.takeAreaAsk());
    } else {
      return;
    }
    _startPeek();
    if (s.route) _swapped = false;
    final interaction = ++_mapInteraction;
    maps.setFollow(FollowMode.free);
    // The view is now the one asked for: a route preview is not fitted again over it.
    _fitTouched = true;
    if (s.route || s.area != null) {
      _spot = null;
    } else {
      _spot = s.at;
      _spotPhase = nav.phase;
    }
    _pushNav();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _controller != c) return;
      final r = nav.route;
      if (s.area != null) {
        _fitArea(c, s.area!);
      } else if (s.route) {
        if (r != null) unawaited(_showWholeRoute(c, r, interaction));
      } else if (s.at != null) {
        _showSpot(s.at!.lat, s.at!.lon);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _showWholeRoute(MapLibreMapController c, MapRoute route, int interaction) async {
    final check = _peek && nav.guiding && nav.routeChoice == null
        ? nav.requestRouteChoice(surface: RouteChoiceSurface.phone) : null;
    await _fitWhole(c, route, candidates: nav.routeComparisonCandidates);
    if (check == null) return;
    final offer = (await check).firstOrNull;
    // Fit a new comparison only while the driver is still looking at the same whole-route map.
    if (!mounted || !_peek || _swapped || c != _controller || interaction != _mapInteraction ||
        maps.follow != FollowMode.free || !identical(nav.route, route) ||
        offer == null || nav.routeChoice?.token != offer.token) {
      return;
    }
    await _fitWhole(c, route, candidates: nav.routeComparisonCandidates);
  }

  /// While the drive screen shows, the map comes on the tab instead ([_peek]) until Back; how the map followed is kept for then.
  void _startPeek() {
    if (!_driveOn || _peek) return;
    _peek = true;
    _followBeforePeek = maps.follow;
    _driveBuilt = false;
    _reportDrive();
  }

  /// The drive screen's Map: the map on the tab, following as it was, until Back.
  void _peekMap() {
    if (!_driveOn || _peek) return;
    _startPeek();
    setState(() {});
  }

  /// [area] fitted into view, clear of the search bar above and the panel or bar below.
  Future<void> _fitArea(MapLibreMapController c, GeoBounds area) async {
    const pad = EdgeInsets.fromLTRB(32, 96, 32, 120);
    _camPad = null;
    try {
      await c.animateCamera(
        CameraUpdate.newLatLngBounds(LatLngBounds(southwest: LatLng(area.south, area.west), northeast: LatLng(area.north, area.east)),
            left: pad.left, right: pad.right, top: pad.top, bottom: pad.bottom),
        duration: const Duration(milliseconds: 600),
      );
    } catch (_) {}
  }

  /// A layer of "Get more layers" asked for ([MapsState.showLayerOnMap]): the layer sheet opens at its switch, once this tab shows.
  void _takeLayerAsk() {
    if (!mounted || !widget.active || maps.layerAsk == null) return;
    final id = maps.takeLayerAsk()!;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _openLayers(focus: id);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// The layer sheet ([focus]: the layer whose switch is brought into view).
  Future<void> _openLayers({String? focus}) => showLayerSheet(context, maps, location,
      regions: widget.regions, notebooks: widget.notebooks, userLayers: widget.userLayers, groupsMap: widget.groupsMap, onOpenTrack: widget.onOpenEntry, onOpenNotebook: widget.onOpenNotebook, onOpenList: widget.onOpenList, focusLayer: focus);

  /// The whole of [r] in view, clear of what covers the map (any phase: the route fit of the preview is [_fitRoute]).
  Future<void> _fitWhole(MapLibreMapController c, MapRoute r, {List<MapRoute> candidates = const []}) async {
    if (r.points.length < 2) return;
    final pad = _fitPaddingFor(r);
    final b = routeComparisonBounds(r, candidates);
    _camPad = null;
    try {
      await c.animateCamera(
        CameraUpdate.newLatLngBounds(LatLngBounds(southwest: LatLng(b[0], b[1]), northeast: LatLng(b[2], b[3])), left: pad.left, right: pad.right, top: pad.top, bottom: pad.bottom),
        duration: const Duration(milliseconds: 600),
      );
    } catch (_) {}
  }

  /// Tells the car the truth at once: the drive screen is showing to a person only when it is built, Cache is in front and
  /// unlocked, the Maps tab is selected and this page is the one on top. Every way it stops showing comes through here the
  /// moment it happens, not at the next frame.
  void _reportDrive() {
    final visible = _inFront && widget.active && _routeCurrent;
    nav.setRouteChoiceEnvironment(visible: visible && nav.guiding && (_styleJson != null || _driveBuilt));
    if (!visible) nav.closeRouteChoiceOverview(RouteChoiceSurface.phone);
    final d = widget.drive;
    if (d == null) return;
    final on = _driveShown && _driveBuilt && visible;
    if (d.signal.value != on) d.signal.value = on;
  }

  MapsState get maps => widget.maps;
  NavState get nav => widget.nav;
  String? _navSig;
  String? _fitFor;
  String? _focusFor;
  LocationService get location => widget.location;
  MapPalette get _palette => mapPaletteFor(widget.themeId);
  bool get _baseOnly => !_mapSettled && maps.uses.any((u) => !u.def.isBase);
  String get _key => '${widget.themeId.name}|${maps.styleKey}|${_baseOnly ? 'base' : 'all'}';

  @override
  void initState() {
    super.initState();
    if (widget.active) _beginMapTiming();
    if (_creditsShownThisLaunch) {
      _creditsFolded = true;
    } else {
      _creditsShownThisLaunch = true;
      _creditsTimer = Timer(kCreditsFoldAfter, _foldCredits);
    }
    maps.addListener(_onMaps);
    location.addListener(_onLocation);
    nav.addListener(_onNav);
    widget.notebooks?.addListener(_pushNotebooks);
    widget.notebooks?.addListener(_notebooksChanged);
    widget.tracks?.addListener(_tracksChanged);
    _trackStripShown = _showTrackStrip;
    widget.userLayers?.addListener(_pushUser);
    widget.userLayers?.selectedRepeater.addListener(_onRepeater);
    // A repeater chosen before this screen existed (a cold launch from its list): the listener will not tell of it, so look once.
    if (widget.userLayers?.focusPending ?? false) WidgetsBinding.instance.addPostFrameCallback((_) => _onRepeater());
    widget.roadEvents?.addListener(_onRoadEvents);
    widget.groupsMap?.addListener(_pushGroups);
    widget.groupsMap?.setActive(widget.active);
    unawaited(widget.roadEvents?.refresh());
    _elevation.addListener(_onElevation);
    widget.drive?.carConnected.addListener(_onCarLink);
    _lifecycle;
    _stopHover = listenMapHover(_onMouseMove);
    // Maps opens on the phone's position when it is known (at the remembered zoom); the remembered view is for when it is
    // not (no fix yet, location off). The search box searches around what the map shows, so it starts there too.
    final c = maps.savedCamera;
    if (c != null) {
      _lat = c.lat;
      _lon = c.lon;
      _zoom = c.zoom;
    }
    final fix = location.fix;
    if (fix != null) {
      _lat = fix.lat;
      _lon = fix.lon;
      if (c == null) _zoom = 14;
    }
    if (fix != null || c != null) nav.setMapCentre(_lat, _lon);
    if (fix != null) _overviewPosition.value = (lat: fix.lat, lon: fix.lon, heading: fix.heading);
    // A draw asked for before this screen was first built (the Regions sheet opened from Home) starts it now.
    if (maps.drawRequest) {
      maps.clearDrawRequest();
      _drawing = widget.regions != null;
    }
    _prepare();
    // A layer asked for before this screen was first built ("Get more layers" from Settings) opens the layer sheet now.
    _takeLayerAsk();
  }

  @override
  void didUpdateWidget(MapsScreen old) {
    super.didUpdateWidget(old);
    if (old.themeId != widget.themeId) _scheduleRestyle();
    if (old.drive != widget.drive) {
      old.drive?.carConnected.removeListener(_onCarLink);
      widget.drive?.carConnected.addListener(_onCarLink);
    }
    if (old.active != widget.active) {
      _reportDrive();
      widget.groupsMap?.setActive(widget.active);
    }
    if (!old.active && widget.active) {
      _beginMapTiming();
      if (_controller != null) unawaited(_observeFirstBaseTile());
      if (_mapSettled) unawaited(maps.loadInventory());
      unawaited(_pushTracks());
    }
    if (!old.active && widget.active) _takeLayerAsk();
    if (old.active && !widget.active && _peek) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !widget.active) _endPeek();
      });
    }
  }

  @override
  void dispose() {
    _baseTilePoll?.cancel();
    final c = _controller;
    if (c != null) phoneMapRest.remove(c);
    _stopHover?.call();
    setMapCursor(false);
    _lifecycle.dispose();
    _inFront = false;
    _driveBuilt = false;
    _reportDrive();
    widget.drive?.carConnected.removeListener(_onCarLink);
    maps.removeListener(_onMaps);
    location.removeListener(_onLocation);
    nav.removeListener(_onNav);
    widget.notebooks?.removeListener(_pushNotebooks);
    widget.notebooks?.removeListener(_notebooksChanged);
    widget.tracks?.removeListener(_tracksChanged);
    widget.userLayers?.removeListener(_pushUser);
    widget.userLayers?.selectedRepeater.removeListener(_onRepeater);
    widget.roadEvents?.removeListener(_onRoadEvents);
    widget.groupsMap?.removeListener(_pushGroups);
    widget.groupsMap?.setActive(false);
    _elevation.removeListener(_onElevation);
    if (widget.elevation == null) _elevation.dispose();
    _swapTimer?.cancel();
    _overviewPosition.dispose();
    _insetPicture?.image.dispose();
    _fullPicture?.image.dispose();
    _restyleTimer?.cancel();
    _idleTimer?.cancel();
    _creditsTimer?.cancel();
    _glideTicker?.dispose();
    _glideTicker = null;
    super.dispose();
  }

  /// Waits for the layer engine and the shipped fonts, then makes the first style.
  Future<void> _prepare() async {
    try {
      _glyphs = await (widget.glyphsLoader?.call() ?? MapAssets.glyphsUrl());
    } catch (_) {
      _glyphs = null;
    }
    unawaited(_tryFirstStyle());
  }

  Future<void>? _firstStyle;
  Future<void> _tryFirstStyle() async {
    if (_initialStyle != null || !maps.engine.ready || _glyphs == null) return;
    await (_firstStyle ??= _buildFirstStyle().whenComplete(() => _firstStyle = null));
  }

  Future<void> _buildFirstStyle() async {
    while (mounted && maps.engine.ready) {
      final key = _key;
      final String json;
      try {
        json = await maps.styleJson(_palette, _glyphs!, baseOnly: _baseOnly);
      } catch (e) {
        if (mounted) logError('First map style', error: e);
        return;
      }
      if (!mounted) return;
      if (key != _key) continue;
      _mapTiming('style built');
      setState(() {
        _initialStyle = json;
        _styleJson = json;
        _appliedKey = key;
      });
      return;
    }
  }

  void _onMaps() {
    if (!mounted) return;
    if (maps.engine.ready) _mapTiming('layer list ready');
    unawaited(_tryFirstStyle());
    if (_initialStyle != null && _key != _appliedKey) _scheduleRestyle();
    if (maps.drawRequest && !_drawing) {
      maps.clearDrawRequest();
      setState(() => _drawing = widget.regions != null);
    }
    if (maps.areaAsk != null) _takeShow();
    _takeLayerAsk();
    setState(() {});
  }

  /// A change of layers, opacity or theme builds the style again, once the changes have settled.
  void _scheduleRestyle() {
    _restyleTimer?.cancel();
    _restyleTimer = Timer(const Duration(milliseconds: 250), _restyle);
  }

  Future<void> _restyle() async {
    final c = _controller;
    if (c == null || _glyphs == null || !maps.engine.ready) return;
    final key = _key;
    final json = await maps.styleJson(_palette, _glyphs!, baseOnly: _baseOnly);
    if (!mounted || key != _key || key == _appliedKey) return;
    _appliedKey = key;
    _styleReady = false;
    _styleGeneration++;
    _styleJson = json;
    _hover.forget();
    await c.setStyle(json);
  }

  // ---- map events ---------------------------------------------------------------------------------------

  Stopwatch? _mapTimingClock;
  final _mapMilestones = <String>{};
  Timer? _baseTilePoll;
  bool _observingBaseTile = false;
  bool _mapSettled = false;
  int _styleGeneration = 0;
  int _overlaysForStyle = -1;

  void _beginMapTiming() {
    if (_mapTimingClock != null) return;
    _mapTimingClock = Stopwatch()..start();
    _mapTiming('tab entry');
    if (maps.engine.ready) _mapTiming('layer list ready');
    if (_initialStyle != null) _mapTiming('style built');
    if (_styleReady) _mapTiming('style loaded');
  }

  void _mapTiming(String point, {Duration? elapsed}) {
    final clock = _mapTimingClock;
    if (clock == null || !_mapMilestones.add(point)) return;
    logInfo('Maps first open: $point ${(elapsed ?? clock.elapsed).inMilliseconds} ms');
  }

  Future<void> _observeFirstBaseTile() async {
    final clock = _mapTimingClock;
    if (clock == null || _observingBaseTile || _mapMilestones.contains('first base tile served') ||
        !widget.active || plat.isWeb || maps.engine.port == 0 || clock.elapsed >= const Duration(seconds: 30)) {
      return;
    }
    _baseTilePoll?.cancel();
    _observingBaseTile = true;
    try {
      // The loopback response marker is independent of the search worker and
      // excludes empty or failed tiles. MapLibre idle marks presentation separately.
      final age = await maps.engine.firstBaseTileAge();
      if (!mounted) return;
      if (age != null) {
        final elapsed = clock.elapsed - age;
        if (!elapsed.isNegative) _mapTiming('first base tile served', elapsed: elapsed);
      } else if (widget.active) {
        _baseTilePoll = Timer(const Duration(milliseconds: 500), _observeFirstBaseTile);
      }
    } finally {
      _observingBaseTile = false;
    }
  }

  void _onMapIdle() {
    if (!_styleReady) return;
    unawaited(_pushTracks());
    final hadOnlyBase = _baseOnly;
    _mapSettled = true;
    _mapTiming('first map idle');
    if (hadOnlyBase) {
      _scheduleRestyle();
    } else {
      _startMapOverlays();
    }
    if (widget.active) unawaited(maps.loadInventory());
  }

  void _onMapCreated(MapLibreMapController c) {
    final old = _controller;
    if (old != null) phoneMapRest.remove(old);
    _styleGeneration++;
    _styleReady = false;
    _controller = c;
    unawaited(_observeFirstBaseTile());
    // The map rests while the phone's window is not on its screen (an iPhone in a pocket with the car screen in use).
    phoneMapRest.add(c, pause: c.pauseMap, resume: c.resumeMap);
    _keepOnline(c);
  }

  /// MapLibre stops asking for tiles when the phone has no connection, even for the app's own tile server on this
  /// phone (127.0.0.1), which is the one place the map reads from. Telling it it is connected keeps the downloaded
  /// areas drawing in airplane mode; whether the layers may use the network is the layer engine's own setting.
  Future<void> _keepOnline(MapLibreMapController c) async {
    try {
      await c.forceOnlineMode();
    } catch (_) {}
  }

  Future<void> _onStyleLoaded() async {
    final c = _controller;
    if (c == null) return;
    _styleReady = true;
    _mapTiming('style loaded');
    _keepOnline(c);
    final tactical = widget.themeId == CacheThemeId.tactical;
    final screenRatio = widget.imagePixelRatio ?? (mounted ? MediaQuery.devicePixelRatioOf(context) : 1.0);
    _pinImages = PinImages((name, png) => c.addImage(name, png), maps.pinStyle, tactical: tactical, flat: isFlatIconTheme(widget.themeId), ratio: pinImageRatio(screenRatio));
    _navSig = null;
    if (_slideWaits) {
      _slideWaits = false;
      await _slideToPin();
    }
    if (!mounted || !identical(c, _controller)) return;
    await _pushNav();
    if (!mounted || !identical(c, _controller)) return;
    _onNav(); // Fit a route or focus a place that arrived while the map was starting.
    try {
      final p = _palette;
      // The car's arrow, at the map's own scale: a phone reads an added image at the screen's pixels per point, a browser at one.
      await c.addImage(kHeadingImage, await VehicleArrow.png(p['position'], p['positionRing'], plat.isWeb ? 1.0 : screenRatio));
    } catch (_) {}
    await _pushPosition();
    _afterCameraSettles();
    if (_mapSettled) _startMapOverlays();
  }

  void _startMapOverlays() {
    final c = _controller;
    if (!mounted || c == null || !_styleReady || _overlaysForStyle == _styleGeneration) return;
    _overlaysForStyle = _styleGeneration;
    unawaited(_pushMapOverlays(c, _styleGeneration).catchError((Object error, StackTrace stack) {
      logError('Map overlays', error: error, stack: stack);
    }));
  }

  Future<void> _pushMapOverlays(MapLibreMapController c, int style) async {
    bool current() => mounted && identical(c, _controller) && style == _styleGeneration;
    final tactical = widget.themeId == CacheThemeId.tactical;
    final screenRatio = widget.imagePixelRatio ?? MediaQuery.devicePixelRatioOf(context);
    try {
      await _pinImages?.ensure(kRepeaterIcon, mapIcon(kRepeaterIcon).icon, repeaterTint(tactical: tactical));
    } catch (_) {}
    if (!current()) return;
    _notebookSig = -1;
    await _pushNotebooks();
    if (!current()) return;
    _userSig = -1;
    await _pushUser();
    await _pushMeasure();
    await _pushTracks();
    await _pushRoadEvents();
    _groupsSig = null;
    await _pushGroups();
    if (!current()) return;
    // The new style has none of the group markers or the pictures: made again for the groups now.
    _stackSig = '';
    _stackGroups = const [];
    _nbPinsFiltered = false;
    _discPngs.clear();
    await _updateStacks();
    await _addPoiChips(c, screenRatio);
    if (!current()) return;
    await _addRoadChips(c, screenRatio);
  }

  /// The road event chips (a block, a car crash, a construction sign), at the screen's own scale like the pins; then the events the sources
  /// stored are drawn (the images must be in the style before a feature names one).
  Future<void> _addRoadChips(MapLibreMapController c, double screenRatio) async {
    try {
      await addRoadChips((name, png) => c.addImage(name, png), _palette, ratio: pinImageRatio(screenRatio), log: (m) => appLog.add(LogLevel.standard, 'WARN', m));
    } catch (_) {}
    _roadSig = null;
    await _pushRoadEvents();
  }

  String? _roadSig;

  /// The road events and the tapped one follow the state: drawn only from what is already stored (nothing is fetched here).
  Future<void> _pushRoadEvents() async {
    final c = _controller, r = widget.roadEvents;
    if (c == null || r == null || !_styleReady || !_mapSettled) return;
    final sig = '${r.selectedId}|${r.events.map((e) => '${e.id}${e.stale}').join(',')}';
    if (sig == _roadSig) return;
    _roadSig = sig;
    try {
      await c.setGeoJsonSource(kRoadEventSource, roadEventsGeoJson(r.events, selectedId: r.selectedId));
    } catch (_) {}
    unawaited(_updateStacks());
  }

  /// A road event was read or chosen: drawn again; a chosen one's card shows over a place card and replaces it.
  void _onRoadEvents() {
    final r = widget.roadEvents;
    if (r?.selectedId != null && nav.selected != null) nav.clearSelection();
    unawaited(_pushRoadEvents());
    if (mounted) setState(() {});
  }

  String? _groupsSig;

  /// The groups' members follow their state: the source is made again only when what is drawn changed.
  Future<void> _pushGroups() async {
    final c = _controller, g = widget.groupsMap;
    if (c == null || g == null || !_styleReady || !_mapSettled) return;
    final json = g.geoJson();
    final sig = jsonEncode(json);
    if (sig == _groupsSig) return;
    _groupsSig = sig;
    try {
      await c.setGeoJsonSource(kGroupMembersSource, json);
    } catch (_) {}
  }

  /// A tap on a group member's dot or area opens their sheet; true when there was one.
  Future<bool> _tapGroupMember(math.Point<double> point) async {
    final c = _controller, g = widget.groupsMap;
    if (c == null || g == null || g.members.isEmpty) return false;
    try {
      final hits = await _query(c, point, groupTapLayers);
      for (final h in hits) {
        final id = h is Map && h['properties'] is Map ? (h['properties'] as Map)['id'] : null;
        final m = g.members.where((m) => m.key == id).firstOrNull;
        if (m == null || !mounted) continue;
        await _memberCard(g, m);
        return true;
      }
    } catch (_) {}
    return false;
  }

  Future<void> _memberCard(GroupsMapState g, MapMember member) {
    HapticFeedback.selectionClick();
    final fix = location.fix;
    return showMemberSheet(
      context,
      state: g,
      member: member,
      fmt: nav.fmt,
      from: fix == null ? null : (lat: fix.lat, lon: fix.lon),
      onDirections: (m) {
        final current = g.searchMembers.where((other) => other.key == m.key).firstOrNull;
        if (current == null || current.approximate) return;
        final p = current.position;
        nav.openDirections(MapPlace.pin(p.lat!, p.lon!, name: current.name));
      },
      onShowArea: _showMemberArea,
    );
  }

  void _showMemberArea(MapMember member) {
    final c = _controller;
    if (c == null || !member.position.hasPlace) return;
    final b = groupAreaBox(member.position);
    unawaited(_fitArea(c, GeoBounds(south: b.south, west: b.west, north: b.north, east: b.east)));
  }

  /// "Sharing with Family", under the search bar, while this device shares its location with a group (or has paused).
  Widget _groupChip(BuildContext context) {
    final g = widget.groupsMap;
    if (g == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: g,
      builder: (context, _) => g.chipText == null
          ? const SizedBox.shrink()
          : Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Align(alignment: Alignment.centerLeft, child: MapOverlay(child: GroupSharingChip(state: g, onTap: () => showGroupSharingSheet(context, g)))),
            ),
    );
  }

  /// A tap on a road event's chip or line chooses it (its card opens); true when there was one. Asked before the base map's labels, so a
  /// closure wins over the road's name under it. Where two events overlap the tap, a full closure wins, then the nearest.
  Future<bool> _tapRoadEvent(math.Point<double> point, LatLng at) async {
    final c = _controller, r = widget.roadEvents;
    if (c == null || r == null || r.events.isEmpty) return false;
    try {
      final hits = await _query(c, point, roadEventTapLayers);
      final ids = [for (final h in hits) if (h is Map && h['properties'] is Map && (h['properties'] as Map)['id'] is String) (h['properties'] as Map)['id'] as String];
      final id = pickEvent(ids, r.events);
      if (id != null) {
        // A town's name label under the icon is what was meant: the town opens. Own pins, repeaters and the route lines were asked before.
        // Only a name whose TEXT is under the finger (a query at the point itself): the label layer is text only, so its hit is the text.
        if (await _tapTownLabel(point, at, exact: true)) return true;
        HapticFeedback.selectionClick();
        if (nav.selected != null) nav.clearSelection();
        widget.userLayers?.clearRepeater();
        r.select(id);
        return true;
      }
    } catch (_) {}
    return false;
  }

  /// A tap on a city or town's own name label opens that town (card and outline); true when it did. Asked when a road event's icon is
  /// also under the tap, so the icon on the name does not take the tap.
  Future<bool> _tapTownLabel(math.Point<double> point, LatLng at, {bool exact = false}) async {
    final c = _controller;
    if (c == null || _areaSource == null) return false;
    final placeIds = [for (final l in _basemapLabels()) if (l.startsWith('places_locality')) l];
    if (placeIds.isEmpty) return false;
    final seq = ++_tapSeq;
    try {
      // [exact]: only a name whose text is under the point itself (not one in the box around it).
      final found = exact ? await c.queryRenderedFeatures(point, placeIds, null) : await _query(c, point, placeIds);
      for (final raw in found) {
        final f = tapFeatureFrom(raw, source: TapSource.basemap, kind: '', tapLat: at.latitude, tapLon: at.longitude);
        if (f == null || f.name == null) continue;
        HapticFeedback.selectionClick();
        if (await _openArea(f.lat, f.lon, seq, townOnly: true, name: f.name)) {
          widget.roadEvents?.select(null);
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  /// The card of the road event a tap chose (null when none).
  Widget? _roadEventCard(double? maxHeight) {
    final r = widget.roadEvents;
    final e = r?.selected;
    if (r == null || e == null) return null;
    return RoadEventCard(event: e, onClose: () => r.select(null), maxHeight: maxHeight);
  }

  /// The public-place chips (the base map's POI layer draws them by name), at the screen's own scale like the pins; then the layer's
  /// filter is set again so its tiles are laid out with the chips (see [poiFilterAfterChips]).
  Future<void> _addPoiChips(MapLibreMapController c, double screenRatio) => installPoiChips(
        add: (name, png) => c.addImage(name, png),
        setVisible: (v) => c.setLayerVisibility(poiLayerIds.first, v),
        relayout: () => c.setFilter(poiLayerIds.first, poiFilterAfterChips()),
        palette: _palette,
        ratio: pinImageRatio(screenRatio),
        log: (m) => appLog.add(LogLevel.standard, 'WARN', m),
      );

  void _onCameraMove(CameraPosition p) {
    _lat = p.target.latitude;
    _lon = p.target.longitude;
    final zoomed = (_zoom - p.zoom).abs() > 1e-6;
    _zoom = p.zoom;
    nav.setMapCentre(_lat, _lon);
    // A fan folds when the map is panned or zoomed.
    if (_fan != null && (zoomed || (_lat - _fanLat).abs() > 1e-9 || (_lon - _fanLon).abs() > 1e-9)) _foldFan();
    _fanLat = _lat;
    _fanLon = _lon;
    if ((_bearing - p.bearing).abs() > 0.5 || (p.bearing != 0 && _bearing == 0) || (p.bearing == 0 && _bearing != 0)) {
      setState(() => _bearing = p.bearing);
    } else {
      _bearing = p.bearing;
    }
    // The scale bar follows the camera.
    if (mounted) setState(() {});
  }

  double _fanLat = 0, _fanLon = 0;

  void _onCameraIdle() {
    unawaited(_updateStacks());
    final c = _controller;
    final p = c?.cameraPosition;
    if (p != null) maps.rememberCamera(p.target.latitude, p.target.longitude, p.zoom);
    _afterCameraSettles();
  }

  void _afterCameraSettles() {
    // The style's set-up is asynchronous and can finish after this screen has gone: no timer is started then (dispose has
    // already cancelled the last one, and nothing would cancel a new one).
    if (!mounted) return;
    _idleTimer?.cancel();
    _idleTimer = Timer(const Duration(milliseconds: 400), () async {
      final c = _controller;
      if (c == null || !mounted || !_styleReady) return;
      try {
        final b = await c.getVisibleRegion();
        final view = GeoBounds(
          south: b.southwest.latitude,
          west: b.southwest.longitude,
          north: b.northeast.latitude,
          east: b.northeast.longitude,
        );
        maps.viewBounds = view;
        await maps.checkCoverage(view, _zoom.floor());
      } catch (_) {}
    });
  }


  // ---- stacked icons: grouped into one marker, fanned out on a tap -------------------------------------------

  List<IconGroup> _stackGroups = const [];
  String _stackSig = '';

  /// The open fan (null: none), where it is on the screen, and the pictures of its discs.
  IconGroup? _fan;
  FanLayout? _fanLayout;
  final Map<String, Uint8List> _discPngs = {};

  /// The icons that may be grouped: a repeater list's repeaters and the road events (never the person's own pins, the chosen place,
  /// the search results, the position or the route's markers), with where each is on the map's plane at the zoom now.
  List<StackIcon> _stackIcons() {
    final out = <StackIcon>[];
    final scale = 512 * math.pow(2, _zoom).toDouble();
    ({double x, double y}) plane(double lat, double lon) {
      final sinLat = math.sin(lat * math.pi / 180).clamp(-0.9999, 0.9999);
      return (x: (lon + 180) / 360 * scale, y: (0.5 - math.log((1 + sinLat) / (1 - sinLat)) / (4 * math.pi)) * scale);
    }

    final u = widget.userLayers;
    if (u != null) {
      for (final r in u.drawnRepeaters) {
        final lat = r.lat, lon = r.lon;
        if (lat == null || lon == null) continue;
        final p = plane(lat, lon);
        out.add(StackIcon(id: 'repeater:${r.listId}/${r.item}', kind: StackKind.repeater, name: r.name, lat: lat, lon: lon, x: p.x, y: p.y));
      }
    }
    // The pins of a repeater notebook (template `repeaters`) are repeaters too. The person's other notebooks' pins are never grouped.
    final nb = widget.notebooks;
    if (nb != null) {
      for (final e in _pins) {
        final place = e.place;
        if (place == null || !_pinNames.containsKey(e.id) || nb.notebook(e.notebookId)?.isRepeaters != true) continue;
        final p = plane(place.lat, place.lon);
        out.add(StackIcon(id: 'nbpin:${e.id}', kind: StackKind.repeater, name: entryTitle(e), lat: place.lat, lon: place.lon, x: p.x, y: p.y));
      }
    }
    final roads = widget.roadEvents;
    if (roads != null) {
      for (final e in roads.events) {
        final at = e.chipAt;
        final p = plane(at.lat, at.lon);
        out.add(StackIcon(id: 'road:${e.id}', kind: StackKind.roadEvent, name: e.road, lat: at.lat, lon: at.lon, x: p.x, y: p.y));
      }
    }
    return out;
  }

  /// One drawn diameter at this zoom, in points: the larger of a repeater's disc and a road chip's, each by the zoom curve.
  double _stackDiameter() => math.max(kFanDisc * iconScaleAt(_zoom), 18 * (0.8 + (1.15 - 0.8) * ((_zoom - 9) / 6).clamp(0.0, 1.0)));

  /// The disc of a group marker at this zoom, in points: no smaller than 0.75 of full size (see the style's stack layer).
  double _markerDiameter() => kFanDisc * math.max(kMarkerMin, iconScaleAt(_zoom));

  /// When a tap on the dim folded a fan: the map under the dim is told of that tap too, and it is not a second one.
  DateTime _dimTapAt = DateTime.fromMillisecondsSinceEpoch(0);
  Offset _dimTapPos = Offset.zero;

  /// Groups the icons that overlap now, and when the groups changed draws their markers and leaves their members out of the layers.
  Future<void> _updateStacks() async {
    final c = _controller;
    if (c == null || !_styleReady || !_mapSettled || !mounted) return;
    final groups = groupIcons(_stackIcons(), diameter: _stackDiameter(), markerDiameter: _markerDiameter(), previous: _stackGroups);
    final sig = groups.map((g) => g.key).join(';');
    if (sig == _stackSig) return;
    _stackSig = sig;
    _stackGroups = groups;
    if (_fan != null && !groups.any((g) => g.key == _fan!.key)) _foldFan();
    final images = _pinImages;
    final p = _palette;
    final ratio = images?.ratio ?? 3;
    final features = <Map<String, dynamic>>[];
    try {
      for (final g in groups) {
        final road = g.members.where((m) => m.kind == StackKind.roadEvent).firstOrNull;
        final name = 'stack-${g.kind.name}-${g.badge}${g.kind == StackKind.roadEvent ? '-${_roadKindOf(road)?.name}' : ''}';
        await images?.ensureNamed(name, () => renderStackMarkerPng(g.kind, g.badge, p, road: _roadKindOf(road) ?? RoadEventKind.work, ratio: ratio));
        features.add({
          'type': 'Feature',
          'geometry': {'type': 'Point', 'coordinates': [g.lon, g.lat]},
          'properties': {'img': name, 'gkey': g.key},
        });
      }
      await c.setGeoJsonSource(kStackSource, {'type': 'FeatureCollection', 'features': features});
      final keys = [for (final g in groups) for (final m in g.members) if (m.id.startsWith('repeater:')) m.id.substring('repeater:'.length)];
      final ids = [for (final g in groups) for (final m in g.members) if (m.kind == StackKind.roadEvent) m.id.substring('road:'.length)];
      await c.setFilter(kUserRepeaters, userRepeatersFilter(keys));
      await c.setFilter(kRoadEventChips, roadChipsFilter(ids));
      final pinIds = [for (final g in groups) for (final m in g.members) if (m.id.startsWith('nbpin:')) m.id.substring('nbpin:'.length)];
      if (pinIds.isNotEmpty || _nbPinsFiltered) {
        _nbPinsFiltered = pinIds.isNotEmpty;
        await c.setFilter(kNotebookPins, notebookPinsFilter(pinIds));
      }
    } catch (_) {}
  }

  RoadEventKind? _roadKindOf(StackIcon? m) {
    if (m == null) return null;
    final id = m.id.substring('road:'.length);
    return widget.roadEvents?.events.where((e) => e.id == id).firstOrNull?.kind;
  }

  /// A tap on a group marker by where it is drawn: its disc and its badge, each with a 44 point target at the least. It wins over the
  /// single icons beneath it (the map's own query can miss the marker's edge or return a repeater under it).
  Future<bool> _tapStackMarker(math.Point<double> point) async {
    final c = _controller;
    if (c == null || _stackGroups.isEmpty) return false;
    try {
      final ratio = plat.isAndroid && mounted ? MediaQuery.devicePixelRatioOf(context) : 1.0;
      final tx = point.x / ratio, ty = point.y / ratio;
      final md = _markerDiameter();
      IconGroup? best;
      var bestD = double.infinity;
      for (final g in _stackGroups) {
        final p = await c.toScreenLocation(LatLng(g.lat, g.lon));
        final cx = p.x / ratio, cy = p.y / ratio;
        for (final (i, k) in markerCircles(0, 0, g.count, md).indexed) {
          final px = cx + k.x, py = cy + k.y;
          final d = math.sqrt((tx - px) * (tx - px) + (ty - py) * (ty - py));
          if (d <= math.max(kStackTargetMin / 2, k.r)) {
            // The disc's own centre is the better guess where both are reached.
            final score = i == 0 ? d : d + 0.001;
            if (score < bestD) {
              bestD = score;
              best = g;
            }
          }
        }
      }
      if (best != null) {
        HapticFeedback.selectionClick();
        await _openGroup(best);
        return true;
      }
    } catch (_) {}
    return false;
  }

  /// A tap on a group marker: its fan opens (or, over 8 members, its list).
  Future<bool> _tapStack(math.Point<double> point) async {
    final c = _controller;
    if (c == null || _stackGroups.isEmpty) return false;
    try {
      for (final h in await _query(c, point, const [kStackMarkers])) {
        final key = h is Map && h['properties'] is Map ? (h['properties'] as Map)['gkey'] : null;
        final g = _stackGroups.where((x) => x.key == key).firstOrNull;
        if (g != null) {
          HapticFeedback.selectionClick();
          await _openGroup(g);
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  Future<Uint8List> _discPng(StackIcon m) async {
    final road = m.kind == StackKind.roadEvent ? _roadKindOf(m) : null;
    final key = '${m.kind.name}-${road?.name}';
    return _discPngs[key] ??= await renderStackDiscPng(m.kind, _palette, road: road ?? RoadEventKind.work, ratio: _images3());
  }

  double _images3() => _pinImages?.ratio ?? 3;

  Future<void> _openGroup(IconGroup g) async {
    final c = _controller;
    if (c == null) return;
    if (g.needsSheet) {
      if (mounted) await _showStackSheet(g);
      return;
    }
    try {
      final ratio = plat.isAndroid && mounted ? MediaQuery.devicePixelRatioOf(context) : 1.0;
      Future<({double x, double y})> screen(double lat, double lon) async {
        final p = await c.toScreenLocation(LatLng(lat, lon));
        return (x: p.x / ratio, y: p.y / ratio);
      }

      final centre = await screen(g.lat, g.lon);
      final truth = [for (final m in g.members) await screen(m.lat, m.lon)];
      for (final m in g.members) {
        await _discPng(m);
      }
      if (!mounted) return;
      final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
      final size = stack != null && stack.hasSize ? stack.size : _mapSize;
      final top = _boxOf(_headerKey)?.bottom ?? 0, bottom = _boxOf(_panelKey)?.top ?? size.height;
      final radius = fanRadius(g.count);
      final at = fanCentre(centre, free: (left: 0, top: top, right: size.width, bottom: bottom), radius: radius);
      final discs = fanDiscs(centre: at, from: truth, radius: radius);
      setState(() {
        _fan = g;
        _fanLayout = FanLayout(centre: at, discs: discs, truth: truth);
      });
    } catch (_) {}
  }

  /// The fan folds: a tap on the map or the dim, Back, a pan or zoom, a card that opens.
  void _foldFan() {
    if (_fan == null) return;
    if (mounted) {
      setState(() {
        _fan = null;
        _fanLayout = null;
      });
    } else {
      _fan = null;
      _fanLayout = null;
    }
  }

  /// A disc of a fan (or a row of the list) was chosen: the icon's usual card opens, and the fan folds.
  void _pickStackMember(StackIcon m) {
    _foldFan();
    HapticFeedback.selectionClick();
    if (m.id.startsWith('repeater:')) {
      final ref = m.id.substring('repeater:'.length).split('/');
      final u = widget.userLayers;
      if (u != null && ref.length == 2 && u.selectRepeater(ref[0], int.tryParse(ref[1]) ?? -1) != null) {
        if (nav.selected != null) nav.clearSelection();
      }
    } else if (m.id.startsWith('nbpin:')) {
      final e = _pins.where((p) => p.id == m.id.substring('nbpin:'.length)).firstOrNull;
      if (e != null && mounted) _notebookCard(e);
    } else if (m.id.startsWith('road:')) {
      final r = widget.roadEvents;
      if (r != null) {
        if (nav.selected != null) nav.clearSelection();
        widget.userLayers?.clearRepeater();
        r.select(m.id.substring('road:'.length));
      }
    }
  }

  Future<void> _showStackSheet(IconGroup g) async {
    final pngs = [for (final m in g.members) await _discPng(m)];
    if (!mounted) return;
    final picked = await showModalBottomSheet<StackIcon>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => StackListSheet(group: g, pictures: pngs),
    );
    if (picked != null && mounted) _pickStackMember(picked);
  }

  Widget? _fanOverlay() {
    final g = _fan, layout = _fanLayout;
    if (g == null || layout == null) return null;
    return StackFan(
      key: const ValueKey('stack-fan'),
      group: g,
      layout: layout,
      pictures: {for (final m in g.members) m.id: _discPngs['${m.kind.name}-${m.kind == StackKind.roadEvent ? _roadKindOf(m)?.name : null}']},
      onPick: _pickStackMember,
      onFold: _foldFan,
      onDimTap: (at) {
        _dimTapAt = DateTime.now();
        _dimTapPos = at;
      },
    );
  }

  // ---- position -----------------------------------------------------------------------------------------

  void _onLocation() {
    if (!mounted) return;
    _pushPosition();
    final f = location.fix;
    _overviewPosition.value = f == null ? null : (lat: f.lat, lon: f.lon, heading: f.heading ?? _lastHeading);
    final fix = location.fix;
    if (fix != null && maps.follow != FollowMode.free) _followTo(fix);
    setState(() {});
  }

  Future<void> _pushPosition() async {
    final c = _controller;
    if (c == null || !_styleReady) return;
    final fix = location.fix;
    final features = <Map<String, dynamic>>[];
    if (fix != null) {
      // While the camera glides from fix to fix the marker is drawn where the camera has got to, so it stays on its spot.
      final shown = _gliding ? _shownPose : null;
      final lat = shown?.lat ?? fix.lat, lon = shown?.lon ?? fix.lon;
      features.add({
        'type': 'Feature',
        'geometry': {
          'type': 'Polygon',
          'coordinates': [circleRing(lat, lon, fix.accuracyM)],
        },
        'properties': <String, dynamic>{},
      });
      if (fix.heading != null) _lastHeading = fix.heading;
      // Heading up, the map turns to the heading as it glides; the arrow turns with it.
      final heading = shown != null && maps.follow == FollowMode.headingUp && (fix.heading ?? _lastHeading) != null ? shown.bearing : fix.heading ?? _lastHeading;
      features.add({
        'type': 'Feature',
        'geometry': {
          'type': 'Point',
          'coordinates': [lon, lat],
        },
        'properties': {'heading': ?heading},
      });
    }
    try {
      await c.setGeoJsonSource(kPositionSource, {'type': 'FeatureCollection', 'features': features});
    } catch (_) {}
  }

  Future<void> _followTo(Fix fix) async {
    final c = _controller;
    if (c == null) return;
    final guiding = nav.guiding;
    // While guiding and standing still the map keeps pointing along the route.
    final routeBearing = guiding ? nav.progress?.routeBearingDeg.toDouble() : null;
    final bearing = maps.follow == FollowMode.headingUp ? (fix.heading ?? routeBearing ?? _lastHeading ?? _bearing) : 0.0;
    final zoom = math.max(_zoom, guiding ? 16 : 14).toDouble();
    if (guiding && !_mapSize.isEmpty && mounted) return _guideTo(c, fix, bearing, zoom);
    _stopGlide();
    await _padTo(c, EdgeInsets.zero);
    await c.animateCamera(
      CameraUpdate.newCameraPosition(CameraPosition(
        target: LatLng(fix.lat, fix.lon),
        zoom: zoom,
        bearing: bearing,
      )),
      duration: const Duration(milliseconds: 400),
    );
  }

  /// Gives the map [pad] as its padding (content insets, in logical points: the map package turns them into the screen's
  /// pixels with the screen's pixel ratio), unless it already has it. A platform without them keeps what it has.
  Future<void> _padTo(MapLibreMapController c, EdgeInsets pad) async {
    final was = _camPad;
    if (was != null && (was.left - pad.left).abs() < 0.5 && (was.top - pad.top).abs() < 0.5 && (was.right - pad.right).abs() < 0.5 && (was.bottom - pad.bottom).abs() < 0.5) return;
    try {
      await c.updateContentInsets(pad);
      _camPad = pad;
    } catch (_) {}
  }

  /// What is over the map while guiding, measured from the layout ([GuideCovers]); in the map's points, as the live map fills
  /// the stack.
  GuideCovers _guideCovers() {
    final map = _mapSize;
    if (_coveredLeft() != null) {
      // Side by side: the banner and the bar are in the column on the left; the scale, the credits, the mini map and the buttons
      // are in the map's corners.
      return GuideCovers(left: _coveredLeft(), tiles: [?_boxOf(_scaleKey), ?_boxOf(_creditsKey), ?_boxOf(_insetKey), ?_boxOf(_controlsKey)]);
    }
    if (map != _bannerFootFor) {
      _bannerFootFor = map;
      _bannerFoot = null;
    }
    final banner = _boxOf(_headerKey)?.bottom;
    if (banner != null) _bannerFoot = math.max(_bannerFoot ?? banner, banner);
    return GuideCovers(
      top: _bannerFoot,
      bottom: _boxOf(_panelKey)?.top,
      tiles: [?_boxOf(_scaleKey), ?_boxOf(_creditsKey), ?_boxOf(_insetKey), ?_boxOf(_controlsKey)],
    );
  }

  /// Where the position sits on the live map while guiding, heading up or north up (Find me after moving the map comes back here
  /// too): low in the free map ([guidanceAnchor]); with the live map in the corner, in its middle.
  Offset _guideAnchor() {
    final map = _mapSize;
    if (_swapped || _measure != null) return map.center(Offset.zero);
    final covers = _guideCovers();
    final free = guidanceFreeMap(map, covers, safe: MediaQuery.paddingOf(context));
    return guidanceAnchor(free, tiles: covers.tiles, reach: math.max(kPositionDotReach, VehicleArrow.reach));
  }

  /// Whether the camera and the marker are gliding from fix to fix (guiding and following).
  bool get _gliding => _shownPose != null && nav.guiding && maps.follow != FollowMode.free;

  void _stopGlide() {
    _glide = null;
    _shownPose = null;
    _lastFixAt = null;
    _glideTicker?.stop();
  }

  /// Guiding: the map follows the phone from fix to fix with the position on its anchor ([_guideAnchor]). The map has no padding
  /// of its own (the centre is worked out here), the first fix (or one far from the last) moves it with the map's animation, and
  /// each fix after that is a glide of the camera and the marker together ([GuideGlide]).
  Future<void> _guideTo(MapLibreMapController c, Fix fix, double bearing, double zoom) async {
    await _padTo(c, EdgeInsets.zero);
    if (!mounted) return;
    final to = (lat: fix.lat, lon: fix.lon, bearing: bearing);
    final now = DateTime.now();
    final since = _lastFixAt == null ? null : now.difference(_lastFixAt!);
    _lastFixAt = now;
    final g = _glide;
    final from = g != null ? g.at(_glideClock - _glideStart) : _shownPose;
    final ticker = _glideTicker ??= createTicker(_onGlideTick);
    final ticking = !ticker.muted; // The map is not drawn (the drive screen shows): no frames to glide in.
    if (from == null || !ticking || poseDistanceM(from, to) >= kGlideFarthestM || (zoom - _glideZoom).abs() > 0.01) {
      _glide = null;
      ticker.stop();
      _shownPose = to;
      _glideZoom = zoom;
      final (lat, lon) = cameraCentreFor(to.lat, to.lon, bearing: to.bearing, zoom: zoom, map: _mapSize, anchor: _guideAnchor());
      await c.animateCamera(CameraUpdate.newCameraPosition(CameraPosition(target: LatLng(lat, lon), zoom: zoom, bearing: to.bearing)), duration: const Duration(milliseconds: 900));
      return;
    }
    _glide = GuideGlide(from: from, to: to, duration: glideDuration(since));
    _glideStart = _glideClock;
    if (!ticker.isActive) {
      _glideClock = Duration.zero;
      _glideStart = Duration.zero;
      ticker.start();
    }
  }

  /// A frame of the glide: the camera and the marker move to where the glide has got to, together (a frame is skipped while the
  /// last move is still on its way to the map).
  void _onGlideTick(Duration elapsed) {
    _glideClock = elapsed;
    final g = _glide, c = _controller;
    if (g == null || c == null || !mounted || !nav.guiding || maps.follow == FollowMode.free || _mapSize.isEmpty) {
      _stopGlide();
      return;
    }
    if (_glideBusy) return;
    final t = elapsed - _glideStart;
    final p = g.at(t);
    final done = g.doneAt(t);
    _shownPose = p;
    if (done) {
      _glide = null;
      _glideTicker?.stop();
    }
    _glideBusy = true;
    final (lat, lon) = cameraCentreFor(p.lat, p.lon, bearing: p.bearing, zoom: _glideZoom, map: _mapSize, anchor: _guideAnchor());
    unawaited(() async {
      try {
        // Both are sent before either is waited for, so the map draws them in the same frame.
        final moved = c.moveCamera(CameraUpdate.newCameraPosition(CameraPosition(target: LatLng(lat, lon), zoom: _glideZoom, bearing: p.bearing)));
        final pushed = _pushPosition();
        await moved;
        await pushed;
      } catch (_) {
      } finally {
        _glideBusy = false;
      }
    }());
  }

  // ---- navigation: route, pins, camera --------------------------------------------------------------------

  /// The route and pin sources follow the navigation state.
  Future<void> _pushNav() async {
    final c = _controller;
    if (c == null || !_styleReady) return;
    final mark = _stepPoint() ?? _spot;
    final choice = nav.routeChoice;
    final results = nav.searchOpen ? nav.results.where((r) => !r.isMember).toList() : const <MapPlace>[];
    final selected = nav.selected ?? _searchSheetPin ?? _hiddenRepeaterPin;
    final sig = '${nav.routes.map((r) => r.routeId).join('+')}|${nav.routeIndex}|${selected?.id}|${nav.phase == NavPhase.previewing}|${_area?.place.id}|${results.map((r) => r.id).join(',')}|${mark?.lat},${mark?.lon}|$_notebookSig|${choice?.token}';
    if (sig == _navSig) return;
    _navSig = sig;
    try {
      await _ensureRouteTimeImages();
      if (!mounted || c != _controller || sig != _navSig || choice?.token != nav.routeChoice?.token) return;
      await c.setGeoJsonSource(kRouteSource, routeGeoJson(
        choice == null ? nav.routes : [nav.route!, ...nav.routeComparisonCandidates], nav.routeIndex,
        fmt: nav.phase == NavPhase.previewing ? nav.fmt : null,
      ));
      // An area's card draws its outline only: no dot.
      final pinImages = await _placePinImages();
      if (!mounted || c != _controller || sig != _navSig) return;
      final areaOn = _area != null && nav.selected?.id == _area!.place.id;
      await c.setGeoJsonSource(kPinSource, pinGeoJson(areaOn ? null : selected, results, mark: mark, pinImages: pinImages));
    } catch (e) {
      appLog.add(LogLevel.standard, 'ERROR', 'map pins and routes not drawn: $e');
    }
    await _pushArea(c);
  }

  /// The images of the routes' time labels the map is about to name (one per text and state), added once each.
  Future<void> _ensureRouteTimeImages() async {
    final images = _pinImages;
    if (images == null || nav.phase != NavPhase.previewing || nav.routes.isEmpty) return;
    final ratio = pinImageRatio(widget.imagePixelRatio ?? (mounted ? MediaQuery.devicePixelRatioOf(context) : 1.0));
    final route = _palette['route'];
    try {
      for (final l in routeLabels(nav.routes, nav.routeIndex, nav.fmt)) {
        await images.ensureNamed(l.image, () => renderRouteTimePng(l.text, selected: l.selected, route: route, ratio: ratio));
      }
    } catch (e) {
      appLog.add(LogLevel.standard, 'ERROR', 'map route time labels not drawn: $e');
    }
  }

  /// The map images of the chosen place and the search results that are notebook entries: the entry's icon in the pin style, as its
  /// notebook pin is drawn (their pins show it instead of a plain dot). By place id; empty for none.
  Future<Map<String, String>> _placePinImages() async {
    final images = _pinImages, nb = widget.notebooks;
    final out = <String, String>{};
    if (images == null) return out;
    // A dropped pin, and the destination while choosing directions, are a map pin in the person's pin style (not a dot).
    final sel = nav.selected;
    if (sel != null && !sel.isCategory && (sel.matched == 'pin' || sel.isCoordinates || nav.phase == NavPhase.previewing)) {
      try {
        out[sel.id] = await images.ensurePlain(_palette['pin']);
        appLog.add(LogLevel.standard, 'INFO', 'map pin image ${out[sel.id]} for ${sel.id}');
      } catch (e) {
        appLog.add(LogLevel.standard, 'ERROR', 'map pin image failed: $e');
      }
    }
    if (nb == null || _pins.isEmpty) return out;
    final places = [?sel, if (nav.searchOpen) ...nav.results.where((p) => !p.isMember)];
    for (final p in places) {
      if (p.isCategory) continue;
      final e = notebookEntryFor(p, _pins, savedKey: nav.savedFor(p)?.key);
      if (e == null) continue;
      final look = PinLook.of(e, nb.notebook(e.notebookId), tactical: widget.themeId == CacheThemeId.tactical);
      try {
        out[p.id] = await images.ensure(look.icon.id, look.glyph, look.tint);
      } catch (_) {}
    }
    return out;
  }

  void _onNav() {
    if (!mounted) return;
    // The step card shows only turns of the route on screen: another route, way of travel, a new set of routes, Start or Back
    // close it (a new route is then fitted into view as always).
    if (_step != null && (nav.phase != NavPhase.previewing || nav.routing || nav.route == null || _stepKey() != _stepFor)) {
      _step = null;
      _stepFor = null;
    }
    if (!_driveOn) _peek = false;
    if (!_driveShown) {
      _driveBuilt = false;
      _reportDrive();
    }
    // A spot shown from elsewhere is marked until the phase changes (a route shown, started or ended).
    if (_spot != null && nav.phase != _spotPhase) _spot = null;
    _takeShow();
    _pushNav();
    _elevation.request(nav.phase == NavPhase.browsing ? null : nav.route, following: nav.guiding);
    if (!nav.guiding) {
      _bannerFoot = null;
      if (_shownPose != null) _stopGlide();
    }
    // Start: the map goes to the guidance view at once from the last known position, moving or not (it no longer waits for the
    // next fix, which a phone standing still may not send for a long time). Once laid out, so the banner and the bar are measured.
    final started = nav.guiding && !_wasGuiding;
    _wasGuiding = nav.guiding;
    if (started) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final f = location.fix;
        if (mounted && nav.guiding && f != null && maps.follow != FollowMode.free) _followTo(f);
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
    if (!nav.guiding || nav.arrived) {
      _swapped = false;
      if (!nav.guiding) _elevation.setOpen(false);
    }
    final r = nav.route;
    // A new set of routes: show all of the chosen one.
    if (_controller != null && _styleReady && nav.phase == NavPhase.previewing && r != null && _fitFor != _routesKey) {
      _fitFor = _routesKey;
      _refits = 0;
      _fitRoute(r);
    }
    if (nav.phase == NavPhase.browsing) {
      _fitFor = null;
      _fitPad = null;
    }
    // Another card, or none: the area's outline goes with its card.
    if (_area != null && nav.selected?.id != _area!.place.id) _area = null;
    if (_searchOutline?.$1 != nav.selected?.id) _searchOutline = null;
    // A place was chosen: bring it into view (a town or county: the whole area).
    final sel = nav.selected;
    if (nav.phase == NavPhase.browsing && sel != null && _focusFor != sel.id) {
      _focusFor = sel.id;
      final a = _area;
      if (a != null && a.place.id == sel.id) {
        _fitAreaOutline(a);
      } else if (sel.bbox != null) {
        unawaited(_fitSearchBounds(sel));
      } else if (sel.matched == 'pin') {
        unawaited(_lookUpPinCounty(sel));
        _focusPin(sel);
      } else {
        // Any other place with a card (a coordinate search, a searched or saved place): the same slide, so its pin shows above the card.
        _focusPin(sel);
      }
    }
    if (sel == null) _focusFor = null;
    setState(() {});
  }

  /// How much of the map's foot the scale and the credits cover (with the panel under them on a phone), from where they were
  /// laid out; null when they are not shown or not laid out yet.
  double? _coveredFoot() {
    final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    final box = _bottomKey.currentContext?.findRenderObject() as RenderBox?;
    if (stack == null || box == null || !stack.hasSize || !box.hasSize) return null;
    return stack.size.height - box.localToGlobal(Offset.zero, ancestor: stack).dy;
  }

  /// How far over the map the column on the left reaches (the header and the panel, from [kSideCardWidth] wide), from where it
  /// was laid out; null when there is no such column (a phone) or it is not laid out yet.
  double? _coveredLeft() {
    final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    final box = _sideKey.currentContext?.findRenderObject() as RenderBox?;
    if (stack == null || box == null || !stack.hasSize || !box.hasSize) return null;
    return box.localToGlobal(Offset(box.size.width, 0), ancestor: stack).dx;
  }

  /// How far in from the map's right edge its buttons reach (Layers, Find me), from where they were laid out; null when they
  /// are not shown or not laid out yet.
  double? _coveredRight() {
    final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    final box = _controlsKey.currentContext?.findRenderObject() as RenderBox?;
    if (stack == null || box == null || !stack.hasSize || !box.hasSize) return null;
    return stack.size.width - box.localToGlobal(Offset.zero, ancestor: stack).dx;
  }

  /// The box of [key]'s widget in the map's own points, from where it was laid out; null when it is not shown.
  Rect? _boxOf(GlobalKey key) {
    final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    final box = key.currentContext?.findRenderObject() as RenderBox?;
    if (stack == null || box == null || !stack.hasSize || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero, ancestor: stack) & box.size;
  }

  /// The room to leave around [r] fitted into view, from what is laid out over the map now. On a phone the route goes into
  /// the one of the map's two free rectangles that shows it larger ([routeFitRect]); from [kSideCardWidth] wide, beside the
  /// column on the left ([routeFitPadding]).
  EdgeInsets _fitPaddingFor(MapRoute r) {
    final screen = MediaQuery.sizeOf(context);
    final map = _fitMapSize();
    final covers = _phoneCovers();
    if (covers == null) {
      return routeFitPadding(screen: screen, map: map, coveredFoot: _coveredFoot(), coveredLeft: _coveredLeft(), coveredRight: _coveredRight());
    }
    final b = _fitBounds(r);
    final rect = routeFitRect(map: map, covers: covers, spanX: (b[3] - b[1]) / 360, spanY: _mercatorY(b[0]) - _mercatorY(b[2]));
    return EdgeInsets.fromLTRB(rect.left, rect.top, map.width - rect.right, map.height - rect.bottom);
  }

  /// What the route preview frames: every route (the chosen one and its alternatives, so all of them show above the panel); [r]'s own
  /// box when it is alone or the preview is not the one on screen. South, west, north, east.
  List<double> _fitBounds(MapRoute r) {
    if (nav.phase != NavPhase.previewing || nav.routes.length < 2) return r.bounds;
    var s = 90.0, w = 180.0, n = -90.0, e = -180.0;
    for (final x in nav.routes) {
      if (x.points.isEmpty) continue;
      final b = x.bounds;
      s = math.min(s, b[0]);
      w = math.min(w, b[1]);
      n = math.max(n, b[2]);
      e = math.max(e, b[3]);
    }
    return n < s ? r.bounds : [s, w, n, e];
  }

  /// The set of routes shown (their ids): a change of it, not the choice of another route, frames the routes again.
  String get _routesKey => nav.routes.map((x) => x.routeId).join('+');

  /// The size of the map a route is fitted on: the stack's, as laid out (the screen's before that).
  Size _fitMapSize() {
    final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    return stack != null && stack.hasSize ? stack.size : MediaQuery.sizeOf(context);
  }

  /// The pieces laid out over the map on a phone; null from [kSideCardWidth] wide (the panel is in the column on the left)
  /// and when nothing has been laid out yet.
  MapCovers? _phoneCovers() {
    if (_coveredLeft() != null) return null;
    final covers = MapCovers(header: _boxOf(_headerKey), chip: _boxOf(_chipKey), buttons: _boxOf(_controlsKey), scale: _boxOf(_scaleKey), credits: _boxOf(_creditsKey), panel: _boxOf(_panelKey));
    return covers.isEmpty ? null : covers;
  }

  /// What the map draws at the ends of the route shown before starting, at the sizes it draws them: the chosen place's pin
  /// where the route goes to and, when directions start from the phone (not From here), the position dot, with its heading
  /// marker when the heading is known.
  List<RouteEndMark> _routeEndMarks() {
    final to = nav.selected, fix = location.fix;
    return [
      if (to != null) RouteEndMark(lat: to.lat, lon: to.lon, reach: kPinSelectedReach),
      if (fix != null && nav.fromPlace == null)
        RouteEndMark(
          lat: fix.lat,
          lon: fix.lon,
          reach: (fix.heading ?? _lastHeading) == null ? kPositionDotReach : math.max(kPositionDotReach, VehicleArrow.reach),
        ),
    ];
  }

  /// Fits [r] into view clear of what covers the map ([_fitPaddingFor]). The panel for this route is laid out in the next
  /// frame, so what covers the map is read after that frame (not during this one, when the panel is still the last route's).
  void _fitRoute(MapRoute r) {
    final c = _controller;
    if (c == null || !_styleReady || r.points.length < 2) return;
    maps.setFollow(FollowMode.free); // GPS must not pull an exact preview out of view.
    _fitTouched = false;
    _fitPad = null;
    WidgetsBinding.instance.addPostFrameCallback((_) => _fitRouteNow(c, r));
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _fitRouteNow(MapLibreMapController c, MapRoute r) async {
    if (!mounted) return;
    if (_controller != c || nav.phase != NavPhase.previewing || nav.route?.routeId != r.routeId || _step != null) return;
    // The room what covers the map leaves ([_fitPad]: a change of it fits the route again). On a phone the pin and the
    // position dot at the route's ends are fitted into that free rectangle too, whole.
    final room = _fitPad = _fitPaddingFor(r);
    final fit = routeFitWithMarks(map: _fitMapSize(), room: room, bounds: _fitBounds(r), marks: _phoneCovers() == null ? const [] : _routeEndMarks());
    final b = fit.bounds, pad = fit.padding;
    // On Android the map keeps the fit's padding for the moves after it (MapLibre's camera for bounds carries it): whatever moves
    // the camera next sets the padding it means ([_padTo]).
    _camPad = null;
    try {
      await c.animateCamera(
        CameraUpdate.newLatLngBounds(LatLngBounds(southwest: LatLng(b[0], b[1]), northeast: LatLng(b[2], b[3])), left: pad.left, right: pad.right, top: pad.top, bottom: pad.bottom),
        duration: const Duration(milliseconds: 600),
      );
    } catch (_) {}
  }

  /// What covers the map changed under a route already fitted into view (the panel grew when its elevation chart arrived, the
  /// position chip appeared) and no finger has moved the map since: the route is fitted again, clear of what is there now.
  void _refitIfCoverChanged() {
    if (!mounted) return;
    final r = nav.route;
    final was = _fitPad;
    if (r == null || was == null || _fitTouched || nav.routing || nav.phase != NavPhase.previewing || _fitFor != _routesKey || _step != null) return;
    if (maps.follow != FollowMode.free) return; // Find me was tapped since: the map is on the position.
    if (_refits >= kRouteRefits) return;
    final now = _fitPaddingFor(r);
    if ((now.left - was.left).abs() < 1 && (now.top - was.top).abs() < 1 && (now.right - was.right).abs() < 1 && (now.bottom - was.bottom).abs() < 1) return;
    _refits++;
    _fitRoute(r);
  }

  // ---- stepping through the route's turns before Start ------------------------------------------------------

  /// What the step card was opened on: the route shown, among which routes, and the way of travel.
  String _stepKey() => '${nav.routes.map((r) => r.routeId).join('+')}|${nav.routeIndex}|${nav.mode}';

  /// Where the turn the step card shows is (marked on the map); null while the card is closed.
  GeoPoint? _stepPoint() {
    final i = _step, r = nav.route;
    if (i == null || r == null || nav.phase != NavPhase.previewing || i < 0 || i >= r.maneuvers.length) return null;
    final m = r.maneuvers[i];
    return GeoPoint(m.lat, m.lon);
  }

  /// The route panel's next arrow: the card opens on the route's first turn.
  void _openSteps() {
    final r = nav.route;
    if (r == null || r.maneuvers.isEmpty || nav.routing || nav.phase != NavPhase.previewing) return;
    setState(() {
      _step = 0;
      _stepFor = _stepKey();
    });
    _showStep();
  }

  /// The card's back and next arrows and its swipe (back from the first turn is [_closeSteps]).
  void _goStep(int i) {
    final r = nav.route;
    if (_step == null || r == null || i < 0 || i >= r.maneuvers.length || i == _step) return;
    setState(() => _step = i);
    _showStep();
  }

  /// The card's close button, its back arrow on the first turn, and the system Back: the routes again, and the whole route
  /// fitted into view as before.
  void _closeSteps() {
    if (_step == null) return;
    setState(() {
      _step = null;
      _stepFor = null;
    });
    _pushNav();
    final r = nav.route;
    if (r != null && nav.phase == NavPhase.previewing) _fitRoute(r);
  }

  /// Marks the turn shown and brings the map to it at a street's zoom, north up, in the middle of the room the header, the
  /// buttons and the card leave free (read after the card is laid out).
  void _showStep() {
    _pushNav();
    maps.setFollow(FollowMode.free);
    WidgetsBinding.instance.addPostFrameCallback((_) => _showStepNow());
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _showStepNow() async {
    final c = _controller, r = nav.route, at = _stepPoint();
    if (!mounted || c == null || !_styleReady || r == null || at == null) return;
    final map = _fitMapSize();
    final room = _fitPaddingFor(r);
    final anchor = Offset((room.left + map.width - room.right) / 2, (room.top + map.height - room.bottom) / 2);
    final (lat, lon) = cameraCentreFor(at.lat, at.lon, bearing: 0, zoom: kStepZoom, map: map, anchor: anchor);
    try {
      await _padTo(c, EdgeInsets.zero);
      await c.animateCamera(CameraUpdate.newCameraPosition(CameraPosition(target: LatLng(lat, lon), zoom: kStepZoom, bearing: 0)), duration: const Duration(milliseconds: 500));
    } catch (_) {}
  }

  /// A spot shown from outside the map (the route header's destination, a stop, a point of the elevation chart): brought to the
  /// middle of the room the header, the buttons and the route panel leave free, at least at zoom 14, north up (as the turn card's
  /// is). The map's middle was under the panel.
  Future<void> _showSpot(double lat, double lon) async {
    final c = _controller;
    if (c == null) return;
    maps.setFollow(FollowMode.free);
    final map = _fitMapSize();
    final zoom = math.max(_zoom, 14.0);
    final (clat, clon) = cameraCentreFor(lat, lon, bearing: 0, zoom: zoom, map: map, anchor: spotAnchor(map, _phoneCovers()));
    try {
      await _padTo(c, EdgeInsets.zero);
      await c.animateCamera(CameraUpdate.newCameraPosition(CameraPosition(target: LatLng(clat, clon), zoom: zoom, bearing: 0)), duration: const Duration(milliseconds: 500));
    } catch (_) {}
  }

  /// The dropped pin the map was slid to, where its card's top was then, and how often the slide was repeated (the card's lines
  /// settle a moment after it opens: the facts about the spot arrive).
  String? _pinShown;
  ({double lat, double lon})? _pinAt;
  double? _pinTop;
  int _pinRefits = 0;

  /// A slide asked for before the map was ready: made once its style has loaded.
  bool _slideWaits = false;

  /// A dropped pin: the map slides so the pin shows in the free room above its card, not under it. The card is measured once it is
  /// laid out (the next frame), and the slide is made again when the card grows or shrinks and no finger has moved the map since.
  void _focusPin(MapPlace pin) => _focusCard(pin.id, pin.lat, pin.lon);

  /// The id of the card showing over the map now: the chosen place's, or the chosen repeater's (null when there is none).
  String? get _cardId {
    final sel = nav.selected;
    if (sel != null) return sel.id;
    final r = widget.userLayers?.selectedRepeater.value;
    return r == null ? null : 'repeater:${r.address}';
  }

  /// The slide for any card over a spot: a dropped pin, a place, a repeater.
  void _focusCard(String id, double lat, double lon) {
    _pinShown = id;
    _pinAt = (lat: lat, lon: lon);
    _pinTop = null;
    _pinRefits = 0;
    _fitTouched = false;
    WidgetsBinding.instance.addPostFrameCallback((_) => _slideToPin());
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _slideToPin() async {
    final at = _pinAt;
    if (!mounted || at == null || _cardId != _pinShown || nav.phase != NavPhase.browsing) return;
    // The map is not made yet (a cold launch): the slide waits for it, and is made when its style has loaded.
    if (_controller == null || !_styleReady) {
      _slideWaits = true;
      return;
    }
    _pinTop = _boxOf(_panelKey)?.top;
    await _showSpot(at.lat, at.lon);
  }

  /// The card changed height under a pin already brought into view, and no finger has moved the map since: slide again.
  void _reslidePin() {
    if (!mounted || _fitTouched || _pinRefits >= 3 || nav.phase != NavPhase.browsing || _cardId != _pinShown) return;
    final was = _pinTop, top = _boxOf(_panelKey)?.top;
    if (was == null || top == null || (top - was).abs() < 1) return;
    _pinRefits++;
    unawaited(_slideToPin());
  }

  Future<void> _focusOn(double lat, double lon) async {
    final c = _controller;
    if (c == null) return;
    maps.setFollow(FollowMode.free);
    try {
      await _padTo(c, EdgeInsets.zero);
      await c.animateCamera(CameraUpdate.newLatLngZoom(LatLng(lat, lon), math.max(_zoom, 14)), duration: const Duration(milliseconds: 500));
    } catch (_) {}
  }

  // ---- notebook pins -------------------------------------------------------------------------------------

  int _notebookSig = -1;
  List<NbEntry> _pins = const [];

  /// Each notebook pin's image name by entry id, and whether the pins layer carries a grouped-entries filter now.
  Map<String, String> _pinNames = const {};
  bool _nbPinsFiltered = false;

  /// The pin images the loaded style has (a new style has none).
  PinImages? _pinImages;

  /// The notebooks' pins follow their entries and map switches.
  Future<void> _pushNotebooks() async {
    final nb = widget.notebooks;
    final c = _controller;
    if (nb == null || c == null || !_styleReady || !_mapSettled || nb.revision == _notebookSig) return;
    _notebookSig = nb.revision;
    try {
      await nb.start();
      _pins = await nb.pins();
      // Each pin's image (its style, icon and colour) is drawn once and added to the style; the layer names it per feature.
      final images = _pinImages;
      final names = <String, String>{};
      if (images != null) {
        for (final e in _pins) {
          final look = PinLook.of(e, nb.notebook(e.notebookId), tactical: widget.themeId == CacheThemeId.tactical);
          names[e.id] = await images.ensure(look.icon.id, look.glyph, look.tint);
        }
      }
      _pinNames = names;
      await c.setGeoJsonSource(kNotebookSource, notebookPinsGeoJson(_pins, pinImages: names));
      unawaited(_updateStacks());
      // The chosen place's pin may be one of these entries: drawn again now that they are known.
      _navSig = null;
      await _pushNav();
    } catch (_) {}
  }

  int _userSig = -1;
  int _notebookSeen = -1;

  bool _trackStripShown = false, _drawingTracks = false, _drawTracksAgain = false;
  int _savedTrackRevision = -1, _trackStyle = -1, _liveCount = 0;
  int _trackDisplayLimit = 0;
  String? _liveId;
  List<NbEntry> _savedTrackEntries = const [];
  final _savedTrackGeometry = SavedTrackGeometryCache();
  Map<String, dynamic> _savedTrackData = emptyTracksGeoJson;
  TrackGeometry? _liveTrack;

  bool get _showTrackStrip {
    final tracks = widget.tracks;
    return tracks != null && (tracks.summary != null || tracks.problem != null || tracks.lastSaved != null);
  }

  void _tracksChanged() {
    if (!mounted || !widget.active) return;
    if (_showTrackStrip != _trackStripShown) {
      setState(() => _trackStripShown = _showTrackStrip);
      if (nav.route case final route? when nav.phase == NavPhase.previewing && !_fitTouched) {
        _fitRoute(route);
      }
    }
    unawaited(_pushTracks());
  }

  Future<void> _pushTracks() async {
    final c = _controller, tracks = widget.tracks;
    if (c == null || tracks == null || !_styleReady || !_mapSettled || _baseOnly || !widget.active || !phoneWindow.visible.value) return;
    if (_drawingTracks) {
      _drawTracksAgain = true;
      return;
    }
    _drawingTracks = true;
    final style = _styleGeneration;
    bool valid() => mounted && widget.active && identical(c, _controller) && style == _styleGeneration;
    try {
      final rev = widget.notebooks?.revision ?? 0;
      final limit = _zoom < 8 ? 700 : _zoom < 12 ? 2000 : _zoom < 15 ? 7000 : 16000;
      final rescale = limit != _trackDisplayLimit;
      final reload = rev != _savedTrackRevision;
      final restyle = style != _trackStyle;
      if (reload) {
        final entries = await tracks.visible();
        if (!valid()) return;
        await _savedTrackGeometry.refresh(entries, tracks.readGeometry);
        if (!valid()) return;
        if ((widget.notebooks?.revision ?? 0) != rev) {
          _drawTracksAgain = true;
          return;
        }
        _savedTrackEntries = entries;
        _savedTrackRevision = rev;
      }
      if (reload || rescale) {
        _savedTrackData = trackGeoJson(_savedTrackGeometry.geometry, perSegment: limit);
      }
      if (reload || rescale || restyle) await c.setGeoJsonSource(kSavedTrackSource, _savedTrackData);
      if (!valid()) return;
      final active = tracks.summary;
      final redraw = active?.id != _liveId || (active?.count ?? 0) != _liveCount;
      if (redraw) {
        if (active?.id != _liveId) {
          _liveTrack = null;
          _liveCount = 0;
          _liveId = active?.id;
        }
        if (active != null && active.count > _liveCount) {
          final added = await tracks.readGeometry(active.id, from: _liveCount);
          if (!valid() || tracks.summary?.id != active.id) return;
          final segments = [...?_liveTrack?.segments];
          if (added.firstContinues && segments.isNotEmpty && added.segments.isNotEmpty) {
            final previous = segments.removeLast();
            final first = added.segments.first;
            final points = [...previous.points, ...first.points];
            // Bound the live display tail while retaining the original samples
            // in the store, including those from early segments.
            final retained = points.length <= 32000 ? points : [
              ...displayTrackPoints(points.sublist(0, 16000), 8000), ...points.skip(16000),
            ];
            segments.add((reason: previous.reason, points: retained));
            segments.addAll(added.segments.skip(1));
          } else {
            segments.addAll(added.segments);
          }
          _liveTrack = TrackGeometry(added.track, segments);
          _liveCount = added.track.count;
        }
      }
      if (redraw || restyle || rescale) {
        final live = _liveTrack;
        await c.setGeoJsonSource(kLiveTrackSource, live == null ? emptyTracksGeoJson : trackGeoJson([live], perSegment: limit));
      }
      _trackStyle = style;
      _trackDisplayLimit = limit;
    } catch (_) {
      _savedTrackRevision = -1;
      _trackStyle = -1;
    } finally {
      _drawingTracks = false;
      if (_drawTracksAgain) {
        _drawTracksAgain = false;
        unawaited(_pushTracks());
      }
    }
  }

  Future<bool> _tapTrack(math.Point<double> point) async {
    final c = _controller, open = widget.onOpenEntry;
    if (c == null || open == null || _savedTrackEntries.isEmpty) return false;
    final hits = await _query(c, point, [kSavedTrackLine]);
    for (final hit in hits) {
      final properties = hit is Map ? hit['properties'] : null;
      final id = properties is Map ? properties['entry'] : null;
      final entry = _savedTrackEntries.where((e) => e.id == id).firstOrNull;
      if (entry != null && mounted) {
        open(entry);
        return true;
      }
    }
    return false;
  }

  Future<bool> _explainTrack() => confirmTrackLocation(context);

  Widget _trackLayout(Widget map) {
    final tracks = widget.tracks;
    if (tracks == null) return map;
    return LayoutBuilder(builder: (context, c) => Column(
      children: [
        Expanded(child: map),
        if (_showTrackStrip) ConstrainedBox(
          constraints: BoxConstraints(maxHeight: math.min(c.maxHeight, math.max(110, c.maxHeight * .52))),
          child: ListenableBuilder(
            listenable: tracks,
            builder: (context, _) {
              final pace = widget.paces;
              return TrackStrip(recorder: tracks, fmt: nav.fmt, open: widget.onOpenEntry,
                notebookName: (id) => widget.notebooks?.notebook(id)?.name,
                extra: pace == null ? null : PaceControls(counter: pace),
                paceStatus: pace == null ? null : PaceStatus(counter: pace),
              );
            },
          ),
        ),
      ],
    ));
  }

  /// A notebook's change can change its layer (a file's lines and areas, its map switch): the user layers are read again.
  void _notebooksChanged() {
    final nb = widget.notebooks;
    if (nb == null || nb.revision == _notebookSeen) return;
    _notebookSeen = nb.revision;
    unawaited(_pushTracks());
    widget.userLayers?.reload();
  }

  /// Repeater lists and imported lines and areas follow their switches.
  Future<void> _pushUser() async {
    final u = widget.userLayers;
    final c = _controller;
    if (u == null || c == null || !_styleReady || !_mapSettled || u.revision == _userSig) return;
    _userSig = u.revision;
    try {
      await c.setGeoJsonSource(kUserSource, await u.mapGeoJson());
    } catch (_) {}
    unawaited(_updateStacks());
  }

  /// A tap on a notebook pin opens its card; true when there was one.
  Future<bool> _tapNotebookPin(math.Point<double> point) async {
    final c = _controller;
    if (c == null || widget.notebooks == null || _pins.isEmpty) return false;
    try {
      final hits = await c.queryRenderedFeatures(point, [kNotebookPins], null);
      for (final h in hits) {
        final props = h is Map ? h['properties'] : null;
        final id = props is Map ? props['entry'] : null;
        final e = _pins.where((p) => p.id == id).firstOrNull;
        if (e != null) {
          if (mounted) _notebookCard(e);
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  /// A tap on a repeater selects it (UserLayersState.selectedRepeater) so its card can open; true when there was one.
  Future<bool> _tapRepeater(math.Point<double> point) async {
    final c = _controller;
    final u = widget.userLayers;
    if (c == null || u == null || u.drawnRepeaters.isEmpty) return false;
    try {
      final hits = await c.queryRenderedFeatures(point, [kUserRepeaters], null);
      for (final h in hits) {
        final ref = repeaterRef(h is Map ? h['properties'] : null);
        if (ref != null && u.selectRepeater(ref.$1, ref.$2) != null) {
          HapticFeedback.selectionClick();
          // One card at a time: the repeater's replaces a place's.
          if (nav.selected != null) nav.clearSelection();
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  /// A tap on a search result's pin opens that result's card; true when there was one.
  Future<bool> _tapResultPin(math.Point<double> point) async {
    final c = _controller;
    if (c == null || nav.results.isEmpty) return false;
    try {
      final hits = await c.queryRenderedFeatures(point, [kPinResults, if (_pinImages != null) kPinResultsIcon], null);
      for (final h in hits) {
        final props = h is Map ? h['properties'] : null;
        final id = props is Map ? props['id'] : null;
        final p = nav.results.where((r) => r.id == id && !r.isCategory).firstOrNull;
        if (p != null) {
          await _selectSearchResult(p);
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  MapPlace? _searchSheetPin;
  (String, Map<String, dynamic>)? _searchOutline;

  Widget? _searchResultIcon(MapPlace place) {
    if (place.isMember) {
      final m = widget.groupsMap?.searchMembers.where((m) => m.key == place.ref).firstOrNull;
      if (m == null) return null;
      return CircleAvatar(radius: 13, backgroundColor: m.color,
        child: Text(m.initial, style: const TextStyle(color: Color(0xFF101010), fontWeight: FontWeight.w600)));
    }
    final ref = place.ref;
    if (ref == null || !ref.startsWith('entry:')) return null;
    final e = _pins.where((e) => e.id == ref.substring(6)).firstOrNull;
    if (e == null) {
      return Icon(place.type == 'repeater' ? Icons.cell_tower : Icons.push_pin_outlined,
        color: pinTint(context, markerColor(place.pinColor).color), size: 26);
    }
    final look = PinLook.of(e, widget.notebooks?.notebook(e.notebookId), tactical: widget.themeId == CacheThemeId.tactical);
    return Icon(look.glyph, color: look.tint, size: 26);
  }

  /// Both the result row and its map marker use this selection path.
  Future<void> _selectSearchResult(MapPlace place) async {
    final ref = place.ref;
    final saved = ref?.startsWith('saved:') == true;
    final book = saved ? widget.notebooks?.savedPlaces : null;
    if (!place.isMine && !place.isMember && !saved) {
      nav.select(place);
      return;
    }
    final seq = ++_tapSeq;
    final query = nav.query;
    bool current() => mounted && seq == _tapSeq && nav.searchOpen && query == nav.query && nav.phase == NavPhase.browsing;
    void unavailable() {
      if (!current()) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('No longer available')));
    }

    void close() {
      nav.closeSearch();
      nav.clearSelection();
      widget.userLayers?.clearRepeater();
    }
    if (place.isMember) {
      final groups = widget.groupsMap;
      final member = groups?.searchMembers.where((m) => m.key == ref).firstOrNull;
      if (groups == null || member == null) {
        unavailable();
        return;
      }
      close();
      if (member.approximate) {
        _showMemberArea(member);
      } else {
        final lat = member.position.lat!, lon = member.position.lon!;
        if (member.hidden) {
          _searchSheetPin = MapPlace.pin(lat, lon, name: member.name);
          unawaited(_pushNav());
        }
        unawaited(_showSpot(lat, lon));
      }
      try {
        await _memberCard(groups, member);
      } finally {
        if (member.hidden && !member.approximate) {
          _searchSheetPin = null;
          if (mounted) unawaited(_pushNav());
        }
      }
      return;
    }
    if (ref == null) {
      unavailable();
      return;
    }
    if (saved && book == null) {
      try {
        final records = await nav.backend.savedPlaces();
        if (!current()) return;
        if (records.any((s) => s.key == ref.substring(6))) {
          nav.select(place);
          return;
        }
      } catch (e) {
        logError('Map search saved place', error: e);
      }
      unavailable();
      return;
    }
    if (ref.startsWith('entry:') || book != null) {
      NbEntry? entry;
      try {
        final notebooks = widget.notebooks;
        if (notebooks != null) {
          if (book == null) {
            entry = await notebooks.entry(ref.substring(6));
          } else {
            final pins = await notebooks.pins(notebookId: book.id);
            entry = pins.where((e) => e.place?.key == ref.substring(6)).firstOrNull;
            entry ??= pins.where((e) {
              final at = e.place;
              return at != null && (at.key ?? '').isEmpty && entryTitle(e) == place.name
                  && (at.lat - place.lat).abs() < 1e-6 && (at.lon - place.lon).abs() < 1e-6;
            }).singleOrNull;
          }
        }
      } catch (e) {
        logError('Map search notebook entry', error: e);
      }
      final picked = entry;
      if (!current()) return;
      if (picked == null || picked.draft || !picked.onMap || picked.place == null) {
        unavailable();
        return;
      }
      close();
      await _notebookCard(picked, fromSearch: true);
      return;
    }
    if (!ref.startsWith('item:')) {
      unavailable();
      return;
    }
    final parts = ref.substring(5).split('/');
    if (parts.length != 2) {
      unavailable();
      return;
    }
    final ord = int.tryParse(parts.last);
    final layers = widget.userLayers;
    if (layers == null || ord == null) {
      unavailable();
      return;
    }
    try {
      if (place.type == 'repeater') {
        final r = (await layers.repeaterSource(parts.first))?.rows.where((r) => r.item == ord).firstOrNull;
        if (!current()) return;
        if (r == null || !r.located) {
          unavailable();
          return;
        }
        close();
        layers.showRepeater(r);
        return;
      }
      final found = await layers.layerFeature(parts.first, ord);
      if (!current()) return;
      if (found == null) {
        unavailable();
        return;
      }
      final (layer, feature) = found;
      final hit = tapFeatureFrom(feature, source: TapSource.imported, kind: layer.name,
        tapLat: place.lat, tapLon: place.lon, notebookId: layer.notebookId);
      if (hit == null) {
        unavailable();
        return;
      }
      final choice = tapChoiceFor(hit, bbox: place.bbox, itemRef: ref);
      final geometry = feature['geometry'];
      if (!layer.visible && place.bbox != null && geometry is Map) {
        _searchOutline = (choice.place.id, Map<String, dynamic>.from(geometry));
      }
      HapticFeedback.selectionClick();
      _openTapChoice(choice);
    } catch (e) {
      logError('Map search selection', error: e);
      unavailable();
    }
  }

  Future<void> _fitSearchBounds(MapPlace place) async {
    final b = place.bbox;
    final c = _controller;
    if (b == null || c == null) return;
    if ((b[3] - b[1]).abs() < 1 && distanceM(b[0], b[1], b[2], b[3]) < 5) {
      await _showSpot(place.lat, place.lon);
      return;
    }
    maps.setFollow(FollowMode.free);
    WidgetsBinding.instance.ensureVisualUpdate();
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || nav.selected?.id != place.id || c != _controller) return;
    final pad = areaFitPadding(map: _fitMapSize(), header: _boxOf(_headerKey), chip: _boxOf(_chipKey),
      buttons: _boxOf(_controlsKey), panel: _boxOf(_panelKey));
    _camPad = null;
    try {
      await c.animateCamera(
        CameraUpdate.newLatLngBounds(LatLngBounds(southwest: LatLng(b[0], b[1]), northeast: LatLng(b[2], b[3])),
          left: pad.left, right: pad.right, top: pad.top, bottom: pad.bottom),
        duration: const Duration(milliseconds: 600),
      );
    } catch (_) {}
  }

  /// A repeater was chosen: its card shows; one chosen outside the map (its list notebook) is brought into view.
  void _onRepeater() {
    final u = widget.userLayers;
    final r = u?.selectedRepeater.value;
    if (u != null && r != null && u.focusPending) {
      u.focusPending = false;
      if (nav.selected != null) nav.clearSelection();
      if (r.located) _focusCard('repeater:${r.address}', r.lat!, r.lon!);
    }
    unawaited(_pushNav());
    if (mounted) setState(() {});
  }

  MapPlace? get _hiddenRepeaterPin {
    final layers = widget.userLayers;
    final r = layers?.selectedRepeater.value;
    if (r == null || !r.located) return null;
    final entry = r.notebookEntry;
    final hidden = entry == null ? layers?.layerById(r.listId)?.visible == false : !_pins.any((e) => e.id == entry.id);
    if (!hidden) return null;
    return MapPlace.pin(r.lat!, r.lon!, name: r.name);
  }

  /// The card of the repeater chosen on the map (null when none, or a place card or route is showing).
  Widget? _repeaterCard() {
    final u = widget.userLayers;
    final r = u?.selectedRepeater.value;
    if (u == null || r == null) return null;
    final here = nav.here;
    final entry = r.notebookEntry;
    final openEntry = widget.onOpenEntry;
    final openList = widget.onOpenRepeaterList;
    return RepeaterCard(
      repeater: r,
      distance: repeaterDistance(r, nav.fmt, fromLat: here?.lat ?? _lat, fromLon: here?.lon ?? _lon, fromMapCentre: here == null),
      onClose: u.clearRepeater,
      onDirections: nav.phase != NavPhase.browsing || !r.located
          ? null
          : () {
              u.clearRepeater();
              nav.openDirections(MapPlace.pin(r.lat!, r.lon!, name: r.name));
            },
      onOpenList: entry != null
          ? (openEntry == null ? null : () => openEntry(entry))
          : (openList == null ? null : () => openList(r)),
    );
  }

  /// The base map's label layers in the style applied last (read again only when the style changes).
  String? _labelStyle;
  List<String> _labelIds = const [];

  /// The town or county card a tap opened, its outline and facts; null when the card is something else.
  AreaChoice? _area;

  /// A place or area card is showing over the map (not while a search list or a route is): Back closes it.
  bool get _cardOpen => nav.phase == NavPhase.browsing && nav.selected != null && !(nav.searchOpen && nav.query.trim().isNotEmpty);

  /// The county line of the shown dropped pin ("Ada County, ID") and the place id it was looked up for; null until found or when the
  /// catalogue has no county there.
  (String, AreaHit)? _pinCounty;
  String? _pinCountyFor;

  /// Looks up the county of a dropped pin from what is on the phone (the catalogue's lookup never fetches).
  Future<void> _lookUpPinCounty(MapPlace pin) async {
    final src = _areaSource;
    _pinCountyFor = pin.id;
    _pinCounty = null;
    if (src == null) return;
    AreaHit? hit;
    try {
      hit = await src.areaAtPoint(pin.lat, pin.lon);
    } catch (_) {}
    if (!mounted || _pinCountyFor != pin.id) return;
    final c = hit?.county;
    if (hit == null || c == null) return;
    final guesses = hit.countyCandidates;
    // A county found from its outline is certain. One named from the boxes alone is a guess: it shows only when no other county's box
    // holds the point, and the outline is fetched right away to check it (below).
    if (guesses.length <= 1) setState(() => _pinCounty = (_countyText(c, hit!), hit));
    if (guesses.isNotEmpty) unawaited(_verifyPinCounty(pin, hit, guesses));
  }

  String _countyText(RegionRecord c, AreaHit hit) {
    final st = stateShort(c, hit);
    return [c.name, if (st.isNotEmpty) st].join(', ');
  }

  /// Checks a county guessed from the boxes against its real outline: each candidate's outline is fetched (kept on the phone) and the
  /// first that holds the pin is the county. None does: no county line. Offline, blocked by the mobile data setting or failing: the
  /// line stays as it was (shown only when one box held the point).
  Future<void> _verifyPinCounty(MapPlace pin, AreaHit hit, List<RegionRecord> candidates) async {
    final src = _areaSource;
    if (src is! AreaFetcher) return;
    try {
      final policy = widget.regions?.policy;
      if (policy != null && await policy.blocksDownload()) return;
    } catch (_) {}
    for (final cand in candidates) {
      Map<String, dynamic>? g;
      try {
        g = await (src as AreaFetcher).fetchGeometry(cand).timeout(_outlineFetchWait);
      } catch (_) {
        return;
      }
      if (!mounted || _pinCountyFor != pin.id) return;
      if (g == null) return;
      if (pointInGeometry(g, pin.lat, pin.lon)) {
        setState(() => _pinCounty = (_countyText(cand, hit), AreaHit(county: cand, state: hit.state)));
        return;
      }
    }
    if (mounted && _pinCountyFor == pin.id) setState(() => _pinCounty = null);
  }

  /// The county line of the card of [sel]: a dropped pin's looked-up county, or a town card's own "county, state" line; null for others.
  String? _countyLineFor(MapPlace sel) {
    final a = _area;
    if (a != null && a.place.id == sel.id) return a.isTown && sel.address.isNotEmpty ? sel.address : null;
    return _pinCountyFor == sel.id ? _pinCounty?.$1 : null;
  }

  /// The card's county line: the county's own card and outline replace the card shown.
  Future<void> _openCountyOf(MapPlace from) async {
    if (nav.selected?.id != from.id || nav.phase != NavPhase.browsing) return;
    await _openArea(from.lat, from.lon, ++_tapSeq, townOnly: false, countyOnly: true);
  }

  /// The room the shown area's outline was fitted into (its padding), for the fill's fade; null when none is shown.
  EdgeInsets? _areaPad;

  AreaSource? get _areaSource => widget.areas ?? widget.regions?.catalogue;

  List<String> _basemapLines() {
    final style = _styleJson;
    final base = maps.uses.where((u) => u.def.isBase).firstOrNull;
    if (style == null || base == null) return const [];
    return basemapLineLayers(style, basemapSource: sourceIdOf(base.def));
  }

  List<String> _basemapLabels() {
    final style = _styleJson;
    final base = maps.uses.where((u) => u.def.isBase).firstOrNull;
    if (style == null || base == null) return const [];
    if (!identical(style, _labelStyle)) {
      _labelStyle = style;
      _labelIds = basemapLabelLayers(style, basemapSource: sourceIdOf(base.def));
    }
    return _labelIds;
  }

  /// The card a tap on an imported file's line or area opened, and that file's notebook (its card's Open).
  ({String placeId, String notebookId})? _tappedBook;

  /// Counts taps, so a slow lookup of an earlier tap never opens over a later one.
  int _tapSeq = 0;

  /// How far around the tapped point the map's query reaches, in the point's own units (Android reports a tap in the screen's
  /// pixels, iOS in points): lines are a few points wide.
  static const double _tapReach = 12;

  /// What the map's query gives for [layers] around [point]: the features in the box ([_tapReach] each way, in the point's own units);
  /// when the box finds none (or the platform has no box query), the point's. [note] gets what each query returned, for the log.
  Future<List<dynamic>> _query(MapLibreMapController c, math.Point<double> point, List<String> layers, [StringBuffer? note]) async {
    if (layers.isEmpty) return const [];
    final r = _tapReach * (plat.isAndroid && mounted ? MediaQuery.devicePixelRatioOf(context) : 1.0);
    var found = const <dynamic>[];
    try {
      found = await c.queryRenderedFeaturesInRect(Rect.fromLTRB(point.x - r, point.y - r, point.x + r, point.y + r), layers, null);
      note?.write(' rect=${found.length}');
    } catch (e) {
      note?.write(' rect=error(${e.runtimeType})');
    }
    if (found.isNotEmpty) return found;
    try {
      found = await c.queryRenderedFeatures(point, layers, null);
      note?.write(' point=${found.length}');
    } catch (e) {
      note?.write(' point=error(${e.runtimeType})');
    }
    return found;
  }

  /// The style's source types and the line layers drawn from each, for the tap's log line: whether an overlay's layers are in the
  /// style at the time of the tap, and from what kind of source.
  String _styleNote(String? style) {
    if (style == null) return 'style=none';
    try {
      final j = jsonDecode(style) as Map;
      final sources = (j['sources'] as Map?) ?? const {};
      final layers = (j['layers'] as List?) ?? const [];
      final per = <String, int>{};
      for (final l in layers) {
        if (l is Map && l['type'] == 'line' && l['source'] is String) per['${l['source']}'] = (per['${l['source']}'] ?? 0) + 1;
      }
      return 'layers=${layers.length} sources=[${[for (final e in sources.entries) '${e.key}:${(e.value as Map)['type']}:${per[e.key] ?? 0}line'].join(' ')}]';
    } catch (_) {
      return 'style=unreadable';
    }
  }

  /// A tap on a base-map label (a place, a town, a point of interest, a road's name), else on a line or an area of an overlay or
  /// of a file imported into a Places notebook, opens its card (map_tap.dart chooses). Only on a tap: nothing runs while panning.
  /// True when there was one. [probe]: only asks whether something is under the tap and opens nothing (the directions are being chosen
  /// and a tap on empty map is Back, one on a label or a chip is not).
  Future<bool> _tapMapFeature(math.Point<double> point, LatLng at, {bool probe = false}) async {
    final c = _controller;
    if (c == null) return false;
    // A tap on a town's name TEXT wins over a public-place chip overlapping it; a chip merely beside the name (the tap on the chip) is
    // still the chip's (it is asked below, in the box around the tap).
    if (!probe && _areaSource != null && await _tapTownLabel(point, at, exact: true)) return true;
    final seq = ++_tapSeq;
    final hits = <TapFeature>[];
    // One line in the app log per tap: what was asked and what came back (Settings > Log, Standard).
    final note = StringBuffer();
    final ratio = plat.isAndroid && mounted ? MediaQuery.devicePixelRatioOf(context) : 1.0;
    note.write('tap point=(${point.x.toStringAsFixed(1)},${point.y.toStringAsFixed(1)}) at=(${at.latitude.toStringAsFixed(5)},${at.longitude.toStringAsFixed(5)}) ratio=$ratio reach=${(_tapReach * ratio).toStringAsFixed(1)} zoom=${_zoom.toStringAsFixed(1)} ${_styleNote(_styleJson)}');
    void logTap(String chose) => appLog.add(LogLevel.standard, 'INFO', 'map $note -> $chose');
    TapFeature? read(Object? raw, TapSource source, String kind, {String? notebookId}) =>
        tapFeatureFrom(raw, source: source, kind: kind, tapLat: at.latitude, tapLon: at.longitude, notebookId: notebookId);
    final labels = [for (final l in _basemapLabels()) if (!poiLayerIds.contains(l)) l];
    note.write(' | labels(${labels.length}):');
    for (final raw in await _query(c, point, labels, note)) {
      final f = read(raw, TapSource.basemap, '');
      if (f != null) hits.add(f);
    }
    // A city or town's own label opens that town's card (and outline): told apart from a road's name by asking its layer on its own.
    final areas = _areaSource;
    if (areas != null && hits.isNotEmpty) {
      final placeIds = [for (final l in _basemapLabels()) if (l.startsWith('places_locality')) l];
      if (placeIds.isNotEmpty) {
        final names = <String>{
          for (final raw in await _query(c, point, placeIds, note)) ?featureName(raw is Map ? raw['properties'] : null),
        };
        for (var i = 0; i < hits.length; i++) {
          final n = hits[i].name;
          if (n != null && names.contains(n)) hits[i] = hits[i].asPlaceLabel();
        }
      }
    }
    // The public places' chips are asked on their own, so they rank above a town or road name beside them (map_tap.dart).
    final chips = [for (final l in _basemapLabels()) if (poiLayerIds.contains(l)) l];
    if (chips.isNotEmpty) {
      note.write(' | pois:');
      for (final raw in await _query(c, point, chips, note)) {
        final f = tapFeatureFrom(raw, source: TapSource.basemap, kind: '', tapLat: at.latitude, tapLon: at.longitude, poi: true);
        if (f != null) hits.add(f);
      }
    }
    // A label is first whatever lies under it: the overlays and files are asked only when there is none.
    if (hits.isEmpty) {
      final u = widget.userLayers;
      if (u != null) {
        note.write(' | user:');
        for (final raw in await _query(c, point, const [kUserLines, kUserAreas], note)) {
          final props = raw is Map ? raw['properties'] : null;
          final layer = props is Map && props['layer'] is String ? u.layerById(props['layer'] as String) : null;
          final f = read(raw, TapSource.imported, layer?.name ?? '', notebookId: layer?.notebookId);
          if (f != null) hits.add(f);
        }
      }
      for (final use in maps.uses) {
        if (use.def.kind != LayerKind.vector) continue;
        final style = _styleJson;
        final drawn = style == null ? const <String>[] : overlayHitLayers(style, source: sourceIdOf(use.def));
        final asked = drawn.isEmpty ? overlayLayerIds(use.def) : drawn;
        note.write(' | ${use.def.id}(${drawn.isEmpty ? 'ids-not-in-style' : 'from-style'} ${asked.join(',')}):');
        for (final raw in await _query(c, point, asked, note)) {
          final f = read(raw, TapSource.overlay, use.def.title);
          if (f != null) hits.add(f);
        }
      }
    }
    // Nothing else is there: a named line of the base map (a path, a track, a road, a river) is a tap on that name, as its label is.
    if (hits.isEmpty) {
      final lines = _basemapLines();
      note.write(' | basemap-lines(${lines.length}):');
      for (final raw in await _query(c, point, lines, note)) {
        final f = read(raw, TapSource.basemap, '');
        if (f != null) hits.add(f);
      }
    }
    final f = pickTapFeature(hits);
    logTap(f == null ? 'nothing (${hits.length} read)' : '${f.source.name}/${f.tier.name} named=${f.named} of ${hits.length} read');
    if (seq != _tapSeq || !mounted) return false;
    if (probe) return f != null;
    // A town's label opens the town. Empty ground drops a pin there (or moves the pin that is shown): its card has Directions, and
    // its county line opens the county. Chips, own pins, lines and overlays rank above both.
    if (f == null) {
      HapticFeedback.selectionClick();
      _tappedBook = null;
      widget.userLayers?.clearRepeater();
      unawaited(nav.dropPin(at.latitude, at.longitude));
      return true;
    }
    if (f.placeLabel && areas != null && await _openArea(f.lat, f.lon, seq, townOnly: true, name: f.name)) return true;
    if (!mounted || seq != _tapSeq) return false;
    HapticFeedback.selectionClick();
    // A chip opens the place the places build linked it to (looked up by the chip's kind, name and point; no name-and-distance guess);
    // no link is the honest card. A town or road name is matched by name and distance, as before.
    // TRANSITION FALLBACK, to remove once every published places build has links (docs/PLACES-TILES.md, "Chip links"): places data
    // from before the links (a build with no poi_links) cannot answer a chip, so only then is the chip matched by name and distance.
    var candidates = const <MapPlace>[];
    MapPlace? linked;
    var oldData = false;
    if (f.poi && f.named && f.rawKind.isNotEmpty) {
      try {
        final a = await nav.backend.poiLink(kind: f.rawKind, name: f.name!, lat: f.lat, lon: f.lon).timeout(const Duration(seconds: 3));
        linked = a.place;
        oldData = !a.linksPresent;
      } catch (_) {}
    }
    if ((f.source == TapSource.basemap && f.tier == TapTier.label && f.named && !f.poi) || (oldData && f.named)) {
      // The places data the search box reads, for the label's name near it: the card then has what a search result has.
      try {
        candidates = (await nav.backend.search(f.name!, near: GeoPoint(f.lat, f.lon), limit: 5, meaning: false).timeout(const Duration(seconds: 3))).results;
      } catch (_) {}
    }
    if (seq != _tapSeq || !mounted || nav.phase != NavPhase.browsing) return true;
    final reachM = math.max(kLabelMatchFloorM, kLabelMatchReach * metresPerPoint(f.lat, _zoom));
    final byName = f.tier == TapTier.label && (!f.poi || oldData);
    final choice = tapChoiceFor(f, match: f.poi && !oldData ? linked : (byName ? matchLabelPlace(f, candidates, reachM: reachM) : null));
    if (f.tier == TapTier.label) {
      appLog.add(LogLevel.standard, 'INFO',
          'map tap ${f.poi ? 'poi' : 'label'} name="${f.name}" kind=${f.rawKind.isEmpty ? (f.kind.isEmpty ? '-' : f.kind) : f.rawKind} ${f.poi && !oldData ? 'link=${linked == null ? 'none' : 'found'}' : '${f.poi ? 'oldData ' : ''}candidates=${candidates.length} reachM=${reachM.round()}'} -> ${choice.place.id} ${choice.place.matched == kPoiMatched || choice.place.id.startsWith('loc:') ? 'no-match' : 'matched'}');
    }
    _openTapChoice(choice);
    return true;
  }

  void _openTapChoice(TapChoice choice) {
    final book = choice.notebookId;
    _tappedBook = book == null ? null : (placeId: choice.place.id, notebookId: book);
    widget.userLayers?.clearRepeater();
    nav.select(choice.place);
  }

  /// The card and outline of the town (or, on empty ground, the county) at a point, from what is on the phone: the catalogue's kept
  /// outlines ([AreaSource.storedGeometry] only reads files, it never fetches, so a tap never waits for the network). The outline is
  /// left out when its file is not there: the card then opens with the selection dot alone. True when a card opened.
  Future<bool> _openArea(double lat, double lon, int seq, {required bool townOnly, String? name, bool countyOnly = false}) async {
    final src = _areaSource;
    if (src == null) return false;
    AreaHit? hit;
    try {
      hit = await src.areaAtPoint(lat, lon);
    } catch (_) {}
    if (seq != _tapSeq || !mounted) return true;
    final rec = hit == null ? null : (townOnly ? hit.town : (countyOnly ? hit.county : areaOf(hit)));
    if (hit == null || rec == null) {
      appLog.add(LogLevel.standard, 'INFO', 'map area at (${lat.toStringAsFixed(5)},${lon.toStringAsFixed(5)}) -> none');
      return false;
    }
    Map<String, dynamic>? geometry;
    try {
      geometry = await src.storedGeometry(rec);
    } catch (_) {}
    if (seq != _tapSeq || !mounted || nav.phase != NavPhase.browsing) return true;
    // The county's own card, even where a town is also there (the pin card's county line).
    if (countyOnly) hit = AreaHit(county: hit.county, state: hit.state);
    final towns = hit.town == null && rec.kind == 'county' ? src.townsIn(rec) : const <RegionRecord>[];
    final choice = areaChoice(hit, geometry: geometry, fmt: nav.fmt, towns: towns);
    // One line per area opened: where its outline came from. A missing one is fetched below and its line is written when that ends.
    if (geometry != null) appLog.add(LogLevel.standard, 'INFO', 'map area ${rec.id} (${rec.kind}) outline source=stored reason=from stored file, no network');
    HapticFeedback.selectionClick();
    _tappedBook = null;
    widget.userLayers?.clearRepeater();
    _area = choice;
    nav.select(choice.place);
    // The card and the outline are up at once; the town's summary (from the places data, which may be slow or not there) joins the card
    // when it is found.
    if (hit.town != null && rec.id == hit.town!.id) unawaited(_addTownSummary(hit, geometry, towns, lat, lon, seq, choice));
    if (geometry == null) unawaited(_fetchOutline(src, rec, choice));
    return true;
  }

  /// The fetch of an outline that is not on the phone is the normal path (it starts as the card opens and is drawn as soon as it arrives);
  /// this only bounds a hung request.
  static const Duration _outlineFetchWait = Duration(seconds: 10);

  /// The outline of an area opened without one: fetched (and kept for next time) and drawn when it arrives, if that card is still the one
  /// shown. Offline, failed or late: the card stays as it is, with no outline. Writes the area's one log line.
  Future<void> _fetchOutline(AreaSource src, RegionRecord rec, AreaChoice shown) async {
    Map<String, dynamic>? g;
    var reason = 'no fetch available';
    if (src is AreaFetcher) {
      try {
        g = await (src as AreaFetcher).fetchGeometry(rec).timeout(_outlineFetchWait);
        if (g == null) reason = 'not available (offline or not published)';
      } on TimeoutException {
        reason = 'timeout after ${_outlineFetchWait.inSeconds} s';
      } catch (e) {
        reason = 'fetch failed (${e.runtimeType})';
      }
    }
    final c = _controller;
    final same = mounted && _area != null && _area!.place.id == shown.place.id && nav.selected?.id == shown.place.id;
    if (g == null || c == null || !same) {
      appLog.add(LogLevel.standard, 'INFO', 'map area ${rec.id} (${rec.kind}) outline source=none reason=${g != null ? 'arrived after the selection changed' : reason}');
      return;
    }
    appLog.add(LogLevel.standard, 'INFO', 'map area ${rec.id} (${rec.kind}) outline source=fetched reason=kept for next time');
    final cur = _area!;
    final next = AreaChoice(place: cur.place, info: cur.info, region: cur.region, geometry: g);
    _area = next;
    await _pushArea(c);
    unawaited(_fitAreaOutline(next));
  }

  Future<void> _addTownSummary(AreaHit hit, Map<String, dynamic>? geometry, List<RegionRecord> towns, double lat, double lon, int seq, AreaChoice shown) async {
    final rec = hit.town!;
    MapPlace? pack;
    try {
      final found = (await nav.backend.search(rec.name, near: GeoPoint(lat, lon), limit: 5, meaning: false).timeout(const Duration(seconds: 3))).results;
      final label = TapFeature(source: TapSource.basemap, tier: TapTier.label, name: rec.name, kind: '', lat: lat, lon: lon);
      pack = matchLabelPlace(label, found, reachM: math.max(kLabelMatchFloorM, 3000));
    } catch (_) {}
    appLog.add(LogLevel.standard, 'INFO', 'map area ${rec.id} places record: ${pack == null ? 'none' : pack.id}');
    // Only if that card is still the one on screen (a later tap, or the X, was not waited for).
    if (pack == null || !mounted || seq != _tapSeq || _area != shown || nav.selected?.id != shown.place.id) return;
    // The outline may have arrived (fetched) while the summary was being looked for: keep it.
    final geo = (_area != null && _area!.place.id == shown.place.id ? _area!.geometry : null) ?? geometry;
    final next = areaChoice(hit, pack: pack, geometry: geo, fmt: nav.fmt, towns: towns);
    _area = next;
    nav.select(next.place);
    // The card grew with its summary: fit again into what is left above it.
    unawaited(_fitAreaOutline(next));
  }

  /// The camera shows the whole area between the top controls and the card, as they are laid out now (measured, not a margin).
  Future<void> _fitAreaOutline(AreaChoice a) async {
    final c = _controller;
    if (c == null) return;
    final g = a.geometry;
    final b = (g == null ? null : geometryBounds(g)) ?? a.region.bbox;
    if (b == null || b[0] > b[2]) {
      _focusOn(a.place.lat, a.place.lon);
      return;
    }
    maps.setFollow(FollowMode.free);
    // The card is laid out in the frame after the selection: wait for it, so its top is where it really is.
    WidgetsBinding.instance.ensureVisualUpdate();
    await WidgetsBinding.instance.endOfFrame;
    // The card's last lines (a note under the summary) settle a moment later: measure it then.
    if (areaFitSettle > Duration.zero) await Future<void>.delayed(areaFitSettle);
    if (!mounted || _area != a) return;
    final size = _fitMapSize();
    final pad = areaFitPadding(map: size, header: _boxOf(_headerKey), chip: _boxOf(_chipKey), buttons: _boxOf(_controlsKey), panel: _boxOf(_panelKey));
    _areaPad = pad;
    _camPad = null;
    try {
      await c.animateCamera(
        CameraUpdate.newLatLngBounds(LatLngBounds(southwest: LatLng(b[1], b[0]), northeast: LatLng(b[3], b[2])), left: pad.left, right: pad.right, top: pad.top, bottom: pad.bottom),
        duration: const Duration(milliseconds: 600),
      );
    } catch (_) {}
    await _pushAreaFade(c);
  }

  /// The fill's fade, from the zoom at which the outline fits the room it was fitted into.
  Future<void> _pushAreaFade(MapLibreMapController c) async {
    if (!mounted) return;
    final a = _area, pad = _areaPad;
    final g = a == null || nav.selected?.id != a.place.id ? null : a.geometry;
    final b = g == null ? null : geometryBounds(g);
    if (b == null || b[0] > b[2] || pad == null) return;
    final size = _fitMapSize();
    final fit = fitZoomFor(b, math.max(120, size.width - pad.horizontal), math.max(120, size.height - pad.vertical));
    try {
      await c.setLayerProperties(kAreaFill, FillLayerProperties(fillColor: _palette.css('pin'), fillOpacity: areaFillOpacity(fit, fill: widget.themeId == CacheThemeId.tactical ? 0.10 : 0.08)));
    } catch (_) {}
  }

  /// The outline on the map: the chosen area's polygon, or none (any other card, or no card). The fill fades once you zoom inside.
  Future<void> _pushArea(MapLibreMapController c) async {
    final a = _area;
    final on = a != null && nav.selected?.id == a.place.id;
    if (!on) _areaPad = null;
    try {
      final search = _searchOutline;
      final geometry = on ? a.geometry : search != null && nav.selected?.id == search.$1 && nav.phase == NavPhase.browsing ? search.$2 : null;
      await c.setGeoJsonSource(kAreaSource, areaOutlineGeoJson(geometry));
    } catch (_) {}
    await _pushAreaFade(c);
  }

  Future<void> _notebookCard(NbEntry e, {bool fromSearch = false}) async {
    final book = widget.notebooks?.notebook(e.notebookId);
    final layers = widget.userLayers;
    if (layers != null && book != null && book.isRepeaters) {
      nav.clearSelection();
      layers.showRepeater(Repeater.fromNotebook(e, book), focus: fromSearch);
      return;
    }
    final at = e.place;
    if (fromSearch && at != null) {
      if (!_pins.any((p) => p.id == e.id)) {
        _searchSheetPin = MapPlace.pin(at.lat, at.lon, name: entryTitle(e));
        unawaited(_pushNav());
      }
      unawaited(_showSpot(at.lat, at.lon));
    }
    try {
      await showFittedSheet<void>(
        context: context,
        showDragHandle: true,
        builder: (ctx) => NotebookPinSheet(entry: e, book: book, nav: nav, onOpenEntry: widget.onOpenEntry),
      );
    } finally {
      if (fromSearch && _searchSheetPin != null) {
        _searchSheetPin = null;
        if (mounted) unawaited(_pushNav());
      }
    }
  }

  Future<void> _onMapTap(math.Point<double> point, LatLng at) async {
    _foldCredits();
    final m = _measure;
    if (m != null) {
      HapticFeedback.selectionClick();
      setState(() => m.add(at.latitude, at.longitude));
      await _pushMeasure();
      return;
    }
    // The tap that folded a fan from the dim also reaches the map: it is the same tap.
    if (DateTime.now().difference(_dimTapAt) < const Duration(milliseconds: 800)) {
      final r = plat.isAndroid && mounted ? MediaQuery.devicePixelRatioOf(context) : 1.0;
      if ((Offset(point.x / r, point.y / r) - _dimTapPos).distance < 24) return;
    }
    // An open fan folds on any tap that is not on one of its discs (those take their own taps).
    if (_fan != null) {
      _foldFan();
      return;
    }
    if (!nav.searchOpen && await _tapGroupMember(point)) return;
    if (!nav.searchOpen && await _tapNotebookPin(point)) return;
    if (!nav.searchOpen && nav.phase == NavPhase.browsing && await _tapTrack(point)) return;
    if (!nav.searchOpen && await _tapStackMarker(point)) return;
    if (!nav.searchOpen && await _tapStack(point)) return;
    if (!nav.searchOpen && await _tapRepeater(point)) return;
    // A road event (a closure over a road's name) wins over what is under it, except a town's name (see _tapRoadEvent).
    if (!nav.searchOpen && nav.phase == NavPhase.browsing && await _tapRoadEvent(point, at)) return;
    // A search result's pin opens that result, as its row in the list does.
    if (nav.searchOpen && await _tapResultPin(point)) return;
    // Another route's line chooses that route, as its card in the panel does.
    if (nav.phase == NavPhase.previewing && !nav.routing) {
      final i = altRouteAt(nav.routes, nav.routeIndex, at.latitude, at.longitude, metresPerPoint: metresPerPoint(at.latitude, _zoom));
      if (i != null) {
        HapticFeedback.selectionClick();
        nav.selectRoute(i);
        return;
      }
    }
    // Empty map while choosing directions: back to the place card the directions came from (as the arrow on the top does). A
    // repeater's or a notebook pin's tap was taken above; the open turn card has its own close.
    if (nav.phase == NavPhase.previewing && _step == null) {
      // The chosen route's own line, a label, a chip or a line under the tap is not empty map: nothing happens, as it did.
      final own = nav.route;
      if (own != null && metresToLine(own.points, at.latitude, at.longitude) <= kRouteTapReach * metresPerPoint(at.latitude, _zoom)) return;
      if (await _tapMapFeature(point, at, probe: true)) return;
      if (!mounted || nav.phase != NavPhase.previewing || _step != null) return;
      HapticFeedback.selectionClick();
      nav.cancelDirections();
      return;
    }
    if (nav.searchOpen) {
      nav.closeSearch(clear: false);
      return;
    }
    // A place, a label, a line or an area of the map opens its card.
    if (nav.phase == NavPhase.browsing && await _tapMapFeature(point, at)) return;
    if (nav.phase == NavPhase.browsing && nav.selected != null) {
      nav.clearSelection();
    }
  }

  // ---- the ring menu (press and hold on the map) --------------------------------------------------------------

  _Ring? _ring;

  void _onMapLongPress(math.Point<double> point, LatLng at) {
    if (nav.guiding || _measure != null) return;
    HapticFeedback.mediumImpact();
    final ring = _Ring(at: _downAt ?? MediaQuery.sizeOf(context).center(Offset.zero), lat: at.latitude, lon: at.longitude);
    setState(() => _ring = ring);
    _nameRing(ring);
  }

  /// A screen point in the map Stack's own coordinates.
  Offset _localOf(Offset global) {
    final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    return stack != null && stack.hasSize ? stack.globalToLocal(global) : global;
  }

  // ---- mouse hover (browser and Linux desktop) ----------------------------------------------------------

  late final MapHover _hover = MapHover(apply: (id, paint) async => _controller?.setLayerProperties(id, RawPaint(paint)));
  void Function()? _stopHover;
  bool _hoverBusy = false;
  math.Point<double>? _hoverAt;
  bool _hoverOver = false;
  int _hoverGen = 0;

  /// The mouse moved over the map ([x], [y] in its own box), or is not over it (null). Only the latest spot is asked about, one
  /// query at a time, so a fast mouse never queues work.
  void _onMouseMove(double? x, double? y) {
    if (!mounted) return;
    if (!mouseHoverOn(web: plat.isWeb, linuxDesktop: isLinuxDesktop(context))) return;
    if (x == null || y == null) {
      _hoverAt = null;
      _hoverGen++;
      if (_hoverOver) _hoverEnd();
      return;
    }
    _hoverAt = math.Point<double>(x, y);
    if (!_hoverBusy) _hoverRun();
  }

  void _hoverEnd() {
    _hoverOver = false;
    setMapCursor(false);
    _hover.show(null, styleLayersById(_styleJson), '');
  }

  Future<void> _hoverRun() async {
    _hoverBusy = true;
    try {
      while (mounted) {
        final at = _hoverAt;
        _hoverAt = null;
        if (at == null) break;
        await _hoverAsk(at);
      }
    } finally {
      _hoverBusy = false;
    }
  }

  Future<void> _hoverAsk(math.Point<double> at) async {
    final c = _controller;
    if (c == null || !_styleReady) return;
    final gen = _hoverGen;
    final layers = styleLayersById(_styleJson);
    List<String> present(Iterable<String> ids) => [for (final id in ids) if (layers.containsKey(id)) id];
    // What a click opens, in the order a tap ranks it: the app's own pins, the public places' chips, the base map's labels, then
    // the lines and areas of imported files.
    final groups = [
      present(const [kNotebookPins, kUserRepeaters, kPinResults]),
      present(poiLayerIds),
      present([for (final l in _basemapLabels()) if (!poiLayerIds.contains(l)) l]),
      present(const [kUserLines, kUserAreas]),
    ];
    HoverTarget? found;
    for (final g in groups) {
      if (g.isEmpty) continue;
      final hits = await _query(c, at, g);
      if (!mounted) return;
      if (hits.isNotEmpty) {
        final raw = hits.first;
        found = HoverTarget(g, featureName(raw is Map ? raw['properties'] : null));
        break;
      }
    }
    // The mouse left the map while the query ran.
    if (gen != _hoverGen) return;
    if ((found != null) != _hoverOver) {
      _hoverOver = found != null;
      setMapCursor(_hoverOver);
    }
    await _hover.show(found, layers, _palette.css('pin'));
  }

  /// A browser's right-click or mouse hold on the map (its long click is a double click): the same ring as a press and hold.
  Future<void> _onMouseRing(Offset page, math.Point<double> inMap) async {
    final c = _controller;
    if (c == null) return;
    final at = await c.toLatLng(inMap);
    if (!mounted) return;
    _downAt = mouseRingCentre(page, inMap);
    _onMapLongPress(inMap, at);
  }

  /// The ring's centre names the spot: the nearest town as the core describes coordinates, when it can.
  Future<void> _nameRing(_Ring ring) async {
    if (nav.coreStatus != null) return;
    try {
      final r = await nav.backend.search('${ring.lat.toStringAsFixed(6)},${ring.lon.toStringAsFixed(6)}', near: nav.here, limit: 1, meaning: false);
      final c = r.results.where((x) => x.isCoordinates).firstOrNull;
      if (c != null && c.address.isNotEmpty && mounted && identical(_ring, ring)) setState(() => ring.name = c.address);
    } catch (_) {}
  }

  static IconData _bookIcon(Notebook n) => switch (n.template) {
        'places' => Icons.place_outlined,
        'journal' => Icons.edit_note,
        'notes' => Icons.sticky_note_2_outlined,
        _ => n.isLog ? Icons.event_available_outlined : Icons.book_outlined,
      };

  /// The ring's wedges: To here, Save (the Notebooks book icon); after Save, the notebooks, most used first, paged by More.
  List<RingItem> _ringItems(_Ring r) {
    if (!r.notebooks) {
      return [
        if (nav.coreStatus == null) ...[
          const RingItem(id: 'to', label: 'To here', icon: Icons.near_me_outlined),
          const RingItem(id: 'from', label: 'From here', icon: Icons.trip_origin),
        ],
        // Add stop only while a route is shown.
        if (nav.phase == NavPhase.previewing) const RingItem(id: 'stop', label: 'Add stop', icon: Icons.add_location_alt_outlined),
        if (nav.coreStatus == null && nav.savedFor(_ringPlace(r)) == null)
          const RingItem(id: 'save-default', label: 'Save place', semanticLabel: 'Save to Saved places', icon: Icons.bookmark_add_outlined),
        if (nav.coreStatus == null && widget.notebooks?.loading == false && widget.onNewEntryAt != null)
          const RingItem(id: 'save', label: 'Notebook', icon: Icons.book_outlined),
        const RingItem(id: 'measure', label: 'Measure', icon: Icons.straighten),
      ];
    }
    final all = [
      for (final n in widget.notebooks?.notebooks ?? const <Notebook>[])
        if (!n.tracksBook)
        RingItem(
          id: n.id,
          label: n.name,
          icon: _bookIcon(n),
          leading: SizedBox(
            height: 24,
            child: PinGlyph(icon: mapIconOrTemplate(n.def.icon ?? defaultNotebookIcon(n)).icon, tint: pinTint(context, markerColor(n.def.color).color), style: maps.pinStyle, size: 24),
          ),
        ),
    ];
    return ringPage(all, r.page);
  }

  int _ringPageCount() => ringPages([for (final n in widget.notebooks?.notebooks ?? const <Notebook>[]) if (!n.tracksBook) RingItem(id: n.id, label: n.name, icon: Icons.book)]);

  void _ringPick(RingItem item) {
    final r = _ring;
    if (r == null) return;
    switch (item.id) {
      case 'to':
        setState(() => _ring = null);
        nav.openDirections(_ringPlace(r));
      case 'from':
        setState(() => _ring = null);
        nav.setFrom(_ringPlace(r));
      case 'stop':
        setState(() => _ring = null);
        nav.addStop(_ringPlace(r));
      case 'measure':
        setState(() {
          _ring = null;
          _measure = MeasureLine(r.lat, r.lon);
        });
        _pushMeasure();
      case 'save-default':
        setState(() => _ring = null);
        unawaited(nav.savePlace(_ringPlace(r)));
      case 'save':
        widget.notebooks?.start();
        setState(() {
          r.notebooks = true;
          r.page = 0;
        });
      case kRingMore:
        setState(() => r.page = (r.page + 1) % _ringPageCount());
      default:
        final book = widget.notebooks?.notebook(item.id);
        setState(() => _ring = null);
        if (book != null) widget.onNewEntryAt?.call(book, NbPlace(lat: r.lat, lon: r.lon, label: _ringPlace(r).name));
    }
  }

  /// The centre: the first ring's opens the spot's coordinate card (the dropped-pin card, with its formats); the notebook ring's
  /// goes back.
  MapPlace _ringPlace(_Ring r) => MapPlace.pin(r.lat, r.lon, name: r.name ?? pinName(r.lat, r.lon), formats: {'decimal': formatDecimal(r.lat, r.lon)});

  // ---- measuring a distance (the ring's Measure) -------------------------------------------------------------

  MeasureLine? _measure;

  Future<void> _pushMeasure() async {
    final c = _controller;
    if (c == null || !_styleReady) return;
    try {
      await c.setGeoJsonSource(kMeasureSource, _measure?.geoJson() ?? const {'type': 'FeatureCollection', 'features': <Object>[]});
    } catch (_) {}
  }

  void _measureDone() {
    setState(() => _measure = null);
    _pushMeasure();
  }

  Widget _measurePanel(BuildContext context, MeasureLine m, CacheTokens k) => MeasurePanel(
        total: nav.fmt.distance(m.totalM),
        points: m.points.length,
        canUndo: m.canUndo,
        onUndo: () {
          setState(m.undo);
          _pushMeasure();
        },
        onDone: _measureDone,
      );

  void _ringBack() {
    final r = _ring;
    if (r == null) return;
    switch (ringCentre(notebooks: r.notebooks, page: r.page)) {
      case RingCentre.coordinates:
        setState(() => _ring = null);
        nav.dropPin(r.lat, r.lon);
      case RingCentre.previousPage:
        setState(() => r.page--);
      case RingCentre.firstRing:
        setState(() => r.notebooks = false);
    }
  }

  Widget _ringOverlay(BuildContext context, _Ring r, CacheTokens k) {
    const size = 232.0;
    final screen = MediaQuery.sizeOf(context);
    final left = (r.at.dx - size / 2).clamp(8.0, math.max(8.0, screen.width - size - 8)).toDouble();
    final top = (r.at.dy - size / 2).clamp(80.0, math.max(80.0, screen.height - size - 8)).toDouble();
    final pages = r.notebooks ? _ringPageCount() : 1;
    final centre = r.notebooks
        ? Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.undo, size: 16, color: k.text), const SizedBox(width: 4), Text('Back', style: TextStyle(fontSize: 14, color: k.text))]),
              if (pages > 1) Text('${r.page + 1} of $pages', style: TextStyle(fontSize: 12, color: k.secondary)),
            ],
          )
        : Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(r.name ?? 'Here', maxLines: 2, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: k.text)),
              Text(formatDecimal(r.lat, r.lon).replaceAll(', ', ',\n'), textAlign: TextAlign.center, style: TextStyle(fontSize: 11, color: k.secondary)),
            ],
          );
    return Positioned.fill(
      child: MapOverlay(
        child: Stack(
        children: [
          Positioned.fill(child: GestureDetector(key: const ValueKey('ring-dismiss'), behavior: HitTestBehavior.opaque, onTap: () => setState(() => _ring = null))),
          Positioned(
            left: left,
            top: top,
            child: RingMenu(key: const ValueKey('ring-menu'), size: size, items: _ringItems(r), onPick: _ringPick, centre: centre, onCentre: _ringBack),
          ),
        ],
        ),
      ),
    );
  }

  /// The polite ask shown before the system prompt (never on launch, only when the user taps for location).
  Future<bool> _explain() async {
    if (linuxUi) return showLocationPrePrompt(context);
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Use your location?'),
        content: const Text(
          'Cache uses your location to show where you are and to answer questions about places near you. '
          'It stays on this device.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Not now')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Continue')),
        ],
      ),
    );
    return yes == true;
  }

  Future<void> _locate({bool explained = false}) async {
    if (location.fix == null) {
      final ok = await location.request(explain: explained ? () async => true : _explain);
      if (!ok) {
        if (mounted) _problemSnack();
        return;
      }
      maps.setFollow(FollowMode.follow);
      if (location.fix != null) await _followTo(location.fix!);
      return;
    }
    final next = switch (maps.follow) {
      // While guiding, Find me after moving the map goes back to the guidance view (heading up).
      FollowMode.free => nav.guiding ? FollowMode.headingUp : FollowMode.follow,
      FollowMode.follow => FollowMode.headingUp,
      FollowMode.headingUp => FollowMode.follow,
    };
    maps.setFollow(next);
    await _followTo(location.fix!);
  }

  void _problemSnack() {
    if (linuxUi) {
      final m = ScaffoldMessenger.of(context);
      m.hideCurrentSnackBar();
      m.showSnackBar(webLocationSnack(location.problem, onHowToAllow: () => showHowToAllow(context), onTryAgain: _locate));
      return;
    }
    final text = switch (location.problem) {
      LocationProblem.off => 'Location is off. Switch on "Show my position" in Layers.',
      LocationProblem.permissionDenied => 'Cache was not allowed to read your location.',
      LocationProblem.permissionBlocked => 'Location is blocked for Cache. Allow it in the device\'s settings.',
      LocationProblem.serviceOff => 'Your device\'s location is switched off.',
      LocationProblem.noFix => 'Could not get a position yet. Try again outdoors.',
      null => 'No position yet.',
    };
    final m = ScaffoldMessenger.of(context);
    m.hideCurrentSnackBar();
    m.showSnackBar(SnackBar(
      content: Text(text),
      action: switch (location.problem) {
        LocationProblem.permissionBlocked => SnackBarAction(label: 'Settings', onPressed: location.openAppSettings),
        LocationProblem.serviceOff => SnackBarAction(label: 'Settings', onPressed: location.openLocationSettings),
        _ => null,
      },
    ));
  }

  Future<void> _northUp() async {
    if (maps.follow == FollowMode.headingUp) maps.setFollow(FollowMode.follow);
    await _controller?.animateCamera(CameraUpdate.bearingTo(0), duration: const Duration(milliseconds: 300));
  }

  // ---- drawing an area ----------------------------------------------------------------------------------

  Future<void> _useDrawn(Rect r) async {
    final c = _controller;
    final regions = widget.regions;
    if (c == null || regions == null) return;
    final ratio = MediaQuery.devicePixelRatioOf(context);
    // Screen points to degrees; the corners of a turned map give the box that holds the whole rectangle.
    final corners = <LatLng>[];
    for (final o in [r.topLeft, r.topRight, r.bottomLeft, r.bottomRight]) {
      corners.add(await c.toLatLng(math.Point<num>(o.dx * ratio, o.dy * ratio)));
    }
    final lats = corners.map((e) => e.latitude);
    final lons = corners.map((e) => e.longitude);
    final area = GeoBounds(south: lats.reduce(math.min), west: lons.reduce(math.min), north: lats.reduce(math.max), east: lons.reduce(math.max));
    if (!mounted) return;
    setState(() => _drawing = false);
    // The same download pop-up as a region from the list. A drawn area is the one region whose size is worked out on the phone.
    final rec = RegionRecord.drawn(area);
    await openRegionOffer(context, regions, rec, drawnSize: () => drawnSizeOf(context, regions, rec));
  }

  // ---- credits ------------------------------------------------------------------------------------------

  void _showCredits() {
    final k = context.t;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
      builder: (ctx) => SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          shrinkWrap: true,
          children: [
            Text('Map credits', style: Theme.of(ctx).textTheme.titleLarge),
            const SizedBox(height: 12),
            for (final u in maps.uses) ...[
              Text(u.def.title, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: k.text)),
              Text(u.def.attribution, style: TextStyle(fontSize: 15, color: k.text)),
              Text(u.def.licence, style: TextStyle(fontSize: 14, color: k.secondary)),
              const SizedBox(height: 12),
            ],
            for (final (i, line) in mapCreditNotes(maps.uses).indexed) ...[
              if (i > 0) const SizedBox(height: 8),
              Text(line, style: TextStyle(fontSize: 14, color: k.secondary)),
            ],
          ],
        ),
      ),
    );
  }

  // ---- guidance: elevation and the route mini map ------------------------------------------------------

  void _onElevation() {
    if (mounted) setState(() {});
  }

  /// A phone (upright or sideways), as opposed to a tablet or a computer.
  bool get _phone => MediaQuery.sizeOf(context).shortestSide < 600;

  /// The corner inset shows while guiding (on phones and tablets; car screens have their own), and hides while the elevation
  /// panel is pulled up on a phone.
  bool get _insetOn => nav.guiding && !nav.arrived && nav.route != null;
  bool get _insetHidden => _elevation.open && _phone;

  /// The inset's side: 112 on a phone upright, 96 sideways, 160 on a tablet or a computer.
  double get _insetSide {
    final size = MediaQuery.sizeOf(context);
    if (!_phone) return 160;
    return size.width > size.height ? 96 : 112;
  }

  /// Tap on the inset: the whole-route picture and the live close-up change places.
  void _toggleSwap() {
    setState(() => _swapped = !_swapped);
    if (_swapped) {
      unawaited(nav.requestRouteChoice(surface: RouteChoiceSurface.phone));
    } else {
      nav.closeRouteChoiceOverview(RouteChoiceSurface.phone);
    }
    // The live map changed size: put the position where it belongs on it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final f = location.fix;
      if (mounted && f != null && maps.follow != FollowMode.free) _followTo(f);
    });
    final seq = ++_swapSeq;
    _swapTimer?.cancel();
    _swapTimer = Timer(_swapSettle, () => unawaited(_afterSwap(seq)));
  }

  int _swapSeq = 0;
  Timer? _swapTimer;

  /// How long after a swap the live map is left to take its new size before it is checked (a browser resizes the map's canvas a moment
  /// after the layout changes).
  static const Duration _swapSettle = Duration(milliseconds: 700);

  /// Whichever way the views were swapped, the live map carries the position and the route: both are written to it again, and when it
  /// is the small one and the position shows outside its frame (the camera was left where it was when the map shrank, which a browser
  /// shows as a corner with no dot and no route), the camera comes back to the position. One line in the log says what was seen.
  Future<void> _afterSwap(int seq) async {
    if (!mounted || seq != _swapSeq) return;
    _navSig = null;
    await _pushNav();
    await _pushPosition();
    final c = _controller, f = location.fix;
    if (!_swapped || c == null || f == null || _mapSize.isEmpty || !_insetOn) return;
    try {
      final p = await c.toScreenLocation(LatLng(f.lat, f.lon));
      if (!mounted || seq != _swapSeq || !_swapped) return;
      final ratio = plat.isAndroid ? MediaQuery.devicePixelRatioOf(context) : 1.0;
      final x = p.x / ratio, y = p.y / ratio;
      final inside = x >= 0 && y >= 0 && x <= _mapSize.width && y <= _mapSize.height;
      appLog.add(LogLevel.standard, 'INFO', 'map swap live=${_mapSize.width.round()}x${_mapSize.height.round()} position=(${x.round()},${y.round()}) inside=$inside');
      if (inside) return;
      _stopGlide();
      await _padTo(c, EdgeInsets.zero);
      await c.animateCamera(CameraUpdate.newCameraPosition(CameraPosition(target: LatLng(f.lat, f.lon), zoom: math.max(_zoom, 16).toDouble(), bearing: maps.follow == FollowMode.headingUp ? (f.heading ?? _bearing) : 0)), duration: const Duration(milliseconds: 400));
    } catch (_) {}
  }

  /// The padding of the full-screen picture: the route stays clear of the banner, the card and the buttons.
  EdgeInsets _fullPadding(Size size) {
    final pad = MediaQuery.paddingOf(context);
    if (size.width >= kSideCardWidth) return EdgeInsets.fromLTRB(pad.left + kMapSideWidth + 40, pad.top + 72, pad.right + 76, pad.bottom + 72);
    return EdgeInsets.fromLTRB(32, pad.top + 150, 32, pad.bottom + 210);
  }

  /// Makes the whole-route pictures that are missing or out of date (another route, theme, style, size or pixel ratio). The live
  /// map is not involved: the native snapshotter renders offscreen.
  void _ensurePictures(Size stack) {
    final r = nav.route;
    final style = _styleJson;
    if (!_insetOn || r == null || style == null || r.points.length < 2) return;
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final side = _insetSide - 4; // inside the 2-point border
    final routeKey = _overviewRoute;
    if (_pictureRoute != routeKey) {
      _insetPicture?.image.dispose();
      _fullPicture?.image.dispose();
      _insetPicture = _fullPicture = null;
      _insetFor = _fullFor = null;
      _pictureRoute = routeKey;
    }
    final insetFor = '$_key|$side|$ratio';
    final fullFor = '$_key|${stack.width.round()}x${stack.height.round()}|$ratio';
    final needInset = _insetFor != insetFor;
    final needFull = _swapped && !stack.isEmpty && _fullFor != fullFor;
    if (!needInset && !needFull) return;
    final candidates = nav.routeComparisonCandidates;
    final b = routeComparisonBounds(r, candidates);
    final imageStyle = overviewStyleJson(style, r, candidates: candidates);
    if (needInset) {
      _insetFor = insetFor;
      final cam = OverviewCamera.fit(south: b[0], west: b[1], north: b[2], east: b[3], size: insetPictureSize(side), padding: insetPicturePadding);
      unawaited(_render(imageStyle, cam, ratio, full: false, sig: insetFor, routeKey: routeKey));
    }
    if (needFull) {
      _fullFor = fullFor;
      final cam = OverviewCamera.fit(south: b[0], west: b[1], north: b[2], east: b[3], size: stack, padding: _fullPadding(stack));
      unawaited(_render(imageStyle, cam, ratio, full: true, sig: fullFor, routeKey: routeKey));
    }
  }

  Future<void> _render(String style, OverviewCamera cam, double ratio, {required bool full, required String sig, required (int, String?, String?) routeKey}) async {
    OverviewPicture? pic;
    try {
      pic = await _snapshotter.render(styleJson: style, camera: cam, pixelRatio: ratio);
    } catch (_) {
      pic = null;
    }
    if (!mounted || _overviewRoute != routeKey || (full ? _fullFor : _insetFor) != sig) {
      pic?.image.dispose();
      return;
    }
    // Not made (no native snapshotter here, or it failed): the land colour and the dot show, and it is tried again when the route,
    // the theme or the size changes.
    if (pic == null) return;
    setState(() {
      if (full) {
        _fullPicture?.image.dispose();
        _fullPicture = pic;
      } else {
        _insetPicture?.image.dispose();
        _insetPicture = pic;
      }
    });
  }

  /// Reads where the inset sits after a layout (the live map is moved there while swapped).
  void _measureInset() {
    final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    final box = _insetKey.currentContext?.findRenderObject() as RenderBox?;
    Rect? rect;
    if (stack != null && stack.hasSize) _stackSize = stack.size;
    if (stack != null && box != null && box.hasSize && stack.hasSize) {
      final o = box.localToGlobal(Offset.zero, ancestor: stack);
      rect = o & box.size;
    }
    if (rect != _insetRect && mounted) setState(() => _insetRect = rect);
  }

  /// The corner inset: in its normal state the whole-route picture with the dot; swapped, the frame the live map shows through.
  /// A tap swaps them (the only gesture: the live map in the corner does not pan or zoom).
  Widget _inset(BuildContext context) {
    final k = context.t;
    final side = _insetSide;
    final checksRoutes = !_swapped && nav.supportsLiveNavigation && nav.mode == 'drive';
    return Semantics(
      button: true,
      label: _swapped ? 'Swap to the close-up' : 'Swap to the whole route',
      hint: checksRoutes ? 'Checks for an alternative route' : null,
      child: GestureDetector(
        key: const ValueKey('route-inset'),
        behavior: HitTestBehavior.opaque,
        onTap: _toggleSwap,
        child: SizedBox(
          key: _insetKey,
          width: side,
          height: side,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: k.surface, width: 2),
              boxShadow: _swapped ? null : const [BoxShadow(color: Color(0x33000000), blurRadius: 8, offset: Offset(0, 2))],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (!_swapped)
                    // The picture is taller than the corner by the strip the snapshotter draws its credit in; that strip is cut off.
                    CreditStripCrop(
                      key: const ValueKey('route-overview-crop'),
                      child: RouteOverview(key: const ValueKey('route-overview-inset'), picture: _currentInset, palette: _palette, position: _overviewPosition, route: nav.route?.points ?? const []),
                    ),
                  Positioned(
                    left: 5,
                    top: 5,
                    child: Container(
                      width: 24,
                      height: 24,
                      decoration: BoxDecoration(color: k.surface, shape: BoxShape.circle, boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 3, offset: Offset(0, 1))]),
                      child: Icon(Icons.open_in_full, size: 14, color: k.text),
                    ),
                  ),
                  if (checksRoutes)
                    Positioned(
                      left: 5, bottom: 5,
                      child: ExcludeSemantics(
                        child: DecoratedBox(
                          decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(6)),
                          child: const Padding(padding: EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                              child: Text('Routes', style: TextStyle(fontSize: 11))),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The scale bar's latitude and zoom: the picture's while it fills the screen, else the live map's.
  (double, double) get _scaleView {
    final full = _swapped && _insetOn ? _currentFull : null;
    if (full == null) return (_lat, _zoom);
    final size = _stackSize;
    final cam = full.camera;
    final cover = size.isEmpty ? 1.0 : math.max(size.width / cam.size.width, size.height / cam.size.height);
    return (cam.lat, cam.zoom + math.log(cover) / math.ln2);
  }

  // ---- build --------------------------------------------------------------------------------------------

  void _copy(String text) {
    Clipboard.setData(ClipboardData(text: text));
    final m = ScaffoldMessenger.of(context);
    m.hideCurrentSnackBar();
    m.showSnackBar(const SnackBar(content: Text('Copied')));
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final style = _initialStyle;
    // While the step card is open on the Maps tab, Back closes it (the routes again) instead of leaving.
    // While the map shows instead of the drive screen ([_peek]), Back brings the drive screen again.
    final map = PopScope(
      canPop: (_ring == null && _fan == null && _step == null && !_peek && !_cardOpen && nav.phase != NavPhase.previewing && widget.onBackToJump == null) || !widget.active,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        // With the long-press ring open, Back closes the ring and nothing else.
        if (_ring != null) {
          setState(() => _ring = null);
          return;
        }
        // An open fan of stacked icons folds, and nothing else.
        if (_fan != null) {
          _foldFan();
          return;
        }
        if (_peek) {
          _endPeek();
        } else if (_step != null) {
          _closeSteps();
        } else if (nav.phase == NavPhase.previewing) {
          // Choosing directions: Back returns to the place card the directions came from (the Android back gesture and button, and
          // the iOS edge swipe, all arrive here).
          nav.cancelDirections();
        } else if (widget.onBackToJump != null) {
          // The card was opened by a jump from another tab (Show on map): Back returns there first, as it always did.
          widget.onBackToJump!.call();
        } else if (_cardOpen) {
          // A place or area card is open: Back closes it (and its outline and selection); the next Back leaves as it always did.
          nav.clearSelection();
        } else {
          widget.onBackToJump?.call();
        }
      },
      child: Scaffold(
        resizeToAvoidBottomInset: _showTrackStrip,
        body: _trackLayout(style == null ? _waiting(context) : _mapStack(context, style, k)),
      ),
    );
    final drive = widget.drive;
    _routeCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    if (drive == null) {
      _reportDrive();
      return map;
    }
    // While a car screen is connected and guiding the drive screen is what shows; the map is kept (not drawn) so it is there at
    // once when the car goes or guidance ends. With no car it is exactly the map screen.
    final on = _driveShown;
    if (on) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_driveShown) return;
        _driveBuilt = true;
        _reportDrive();
      });
    } else {
      _driveBuilt = false;
    }
    _reportDrive();
    return Stack(
      children: [
        Positioned.fill(child: Offstage(offstage: on, child: TickerMode(enabled: !on, child: map))),
        if (on)
          Positioned.fill(
            child: DriveScreen(nav: nav, elevation: _elevation, palette: _palette, themeId: widget.themeId, onMap: _peekMap),
          ),
      ],
    );
  }

  Widget _waiting(BuildContext context) {
    final k = context.t;
    final problem = maps.engine.problem;
    final Widget body;
    if (maps.needsNetworkAccess) {
      body = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.public_off, size: 40, color: k.secondary),
          const SizedBox(height: 16),
          Text('Maps need network access',
              textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            maps.networkRefused
                ? 'Network access is switched off for Cache. Allow it in the settings of this device to see the map.'
                : 'Cache streams map tiles when you are online and keeps downloaded areas for when you are not. '
                    'The map cannot start without network access.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 16, color: k.secondary),
          ),
          const SizedBox(height: 16),
          if (maps.networkRefused)
            FilledButton(onPressed: location.openAppSettings, child: const Text('Open settings'))
          else
            FilledButton(onPressed: maps.allowNetwork, child: const Text('Allow')),
        ],
      );
    } else if (problem != null) {
      body = Text(problem, textAlign: TextAlign.center, style: TextStyle(fontSize: 18, color: k.secondary));
    } else {
      body = const CircularProgressIndicator();
    }
    return SafeArea(child: Stack(
      fit: StackFit.expand,
      children: [
        Center(child: Padding(padding: const EdgeInsets.all(24), child: body)),
        if (widget.tracks != null && (plat.isAndroid || plat.isIOS) && !_showTrackStrip)
          Align(
            alignment: Alignment.bottomRight,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: MapOverlay(child: MapButton(
                key: const ValueKey('record-track'),
                icon: Icons.fiber_manual_record,
                iconColor: k.emergency,
                tooltip: 'Record track',
                onPressed: () => widget.tracks!.start(explain: _explainTrack),
              )),
            ),
          ),
      ],
    ));
  }

  Widget _mapStack(BuildContext context, String style, CacheTokens k) {
    final fix = location.fix;
    final follow = maps.follow;
    final drawing = _drawing;
    final inset = _insetOn && !drawing && _measure == null;
    final swapped = inset && _swapped;
    if (inset) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _measureInset();
        _ensurePictures(_stackSize);
      });
    }
    if (nav.phase == NavPhase.previewing && _fitPad != null && !_fitTouched && _step == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _refitIfCoverChanged());
    }
    if (_pinShown != null && !_fitTouched && nav.phase == NavPhase.browsing && _cardId == _pinShown) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reslidePin());
    }
    // Swapped, the live map (the same widget, so the same map) moves into the inset's frame; hidden with the inset, it is kept
    // but not drawn.
    final corner = swapped ? _insetRect?.deflate(2) : null;
    final hideLive = swapped && (_insetHidden || corner == null);
    return Stack(
      key: _stackKey,
      children: [
        if (swapped)
          Positioned.fill(
            key: const ValueKey('route-overview-full'),
            child: RouteOverview(picture: _currentFull, palette: _palette, position: _overviewPosition, route: nav.route?.points ?? const [], dotScale: 1.6),
          ),
        Positioned(
          key: const ValueKey('live-map'),
          left: corner?.left ?? 0,
          top: corner?.top ?? 0,
          right: corner == null ? 0 : null,
          bottom: corner == null ? 0 : null,
          width: corner?.width,
          height: corner?.height,
          child: Visibility(
            visible: !hideLive,
            maintainState: true,
            child: ClipRRect(
            borderRadius: BorderRadius.circular(corner == null ? 0 : 16),
            clipBehavior: corner == null ? Clip.none : Clip.antiAlias,
            child: LayoutBuilder(builder: (context, box) {
            _mapSize = box.biggest;
              return Listener(
              behavior: HitTestBehavior.translucent,
              // A finger moving on the map while it follows the phone means the user wants to look elsewhere.
              onPointerSignal: (_) {
                _mapInteraction++;
                _foldCredits();
              },
              onPointerDown: (e) {
                _mapInteraction++;
                // A finger or a mouse button on the map (a tap, a pan, the start of a pinch): the credit line folds to the (i).
                _foldCredits();
                // The ring is drawn inside the Stack, so its centre is kept in the Stack's own coordinates (not the screen's, which a
                // side rail shifts, and not this Listener's, which the inset frame offsets).
                final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
                _downAt = stack != null && stack.hasSize ? stack.globalToLocal(e.position) : e.localPosition;
                _fitTouched = true;
              },
              onPointerMove: (e) {
                final d = _downAt;
                if (d != null && (_localOf(e.position) - d).distance > 12 && maps.follow != FollowMode.free) {
                  maps.setFollow(FollowMode.free);
                }
              },
              child: MapPointerGate(
                extraBlock: _ring != null,
                child: MapMouseRing(
                  onRing: _onMouseRing,
                  child: MapLibreMap(
                styleString: style,
                initialCameraPosition: CameraPosition(target: LatLng(_lat, _lon), zoom: _zoom),
                onMapCreated: _onMapCreated,
                onStyleLoadedCallback: _onStyleLoaded,
                onCameraMove: _onCameraMove,
                onCameraIdle: _onCameraIdle,
                onMapIdle: _onMapIdle,
                onMapClick: _onMapTap,
                onMapLongClick: _onMapLongPress,
                trackCameraPosition: true,
                compassEnabled: false,
                tiltGesturesEnabled: false,
                logoEnabled: false,
                // Credits are shown by the app (below), so the SDK's own button is moved out of sight.
                attributionButtonMargins: const math.Point(-200, -200),
                myLocationEnabled: false,
                rotateGesturesEnabled: true,
              ),
                ),
              ),
            );
          }),
          ),
          ),
        ),
        if (!drawing && maps.baseProblem != null)
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: NoticePill(text: maps.baseProblem!),
            ),
          ),
        // An open fan of stacked icons: over the map, under the cards, the panel and the buttons (they are not dimmed).
        if (!drawing) ?_fanOverlay(),
        if (!drawing && MediaQuery.sizeOf(context).width >= kSideCardWidth && _measure == null)
          _sideLayers(context, fix, follow)
        else if (!drawing) ...[
          _topLayer(context, fix, follow),
          if (_measure == null) _bottomLayer(context),
        ],
        if (_ring != null && !drawing) _ringOverlay(context, _ring!, k),
        if (_measure != null && !drawing)
          Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(child: Padding(padding: const EdgeInsets.all(12), child: MapOverlay(child: _measurePanel(context, _measure!, k)))),
          ),
        if (drawing)
          AreaDrawOverlay(
            onUse: _useDrawn,
            onCancel: () => setState(() => _drawing = false),
          ),
      ],
    );
  }

  /// The top: the search bar (or the directions header, or the turn banner), and under it the controls.
  Widget _searchBar(Fix? fix) {
    final regions = widget.regions;
    return NavSearchBar(
      nav: nav, fmt: nav.fmt, regions: regions,
      onResult: (p) => unawaited(_selectSearchResult(p)),
      resultIcon: _searchResultIcon,
      localArea: widget.offerFirstArea && regions != null && nav.selected == null
          ? FirstAreaOffer(regions: regions, fix: fix, locate: () => _locate(explained: true))
          : null,
    );
  }

  Widget _topLayer(BuildContext context, Fix? fix, FollowMode follow) {
    final guiding = nav.guiding;
    final previewing = nav.phase == NavPhase.previewing;
    final Widget top = MapOverlay(
      child: guiding
          ? GuidanceBanner(nav: nav, fmt: nav.fmt)
          : previewing
              ? DirectionsHeader(nav: nav)
              : _searchBar(fix),
    );
    final searching = nav.searchOpen && nav.phase == NavPhase.browsing && nav.query.trim().isNotEmpty;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(12, 12, 12, 12 + (searching && !_showTrackStrip ? MediaQuery.viewInsetsOf(context).bottom : 0)),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(child: KeyedSubtree(key: _headerKey, child: top)),
            if (!previewing && !guiding && nav.fromPlace != null) Padding(padding: const EdgeInsets.only(top: 8), child: MapOverlay(child: _fromChip(context))),
            if (!previewing && !guiding && !searching) _groupChip(context),
            if (!searching) ...[
              const SizedBox(height: 10),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (fix != null && !guiding) KeyedSubtree(key: _chipKey, child: MapOverlay(child: _coordsChip(context, fix))),
                  const Spacer(),
                  MapOverlay(child: _controls(context, fix, follow)),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// The desktop map layout: in the browser, and in Cache on Linux's desktop window (1024 wide and up). The one place that says so;
  /// a phone, upright or held sideways, never has it, and is laid out as it always was.
  bool get _deskMap => plat.isWeb || isLinuxDesktop(context);

  Widget _controls(BuildContext context, Fix? fix, FollowMode follow, {bool zoom = false}) {
    return Column(
      key: _controlsKey,
      mainAxisSize: MainAxisSize.min,
      children: [
        // The map shown instead of the drive screen while a car guides: Back brings the drive screen again (as the phone's Back does).
        if (_peek && _driveOn) ...[
          MapButton(key: const ValueKey('peek-back'), icon: Icons.arrow_back, tooltip: 'Back', onPressed: _endPeek),
          const SizedBox(height: 12),
        ],
        if (!nav.guiding && widget.onOpenSettings != null) ...[
          MapButton(key: const ValueKey('maps-settings'), icon: Icons.settings_outlined, tooltip: 'Maps settings', onPressed: widget.onOpenSettings!),
          const SizedBox(height: 12),
        ],
        if (!nav.guiding)
          MapButton(
            icon: Icons.layers_outlined,
            tooltip: 'Layers',
            onPressed: _openLayers,
          ),
        if (!nav.guiding) const SizedBox(height: 12),
        if (widget.tracks != null && (plat.isAndroid || plat.isIOS) && !_showTrackStrip) ...[
          MapButton(
            key: const ValueKey('record-track'),
            icon: Icons.fiber_manual_record,
            iconColor: context.t.emergency,
            tooltip: 'Record track',
            onPressed: () => widget.tracks!.start(explain: _explainTrack),
          ),
          const SizedBox(height: 12),
        ],
        MapButton(
          icon: switch (follow) {
            FollowMode.free => fix == null ? Icons.location_searching : Icons.my_location,
            FollowMode.follow => Icons.my_location,
            FollowMode.headingUp => Icons.navigation_outlined,
          },
          tooltip: switch (follow) {
            FollowMode.free => 'Find me',
            FollowMode.follow => 'Following you, north up. Tap to turn with your heading',
            FollowMode.headingUp => 'Following you, heading up. Tap for north up',
          },
          active: follow != FollowMode.free,
          onPressed: _locate,
        ),
        if (_bearing.abs() > 0.5 || follow == FollowMode.headingUp) ...[
          const SizedBox(height: 12),
          MapButton(
            icon: Icons.navigation,
            tooltip: 'North up',
            onPressed: _northUp,
            child: CompassNeedle(bearing: _bearing),
          ),
        ],
        // Zoom, with the other buttons (the desktop layout only: a phone zooms with two fingers).
        if (zoom) ...[
          const SizedBox(height: 12),
          MapButton(icon: Icons.add, tooltip: 'Zoom in', onPressed: () => _controller?.animateCamera(CameraUpdate.zoomIn())),
          const SizedBox(height: 12),
          MapButton(icon: Icons.remove, tooltip: 'Zoom out', onPressed: () => _controller?.animateCamera(CameraUpdate.zoomOut())),
        ],
      ],
    );
  }

  /// The place card, the way to go, the guidance bar or a repeater's card; null when none shows.
  /// [maxHeight]: the room in the map's side column, which the card or the way to go fills before it scrolls.
  Widget? _panel(bool searching, {double? maxHeight}) {
    final p = _panelBody(searching, maxHeight: maxHeight);
    return p == null ? null : MapOverlay(child: p);
  }

  Widget? _panelBody(bool searching, {double? maxHeight}) {
    final sel = nav.selected;
    if (nav.guiding) return GuidanceDock(nav: nav, elevation: _elevation, palette: _palette, onRouteChoiceApplied: _endPeek);
    if (nav.phase == NavPhase.previewing) {
      final step = _step;
      final rows = step == null ? const <DriveRow>[] : previewStepRows(nav);
      if (step != null && rows.isNotEmpty) return RouteStepCard(nav: nav, rows: rows, index: step, onStep: _goStep, onClose: _closeSteps);
      final regions = widget.regions;
      return RoutePanel(
        nav: nav,
        fmt: nav.fmt,
        maxHeight: maxHeight,
        elevation: RouteElevationSummary(elevation: _elevation, fmt: nav.fmt, palette: _palette, onSpot: nav.showAlongRoute),
        onNextTurn: _openSteps,
        // A swipe down on the panel: back to the place card, as the arrow on the top pill does.
        onSwipeDown: nav.cancelDirections,
        // A route error that names missing data: the download for the route's area.
        onDownloadArea: regions == null ? null : () => getRouteArea(context, regions, nav.routeEnds),
        onAddOffroad: regions == null ? null : () => addRouteOffroad(context, regions, nav.routeEnds),
      );
    }
    if (sel != null && !searching) {
      final open = widget.onOpenEntry;
      final entry = open == null || widget.notebooks == null ? null : notebookEntryFor(sel, _pins, savedKey: nav.savedFor(sel)?.key);
      // A line or an area of an imported file: Open is its notebook.
      final book = _tappedBook?.placeId == sel.id ? _tappedBook!.notebookId : null;
      final openBook = widget.onOpenNotebook;
      final VoidCallback? onOpen = entry != null
          ? () => open!(entry)
          : (book != null && openBook != null ? () => openBook(book) : null);
      return PlaceCard(nav: nav, place: sel, fmt: nav.fmt, onClose: nav.clearSelection, about: widget.about, maxHeight: maxHeight, onOpenEntry: onOpen, area: _area != null && _area!.place.id == sel.id ? _area!.info : null, facts: _pointFacts, county: _countyLineFor(sel), onOpenCounty: () => _openCountyOf(sel));
    }
    if (!searching && nav.phase == NavPhase.browsing) return _roadEventCard(maxHeight) ?? _repeaterCard();
    return null;
  }

  /// From [kSideCardWidth] wide (a tablet, a computer's window, a phone held sideways): a column on the left with the search bar
  /// (or the directions header, or the turn banner) and under it the place card or the way to go (the guidance bar at its foot),
  /// scrolling when taller than the room; beside it, over the map, the position and the buttons at the top and the scale and
  /// credits at the foot. Nothing covers anything, and the map stays in view.
  Widget _sideLayers(BuildContext context, Fix? fix, FollowMode follow) {
    final guiding = nav.guiding;
    final previewing = nav.phase == NavPhase.previewing;
    final searching = nav.searchOpen && nav.phase == NavPhase.browsing && nav.query.trim().isNotEmpty;
    final Widget top = MapOverlay(
      child: guiding
          ? GuidanceBanner(nav: nav, fmt: nav.fmt)
          : previewing
              ? DirectionsHeader(nav: nav)
              : _searchBar(fix),
    );
    final panel = _panel(searching);
    final desk = _deskMap;
    // The same state that decides the column's panel: with none, the column has nothing at its foot and the scale may be there.
    // (Searching, the foot is not drawn at all.)
    final scaleAtLeft = desk && panel == null && !searching;
    final Widget scaleBar = KeyedSubtree(key: _scaleKey, child: ScaleBarWidget(lat: _scaleView.$1, zoom: _scaleView.$2));
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(12, 12, 12, 8 + (searching && !_showTrackStrip ? MediaQuery.viewInsetsOf(context).bottom : 0)),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              key: _sideKey,
              width: kMapSideWidth,
              child: LayoutBuilder(
                builder: (context, c) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (panel == null) (scaleAtLeft ? top : Flexible(child: top)) else ConstrainedBox(constraints: BoxConstraints(maxHeight: c.maxHeight / 2), child: top),
                    if (!previewing && !guiding && nav.fromPlace != null) Padding(padding: const EdgeInsets.only(top: 8), child: MapOverlay(child: _fromChip(context))),
                    if (!previewing && !guiding && !searching) _groupChip(context),
                    if (panel != null) ...[
                      const SizedBox(height: 8),
                      Expanded(
                        child: LayoutBuilder(
                          builder: (context, room) => Align(
                            alignment: guiding ? Alignment.bottomCenter : Alignment.topCenter,
                            child: SingleChildScrollView(child: SizedBox(width: double.infinity, child: _panel(searching, maxHeight: room.maxHeight))),
                          ),
                        ),
                      ),
                    ],
                    // The desktop layout, no panel: the scale at the map's bottom left, under the search bar.
                    if (scaleAtLeft) ...[const Spacer(), Align(alignment: Alignment.bottomLeft, child: scaleBar)],
                  ],
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (!searching)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // The desktop layout: the chip has the room to the buttons (a Flexible beside a Spacer shared it, and the
                        // buttons came to rest part-way across), so the buttons are at the right edge with or without it.
                        if (desk)
                          Expanded(child: Align(alignment: Alignment.topLeft, child: fix != null && !guiding ? MapOverlay(child: _coordsChip(context, fix)) : const SizedBox.shrink()))
                        else ...[
                          if (fix != null && !guiding) Flexible(child: MapOverlay(child: _coordsChip(context, fix))),
                          const Spacer(),
                        ],
                        MapOverlay(child: _controls(context, fix, follow, zoom: desk)),
                      ],
                    ),
                  const Spacer(),
                  if (maps.notice != null && panel == null) ...[
                    Center(child: NoticePill(text: maps.notice!)),
                    const SizedBox(height: 8),
                  ],
                  if (!searching)
                    // One box, so what the scale and the credits cover of the map's foot can be read (see _coveredFoot).
                    Column(
                      key: _bottomKey,
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            // The desktop layout with no panel in the column on the left: the scale is at the map's own foot, over
                            // that column (below), not here.
                            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [if (!scaleAtLeft) scaleBar])),
                            if (_insetOn && !_insetHidden) ...[const SizedBox(width: 8), MapOverlay(child: _inset(context))],
                          ],
                        ),
                        // The one readable credit, the whole width under the row (beside the corner picture it wrapped to two lines).
                        const SizedBox(height: 6),
                        Align(alignment: desk ? Alignment.centerRight : Alignment.centerLeft, child: KeyedSubtree(key: _creditsKey, child: MapOverlay(child: AttributionChip(lines: maps.attributions, onTap: _showCredits, folded: _creditsFolded)))),
                      ],
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// "From (a place): choose where to go", with the way back to starting from where you are.
  Widget _fromChip(BuildContext context) => Container(
      key: const ValueKey('from-chip'),
      padding: const EdgeInsets.only(left: 14),
      decoration: mapPanel(context, radius: 16),
      child: Row(
        children: [
          Icon(Icons.trip_origin, size: 18, color: context.t.accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text('From ${nav.fromPlace!.name}: choose where to go',
                maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, color: context.t.text)),
          ),
          IconButton(
            tooltip: 'Start from your location',
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            icon: const Icon(Icons.close, size: 18),
            onPressed: nav.clearFrom,
          ),
        ],
      ),
    );

  /// The bottom: the scale and credits, and above them the place card, the way to go, or the guidance bar.
  Widget _bottomLayer(BuildContext context) {
    final searching = nav.searchOpen && nav.phase == NavPhase.browsing && nav.query.trim().isNotEmpty;
    final panel = _panel(searching);
    return Align(
      alignment: Alignment.bottomCenter,
      child: Padding(
        padding: EdgeInsets.fromLTRB(12, 0, 12, panel == null ? 8 : 0),
        child: SafeArea(
          top: false,
          // The guidance card sits above the home indicator (the card itself has no empty strip at its foot).
          bottom: panel == null || nav.guiding,
          child: Column(
            key: _bottomKey,
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (maps.notice != null && panel == null) ...[
                Center(child: NoticePill(text: maps.notice!)),
                const SizedBox(height: 8),
              ],
              if (!searching) ...[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [KeyedSubtree(key: _scaleKey, child: ScaleBarWidget(lat: _scaleView.$1, zoom: _scaleView.$2))])),
                    if (_insetOn && !_insetHidden) ...[const SizedBox(width: 8), MapOverlay(child: _inset(context))],
                  ],
                ),
                // The one readable credit, the whole width under the row (beside the corner picture it wrapped to two lines).
                const SizedBox(height: 6),
                Align(alignment: Alignment.centerLeft, child: KeyedSubtree(key: _creditsKey, child: MapOverlay(child: AttributionChip(lines: maps.attributions, onTap: _showCredits, folded: _creditsFolded)))),
                const SizedBox(height: 8),
              ],
              // (From kSideCardWidth wide the panels sit in a column on the left: see _sideLayers.)
              if (panel != null && !searching)
                SizedBox(
                  key: _panelKey,
                  width: double.infinity,
                  child: Padding(padding: const EdgeInsets.only(bottom: 8), child: panel),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _coordsChip(BuildContext context, Fix fix) {
    final k = context.t;
    final text = formatDecimal(fix.lat, fix.lon);
    return Semantics(
      button: true,
      label: 'Your position $text. Tap to copy',
      child: GestureDetector(
        onTap: () => _copy(text),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: mapPanel(context, radius: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(text, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: k.text)),
              Text('Within ${fix.accuracyM.round()} m', style: TextStyle(fontSize: 13, color: k.secondary)),
            ],
          ),
        ),
      ),
    );
  }
}

/// A press and hold on the map: where (on screen and on the map), the spot's name once known, and which ring shows.
class _Ring {
  _Ring({required this.at, required this.lat, required this.lon});

  final Offset at;
  final double lat;
  final double lon;
  String? name;

  /// The notebook ring (after Save), and its page.
  bool notebooks = false;
  int page = 0;
}

/// The measuring bar: the running total in the person's units, how many points, Undo for the last point, and Done.
class MeasurePanel extends StatelessWidget {
  const MeasurePanel({super.key, required this.total, required this.points, required this.canUndo, required this.onUndo, required this.onDone});

  final String total;
  final int points;
  final bool canUndo;
  final VoidCallback onUndo;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Container(
      key: const ValueKey('measure-panel'),
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
      decoration: mapPanel(context, radius: 20),
      child: Row(
        children: [
          Icon(Icons.straighten, color: k.accent),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(total, key: const ValueKey('measure-total'), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: k.text)),
                // In full, on a second line when the bar is a phone's width (it used to be cut at one line).
                Text(points < 2 ? 'Tap the map to add points' : '$points points · tap the map to add more',
                    style: TextStyle(fontSize: 13, color: k.secondary)),
              ],
            ),
          ),
          TextButton(key: const ValueKey('measure-undo'), onPressed: canUndo ? onUndo : null, child: const Text('Undo')),
          FilledButton(key: const ValueKey('measure-done'), onPressed: onDone, child: const Text('Done')),
        ],
      ),
    );
  }
}

/// The sheet of a notebook pin tapped on the map: its title and place, Open (the entry) and Directions (one tap to the route
/// preview, as the place card's own Directions is).
class NotebookPinSheet extends StatelessWidget {
  const NotebookPinSheet({super.key, required this.entry, required this.book, required this.nav, this.onOpenEntry});

  final NbEntry entry;
  final Notebook? book;
  final NavState nav;
  final void Function(NbEntry)? onOpenEntry;

  @override
  Widget build(BuildContext ctx) {
    final e = entry;
    final place = e.place!;
    return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(entryTitle(e), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: ctx.t.text)),
              Text([?book?.name, dayText(e.when, now: DateTime.now()), place.display].join(' · '), style: TextStyle(fontSize: 15, color: ctx.t.secondary)),
              const SizedBox(height: 12),
              Row(
                children: [
                  if (onOpenEntry != null)
                    FilledButton(
                      key: const ValueKey('pin-open'),
                      onPressed: () {
                        Navigator.pop(ctx);
                        onOpenEntry!(e);
                      },
                      child: const Text('Open'),
                    ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    key: const ValueKey('pin-directions'),
                    onPressed: nav.phase != NavPhase.browsing || !nav.available
                        ? null
                        : () {
                            Navigator.pop(ctx);
                            nav.openDirections(MapPlace(
                              id: 'notebook:${e.id}',
                              type: 'place',
                              name: entryTitle(e),
                              kind: book?.name ?? '',
                              address: place.label ?? '',
                              lat: place.lat,
                              lon: place.lon,
                              matched: '',
                              formats: const {},
                            ));
                          },
                    child: const Text('Directions'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
  }
}
