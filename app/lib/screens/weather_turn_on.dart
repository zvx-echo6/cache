import 'dart:async';

import 'package:cache_search/cache_search.dart' show MapPlace;
import 'package:flutter/material.dart';

import '../linux_ui.dart';
import '../location/location_service.dart';
import '../location/location_web_ui.dart';
import '../location/position_source.dart' show LocationPermissionState;
import '../settings/app_settings.dart' show kWatchHere;
import '../theme.dart';
import '../weather/curated.dart';
import '../weather/places.dart';
import '../weather/weather_state.dart';

/// "Turn on weather" in one step, from the Weather screen and Home: the forecast, alerts and wildfires for where the phone is,
/// or for a place the person chooses when the location cannot be used. Settings > Weather and alerts stays the place for the rest.
class WeatherTurnOn {
  const WeatherTurnOn({required this.weather, this.location, this.searchPlaces, this.savePlace});

  final WeatherState weather;

  /// The phone's location; without it "Turn on weather" goes straight to choosing a place.
  final LocationService? location;

  /// Finds places by name (the map's search); null when there is no place search, and only saved places can be chosen.
  final Future<List<MapPlace>> Function(String query)? searchPlaces;

  /// Saves a found place to the saved places, so it can be watched.
  final Future<void> Function(MapPlace place)? savePlace;

  /// Cache has no location permission (never asked, denied, or blocked): the one reason Home's card waits for a position and offers
  /// "Use my location". With the permission given and the fix not in yet there is nothing to ask for.
  bool get lacksLocationPermission => location != null && location!.permission != LocationPermissionState.granted;

  /// The switches it turns on: Weather forecast, Weather alerts and Wildfires.
  static List<CuratedRow> get rows => WeatherState.defaultRows;

  Future<void> switchOn() async {
    for (final r in rows) {
      if (!weather.rowIsOn(r)) await weather.setRowOn(r, true);
    }
    // the emergency alerts (FEMA IPAWS) go with the weather alerts
    await weather.applyAlertDefaults(force: true);
  }
}

/// Switches weather, alerts and wildfires on for "Where I am", asks for the location the usual way, and updates. When the
/// location cannot be used, it offers to choose a place instead.
Future<void> turnOnWeather(BuildContext buttonContext, WeatherTurnOn t) async {
  // The button goes away once weather is on, so the steps after it use the screen's overlay, which stays.
  final context = _lasting(buttonContext);
  await t.switchOn();
  t.weather.settings.setWatched(kWatchHere, true);
  final loc = t.location;
  var located = loc?.fix != null;
  if (!located && loc != null && context.mounted) {
    var explained = false;
    if (!loc.enabled) {
      if (!await _explainLocation(context)) {
        if (context.mounted) await chooseWeatherPlace(context, t, why: 'Location is off. Choose a place instead.');
        return;
      }
      await loc.setEnabled(true);
      explained = true;
    }
    if (!context.mounted) return;
    located = await loc.request(explain: explained ? () async => true : () => _explainLocation(context));
  }
  if (!context.mounted) return;
  if (!located) {
    await chooseWeatherPlace(context, t, why: 'Cache could not use your location. Choose a place instead.');
    return;
  }
  await _update(context, t.weather);
}

/// Home's "Use my location": the same request "Turn on weather" makes (the reason first when the permission was never asked, then the
/// system's question; when it is blocked, the app's settings page opens), for a card that waits for a position because Cache has no location permission. When it is given, the weather
/// part is told the position is there and goes on to the forecast; when it is refused nothing changes and nothing is said.
Future<void> useMyLocation(BuildContext buttonContext, WeatherTurnOn t) async {
  final context = _lasting(buttonContext);
  final loc = t.location;
  if (loc == null) return;
  final wasOff = !loc.enabled;
  if (wasOff) {
    if (!await _explainLocation(context)) return;
    await loc.setEnabled(true);
  }
  if (!context.mounted) return;
  final located = await loc.request(explain: () async => (linuxUi && wasOff) || await _explainLocation(context));
  if (!located) {
    // Blocked ("denied forever"): the system will not ask again, so the app's own settings page is where it is given.
    if (linuxUi) {
      if (context.mounted) await showHowToAllowIfBlocked(context, loc);
    } else if (loc.problem == LocationProblem.permissionBlocked) {
      await loc.openAppSettings();
    }
    return;
  }
  t.weather.positionChanged();
  await t.weather.updateNow(force: true);
}

/// Lets the person pick a saved place (or a downloaded region), or find one, to watch; then switches weather on and updates.
/// With [switchOn] false nothing is switched on (Weather's "Add a place": the sources stay as the person has them).
Future<void> chooseWeatherPlace(BuildContext buttonContext, WeatherTurnOn t, {String? why, bool switchOn = true}) async {
  final context = _lasting(buttonContext);
  final picked = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _ChoosePlaceSheet(t: t, why: why),
  );
  if (picked != true || !context.mounted) return;
  if (switchOn) await t.switchOn();
  if (context.mounted) await _update(context, t.weather);
}

/// A context that outlives the button that was tapped: the navigator's overlay (under the navigator and the messenger).
BuildContext _lasting(BuildContext context) => Navigator.of(context).overlay?.context ?? context;

Future<bool> _explainLocation(BuildContext context) async {
  if (linuxUi) return showLocationPrePrompt(context, weather: true);
  return await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Use your location?'),
      content: const Text('Cache uses your location for the weather where you are. You can turn location off in Weather settings.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Not now')),
        TextButton(key: const ValueKey('weather-location-continue'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Continue')),
      ],
    ),
  ) == true;
}

Future<void> _update(BuildContext context, WeatherState w) async {
  final r = await w.updateNow(force: true);
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(r.words)));
}

/// The two buttons of the weather's empty states: "Turn on weather" and "Choose a place instead".
class WeatherTurnOnButtons extends StatelessWidget {
  const WeatherTurnOnButtons({super.key, required this.turnOn, this.secondary = true, this.inline = false});

  final WeatherTurnOn turnOn;

  /// Shows "Choose a place instead" under the main button.
  final bool secondary;

  /// The Linux desktop's empty page: intrinsic-width 36-pixel buttons, left-aligned in a row.
  final bool inline;

  @override
  Widget build(BuildContext context) {
    if (inline) {
      ButtonStyle style(ButtonStyle? themed) => ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(Size(48, 36)),
        fixedSize: const WidgetStatePropertyAll(Size.fromHeight(36)),
        textStyle: WidgetStatePropertyAll((themed?.textStyle?.resolve(const {}) ?? const TextStyle()).copyWith(fontSize: 14, fontWeight: FontWeight.w600)),
      );
      final theme = Theme.of(context);
      return Align(
        alignment: Alignment.centerLeft,
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton(
              key: const ValueKey('weather-turn-on'),
              style: style(theme.filledButtonTheme.style),
              onPressed: () => turnOnWeather(context, turnOn),
              child: const Text('Turn on weather'),
            ),
            if (secondary)
              OutlinedButton(
                key: const ValueKey('weather-choose-place'),
                style: style(theme.outlinedButtonTheme.style),
                onPressed: () => chooseWeatherPlace(context, turnOn),
                child: const Text('Choose a place instead'),
              ),
          ],
        ),
      );
    }
    return _stacked(context);
  }

  Widget _stacked(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      FilledButton(
        key: const ValueKey('weather-turn-on'),
        onPressed: () => turnOnWeather(context, turnOn),
        child: const Text('Turn on weather'),
      ),
      if (secondary) ...[
        const SizedBox(height: 8),
        OutlinedButton(
          key: const ValueKey('weather-choose-place'),
          onPressed: () => chooseWeatherPlace(context, turnOn),
          child: const Text('Choose a place instead'),
        ),
      ],
    ],
  );
}

class _ChoosePlaceSheet extends StatefulWidget {
  const _ChoosePlaceSheet({required this.t, this.why});

  final WeatherTurnOn t;
  final String? why;

  @override
  State<_ChoosePlaceSheet> createState() => _ChoosePlaceSheetState();
}

class _ChoosePlaceSheetState extends State<_ChoosePlaceSheet> {
  final _query = TextEditingController();
  List<WatchPlace>? _saved;
  List<MapPlace>? _found;
  bool _searching = false;
  String? _error;
  Timer? _debounce;
  int _searchSeq = 0;

  WeatherState get w => widget.t.weather;

  @override
  void initState() {
    super.initState();
    _loadSaved();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    super.dispose();
  }

  Future<void> _loadSaved() async {
    final all = await w.placeChoices();
    if (mounted) setState(() => _saved = [for (final p in all) if (p.kind != PlaceKind.here) p]);
  }

  void _watch(WatchPlace p) {
    w.settings.setWatched(p.id, true);
    Navigator.pop(context, true);
  }

  /// The field changed: search after a short pause in typing (as the map's search does). An empty field shows the saved list.
  void _onQueryChanged(String text) {
    _debounce?.cancel();
    if (text.trim().isEmpty) {
      _searchSeq++;
      setState(() {
        _found = null;
        _searching = false;
        _error = null;
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 300), _search);
  }

  /// Only the newest search may show its answer; an older one that arrives late is dropped.
  Future<void> _search() async {
    _debounce?.cancel();
    final q = _query.text.trim();
    final search = widget.t.searchPlaces;
    if (q.isEmpty || search == null) return;
    final seq = ++_searchSeq;
    setState(() {
      _searching = true;
      _error = null;
    });
    try {
      final r = await search(q);
      if (mounted && seq == _searchSeq) setState(() => _found = r);
    } catch (_) {
      if (mounted && seq == _searchSeq) setState(() => _error = 'Could not search for places.');
    } finally {
      if (mounted && seq == _searchSeq) setState(() => _searching = false);
    }
  }

  /// Saves the found place, then watches it.
  Future<void> _pickFound(MapPlace p) async {
    try {
      await widget.t.savePlace!(p);
      final saved = await w.placeChoices();
      final match = saved.where((s) =>
          s.kind == PlaceKind.saved && s.name == p.name && (s.lat! - p.lat).abs() < 1e-5 && (s.lon! - p.lon).abs() < 1e-5);
      if (match.isEmpty) throw StateError('not saved');
      if (mounted) _watch(match.first);
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not save the place.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final saved = _saved;
    final found = _found;
    final canSearch = widget.t.searchPlaces != null && widget.t.savePlace != null;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            children: [
              Text('Choose a place', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600, color: k.text)),
              if (widget.why != null) ...[
                const SizedBox(height: 6),
                Text(widget.why!, key: const ValueKey('weather-place-why'), style: TextStyle(fontSize: 15, color: k.secondary)),
                if (widget.t.location case final loc? when linuxUi && webLocationBlocked(loc))
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(onPressed: () => showHowToAllow(context), child: const Text('How to allow location')),
                  ),
              ],
              const SizedBox(height: 12),
              if (canSearch)
                TextField(
                  key: const ValueKey('weather-place-search'),
                  controller: _query,
                  textInputAction: TextInputAction.search,
                  onChanged: _onQueryChanged,
                  onSubmitted: (_) => _search(),
                  decoration: InputDecoration(
                    hintText: 'Find a town or place',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: _searching
                        ? const Padding(padding: EdgeInsets.all(14), child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)))
                        : null,
                  ),
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(_error!, style: TextStyle(fontSize: 15, color: k.emergency)),
                ),
              if (found != null) ...[
                if (found.isEmpty && !_searching)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text('No places match.', style: TextStyle(fontSize: 15, color: k.secondary)),
                  ),
                for (final p in found)
                  ListTile(
                    key: ValueKey('weather-found-${p.id}'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.place_outlined),
                    title: Text(p.name),
                    subtitle: p.address.isEmpty ? null : Text(p.address),
                    onTap: () => _pickFound(p),
                  ),
              ],
              if (saved != null && saved.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('Saved places', style: TextStyle(fontSize: 13, letterSpacing: 0.6, color: k.secondary)),
                for (final p in saved)
                  ListTile(
                    key: ValueKey('weather-saved-${p.id}'),
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(p.kind == PlaceKind.region ? Icons.map_outlined : Icons.bookmark_outline),
                    title: Text(p.name),
                    subtitle: Text(p.subtitle),
                    onTap: () => _watch(p),
                  ),
              ] else if (saved != null && !canSearch)
                Text('No saved places yet. Save one from Maps.', style: TextStyle(fontSize: 15, color: k.secondary)),
            ],
          ),
        ),
      ),
    );
  }
}
