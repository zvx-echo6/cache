import 'dart:async';
import 'dart:math' as math;

import 'package:cache_search/cache_search.dart';
import 'package:flutter/material.dart';

import '../../maps/ui/map_widgets.dart';
import '../../models/search_model.dart' show SearchModel;
import '../../regions/region_catalogue.dart';
import '../../regions/regions_state.dart';
import '../../regions/ui/region_actions.dart';
import '../../regions/ui/regions_screen.dart';
import '../../theme.dart';
import '../nav_state.dart';
import '../units.dart';

/// The Maps tab's one search bar. It takes a place name, a kind of place, coordinates in any format, or a few words about what
/// is needed, and lists answers as you type. When the phone has no places for the search, it says so and offers the region.
class NavSearchBar extends StatefulWidget {
  const NavSearchBar({super.key, required this.nav, required this.fmt, this.regions, this.localArea, this.onResult, this.resultIcon});

  final NavState nav;
  final Fmt fmt;

  /// Regions and downloads, for "Get a region"; null hides the buttons (tests that do not need them).
  final RegionsState? regions;
  final Widget? localArea;
  final ValueChanged<MapPlace>? onResult;
  final Widget? Function(MapPlace)? resultIcon;

  @override
  State<NavSearchBar> createState() => _NavSearchBarState();
}

class _NavSearchBarState extends State<NavSearchBar> {
  final TextEditingController _text = TextEditingController();
  final FocusNode _focus = FocusNode();
  String? _regionQuery;
  Future<List<RegionHit>>? _regionHits;
  Timer? _regionDebounce;

  NavState get nav => widget.nav;

  @override
  void initState() {
    super.initState();
    // The bar comes back while a place is chosen (after Back from the directions): it starts with the state's text.
    _text.text = nav.query;
    nav.addListener(_sync);
    _focus.addListener(() {
      if (_focus.hasFocus) {
        _regionQuery = null;
        nav.openSearch();
      }
      // The cursor is in the map's search box: the search model loads ahead of the first search.
      if (_focus.hasFocus) SearchModel.aboutToSearch();
      if (_focus.hasFocus) _selectChosenName();
    });
  }

  /// The box is entered while it shows the name of the chosen place, which the state wrote there and the person did not type:
  /// the name is selected, so typing starts a new search in its place instead of adding to it (after "Alder Flat" was chosen,
  /// typing "tamber" searched for "Alder Flattamber"). A second tap puts the cursor in the name, to change it.
  void _selectChosenName() {
    final name = nav.selected?.name;
    if (name == null || name.isEmpty || _text.text != name || nav.query != name) return;
    _text.selection = TextSelection(baseOffset: 0, extentOffset: name.length);
  }

  @override
  void dispose() {
    _regionDebounce?.cancel();
    nav.removeListener(_sync);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// The field follows the state when something else changes it (a result was chosen, the search was closed).
  void _sync() {
    if (_text.text != nav.query) {
      _text.value = TextEditingValue(text: nav.query, selection: TextSelection.collapsed(offset: nav.query.length));
    }
    if (!nav.searchOpen && _focus.hasFocus) _focus.unfocus();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final open = nav.searchOpen;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          decoration: mapPanel(context, radius: kControlRadius),
          child: Row(
            children: [
              if (open || nav.query.isNotEmpty)
                IconButton(
                  tooltip: 'Close search',
                  icon: Icon(Icons.arrow_back, color: k.text),
                  onPressed: () => nav.closeSearch(),
                )
              else
                Padding(padding: const EdgeInsets.only(left: 16, right: 8), child: Icon(Icons.search, color: k.secondary)),
              Expanded(
                child: TextField(
                  key: const ValueKey('map-search-field'),
                  controller: _text,
                  focusNode: _focus,
                  enabled: nav.coreStatus == null,
                  textInputAction: TextInputAction.search,
                  onChanged: nav.onQueryChanged,
                  onSubmitted: (_) => nav.submitSearch(),
                  style: TextStyle(fontSize: 18, color: k.text),
                  cursorColor: k.accent,
                  decoration: InputDecoration(
                    hintText: nav.coreStatus ?? 'Search places, your pins, layers or coordinates',
                    hintStyle: TextStyle(fontSize: 18, color: k.secondary),
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    filled: false,
                    contentPadding: const EdgeInsets.symmetric(vertical: 16),
                  ),
                ),
              ),
              if (nav.query.isNotEmpty)
                IconButton(
                  tooltip: 'Clear',
                  icon: Icon(Icons.close, color: k.secondary),
                  onPressed: () {
                    nav.onQueryChanged('');
                    _focus.requestFocus();
                  },
                )
              else
                const SizedBox(width: 8),
            ],
          ),
        ),
        if (!open && widget.localArea != null) widget.localArea!,
        if (open && nav.query.trim().isNotEmpty) ...[
          const SizedBox(height: 8),
          // The list takes what the screen has left above the keyboard (the Maps screen leaves room for it).
          Flexible(
            child: Container(
              decoration: mapPanel(context, radius: 16),
              clipBehavior: Clip.antiAlias,
              child: Material(type: MaterialType.transparency, child: _results(context)),
            ),
          ),
        ],
      ],
    );
  }

  /// The Downloads tab of the regions screen. The field gives up the focus first, so the keyboard does not come back with it.
  void _getRegion() {
    final regions = widget.regions;
    if (regions == null) return;
    _focus.unfocus();
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => RegionsScreen(regions: regions, initialTab: 0)));
  }

  /// The region where the map is looking, when the catalogue already knows it; else the Downloads tab.
  void _getThisArea() {
    final regions = widget.regions;
    if (regions == null) return;
    final c = nav.mapCentre ?? nav.here;
    final rec = c == null ? null : regions.catalogue.regionAt(c.lat, c.lon);
    if (rec == null) {
      _getRegion();
      return;
    }
    _focus.unfocus();
    openRegionOffer(context, regions, rec);
  }

  Future<List<RegionHit>> _findRegions(RegionsState regions, String query) {
    if (_regionQuery == query && _regionHits != null) return _regionHits!;
    _regionQuery = query;
    final localeCountry = WidgetsBinding.instance.platformDispatcher.locale.countryCode;
    final result = Completer<List<RegionHit>>();
    Future<List<RegionHit>> matches() async {
      if (!mounted || !nav.searchOpen || nav.query.trim() != query) return [];
      final rows = await regions.catalogue.searchRowsFor(query,
          position: regions.position?.call(), localeCountry: localeCountry,
          countries: [for (final r in regions.local) if (!r.isArea && r.kind != kDrawnRegionKind) r.id.split('-').first]);
      return searchRegions(query, rows, limit: 5, includeInside: true);
    }
    _regionDebounce?.cancel();
    _regionDebounce = Timer(const Duration(milliseconds: 200), () => result.complete(matches()));
    return _regionHits = result.future;
  }

  Widget _results(BuildContext context) {
    final k = context.t;
    final rows = nav.results;
    final places = nav.placesState;
    final quiet = !nav.searching && nav.searchError == null;
    final regions = widget.regions;
    final query = nav.query.trim();
    final children = <Widget>[
      if (nav.searching) LinearProgressIndicator(minHeight: 2, color: k.accent, backgroundColor: Colors.transparent),
      if (nav.searchError != null)
        Padding(padding: const EdgeInsets.all(16), child: Text(nav.searchError!, style: TextStyle(fontSize: 16, color: k.emergency))),
      for (final p in rows.take(3)) _resultRow(p),
      if (regions != null)
        FutureBuilder<List<RegionHit>>(
          future: _findRegions(regions, query),
          key: ValueKey(query),
          builder: (context, snapshot) {
            if (snapshot.hasError) return const ListTile(title: Text('Region search needs a connection the first time.'));
            final hits = snapshot.data ?? const <RegionHit>[];
            return Column(children: [
              for (final hit in hits)
                ListTile(
                  key: ValueKey('map-region-${hit.id}'),
                  leading: const Icon(Icons.map_outlined),
                  title: Text(hit.name),
                  subtitle: Text(['Offline region', if (hit.inside.isNotEmpty) hit.inside].join(' · ')),
                  onTap: () => openRegionHit(context, regions, hit),
                ),
              if (quiet && rows.isEmpty && hits.isEmpty && snapshot.hasData && places == PlacesState.ok)
                ListTile(title: Text('Nothing found for "$query"')),
            ]);
          },
        ),
      if (rows.isEmpty && quiet && places == PlacesState.none)
        Padding(
          key: const ValueKey('no-places'),
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('No places on this device.', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: k.text)),
              const SizedBox(height: 4),
              Text('Download a region to search places and addresses.', style: TextStyle(fontSize: 16, color: k.secondary)),
              if (widget.regions != null) ...[
                const SizedBox(height: 12),
                FilledButton(key: const ValueKey('get-region'), onPressed: _getRegion, child: const Text('Get a region')),
              ],
            ],
          ),
        )
      else if (rows.isEmpty && quiet && places != PlacesState.fetching && regions == null)
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text('Nothing found for "${nav.query.trim()}"', style: TextStyle(fontSize: 16, color: k.secondary)),
        ),
      for (final p in rows.skip(3)) _resultRow(p),
      if (rows.isNotEmpty && places == PlacesState.none)
        _placesLine(context, 'No places on this device.', 'Get a region', _getRegion, const ValueKey('get-region')),
      if (places == PlacesState.notHere)
        _placesLine(context, 'No places downloaded here.', 'Get this area', _getThisArea, const ValueKey('get-this-area')),
      if (places == PlacesState.fetching)
        Padding(
          key: const ValueKey('fetching-places'),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Getting places for this area…', style: TextStyle(fontSize: 15, color: k.secondary)),
              const SizedBox(height: 8),
              LinearProgressIndicator(minHeight: 2, color: k.accent, backgroundColor: Colors.transparent),
            ],
          ),
        ),
      if (nav.searchNote != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Text(nav.searchNote!, style: TextStyle(fontSize: 13, color: k.secondary)),
        ),
    ];
    return ListView(shrinkWrap: true, padding: EdgeInsets.zero, children: children);
  }

  Widget _resultRow(MapPlace p) => _ResultRow(
    key: ValueKey('map-result-${p.id}'),
    place: p, nav: nav, fmt: widget.fmt,
    onTap: () => (widget.onResult ?? nav.select)(p),
    leading: widget.resultIcon?.call(p),
  );

  /// One 15 px line under the results about the places data, with its button when the regions are at hand.
  Widget _placesLine(BuildContext context, String text, String action, VoidCallback onPressed, Key key) {
    final k = context.t;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
      child: Row(
        children: [
          Expanded(child: Text(text, style: TextStyle(fontSize: 15, color: k.secondary))),
          if (widget.regions != null) TextButton(key: key, onPressed: onPressed, child: Text(action)),
        ],
      ),
    );
  }
}

IconData iconForPlace(MapPlace p) {
  if (p.isCategory) return Icons.category_outlined;
  if (p.isCoordinates) return Icons.pin_drop_outlined;
  if (p.type == 'town') return Icons.location_city_outlined;
  return switch (p.category) {
    'pharmacy' => Icons.local_pharmacy_outlined,
    'hospital' || 'emergency_room' || 'urgent_care' => Icons.local_hospital_outlined,
    'fuel' => Icons.local_gas_station_outlined,
    'water' => Icons.water_drop_outlined,
    'police' => Icons.local_police_outlined,
    'fire_station' => Icons.fire_truck_outlined,
    'campground' => Icons.cabin_outlined,
    'trailhead' => Icons.hiking,
    'shelter' => Icons.home_work_outlined,
    _ => Icons.place_outlined,
  };
}

/// "0.4 mi NE" from the phone when its position is known, else from where the search was centred.
String? distanceLine(NavState nav, Fmt fmt, MapPlace p) {
  final here = nav.here;
  if (here != null) {
    final d = nav.distanceFromHere(p)!;
    return '${fmt.distance(d)} ${compass8(bearingBetween(here.lat, here.lon, p.lat, p.lon))}';
  }
  if (p.distanceM != null) return '${fmt.distance(p.distanceM!)}${p.direction == null ? '' : ' ${p.direction}'}';
  return null;
}

/// A search result's "0.4 mi NE": from the point the search was centred on (the map's centre, else the phone), the point
/// the results were ranked around, so the distances never contradict the order. A result without one falls back to
/// [distanceLine].
String? resultDistanceLine(NavState nav, Fmt fmt, MapPlace p) {
  if (p.distanceM != null) return '${fmt.distance(p.distanceM!)}${p.direction == null ? '' : ' ${p.direction}'}';
  return distanceLine(nav, fmt, p);
}

double bearingBetween(double lat1, double lon1, double lat2, double lon2) {
  double rad(double d) => d * math.pi / 180;
  final dl = rad(lon2 - lon1);
  final y = math.sin(dl) * math.cos(rad(lat2));
  final x = math.cos(rad(lat1)) * math.sin(rad(lat2)) - math.sin(rad(lat1)) * math.cos(rad(lat2)) * math.cos(dl);
  return (math.atan2(y, x) * 180 / math.pi + 360) % 360;
}

String compass8(double deg) => const ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'][(((deg % 360) + 22.5) ~/ 45) % 8];

class _ResultRow extends StatelessWidget {
  const _ResultRow({super.key, required this.place, required this.nav, required this.fmt, required this.onTap, this.leading});

  final MapPlace place;
  final NavState nav;
  final Fmt fmt;
  final VoidCallback onTap;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final dist = place.isCategory ? null : resultDistanceLine(nav, fmt, place);
    final sub = switch (place.source) {
      'member' => ['Group', if (place.hidden) 'hidden', ?place.detail].join(' · '),
      'mine' => [?place.detail, if (place.hidden) 'hidden'].join(' · '),
      _ => place.isCategory ? 'All nearby' : [place.kind, if (place.address.isNotEmpty) place.address].join(' · '),
    };
    final icon = switch (place.type) {
      'entry' => Icons.push_pin_outlined,
      'repeater' => Icons.cell_tower,
      'line' || 'area' || 'layer_pin' => Icons.layers_outlined,
      'street' => Icons.route_outlined,
      'member' => Icons.person_outline,
      _ => iconForPlace(place),
    };
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 60),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              leading ?? Icon(icon, color: k.accent, size: 26),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(place.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: k.text)),
                    if (sub.isNotEmpty) Text(sub, maxLines: place.isMember ? 2 : 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, color: k.secondary)),
                  ],
                ),
              ),
              if (dist != null) ...[
                const SizedBox(width: 10),
                Text(dist, style: TextStyle(fontSize: 14, color: k.secondary)),
              ],
              if (nav.available && !place.isCategory && !(place.isMember && place.approximate))
                IconButton(
                  tooltip: 'Directions to ${place.name}',
                  icon: const Icon(Icons.directions),
                  onPressed: () => nav.openDirections(place),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
