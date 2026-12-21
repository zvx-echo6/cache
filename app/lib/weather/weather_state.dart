import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:flutter/foundation.dart';

import '../actions/setup_status.dart' show setupAge;
import '../chat/system_prompt.dart' show isoWithOffset;
import '../settings/app_settings.dart';
import '../settings/data_policy.dart';
import '../settings/web_search_setup.dart' show KeyCheck, KeyFailure;
import '../video/token_store.dart';
import 'catalogue.dart';
import 'catalogue_store.dart';
import 'connector.dart';
import 'curated.dart';
import 'desktop_alert_client.dart';
import 'live_core.dart';
import 'live_folder.dart';
import 'alert_notifier.dart';
import 'alert_watch.dart';
import 'live_view.dart';
import 'own_source.dart';
import 'place_alerts.dart';
import 'place_summary.dart' show conditionsOf, kNamedPeriodLasts, kReadingLasts, periodsNotPassed, readingOf;
import '../roads/road_state.dart';
import 'places.dart';
import 'source_health.dart';
import '../notebook/places.dart' show distanceM;
import 'weather_files.dart';
import 'words.dart';
import '../platform/app_log.dart';

export 'source_health.dart';

/// Where the phone is, as far as weather is concerned.
typedef Position = ({double lat, double lon});
typedef _WeatherAnswers = List<(SourceView, Map<String, dynamic>?)>;

/// What the one status line at the top of Weather and alerts says.
class WeatherStatus {
  const WeatherStatus({required this.headline, required this.tone});

  /// The age, and the reason when the data is old: "Updated 1 hour ago", "Updated 3 days ago · No connection since Friday".
  final String headline;
  final StatusTone tone;
}

enum StatusTone { ok, warn, quiet }

const String kWeatherStarting = 'Refreshing forecast…';

/// What Home and the Weather screen say in the one state where weather does not work ([WeatherState.nothingWatched]).
const String kWeatherHereOff = "Weather is off: your location isn't watched";


/// What the Weather and alerts card on Home shows (see [WeatherState.homeCard]).
class HomeWeather {
  const HomeWeather({
    this.message,
    this.off = false,
    this.hereOff = false,
    this.place = '',
    this.temperature,
    this.conditions,
    this.period,
    this.high,
    this.low,
    this.age,
    this.expired = false,
    this.forecastMissing = false,
    this.alerts = const [],
    this.alertsKnown = false,
    this.alertsExpired = false,
    this.checked,
    this.forecastFetchedAt,
    this.answer,
  });

  /// What the card was worked out from, so that it can be worked out again for a later moment
  /// ([WeatherState.homeCardAsOfNow]); null for words in place of a card.
  final HomeAnswer? answer;

  /// Words in place of the card's data: "Not set up yet", "Waiting for your position", "Weather is off: your location isn't watched".
  final String? message;

  /// Weather was on and every source is off now: the card says "Weather is off" with Turn on (Settings > Weather and alerts).
  final bool off;

  /// Weather is off because nothing is watched: "Your location" was switched off and no other place is watched. The card offers to
  /// watch the location again with one tap.
  final bool hereOff;
  final String place;

  /// "45 °F" and "clear sky", as the forecast source writes them.
  final String? temperature;
  final String? conditions;

  /// The label of the forecast period [conditions], [high] and [low] are for ("Wed Nov 11"), when they are not a reading taken
  /// now: the source's "Now" has ended and this is its forecast for the period that covers now. Home writes it before them, as
  /// the Weather screen lists a period under its label. Null for a reading.
  final String? period;
  final String? high;
  final String? low;

  /// "1 hour old".
  final String? age;

  /// The forecast is past its time and needs a connection.
  final bool expired;

  /// A forecast source is on but nothing is downloaded for the place yet.
  final bool forecastMissing;
  final DateTime? forecastFetchedAt;

  /// Warnings first, then fires.
  final List<HomeAlert> alerts;

  /// Something is known about alerts here (a source is on and has downloaded for the place).
  final bool alertsKnown;
  final bool alertsExpired;

  /// How old the alert data is ("20 minutes old").
  final String? checked;
}

/// What a Home card was worked out from: the place Home talks about and what each source that is on answered for it, as the
/// core gave it. Home keeps its last card while the next one is awaited, and that can be hours later (the app left in memory
/// overnight), so the card is worked out again from this for the moment it is shown ([WeatherState.homeCardAsOfNow]).
class HomeAnswer {
  const HomeAnswer._(this.place, this._answers);

  final WatchPlace place;

  /// Each source's view as it was when the core answered, and the answer it was made from (null where the source holds nothing).
  final List<(SourceView, Map<String, dynamic>?)> _answers;
}

/// One warning or fire on the Home card: its name and one line of detail.
class HomeAlert {
  const HomeAlert({required this.fire, required this.label, required this.detail, required this.focus});

  final bool fire;
  final String label;
  final String detail;
  final AlertFocus focus;
}

/// What one "Update now" did.
class UpdateReport {
  const UpdateReport({this.fetched = 0, this.upToDate = 0, this.failures = const [], this.offline = false, this.nothingToDo});

  /// Downloads that brought new data.
  final int fetched;

  /// Places and sources whose stored copy was still fresh.
  final int upToDate;

  /// "NWS for Home: HTTP 503" and so on, one per failed download.
  final List<String> failures;

  final bool offline;

  /// Why there was nothing to update ("Nothing is switched on", "No place is being watched").
  final String? nothingToDo;

  bool get ok => !offline && nothingToDo == null && failures.isEmpty;

  /// One sentence for the person.
  String get words {
    if (offline) return 'No connection. Update when you are online.';
    if (nothingToDo != null) return nothingToDo!;
    if (failures.isNotEmpty) return fetched + upToDate > 0 ? 'Updated, but ${failures.first}' : failures.first;
    return fetched > 0 ? 'Updated' : 'Already up to date';
  }
}

/// What is known about a source's stored data for the watched places.
class SourceInfo {
  const SourceInfo({this.age, this.fetchedAt, this.lastError, this.expired = false});

  final String? age;
  final String? fetchedAt;
  final String? lastError;
  final bool expired;
}

/// The Weather and alerts part of the app: which live data sources there are (built in and from catalogues), which are switched on,
/// their keys, the places to watch, and Update now. It tells the search core what it may fetch (the policy), gives it the keys (memory
/// only) and keeps the core's source folder holding the definitions of the sources that are on.
class WeatherState extends ChangeNotifier {
  WeatherState({
    required this.settings,
    required this.policy,
    required this.core,
    required this.secrets,
    this.catalogueDir,
    this.liveDir,
    this.catalogueFiles,
    this.liveFiles,
    this.onPlan,
    this.desktopAlerts,
    this.diagnostics,
    required this.builtIns,
    this.position,
    this.regions,
    this.roads,
    this.notifier,
    this.told,
    this.onPlacesChanged,
    this.heldPlaceKeys,
    this.deleteSavedPlace,
    FetchBytes? fetch,
    OwnFetch? ownFetch,
    this.ownTimeout = const Duration(seconds: 20),
    DateTime Function()? clock,
    this.hereSettle = const Duration(seconds: 45),
    this.hereGap = const Duration(minutes: 15),
    this.hereMaxWait = const Duration(minutes: 5),
    this.townOf,
    Timer Function(Duration, void Function())? timer,
  }) : _fetch = fetch ?? fetchBytes,
       _makeTimer = timer ?? Timer.new,
       _ownFetch = ownFetch ?? fetchOwnAddress,
       _now = clock ?? DateTime.now;

  final DiagnosticRecorderGetter? diagnostics;
  final AppSettings settings;
  final DataPolicy policy;
  final LiveCore core;
  final Future<Iterable<String>> Function()? heldPlaceKeys;
  final Future<void> Function(String key)? deleteSavedPlace;

  /// How long "Where I am" must stay at its key before its sources are fetched ([positionChanged]).
  final Duration hereSettle;

  /// The least time between two fetches for "Where I am" that [positionChanged] starts.
  final Duration hereGap;

  /// The longest a fetch for "Where I am" is put off by it moving: each move restarts the [hereSettle] wait, and in a moving car the
  /// key never settles, so this long after the first unsettled move its sources are fetched wherever it is ([positionChanged]).
  final Duration hereMaxWait;

  /// The nearest town to a position, as the places tools name it ("Burley, ID"), from the offline places data; null when there is
  /// none or the places data is not there. "Where I am" is named after it ([hereName]).
  final Future<String?> Function(double lat, double lon)? townOf;
  final Timer Function(Duration, void Function()) _makeTimer;
  final TokenStore secrets;

  /// Called after a saved place is removed here (the assistant's list of places to watch is published again).
  final void Function()? onPlacesChanged;

  /// Where downloaded catalogues are kept (a phone: a folder; give [catalogueFiles] instead in a browser).
  final Future<Directory> Function()? catalogueDir;

  /// The core's source folder, or null when there is no core (a phone; give [liveFiles] instead in a browser).
  final Future<Directory?> Function()? liveDir;

  /// The same two folders in a browser, where they are on Cache Server (the catalogues in the support folder, the core's source
  /// folder in the documents folder). They are used when given.
  final Future<WeatherFiles> Function()? catalogueFiles;
  final Future<WeatherFiles?> Function()? liveFiles;

  /// Told what the server's own timer should keep fetching when no tab is open (see [watchPlan]); null on a phone, whose
  /// background run reads the settings and the last place itself.
  final Future<void> Function(Map<String, dynamic> plan)? onPlan;
  final DesktopAlertClient? desktopAlerts;

  /// The text of each built-in definition.
  final Future<List<String>> Function() builtIns;
  final Position? Function()? position;
  final List<WatchRegion> Function()? regions;

  /// The road sources (511 road events, WZDx road work): their connectors are listed with the others and their downloads count against
  /// their site's rate limit. Null where there are none (tests that do not use them).
  final RoadSources? roads;
  final FetchBytes _fetch;
  final OwnFetch _ownFetch;

  /// How long Try it waits for a source of your own to answer.
  final Duration ownTimeout;
  final DateTime Function() _now;

  /// Shows alert pop-ups; null where there are none (tests, or before the app sets it up).
  final AlertNotifier? notifier;

  /// What has been told about already, so a pop-up is never repeated; null with [notifier].
  final ToldStore? told;

  /// Each place's own alert rule (the Places notebook's gear); null = every place follows the alert setting.
  PlaceAlerts? placeAlerts;

  /// Set when an alert pop-up is tapped: the Weather screen shows that place and opens that item.
  final ValueNotifier<AlertFocus?> focus = ValueNotifier<AlertFocus?>(null);

  /// Where a key is kept in secure storage (by the name the definition gives it; several sources can share one).
  static String secretName(String alias) => 'live.key.$alias';

  CatalogueStore? _store;
  LiveFolder? _folder;
  List<Connector> _builtIn = [];
  List<LoadedCatalogue> _catalogues = [];
  final Set<String> _keys = {};
  Set<String> _registered = {};
  bool _started = false;
  Future<void>? _starting;
  bool _startupPolicyReady = false;
  Timer? _firstForecastTimer;
  bool _firstForecastWaitEnded = false;
  static const firstForecastWait = Duration(seconds: 4);

  /// Shown while no forecast is available locally. The provider can still finish after this initial wait.
  String get firstForecastStatus {
    if (noNetwork) return 'Offline · No forecast saved';
    return _firstForecastWaitEnded ? 'No forecast saved yet' : kWeatherStarting;
  }

  String? preferredPlaceId;
  bool _updating = false;
  bool _refreshing = false;
  final Map<String, String> _catalogueErrors = {};
  final Map<String, String> _sourceErrors = {};
  final _placeSourceErrors = <(String, String, String?), String>{};
  final Map<String, SourceHealth> _health = {};
  DateTime? _lastOkAt;
  DateTime? _lastRunAt;
  DateTime? _lastOnlineAt;
  String? _lastFailure;
  ConnectionKind _kind = ConnectionKind.wifi;
  StreamSubscription<ConnectionKind>? _sub;
  String _lastPolicy = '';

  bool get updating => _updating;
  bool get refreshingCatalogues => _refreshing;
  bool get started => _started;
  DateTime? get lastOkAt => _lastOkAt;
  ConnectionKind get connection => _kind;

  /// Why a catalogue (by address) could not be loaded last time, in words.
  Map<String, String> get catalogueErrors => Map.unmodifiable(_catalogueErrors);

  /// The last failure of each source in the last update, by source id.
  Map<String, String> get sourceErrors => Map.unmodifiable(_sourceErrors);

  /// What is known about [c]'s downloads; null before any try (and for a file written before this record existed).
  SourceHealth? healthOf(Connector c) => _health[c.id];

  /// There is no connection: one notice for the whole list, not a state of any row.
  bool get noNetwork => _kind == ConnectionKind.none || _coreOffline;

  /// The core answered a download with "offline" (its own policy says so) in the last update.
  bool _coreOffline = false;

  /// What Settings says about [c]: Updating while it is being updated, else [lastStatusOf].
  SourceRowState statusOf(Connector c) {
    final s = lastStatusOf(c);
    final busy = _updating || _updatingIds.contains(c.id);
    return busy && s != SourceRowState.off && s != SourceRowState.needsKey ? SourceRowState.updating : s;
  }

  /// What is known of [c] without a refresh that is running: its last state. A failed update alone changes nothing the person sees
  /// while the saved copy is still current (the core's `expired` flag, as of the last try); only an out-of-date copy turns the
  /// failure into the row's state.
  SourceRowState lastStatusOf(Connector c) {
    if (!isOn(c.id)) return SourceRowState.off;
    // A keyed source that is on with no key is silent (decided 2026-11-22): it reads as working and downloads nothing.
    if (!keyReady(c)) return SourceRowState.working;
    final h = _health[c.id];
    if (h == null || h.failure == SourceFailure.none) return SourceRowState.working;
    // a rejected or missing key needs the person, so it shows at once; the rest wait for the saved copy to go out of date
    if (h.failure != SourceFailure.keyRejected && h.failure != SourceFailure.keyMissing && h.copyCurrent) return SourceRowState.working;
    return switch (h.failure) {
      SourceFailure.keyRejected => SourceRowState.keyRejected,
      SourceFailure.limit => SourceRowState.limitReached,
      SourceFailure.unreachable || SourceFailure.providerError || SourceFailure.unreadable => SourceRowState.notAnswering,
      SourceFailure.keyMissing || SourceFailure.none => SourceRowState.working,
    };
  }

  /// With no connection a failed download is not shown as a fault (the one "No connection" notice says it): a row whose saved copy
  /// is out of date says it is waiting for a connection (quietly, no button, not counted); one with a current copy is Working anyway.
  SourceRowState _offlineAware(SourceRowState s) => noNetwork && s == SourceRowState.notAnswering ? SourceRowState.waitingForConnection : s;

  /// What Settings shows on [c]'s row: [statusOf] with the no-connection rule.
  SourceRowState rowStateOf(Connector c) => _offlineAware(statusOf(c));

  /// The state [c] counts and is grouped by: its last state, so a refresh that has started does not turn every row Updating (and the
  /// summary all-good) before it has an answer.
  SourceRowState lastRowStateOf(Connector c) => _offlineAware(lastStatusOf(c));

  /// A state that needs the person to do something (counted in "N need attention"). Limit reached does not.
  static bool needsAttention(SourceRowState s) => s == SourceRowState.keyRejected || s == SourceRowState.notAnswering;

  /// The sources Settings > Weather and alerts lists above More sources: the featured ones and any other that is on, your own
  /// included (a source that is off and not featured is under More sources).
  List<Connector> get listedSources => [for (final c in sources) if (c.featured || isOn(c.id)) c];

  /// How many listed sources are on and fine, how many are on and need attention, and how many are off.
  ({int working, int attention, int off}) get sourceCounts {
    var working = 0, attention = 0, off = 0;
    for (final c in listedSources) {
      final s = lastRowStateOf(c);
      if (s == SourceRowState.off) {
        off++;
      } else if (needsAttention(s)) {
        attention++;
      } else {
        working++;
      }
    }
    return (working: working, attention: attention, off: off);
  }

  /// When the last update ran (whether or not it got something); null before any.
  DateTime? get lastCheckedAt => _lastRunAt ?? _lastOkAt;

  /// The kind of a failed download, from the core's error code and the HTTP status in its message.
  static SourceFailure failureKind(CacheSearchException e, {required bool needsKey, required bool hasKey}) {
    switch (e.code) {
      case 'quota':
        return SourceFailure.limit;
      case 'key_missing':
        return SourceFailure.keyMissing;
      case 'bad_response' || 'bad_json':
        return SourceFailure.unreadable;
      case 'busy' || 'internal':
        return SourceFailure.providerError;
      case 'not_configured':
        return needsKey && !hasKey ? SourceFailure.keyMissing : SourceFailure.providerError;
      case 'fetch_failed':
        final m = RegExp(r'HTTP (\d{3})').firstMatch(e.message);
        if (m == null) return SourceFailure.unreachable;
        final code = int.parse(m.group(1)!);
        if (code == 401 || code == 403) {
          if (!needsKey) return SourceFailure.providerError;
          return hasKey ? SourceFailure.keyRejected : SourceFailure.keyMissing;
        }
        return code == 429 ? SourceFailure.limit : SourceFailure.providerError;
      default:
        return SourceFailure.unreachable;
    }
  }

  SourceFailure _failureOf(Connector c, Object e) => e is CacheSearchException
      ? failureKind(e, needsKey: c.needsKey, hasKey: !c.needsKey || hasKey(c.keyAlias!))
      : SourceFailure.unreachable;

  /// Notes the outcome of a try for [c]: a success clears the failure; a failure keeps the time it began, and whether the core
  /// still holds a current copy (read now, so [statusOf] needs no read).
  Future<void> _noteOutcome(Connector c, SourceFailure failure) async {
    final now = _now();
    final before = _health[c.id];
    if (failure == SourceFailure.none) {
      _health[c.id] = SourceHealth(lastOkAt: now, lastAttemptAt: now);
      return;
    }
    var current = false;
    try {
      final i = await infoFor(c);
      current = i.age != null && !i.expired;
    } catch (_) {}
    _health[c.id] = SourceHealth(
      lastOkAt: before?.lastOkAt,
      lastAttemptAt: now,
      failure: failure,
      failureSince: before != null && before.failure != SourceFailure.none ? (before.failureSince ?? now) : now,
      copyCurrent: current,
    );
  }

  /// The address of the main source list (Settings > Storage > Advanced > Source list address can change it).
  String get catalogueUrl => settings.catalogueUrl ?? kDefaultCatalogueUrl;

  /// The source lists in use: the main one, then links added by earlier versions that are not moved to "Your own" yet (see
  /// [_moveLinkedLists]).
  List<String> get catalogueUrls => [catalogueUrl, ...settings.extraCatalogues.where((u) => u != catalogueUrl)];

  List<LoadedCatalogue> get catalogues {
    final order = catalogueUrls;
    final out = [..._catalogues]..sort((a, b) => order.indexOf(a.url).compareTo(order.indexOf(b.url)));
    return [for (final c in out) if (order.contains(c.url)) c];
  }

  // ---------------------------------------------------------------- sources

  /// Every source that can be used, once: catalogue sources (the main catalogue first; a source id already provided is not offered
  /// again) and the built-in ones that no catalogue source replaces.
  List<Connector> get sources {
    final out = <Connector>[];
    final seen = <String>{};
    // Road sources first: they keep the ids of the catalogue's Idaho sources, which are left out (the model's tool lists the ids).
    for (final k in roads?.connectors ?? const <Connector>[]) {
      if (seen.add(k.id)) out.add(k);
    }
    for (final c in [...catalogues, ?_own]) {
      for (final k in c.connectors) {
        if (roads != null && kRetiredRoadIds.contains(k.id)) continue;
        if (seen.add(k.id)) out.add(k);
      }
    }
    final replaced = {for (final id in seen) if (liveReplaces[id] != null) liveReplaces[id]!};
    for (final b in _builtIn) {
      if (!replaced.contains(b.id) && seen.add(b.id)) out.add(b);
    }
    return out;
  }

  Connector? sourceById(String id) {
    for (final c in sources) {
      if (c.id == id) return c;
    }
    return null;
  }

  /// The ids that stand for [id]: itself and the built-in one it replaces (or the one that replaces it).
  Set<String> _same(String id) => {
    id,
    ?liveReplaces[id],
    for (final e in liveReplaces.entries) if (e.value == id) e.key,
  };

  bool isOn(String id) => _same(id).any(settings.liveSourcesOn.contains);

  /// For the log: how many sources the settings have on, how many of them the app recognises as on (catalogue loaded), how many the
  /// catalogues offer, and how many places are watched. Settings on with none recognised means the catalogue, not the switches.
  String sourcesLine() =>
      'weather sources: ${settings.liveSourcesOn.length} on in settings, ${enabledSources.length} recognised as on, '
      '${sources.length} in the catalogues, started $_started; ${settings.watchedPlaces.length} places watched';

  /// The sources that are on and can be used.
  List<Connector> get enabledSources => [for (final c in sources) if (isOn(c.id)) c];

  /// The curated row's sources that exist (catalogue ids, or the built-in source that stands in).
  List<Connector> rowSources(CuratedRow r) => [for (final id in r.ids) ?sourceById(id) ?? _builtInFor(id)];

  Connector? _builtInFor(String id) {
    final b = liveReplaces[id];
    if (b == null) return null;
    for (final c in _builtIn) {
      if (c.id == b) return c;
    }
    return null;
  }

  bool rowIsOn(CuratedRow r) => rowSources(r).any((c) => isOn(c.id));

  /// The one time weather does not work (owner, 2026-11-15): the person switched off watching "Your location" and watches no
  /// other place.
  bool get nothingWatched => !settings.watchedPlaces.contains(kWatchHere) && watchedPlacesNow().isEmpty;

  /// Watching "Your location" again, from the one tap Home and the Weather screen offer when [nothingWatched].
  Future<void> watchHereAgain() async {
    logInfo('Weather: Watch my location tapped');
    settings.setWatched(kWatchHere, true);
    positionChanged();
    await updateNow();
  }

  /// The default switches: what "Turn on weather" turns on, and what comes back by itself whenever no source would be on.
  static List<CuratedRow> get defaultRows => [
    for (final title in const ['Weather forecast', 'Weather alerts', 'Wildfires']) kCurated.firstWhere((r) => r.title == title),
  ];

  /// Weather always works (owner, 2026-11-15): whenever no source would be on (at start, after a settings sync from a linked
  /// device, after a switch), the default sources come back on by themselves, with no message. Only once the catalogues are there
  /// (before, no source can be recognised as on). Writes the setting directly, not through [setSourcesOn], so it never loops.
  Future<bool> _keepDefaultsOn() async {
    // The catalogues must be there, not only the built-in sources: the built-ins stand in for forecast and alerts but not for Wildfires,
    // so switching on before the catalogue came left Wildfires off for good. A first start waits for the catalogue.
    if (!_started || _catalogues.isEmpty || sources.isEmpty || enabledSources.isNotEmpty) return false;
    final ids = <String>{for (final r in defaultRows) for (final c in rowSources(r)) ..._same(c.id)};
    if (ids.isEmpty) return false;
    settings.setLiveSourcesOn(ids, true);
    logInfo('Weather: no source was on; the default sources are on again; ${sourcesLine()}');
    await applyAlertDefaults(force: true);
    return true;
  }

  /// A switch: all of the sources behind it.
  Future<void> setRowOn(CuratedRow r, bool on) => setSourcesOn(rowSources(r), on);

  Future<void> setSourcesOn(Iterable<Connector> list, bool on) async {
    final ids = <String>{for (final c in list) ..._same(c.id)};
    if (ids.isEmpty) return;
    settings.setLiveSourcesOn(ids, on);
    await _keepDefaultsOn();
    await _applyAll();
  }

  Future<void> setSourceOn(Connector c, bool on) => setSourcesOn([c], on);

  // ---------------------------------------------------------------- keys

  /// A key is saved for this name. (A key itself is never handed out.)
  bool hasKey(String alias) => _keys.contains(alias);

  /// The key names saved, sorted.
  List<String> get savedKeyAliases => _keys.toList()..sort();

  /// The sources that use the key [alias].
  List<Connector> sourcesUsingKey(String alias) => [for (final c in sources) if (c.keyAlias == alias) c];

  /// True when [c] can be fetched as far as its key goes.
  bool keyReady(Connector c) => !c.needsKey || hasKey(c.keyAlias!);

  /// Checks [raw] with one real download from the provider and, only if it is accepted, keeps it in secure storage, hands it to the
  /// core (memory only) and, when [switchOn], switches [forSource] on. A key that fails the check is not saved. The key is never
  /// shown again and is in no message.
  Future<KeyCheck> saveKey(Connector forSource, String raw, {bool switchOn = true, DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherKeySpan(recorder, DiagnosticSuboperation.apiKeySave, write: true);
    try {
      final alias = forSource.keyAlias;
      if (alias == null) { _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable); return const KeyCheck.failed('This source needs no key.'); }
      final key = raw.trim();
      if (key.isEmpty) { _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable); return const KeyCheck.failed('Paste your key first.'); }
      final KeyCheck r = await _checkKey(forSource, key, diagnostics: () => recorder);
      if (!r.ok) { _weatherEnd(span, DiagnosticOutcome.failed, DiagnosticReason.unknown); return r; }
      final storage = _weatherKeySpan(recorder, DiagnosticSuboperation.apiKeySave, write: true);
      try {
        await secrets.write(secretName(alias), key);
        _weatherEnd(storage, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
      } catch (e) {
        _weatherFailure(storage, e);
        _weatherFailure(span, e);
        return const KeyCheck.failed("The key was accepted but couldn't be saved on this device.");
      }
      _keys.add(alias);
      for (final u in sourcesUsingKey(alias)) {
        final h = _health[u.id];
        if (h != null && (h.failure == SourceFailure.keyRejected || h.failure == SourceFailure.keyMissing)) _health.remove(u.id);
      }
      if (switchOn) settings.setLiveSourcesOn({..._same(forSource.id)}, true);
      notifyListeners();
      await _applyAll(diagnostics: () => recorder);
      _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
      return r;
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  /// One real download with [key] (stores nothing): the key sheet's check and a key row's Test.
  Future<KeyCheck> checkKey(Connector c, String key, {DiagnosticRecorderGetter? diagnostics}) => _checkKey(c, key, diagnostics: diagnostics);

  Future<KeyCheck> _checkKey(Connector c, String key, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherKeySpan(recorder, DiagnosticSuboperation.weatherKeyCheck);
    try {
      final at = _probePlace();
      try {
        final r = await core.preview({
          'definition': c.def,
          'place': {'lat': at.lat, 'lon': at.lon, 'name': 'Key check'},
          'api_key': key,
          'now': isoWithOffset(_now()),
          'max_items': 1,
          'raw_chars': 400,
        });
        // A provider that answers a bad key with a page of its own comes back as a response the mapping cannot read.
        if (r['mapping_error'] != null) {
          _weatherEnd(span, DiagnosticOutcome.failed, DiagnosticReason.decode);
          return KeyCheck.failed("${_providerOf(c)} didn't accept this key, or answered with something Cache couldn't read. Check you copied all of it.", kind: KeyFailure.refused);
        }
        _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
        return const KeyCheck.ok();
      } on CacheSearchException catch (e) {
        _weatherFailure(span, e);
        return KeyCheck.failed(_keyFailureWords(c, e), kind: _keyFailureKind(e));
      } catch (e) {
        _weatherFailure(span, e);
        return const KeyCheck.failed("Couldn't check the key. Try again.");
      }
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  static KeyFailure _keyFailureKind(CacheSearchException e) {
    if (e.code == 'key_missing') return KeyFailure.refused;
    if (e.code == 'quota') return KeyFailure.limit;
    final m = RegExp(r'HTTP (\d{3})').firstMatch(e.message);
    if (e.code == 'fetch_failed') {
      if (m == null) return KeyFailure.offline;
      final code = int.parse(m.group(1)!);
      if (code == 401 || code == 403) return KeyFailure.refused;
      if (code == 429) return KeyFailure.limit;
    }
    return KeyFailure.other;
  }

  String _providerOf(Connector c) => c.provider.isEmpty ? 'The service' : c.provider;

  String _keyFailureWords(Connector c, CacheSearchException e) {
    final who = _providerOf(c);
    if (e.code == 'key_missing') return "$who didn't accept this key. Check you copied all of it.";
    if (e.code == 'quota') return '$who says this key has no credit or has reached its limit.';
    final m = RegExp(r'HTTP (\d{3})').firstMatch(e.message);
    if (e.code == 'fetch_failed') {
      if (m == null) return "Can't reach $who. Check your connection.";
      final code = int.parse(m.group(1)!);
      if (code == 401 || code == 403) return "$who didn't accept this key. Check you copied all of it.";
      if (code >= 500) return '$who had a problem. Try again in a moment.';
      return '$who answered with an error.';
    }
    if (e.code == 'bad_response') return "$who answered with something Cache couldn't read. Try again later.";
    return "Couldn't check the key. Try again.";
  }

  /// Where the key check downloads: the phone's position, else the first watched place, else the middle of Idaho (a point the
  /// providers answer for; the key is being checked, not the place).
  ({double lat, double lon}) _probePlace() {
    final p = position?.call();
    if (p != null) return (lat: p.lat, lon: p.lon);
    return (lat: 44.07, lon: -114.74);
  }

  /// Forgets the key on this device and in the core. No source is switched off: they keep their switches and quietly use what is on the
  /// device.
  Future<void> removeKey(String alias, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherKeySpan(recorder, DiagnosticSuboperation.apiKeyRemove, write: true);
    try {
      final storage = _weatherKeySpan(recorder, DiagnosticSuboperation.apiKeyRemove, write: true);
      try {
        await secrets.delete(secretName(alias));
        _weatherEnd(storage, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
      } catch (e) { _weatherFailure(storage, e); }
      _keys.remove(alias);
      notifyListeners();
      await _applyAll(diagnostics: () => recorder);
      _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  // ---------------------------------------------------------------- start and the core's view

  /// Reads what is kept on the phone, tells the core what it may fetch and holds, and (when due) looks for catalogue updates.
  /// Called once the core has opened.
  Future<void> start({DiagnosticRecorderGetter? diagnostics}) {
    if (_started && _starting == null) return Future.value();
    return _starting ??= _start(diagnostics: diagnostics).whenComplete(() => _starting = null);
  }

  Future<void> _start({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherStart);
    final clock = Stopwatch()..start();
    _firstForecastTimer ??= Timer(firstForecastWait, () {
      _firstForecastWaitEnded = true;
      notifyListeners();
    });
    try {
      _store = catalogueFiles != null ? CatalogueStore.files(await catalogueFiles!()) : CatalogueStore((await catalogueDir!()));
      try {
        _builtIn = [for (final t in await builtIns()) Connector.parse(t)];
      } catch (e) {
        _weatherFailure(span, e);
        logError('Built-in live sources', error: e);
      }
      _catalogues = await _store!.loadAllInBackground();
      await _moveLinkedLists();
      _readStatus();
      _readHereData();
      _readSaved();
      await _readShown();
      _started = true;
      logInfo('Weather startup: local cache ready ${clock.elapsedMilliseconds} ms');
      notifyListeners();
      try {
        await roads?.load();
        await roads?.migrateIdaho(secrets);
      } catch (e) {
        _weatherFailure(span, e);
        logError('Road sources move', error: e);
      }
      await _readKeys(diagnostics: () => recorder);
      _kind = await policy.probe.current();
      if (_kind != ConnectionKind.none) _lastOnlineAt = _now();
      notifyListeners();
      settings.addListener(_onSettings);
      try {
        _sub = policy.probe.changes.listen(_onConnection);
      } catch (_) {}
      await _keepDefaultsOn();
      await _applyAll(diagnostics: () => recorder);
      _startupPolicyReady = true;
      _dataRevision++;
      notifyListeners();
      if (_catalogueDue) {
        _startupRefresh = refreshCatalogues(diagnostics: () => recorder);
        unawaited(_startupRefresh);
      }
      _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  Future<void>? _startupRefresh;

  /// The catalogue check [start] began in the background, if it began one (so tests can wait for it).
  @visibleForTesting
  Future<void>? get startupRefresh => _startupRefresh;

  bool get _catalogueDue {
    if (_kind == ConnectionKind.none) return false;
    final cats = catalogues;
    if (!catalogueUrls.every((u) => cats.any((c) => c.url == u))) return true;
    return cats.any((c) => _now().difference(c.fetchedAt) > const Duration(days: 1));
  }

  /// Reads again which keys are saved (a browser's server keystore changed under this tab).
  Future<void> rescanKeys({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherKeySpan(recorder, DiagnosticSuboperation.apiKeyRescan);
    try {
      await _readKeys(diagnostics: () => recorder);
      notifyListeners();
      _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  Future<void> _readKeys({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherKeySpan(recorder, DiagnosticSuboperation.apiKeyRescan);
    try {
      _keys.clear();
      final aliases = <String>{for (final c in [..._builtIn, for (final k in _catalogues) ...k.connectors, ...?roads?.connectors]) ?c.keyAlias, ...?roads?.allKeyAliases};
      for (final a in aliases) {
        final storage = _weatherKeySpan(recorder, DiagnosticSuboperation.apiKeyRead);
        try {
          if ((await secrets.read(secretName(a)))?.isNotEmpty == true) _keys.add(a);
          _weatherEnd(storage, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
        } catch (e) { _weatherFailure(storage, e); }
      }
      _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  void _onConnection(ConnectionKind k) {
    _kind = k;
    if (k != ConnectionKind.none) {
      _lastOnlineAt = _now();
      _saveStatus();
    }
    unawaited(pushPolicy());
    notifyListeners();
  }

  void _onSettings() {
    if (_startupPolicyReady) {
      unawaited(pushPolicy());
      unawaited(publishPlan());
    }
    notifyListeners();
  }

  /// The alert sources a catalogue switches on by default for US places that no curated switch holds (FEMA IPAWS): they go with
  /// the "Weather alerts" switch (NWS, US).
  List<Connector> get _usAlertDefaults {
    final curated = {for (final r in kCurated) ...r.ids, ...liveReplaces.keys, ...liveReplaces.values};
    return [
      for (final c in sources)
        if (c.entry?.defaultOn == true && c.category == 'alerts' && c.coverage == 'US' && !c.needsKey && !curated.contains(c.id)) c,
    ];
  }

  bool get _weatherAlertsOn => rowIsOn(kCurated.firstWhere((r) => r.title == 'Weather alerts'));

  /// Switches on the US alert sources that go with "Weather alerts" (FEMA IPAWS): the first time a catalogue offers one, where
  /// "Weather alerts" is on, and always with [force] (Turn on weather). After that it is the person's switch.
  Future<void> applyAlertDefaults({bool force = false}) async {
    final news = [for (final c in _usAlertDefaults) if (force || !settings.liveDefaultsSeen.contains(c.id)) c];
    if (news.isEmpty) return;
    settings.noteLiveDefaults([for (final c in news) c.id]);
    if (force || _weatherAlertsOn) await setSourcesOn(news, true);
  }

  /// Syncs everything the core holds from what is on: the definitions folder, the keys and the fetch policy.
  Future<void> _applyAll({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    if (!_started && _store == null) return;
    // a US alert source new in the catalogue goes with "Weather alerts" once (FEMA IPAWS for someone who has NWS alerts on)
    final defaults = [for (final c in _usAlertDefaults) if (!settings.liveDefaultsSeen.contains(c.id)) c];
    if (defaults.isNotEmpty) {
      settings.noteLiveDefaults([for (final c in defaults) c.id]);
      if (_weatherAlertsOn) settings.setLiveSourcesOn({for (final c in defaults) c.id}, true);
    }
    await _syncFolder(diagnostics: () => recorder);
    await pushKeys(diagnostics: () => recorder);
    await pushPolicy(diagnostics: () => recorder);
    notifyListeners();
  }

  Future<void> _syncFolder({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherRegisterSources);
    try {
      if (_folder == null) {
        if (liveFiles != null) {
          final files = await liveFiles!();
          if (files == null) { _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable); return; }
          _folder = LiveFolder.files(files);
        } else {
          final dir = await liveDir!();
          if (dir == null) { _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable); return; }
          _folder = LiveFolder(dir);
        }
      }
      _folder!.apply(
        {for (final c in enabledSources) c.id: c.defText},
        formerly: [for (final c in _builtIn) c.id],
      );
      // A browser's writes are queued: the core reads the folder itself, so they are waited for. A phone's are done already.
      if (liveFiles != null) await _folder!.files.flush();
      final listed = await core.sources();
      _registered = {for (final s in (listed['sources'] as List? ?? const [])) (s as Map)['id'] as String};
      unawaited(publishPlan());
      _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) {
      _weatherFailure(span, e);
      logError('Live sources folder', error: e);
    }
  }

  /// The core's source folder once it is known (Storage counts it).
  Directory? get liveFolder => _folder?.dir;

  /// The sources the core has registered (the ones that are on).
  Set<String> get registeredIds => Set.unmodifiable(_registered);

  /// cs_live_set_key for every source that takes a key: the saved key, or nothing.
  Future<void> pushKeys({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherKeySpan(recorder, DiagnosticSuboperation.weatherKeyApply, write: true);
    try {
      for (final c in sources) {
        final alias = c.keyAlias;
        if (alias == null) continue;
        String? key;
        if (_keys.contains(alias)) {
          final storage = _weatherKeySpan(recorder, DiagnosticSuboperation.apiKeyRead);
          try {
            key = await secrets.read(secretName(alias));
            _weatherEnd(storage, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
          } catch (e) { _weatherFailure(storage, e); }
        }
        final apply = _weatherKeySpan(recorder, DiagnosticSuboperation.weatherKeyApply, write: true);
        try {
          await core.setKey(c.id, key);
          _weatherEnd(apply, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
        } catch (e) {
          _weatherFailure(apply, e);
          _weatherFailure(span, e);
          logError('Live key', error: e.runtimeType);
          return;
        }
      }
      _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  String _lastPlan = '';
  Future<void>? _publishingPlan;
  bool _planChanged = false;

  /// What the server's own timer keeps fetching with no tab open (a browser; see [onPlan]): the sources that are on and ready, and the
  /// watched places with the request the core takes for each. Sent only when it changed.
  Future<void> publishPlan() async {
    final send = onPlan;
    if (send == null || !_started) return;
    _planChanged = true;
    await (_publishingPlan ??= _publishPlans(send).whenComplete(() => _publishingPlan = null));
  }

  Future<void> _publishPlans(Future<void> Function(Map<String, dynamic>) send) async {
    try {
      while (_planChanged && !_disposed) {
        _planChanged = false;
        final places = await watchedPlaces();
        if (_disposed) return;
        final plan = <String, dynamic>{
          'sources': [
            for (final c in enabledSources)
              if (keyReady(c)) {'id': c.id, 'title': c.title, 'category': c.category, 'alerts': c.category == 'alerts' || c.category == 'fire' || c.id == 'alerts'},
          ],
          'places': [for (final p in places) {'id': p.id, 'name': p.name, 'request': placeRequest(p)}],
        };
        final text = jsonEncode(plan);
        if (text == _lastPlan) continue;
        await send(plan);
        _lastPlan = text;
      }
    } catch (e) {
      logError('Live plan for the server', error: e);
    }
  }

  Timer? _openWatch;

  /// While a tab is open (a browser): now, then every [every], an update that is [due] runs, or else the alerts are checked, so what
  /// the server's timer fetched while no tab was open pops up as a notification, once, by the told list.
  void watchWhileOpen({required Duration every, required Duration due}) {
    _openWatch?.cancel();
    Future<void> pass() async {
      if (!_started || _updating || enabledSources.isEmpty) return;
      try {
        if (await updateIfDue(due) == null) await checkAlerts();
      } catch (e) {
        logError('Weather check', error: e);
      }
    }

    unawaited(pass());
    _openWatch = Timer.periodic(every, (_) => unawaited(pass()));
  }

  /// cs_live_set_fetch_policy: online, metered, mobile data allowed (updates always use any connection), and the sources that are on.
  Future<void> pushPolicy({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherPushPolicy);
    try {
      final k = await policy.probe.current();
      _kind = k;
      final body = <String, dynamic>{
        'online': k != ConnectionKind.none,
        'allow_metered': true,
        'metered': k == ConnectionKind.mobile,
        'enabled_sources': ([for (final c in enabledSources) c.id]..sort()),
      };
      final text = jsonEncode(body);
      if (text == _lastPolicy) { _weatherEnd(span, DiagnosticOutcome.skipped); return; }
      try {
        await core.setFetchPolicy(body);
        _lastPolicy = text;
        _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
      } catch (e) {
        _weatherFailure(span, e);
        logError('Live policy', error: e);
      }
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  // ---------------------------------------------------------------- catalogues

  /// Downloads every catalogue in use again and replaces what is kept; the sources on are re-registered. A catalogue that cannot be
  /// reached keeps what it had, with the reason in [catalogueErrors].
  Future<void> refreshCatalogues({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherCatalogueRefresh);
    try {
      if (_refreshing || _store == null) { _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable); return; }
      _refreshing = true;
      _catalogueErrors.clear();
      notifyListeners();
      try {
        for (final url in catalogueUrls) {
          final entry = _weatherSpan(recorder, DiagnosticSuboperation.weatherCatalogueRefresh);
          try {
            if (await policy.probe.current() == ConnectionKind.none) throw const NetworkProblem('No connection.');
            final loaded = await _loaderFor(recorder).load(url);
            _store!.save(loaded);
            _catalogues = await _store!.loadAllInBackground();
            _weatherEnd(entry, DiagnosticOutcome.succeeded);
          } on CatalogueException catch (e) {
            _weatherEnd(entry, DiagnosticOutcome.failed, e is NetworkProblem ? DiagnosticReason.transport : DiagnosticReason.decode);
            _catalogueErrors[url] = e.message;
          } catch (e) {
            _weatherFailure(entry, e);
            _catalogueErrors[url] = "Couldn't load the list of sources.";
          }
        }
      } finally {
        _refreshing = false;
      }
      await _moveLinkedLists();
      await _readKeys(diagnostics: () => recorder);
      await _keepDefaultsOn();
      await _applyAll(diagnostics: () => recorder);
      _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  CatalogueLoader get _loader => CatalogueLoader(fetch: _fetch, check: _checkDefinition, now: _now);

  CatalogueLoader _loaderFor(DiagnosticRecorder? recorder) => CatalogueLoader(fetch: _fetch,
      check: (text) => _checkDefinition(text, diagnostics: () => recorder), now: _now);

  Future<void> _checkDefinition(String text, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherDefinitionCheck);
    try {
      try {
        await core.check(text);
        _weatherEnd(span, DiagnosticOutcome.succeeded);
      } on CacheSearchException catch (e) {
        _weatherFailure(span, e);
        throw CatalogueException(_firstLines(e.message));
      }
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  static String _firstLines(String m) {
    final s = m.trim();
    return s.length > 240 ? '${s.substring(0, 240)}…' : s;
  }

  // ---------------------------------------------------------------- your own sources

  /// What the "Your own" collection is kept under in the store (it is kept like a downloaded list, in the same format, and is never
  /// downloaded again).
  static const String ownListUrl = 'cache:own';

  /// The id and title of the collection; its sources' [Origin].
  static const String ownListId = 'own';
  static const String ownListTitle = 'Your own';

  LoadedCatalogue? get _own => _catalogues.where((c) => c.url == ownListUrl).firstOrNull;

  /// The sources of your own: made with Add your own source, imported from a source file, or moved from a link an earlier version
  /// added. They behave like every other source.
  List<Connector> get ownSources => _own?.connectors ?? const [];

  bool isOwn(Connector c) => c.origin.catalogueId == ownListId;

  /// The sources of your own as a linked device takes them (Settings > Sharing and sync > a device > Settings): each source's
  /// entry and definition, sorted by id. Their keys are not here (see API keys there).
  List<Map<String, dynamic>> get ownSourcesJson {
    final own = _own;
    if (own == null) return const [];
    final entries = [...own.catalogue.entries]..sort((a, b) => a.id.compareTo(b.id));
    return [
      for (final e in entries)
        if (own.definitions[e.id] != null) {'entry': catalogueEntryJson(e), 'definition': own.definitions[e.id]},
    ];
  }

  /// Reads the own sources from the files again (a change from a linked device was applied to them on the server), takes them into
  /// the core's view and tells listeners. Nothing is written. The other catalogues stay as they are in memory.
  Future<void> reloadOwn() async {
    final store = _store;
    if (store == null) return;
    final fresh = (await store.loadAllInBackground()).where((c) => c.url == ownListUrl).firstOrNull;
    _catalogues = [for (final c in _catalogues) if (c.url != ownListUrl) c, ?fresh];
    await _readKeys();
    await _applyAll();
    notifyListeners();
  }

  /// The sources of your own exactly as a linked device has them ([ownSourcesJson]); each definition is checked by the core as
  /// any other, and one that fails is left out. Applied at once.
  Future<void> replaceOwnSources(Object? list) async {
    if (_store == null) return;
    final entries = <CatalogueEntry>[];
    final defs = <String, String>{};
    for (final x in (list is List ? list : const [])) {
      if (x is! Map || x['entry'] is! Map || x['definition'] is! String) continue;
      try {
        final e = _ownEntry(CatalogueEntry.fromJson((x['entry'] as Map).cast<String, dynamic>()));
        Connector.parse(x['definition'] as String);
        if (defs.containsKey(e.id)) continue;
        entries.add(e);
        defs[e.id] = x['definition'] as String;
      } catch (_) {}
    }
    await _saveOwn(entries, defs);
    await _readKeys();
    await _applyAll();
    notifyListeners();
  }

  /// The live sources switched on changed from outside this page (a linked device's settings): the core is told at once.
  Future<void> sourcesChanged() async {
    await _keepDefaultsOn();
    await _applyAll();
    notifyListeners();
  }

  /// Keeps a key a linked device sent, under [alias], and uses it at once.
  Future<void> keepKey(String alias, String key, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherKeySpan(recorder, DiagnosticSuboperation.apiKeySave, write: true);
    try {
      final storage = _weatherKeySpan(recorder, DiagnosticSuboperation.apiKeySave, write: true);
      try {
        await secrets.write(secretName(alias), key);
        _weatherEnd(storage, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
      } catch (e) { _weatherFailure(storage, e); rethrow; }
      await _readKeys(diagnostics: () => recorder);
      _keys.add(alias);
      await _applyAll(diagnostics: () => recorder);
      notifyListeners();
      _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  /// Replaces the collection with [entries] and their [defs].
  Future<void> _saveOwn(List<CatalogueEntry> entries, Map<String, String> defs) async {
    final cat = Catalogue(
      id: ownListId,
      title: ownListTitle,
      maintainer: '',
      homepage: '',
      baseUrl: Uri.parse('https://localhost/own/'),
      updated: '',
      entries: entries,
    );
    _store!.save(LoadedCatalogue(url: ownListUrl, catalogue: cat, definitions: {for (final e in entries) e.id: defs[e.id]!}, skipped: const {}, at: _now()));
    _catalogues = await _store!.loadAllInBackground();
  }

  /// [e] as an entry of the collection: listed under "Your own" (not featured, not switched on by default), its definition beside it.
  static CatalogueEntry _ownEntry(CatalogueEntry e) => CatalogueEntry(
    id: e.id,
    title: e.title,
    description: e.description,
    category: e.category,
    provider: e.provider,
    coverage: e.coverage,
    needsKey: e.needsKey,
    keyAlias: e.keyAlias,
    defaultOn: false,
    featured: false,
    path: 'defs/${e.id}.json',
    attribution: e.attribution,
    license: e.license,
    docs: e.docs,
    sha256: null,
  );

  /// An entry for a definition that came without one (one source file, or the form): its words from the definition.
  static CatalogueEntry _entryOf(Connector c) => _ownEntry(CatalogueEntry(
    id: c.id,
    title: c.title,
    description: c.description,
    category: 'other',
    provider: c.provider,
    coverage: '',
    needsKey: c.needsKey,
    keyAlias: c.keyAlias,
    defaultOn: false,
    path: '',
    attribution: c.attribution,
    license: '',
    docs: null,
    sha256: null,
  ));

  /// Ids a new source of your own may not take: every source there is but the ones of [except].
  Set<String> _takenIds({Iterable<String> except = const []}) => {
    for (final c in sources) c.id,
    for (final c in _builtIn) c.id,
    ...liveReplaces.keys,
  }..removeAll(except);

  /// Links an earlier version added under "Add sources from a link" become part of "Your own": every source the kept copy holds is
  /// moved (its switch and its key stay, the ids are the same), and the link is dropped. A link not downloaded yet stays until a
  /// refresh brings its copy. A source the main list also has is the main list's. True when something moved.
  Future<bool> _moveLinkedLists() async {
    final store = _store;
    if (store == null) return false;
    final links = [for (final u in settings.extraCatalogues) if (u != catalogueUrl) u];
    if (links.isEmpty) return false;
    final own = _own;
    final entries = [...?own?.catalogue.entries];
    final defs = {...?own?.definitions};
    final main = _catalogues.where((c) => c.url == catalogueUrl).firstOrNull;
    final taken = <String>{
      for (final e in entries) e.id,
      for (final e in main?.catalogue.entries ?? const <CatalogueEntry>[]) e.id,
      for (final c in _builtIn) c.id,
      ...liveReplaces.keys,
    };
    var moved = false;
    for (final url in links) {
      final kept = _catalogues.where((c) => c.url == url).firstOrNull;
      if (kept == null) continue;
      for (final e in kept.catalogue.entries) {
        final text = kept.definitions[e.id];
        if (text == null || !taken.add(e.id)) continue;
        entries.add(_ownEntry(e));
        defs[e.id] = text;
      }
      store.remove(url);
      settings.removeCatalogue(url);
      _catalogueErrors.remove(url);
      moved = true;
    }
    if (!moved) return false;
    await _saveOwn(entries, defs);
    return true;
  }

  /// Where Try it asks for: the first watched place, else where the phone is, else the middle of Idaho.
  Future<({double lat, double lon})> _tryPlace() async {
    try {
      final w = await watchedPlaces();
      if (w.isNotEmpty) return (lat: w.first.lat!, lon: w.first.lon!);
    } catch (_) {}
    return _probePlace();
  }

  /// Try it: fetches the address of [d] once, for the first watched place, with the key typed (or, editing, the one kept), and
  /// gives the values found. Nothing is kept.
  Future<OwnTry> tryOwnSource(OwnDraft d) async {
    final host = ownHost(d.keptAddress);
    if (await policy.probe.current() == ConnectionKind.none) return OwnTry.failed(host, OwnTryFailure.offline);
    final at = await _tryPlace();
    var key = d.key.trim();
    if (key.isEmpty && d.needsKey && d.id != null) {
      try {
        key = await secrets.read(secretName(d.id!)) ?? '';
      } catch (_) {}
    }
    final url = Uri.tryParse(fillAddress(d.keptAddress, lat: at.lat, lon: at.lon, key: key));
    if (url == null || !isAllowedAddress(url)) return OwnTry.failed(host, OwnTryFailure.notAllowed);
    final t = await tryOwnAddress(url, fetch: _ownFetch, timeout: ownTimeout, place: at);
    logInfo(ownTryLogLine(ownAddressForLog(d.keptAddress, lat: at.lat, lon: at.lon, key: key), at.lat, at.lon, t));
    return t;
  }

  /// Saves the source [d] makes with the values [picks] (a new one, or the one being edited, [OwnDraft.id]): its definition is
  /// checked by the core as every published definition is, the key goes to secure storage only, and the source is switched on.
  /// Gives the reason in words when it cannot be saved, else null.
  Future<String?> saveOwnSource(OwnDraft d, List<OwnPick> picks, {({String lat, String lon})? point}) async {
    if (_store == null) return 'Weather and alerts is still starting. Try again in a moment.';
    if (picks.isEmpty) return 'Tick at least one value to show.';
    final id = d.id ?? ownIdFor(d.name, _takenIds());
    final text = buildOwnDefinition(id: id, draft: d, picks: picks, point: point);
    try {
      await _checkDefinition(text);
    } on CatalogueException catch (e) {
      return "Cache can't use this source: ${e.message}";
    }
    final key = d.key.trim();
    try {
      if (d.needsKey && key.isNotEmpty) await secrets.write(secretName(id), key);
      if (!d.needsKey) await secrets.delete(secretName(id));
    } catch (_) {
      return "The key couldn't be saved on this device.";
    }
    final c = Connector.parse(text);
    final own = _own;
    final entries = [for (final e in own?.catalogue.entries ?? const <CatalogueEntry>[]) if (e.id != id) e, _entryOf(c)];
    final defs = {...?own?.definitions, id: text};
    await _saveOwn(entries, defs);
    settings.setLiveSourcesOn({id}, true);
    await _readKeys();
    await _applyAll();
    return null;
  }

  /// Removes a source of your own: it is switched off and taken off this device, with its key when no other source uses it.
  Future<void> removeOwnSource(String id) async {
    final own = _own;
    if (own == null || !own.catalogue.entries.any((e) => e.id == id)) return;
    final alias = sourceById(id)?.keyAlias;
    settings.setLiveSourcesOn(_same(id), false);
    await _saveOwn([for (final e in own.catalogue.entries) if (e.id != id) e], own.definitions);
    if (alias != null && sourcesUsingKey(alias).isEmpty) {
      try {
        await secrets.delete(secretName(alias));
      } catch (_) {}
      _keys.remove(alias);
    }
    await _applyAll();
  }

  /// Reads a source file ([text], or the file at [link]): one source definition, or a list of sources in the published list format
  /// (its definitions are downloaded from the address it gives). Every source is checked by the core, as the published ones are;
  /// one that fails, or that is here already, is left out with the reason. Nothing is kept: [addImported] keeps it. Throws
  /// [CatalogueException] with the reason in words.
  Future<LoadedCatalogue> previewImport({String? text, String? link}) async {
    var body = text;
    final from = link?.trim() ?? 'file';
    if (body == null) {
      final u = Uri.tryParse(from);
      if (u == null || !isAllowedAddress(u)) throw const CatalogueException('Enter an address that starts with https://');
      if (await policy.probe.current() == ConnectionKind.none) throw const NetworkProblem('No connection. Connect to read the link.');
      body = utf8.decode(await _fetch(u), allowMalformed: true);
    }
    final Object? j;
    try {
      j = jsonDecode(body.replaceFirst('\u{feff}', ''));
    } on FormatException {
      throw const CatalogueException("This isn't a source file. Cache reads source files written in JSON.");
    }
    if (j is! Map<String, dynamic>) throw const CatalogueException("This isn't a source file.");
    final LoadedCatalogue read;
    if (j.containsKey('connectors')) {
      if (await policy.probe.current() == ConnectionKind.none) throw const NetworkProblem('No connection. Connect to read the sources in the list.');
      read = await _loader.loadText(body, from);
    } else if (j.containsKey('items') || j.containsKey('request')) {
      final c = Connector.parse(body);
      try {
        await _checkDefinition(body);
      } on CatalogueException catch (e) {
        throw CatalogueException("Cache can't use this source: ${e.message}");
      }
      final e = _entryOf(c);
      read = LoadedCatalogue(
        url: from,
        catalogue: Catalogue(id: ownListId, title: c.title, maintainer: c.provider, homepage: '', baseUrl: Uri.parse('https://localhost/own/'), updated: '', entries: [e]),
        definitions: {c.id: body},
        skipped: const {},
        at: _now(),
      );
    } else {
      throw const CatalogueException("This isn't a source file: it is neither a source nor a list of sources.");
    }
    final taken = _takenIds();
    final defs = <String, String>{};
    final skipped = {...read.skipped};
    for (final e in read.catalogue.entries) {
      final t = read.definitions[e.id];
      if (t == null) continue;
      if (!isValidSourceId(e.id)) {
        skipped[e.id] = 'Its id must be lower-case letters, digits, - and _, at most 64.';
      } else if (taken.contains(e.id)) {
        skipped[e.id] = 'You have this source already.';
      } else {
        defs[e.id] = t;
      }
    }
    if (defs.isEmpty) {
      throw CatalogueException(skipped.isEmpty ? 'There is no source in it that Cache can add.' : 'None of its sources can be added. ${skipped.values.first}');
    }
    return LoadedCatalogue(url: read.url, catalogue: read.catalogue, definitions: defs, skipped: skipped, at: read.fetchedAt);
  }

  /// Keeps the sources [previewImport] read, in "Your own". They stay off until switched on.
  Future<void> addImported(LoadedCatalogue p) async {
    if (_store == null) return;
    final own = _own;
    final entries = [...?own?.catalogue.entries];
    final defs = {...?own?.definitions};
    final have = {for (final e in entries) e.id};
    for (final e in p.catalogue.entries) {
      final t = p.definitions[e.id];
      if (t == null || !have.add(e.id)) continue;
      entries.add(_ownEntry(e));
      defs[e.id] = t;
    }
    await _saveOwn(entries, defs);
    await _readKeys();
    await _applyAll();
  }

  /// Sets the main source list's address (Settings > Storage > Advanced); null or empty puts the default back. The old copy is
  /// dropped and the new one fetched.
  Future<void> setCatalogueUrl(String? address) async {
    final old = catalogueUrl;
    settings.setCatalogueUrl(address);
    if (catalogueUrl == old) return;
    _store?.remove(old);
    _catalogues = await _store?.loadAllInBackground() ?? [];
    await _applyAll();
    await refreshCatalogues();
  }

  // ---------------------------------------------------------------- places

  /// The weather watch settings' own places (1.0.29: they left the Places notebook): "Where I am" and each downloaded region,
  /// each with its switch. Saved places are switched from the Places notebook. The screen that lists these drops in later.
  Future<List<({WatchPlace place, bool on})>> watchAreas() async => [
    for (final p in await placeChoices())
      if (p.kind != PlaceKind.saved) (place: p, on: settings.watchedPlaces.contains(p.id)),
  ];

  /// Everything that can be watched: where the phone is, each saved place by name, and the downloaded regions. The saved places are
  /// the core's; when it cannot answer, the ones it last gave.
  Future<List<SavedPlaceRecord>>? _readingPlaces;
  int _placeRead = 0;
  int _placeRevision = 0;

  Future<List<WatchPlace>> placeChoices() async {
    final saved = await (_readingPlaces ??= _readPlaces(_placeRead));
    return _choices(saved);
  }

  Future<List<SavedPlaceRecord>> _readPlaces(int revision) async {
    List<SavedPlaceRecord> saved;
    try {
      saved = await core.savedPlaces();
      final held = await heldPlaceKeys?.call() ?? const <String>[];
      if (revision != _placeRead || _disposed) return _savedKept ?? const [];
      _keepSaved(saved);
      // A newly saved place is watched (see AppSettings.noteSavedPlaces).
      settings.noteSavedPlaces(
        [for (final s in saved) 'place:${s.key}'],
        held: [for (final key in held) 'place:$key'],
      );
    } catch (_) {
      saved = _savedKept ?? const [];
    } finally {
      if (revision == _placeRead) _readingPlaces = null;
    }
    return saved;
  }

  /// [placeChoices] at once, without the core: the saved places it last gave (kept in a file). At start the core can be busy for
  /// seconds; the Weather screen and Home show "Where I am" and the kept places meanwhile.
  List<WatchPlace> placeChoicesNow() => _choices(_savedKept ?? const []);

  /// The saved places may have changed under the watches: a notebook came in (Notebooks sharing was switched on), so a place a linked
  /// device watches is here now. A watch whose place is not on this device stays in the setting, is not listed and is not fetched; the
  /// moment its place is here it is listed (the screens hear this) and its weather is fetched, with no tap and no restart.
  Future<void> savedPlacesChanged() async {
    if (_disposed) return;
    final before = _savedKept;
    _placeRead++;
    _readingPlaces = null;
    await placeChoices();
    if (identical(before, _savedKept)) return;
    final w = settings.watchedPlaces;
    final previous = {for (final s in before ?? const <SavedPlaceRecord>[]) s.key};
    final after = {for (final s in _savedKept ?? const <SavedPlaceRecord>[]) s.key};
    notifyListeners();
    onPlacesChanged?.call();
    if (after.difference(previous).any((k) => w.contains('place:$k'))) unawaited(updateNow());
  }

  /// [watchedPlaces] at once, without the core (see [placeChoicesNow]).
  List<WatchPlace> watchedPlacesNow() => _watched(placeChoicesNow());

  List<WatchPlace> _choices(List<SavedPlaceRecord> saved) {
    final p = position?.call();
    final out = <WatchPlace>[
      WatchPlace(
        id: kWatchHere,
        kind: PlaceKind.here,
        name: hereName,
        subtitle: p == null ? 'Follows this device · position not known yet' : 'Follows this device',
        lat: p?.lat,
        lon: p?.lon,
        key: p == null ? null : _hereKey(p.lat, p.lon),
      ),
    ];
    for (final s in saved) {
      out.add(WatchPlace(
        id: 'place:${s.key}',
        kind: PlaceKind.saved,
        name: s.name,
        subtitle: (s.label != null && s.label!.isNotEmpty) ? s.label! : '${s.lat.toStringAsFixed(2)}, ${s.lon.toStringAsFixed(2)}',
        lat: s.lat,
        lon: s.lon,
        key: s.key,
      ));
    }
    for (final r in regions?.call() ?? const <WatchRegion>[]) {
      out.add(WatchPlace(
        id: 'region:${r.name}',
        kind: PlaceKind.region,
        name: r.name,
        subtitle: 'Downloaded region',
        lat: r.lat,
        lon: r.lon,
        key: 'region-${_slug(r.name)}',
        area: r.area,
      ));
    }
    return out;
  }

  String? _hereSeen;

  /// The phone's position changed (the app calls this from the location service). The position is read when asked for, so
  /// without this Home and the place lists kept "Where I am" as "not known yet" after the first fix arrived, until something
  /// else changed. Listeners hear when "Where I am" gains, loses or moves its position (its key).
  void positionChanged() {
    final p = position?.call();
    final key = p == null ? null : _hereKey(p.lat, p.lon);
    if (key == _hereSeen) return;
    _hereSeen = key;
    unawaited(publishPlan());
    notifyListeners();
    if (key != null) {
      unawaited(_lookUpHereName());
      // Each move restarts the settle wait; in a moving car that never ends, so the wait is cut short once [hereMaxWait] has passed
      // since the first move that did not settle.
      final now = _now();
      final since = _hereMovingSince ??= now;
      final left = hereMaxWait - now.difference(since);
      final wait = left < hereSettle ? (left.isNegative ? Duration.zero : left) : hereSettle;
      _scheduleHereFetch(wait);
    }
  }

  /// When "Where I am" first moved without settling since the last fetch for it; null while it is still or after a fetch.
  DateTime? _hereMovingSince;

  /// The town "Where I am" is in, by its key, as [townOf] gave it (kept so it is not looked up at every build).
  final Map<String, String> _hereTowns = {};
  bool _townLooking = false;

  /// The name of "Where I am": the nearest town when it is known, else "Current location".
  String get hereName {
    final p = position?.call();
    final t = p == null ? null : _hereTowns[_hereKey(p.lat, p.lon)];
    return t ?? kCurrentLocation;
  }

  /// Looks up the town for the key "Where I am" is at, once per key and one lookup at a time (a moving car changes its key every
  /// kilometre; a lookup that finishes after it moved on is kept for its own key and the next one is started).
  Future<void> _lookUpHereName() async {
    final lookup = townOf;
    if (lookup == null || _townLooking || _disposed) return;
    final p = position?.call();
    if (p == null) return;
    final key = _hereKey(p.lat, p.lon);
    if (_hereTowns.containsKey(key)) return;
    _townLooking = true;
    String? town;
    try {
      town = await lookup(p.lat, p.lon);
    } catch (_) {}
    _townLooking = false;
    if (_disposed) return;
    if (town != null && town.isNotEmpty) {
      if (_hereTowns.length > 20) _hereTowns.clear();
      _hereTowns[key] = town;
      notifyListeners();
    }
    final now = position?.call();
    if (now != null && _hereTown(now) == null && _hereKey(now.lat, now.lon) != key) unawaited(_lookUpHereName());
  }

  String? _hereTown(Position p) => _hereTowns[_hereKey(p.lat, p.lon)];

  Timer? _hereTimer;
  DateTime? _hereFetchedAt;

  /// When the sources were last fetched for "Where I am" alone, after it moved ([positionChanged]). That fetch changes no
  /// update time, so the Weather screen reads this to know there is something new to show for the place.
  DateTime? get hereFetchedAt => _hereFetchedAt;

  /// "Where I am" moved to a place nothing was downloaded for, so Home said "no forecast yet" until the next scheduled update
  /// (build 48). Once the key has settled ([hereSettle], restarted by each move) its sources are fetched for that place alone, at
  /// most once per [hereGap]. Like every update it uses any connection (mobile data too) and none while offline; the core's own
  /// refresh intervals and quotas still apply, so a fresh copy is not downloaded again.
  void _scheduleHereFetch(Duration after) {
    _hereTimer?.cancel();
    if (_disposed || !_started) return;
    _hereTimer = _makeTimer(after, () async {
      final last = _hereFetchedAt;
      if (last != null && _now().difference(last) < hereGap) {
        _scheduleHereFetch(hereGap - _now().difference(last));
        return;
      }
      _hereMovingSince = null;
      await _fetchHere();
    });
  }

  Future<void> _fetchHere() async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherFetchHere);
    try {
      if (!_startupPolicyReady) await _starting;
      if (_disposed || _updating || _updateRunning) { _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.policyHeld); return; }
      final srcs = [for (final c in enabledSources) if (keyReady(c)) c];
      final here = [for (final p in await watchedPlaces()) if (p.kind == PlaceKind.here) p];
      unawaited(_lookUpHereName());
      if (srcs.isEmpty || here.isEmpty) { _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable); return; }
      if (await policy.probe.current() == ConnectionKind.none) { _weatherEnd(span, DiagnosticOutcome.held, DiagnosticReason.offline); return; }
      _hereFetchedAt = _now();
      await _syncFolder(diagnostics: () => recorder);
      await pushPolicy(diagnostics: () => recorder);
      await Future.wait([
        for (final c in srcs)
          () async {
            final fetch = _weatherSpan(recorder, DiagnosticSuboperation.weatherFetch);
            try {
              final result = await _fetchCore(c, {'source': c.id, 'place': placeRequest(here.first), 'now': isoWithOffset(_now())}, diagnostics: () => recorder);
              _weatherFetchResult(fetch, result);
              _noteHere(c, here.first);
              await _publishFetch(c, here.first, recorder);
              _coreOffline = false;
              await _noteOutcome(c, SourceFailure.none);
            } catch (e) {
              _weatherFailure(fetch, e);
              logInfo('Live update for where I am, ${c.id}: failed');
              if (e is CacheSearchException && e.code == 'offline') _coreOffline = true;
              await _noteOutcome(c, _failureOf(c, e));
            }
          }(),
      ]);
      _dataRevision++;
      notifyListeners();
      await checkAlerts(diagnostics: () => recorder);
      _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  /// "Where I am" is ticked and its position is not known yet: the place is waiting, not missing.
  bool get waitingForPosition => settings.watchedPlaces.contains(kWatchHere) && position?.call() == null;

  /// What Home says while it has no place to talk about.
  String get _noPlaceWords => waitingForPosition ? 'Waiting for your position' : 'Choose a place to watch in Settings';

  /// The key for "where the phone is": the position rounded to 0.01 degrees, which the core's live_data tool also looks for.
  static String _hereKey(double lat, double lon) => 'at:${lat.toStringAsFixed(2)},${lon.toStringAsFixed(2)}';

  static String _slug(String s) {
    final t = s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
    return t.isEmpty ? 'region' : t;
  }

  /// The place object the core takes for a download. A region carries its whole area, which alert sources that match by area
  /// (FEMA IPAWS) match against; a point source (NWS by point) still uses the middle.
  static Map<String, dynamic> placeRequest(WatchPlace p) => {
    'key': p.key,
    'name': p.kind == PlaceKind.here ? 'current location' : p.name,
    'lat': p.lat,
    'lon': p.lon,
    if (p.area != null) 'area': p.area,
  };

  /// Removes a saved place: the core forgets it and it is no longer watched. Only saved places can be removed.
  Future<void> removePlace(WatchPlace p) async {
    final key = p.key;
    if (p.kind != PlaceKind.saved || key == null) return;
    await (deleteSavedPlace ?? core.deleteSavedPlace)(key);
    if (deleteSavedPlace == null) {
      settings.forgetWatched([p.id]);
      await placeAlerts?.forget(p.id);
    }
    notifyListeners();
    onPlacesChanged?.call();
  }

  /// The watched places that can be fetched for now (a place without a position, like "Where I am" before the first fix, waits).
  Future<List<WatchPlace>> watchedPlaces() async => _watched(await placeChoices());

  List<WatchPlace> _watched(List<WatchPlace> all) {
    final w = settings.watchedPlaces;
    return [for (final p in all) if (w.contains(p.id) && p.located) p];
  }

  /// The saved places the core last gave, also kept in a file (read at start, before the core opens).
  List<SavedPlaceRecord>? _savedKept;

  static const String _savedFile = 'saved-places.json';

  static Map<String, dynamic> _savedJson(SavedPlaceRecord s) => {'key': s.key, 'name': s.name, 'lat': s.lat, 'lon': s.lon, 'label': ?s.label};

  void _readSaved() {
    try {
      final text = _store?.files.read(_savedFile);
      if (text == null) return;
      final j = jsonDecode(text);
      if (j is! List) return;
      _savedKept ??= [for (final e in j) if (e is Map) SavedPlaceRecord.fromJson(e.cast<String, dynamic>())];
    } catch (_) {}
  }

  void _keepSaved(List<SavedPlaceRecord> saved) {
    final text = jsonEncode([for (final s in saved) _savedJson(s)]);
    final before = _savedKept == null ? null : jsonEncode([for (final s in _savedKept!) _savedJson(s)]);
    if (text == before) return;
    _savedKept = saved;
    _placeRevision++;
    try {
      _store?.files.write(_savedFile, text);
    } catch (_) {}
  }

  /// The watched places by name, one per line ("Where I am", "Home", "Cabin", "+2 more"): a name can hold a comma, as
  /// coordinates do.
  Future<String> watchedSummary() async {
    final all = await placeChoices();
    final w = settings.watchedPlaces;
    final names = [for (final p in all) if (w.contains(p.id)) p.name];
    if (names.isEmpty) return 'None';
    if (names.length <= 3) return names.join('\n');
    return [...names.take(3), '+${names.length - 3} more'].join('\n');
  }

  // ---------------------------------------------------------------- Update now

  /// Fetches every source that is on, for every watched place, through the core: the same fetch the assistant uses, with the core's
  /// own refresh intervals and quotas, so a copy that is still fresh is not downloaded again. Updates use any connection, mobile data
  /// too. [force] is a person's refresh: every source is downloaded again even when its copy is younger than its refresh interval (a
  /// forecast is kept for 3 hours), still within the core's quotas.
  Future<UpdateReport> updateNow({bool force = false, bool waitForAlerts = true, DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherUpdate);
    // One fetch round at a time, including its initial setup.
    if (_updating || _updateRunning) { _weatherEnd(span, DiagnosticOutcome.held, DiagnosticReason.policyHeld); return const UpdateReport(nothingToDo: 'Already updating'); }
    _updateRunning = true;
    final (UpdateReport, Future<int>?) result;
    try {
      if (!_startupPolicyReady) await _starting;
      result = await _update(force, recorder, span);
      _weatherReport(span, result.$1);
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    } finally {
      _updateRunning = false;
    }
    if (waitForAlerts) {
      await result.$2;
      await _writingShown;
    }
    return result.$1;
  }

  /// An [updateNow] is under way, from before its first wait.
  bool _updateRunning = false;

  Future<(UpdateReport, Future<int>?)> _update(bool force, DiagnosticRecorder? recorder, DiagnosticSpan? span) async {
    final srcs = [for (final c in enabledSources) if (keyReady(c)) c];
    if (srcs.isEmpty) {
      _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable);
      return (const UpdateReport(nothingToDo: 'Switch on a source to update it.'), null);
    }
    final places = _prioritized(await watchedPlaces());
    if (places.isEmpty) {
      _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable);
      return (UpdateReport(nothingToDo: waitingForPosition ? 'Waiting for your position.' : 'No place is being watched. Choose one under Places.'), null);
    }
    _kind = await policy.probe.current();
    if (_kind == ConnectionKind.none) {
      notifyListeners();
      return (const UpdateReport(offline: true), null);
    }
    _lastOnlineAt = _now();
    _updating = true;
    _sourceErrors.clear();
    _placeSourceErrors.clear();
    final kinds = <String, SourceFailure>{};
    _coreOffline = false;
    notifyListeners();
    var fetched = 0, fresh = 0;
    final all = Stopwatch()..start();
    final List<(bool, String?)> outcomes;
    final Future<int> alerts;
    try {
      // Definitions and policy must be in place before the first request is admitted.
      await _syncFolder(diagnostics: () => recorder);
      await pushPolicy(diagnostics: () => recorder);
      final sources = {
        for (final c in srcs) c: _fetchPlaces(c, places, force, kinds, recorder),
      };
      alerts = _alertsAfter(sources, places, recorder);
      unawaited(alerts.then<void>((_) {}, onError: (Object error, StackTrace stack) {
        logError('Weather alert check', error: error, stack: stack);
      }));
      outcomes = (await Future.wait(sources.values)).expand((result) => result).toList();
    } finally {
      _updating = false;
    }
    // One note per source for the whole update: a place that failed counts, whatever order the places answered in.
    for (final c in srcs) {
      await _noteOutcome(c, kinds[c.id] ?? SourceFailure.none);
    }
    final failures = <String>[];
    for (final (got, failure) in outcomes) {
      if (failure != null) {
        failures.add(failure);
      } else {
        got ? fetched++ : fresh++;
      }
    }
    logInfo('Live update: ${outcomes.length} fetches in ${all.elapsedMilliseconds} ms ($fetched downloaded, $fresh still fresh, ${failures.length} failed)');
    _lastRunAt = _now();
    if (fetched + fresh > 0) _lastOkAt = _lastRunAt;
    _dataRevision++;
    // Every source that failed, not only the first.
    _lastFailure = failures.isEmpty ? null : (failures.length == 1 ? failures.single : '${failures.length} updates failed: ${failures.join('; ')}');
    _saveStatus();
    notifyListeners();
    return (UpdateReport(fetched: fetched, upToDate: fresh, failures: failures), alerts);
  }

  List<WatchPlace> _prioritized(List<WatchPlace> places) {
    final first = places.where((p) => p.id == preferredPlaceId).firstOrNull ?? _homeOf(places);
    return [?first, for (final p in places) if (p != first) p];
  }

  Future<List<(bool, String?)>> _fetchPlaces(Connector source, List<WatchPlace> places,
      bool force, Map<String, SourceFailure> kinds, DiagnosticRecorder? recorder) async {
    Future<(bool, String?)> fetch(WatchPlace place) =>
        _fetchOne(source, place, force, kinds, diagnostics: () => recorder);
    final selected = await fetch(places.first);
    return [selected, ...await Future.wait(places.skip(1).map(fetch))];
  }

  PlaceAlertRule _alertRule(WatchPlace place) => placeAlerts?.ruleFor(place.id) ?? PlaceAlertRule.same;

  Future<int> _alertsAfter(Map<Connector, Future<List<(bool, String?)>>> fetches,
      List<WatchPlace> places, DiagnosticRecorder? recorder) async {
    await placeAlerts?.load();
    await Future.wait([
      for (final e in fetches.entries)
        if (places.any((place) => watchesAlertsFrom(e.key, _alertRule(place)))) e.value,
    ]);
    if (_disposed) return 0;
    return checkAlerts(diagnostics: () => recorder);
  }

  /// A download through the core. A road source's download first asks its site's limiter (one budget per site, ten calls every 60
  /// seconds on a 511 site): when the budget is used it waits for room. A download the core answered from its stored copy gives the call back.
  Future<Map<String, dynamic>> _fetchCore(Connector c, Map<String, dynamic> request, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    DiagnosticSpan? span;
    try {
      final host = c.rateHost, limiter = roads?.limiter;
      if (host == null || limiter == null) {
        // The caller observes this result/error at its existing await boundary.
        return core.fetch(request);
      }
      span = _weatherSpan(recorder, DiagnosticSuboperation.weatherFetch);
      for (var i = 0; i < 6; i++) {
        final wait = limiter.tryAcquire(host);
        if (wait == null) break;
        logInfo('Road sources: ${c.id} waits ${wait.inSeconds + 1} s for room under the site\'s limit');
        final waiting = _weatherSpan(recorder, DiagnosticSuboperation.weatherRateWait);
        waiting?.event(DiagnosticPhase.waiting, measures: {DiagnosticMeasure.attempt: i + 1});
        await Future<void>.delayed(wait + const Duration(milliseconds: 50));
        _weatherEnd(waiting, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
      }
      final r = await core.fetch(request);
      if (r['fetched'] != true) limiter.release(host);
      _weatherFetchResult(span, r);
      return r;
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  /// One download of [c] for [p]; the kind of a failure goes into [kinds], its words into [sourceErrors].
  Future<(bool, String?)> _fetchOne(Connector c, WatchPlace p, bool force, Map<String, SourceFailure> kinds, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherFetch);
    final took = Stopwatch()..start();
    final placeSource = (c.id, p.id, p.key);
    try {
      final r = await _fetchCore(c, {'source': c.id, 'place': placeRequest(p), 'now': isoWithOffset(_now()), if (force) 'force': true}, diagnostics: () => recorder);
      final got = r['fetched'] == true;
      _weatherFetchResult(span, r);
      _noteHere(c, p);
      _placeSourceErrors.remove(placeSource);
      logInfo('Live update ${c.id}: ${took.elapsedMilliseconds} ms, ${got ? 'downloaded' : 'still fresh'}');
      await _publishFetch(c, p, recorder);
      return (got, null);
    } on CacheSearchException catch (e) {
      _weatherFailure(span, e);
      // A keyed source with no key is silent: nothing was downloaded and nothing is said about it.
      if (_failureOf(c, e) == SourceFailure.keyMissing && !keyReady(c)) return (false, null);
      logInfo('Live update ${c.id}: ${took.elapsedMilliseconds} ms, failed (${e.code})');
      logError('Live update failed (${e.code})', error: e.message, detail: c.id);
      final who = c.provider.isEmpty ? c.title : c.provider;
      _sourceErrors[c.id] = _placeSourceErrors[placeSource] = _fetchFailureWords(c, e);
      kinds.putIfAbsent(c.id, () => _failureOf(c, e));
      if (e.code == 'offline') _coreOffline = true;
      notifyListeners();
      return (false, '$who for ${p.name} failed: ${_fetchFailureWords(c, e)}');
    } catch (e) {
      _weatherFailure(span, e);
      logInfo('Live update ${c.id}: ${took.elapsedMilliseconds} ms, failed');
      logError('Live update failed', error: e, detail: c.id);
      _sourceErrors[c.id] = _placeSourceErrors[placeSource] = "Couldn't update.";
      kinds.putIfAbsent(c.id, () => _failureOf(c, e));
      notifyListeners();
      return (false, '${c.title} for ${p.name} failed');
    }
  }

  Future<void> _publishFetch(Connector source, WatchPlace place, DiagnosticRecorder? recorder) async {
    bool current() => !_disposed &&
        enabledSources.any((c) => c.id == source.id && c.defText == source.defText) &&
        watchedPlacesNow().any((p) => p.id == place.id && p.key == place.key);
    if (!current()) return;
    await _readAnswers(place, [source], current, diagnostics: () => recorder);
  }

  /// Sources being updated one by one ([updateSource]); a row of such a source says Updating.
  final Set<String> _updatingIds = {};
  Set<String> get updatingIds => Set.unmodifiable(_updatingIds);

  /// "Try again" on one source: downloads just [c], for the watched places, whatever its copy's age; the others are left alone. Its
  /// row says Updating while it runs and its state afterwards.
  Future<UpdateReport> updateSource(Connector c, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherUpdateSource);
    try {
      if (_updating || _updateRunning || _updatingIds.contains(c.id)) { _weatherEnd(span, DiagnosticOutcome.held, DiagnosticReason.policyHeld); return const UpdateReport(nothingToDo: 'Already updating'); }
      if (!isOn(c.id) || !keyReady(c)) { _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable); return const UpdateReport(nothingToDo: 'Switch on a source to update it.'); }
      final places = _prioritized(await watchedPlaces());
      if (places.isEmpty) {
        _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable);
        return UpdateReport(nothingToDo: waitingForPosition ? 'Waiting for your position.' : 'No place is being watched. Choose one under Places.');
      }
      _kind = await policy.probe.current();
      if (_kind == ConnectionKind.none) {
        notifyListeners();
        _weatherEnd(span, DiagnosticOutcome.held, DiagnosticReason.offline);
        return const UpdateReport(offline: true);
      }
      _updatingIds.add(c.id);
      _sourceErrors.remove(c.id);
      _placeSourceErrors.removeWhere((key, _) => key.$1 == c.id);
      _coreOffline = false;
      notifyListeners();
      final kinds = <String, SourceFailure>{};
      final List<(bool, String?)> outcomes;
      try {
        await _syncFolder(diagnostics: () => recorder);
        await pushPolicy(diagnostics: () => recorder);
        logInfo('Live update of ${c.id} alone for ${places.length} places');
        outcomes = await _fetchPlaces(c, places, true, kinds, recorder);
      } finally {
        _updatingIds.remove(c.id);
      }
      await _noteOutcome(c, kinds[c.id] ?? SourceFailure.none);
      var fetched = 0, fresh = 0;
      final failures = <String>[];
      for (final (got, failure) in outcomes) {
        if (failure != null) {
          failures.add(failure);
        } else {
          got ? fetched++ : fresh++;
        }
      }
      _lastRunAt = _now();
      if (fetched + fresh > 0) _lastOkAt = _lastRunAt;
      _dataRevision++;
      _saveStatus();
      notifyListeners();
      await checkAlerts(diagnostics: () => recorder);
      final report = UpdateReport(fetched: fetched, upToDate: fresh, failures: failures);
      _weatherReport(span, report);
      return report;
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  /// When the app starts or comes back to the screen: the scheduled background run may not have come (iOS decides when, and
  /// may not run it for hours), so an update that is due ([every] since the last run) runs now. What a background run wrote is
  /// read first, so its time shows and it is not repeated. The core's refresh intervals still apply (no forced download).
  Future<UpdateReport?> updateIfDue(Duration every, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherDueCheck);
    try {
      if (!_startupPolicyReady || _updating || _updateRunning || enabledSources.isEmpty) { _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unknown); return null; }
      // The server's own timer writes this file too (a browser); a phone has nothing to read again.
      if (catalogueFiles != null) await _store?.files.reload(_statusFile);
      _readStatus();
      notifyListeners();
      // Only a run that got something counts as recent: a run where every fetch failed must not hold the next one back.
      final last = _lastOkAt;
      if (last != null && _now().difference(last) < every) { _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.policyHeld); return null; }
      span?.event(DiagnosticPhase.admitted);
      _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
      return updateNow(diagnostics: () => recorder);
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  /// A failed download as the person reads it (after "… failed:" for an update, after "Not downloaded:" on the Weather screen): from
  /// the failure kind, never the HTTP status or the core's own words (those are in the log).
  String _fetchFailureWords(Connector c, CacheSearchException e) => _failureWords(_failureOf(c, e));

  static String _failureWords(SourceFailure k) => switch (k) {
    SourceFailure.limit => 'reached its limit for now',
    SourceFailure.keyMissing => "couldn't update",
    SourceFailure.keyRejected => 'no longer accepts the saved key',
    SourceFailure.unreadable => 'sent something Cache could not read',
    SourceFailure.providerError => 'the service had a problem',
    SourceFailure.unreachable => "couldn't be reached",
    SourceFailure.none => "couldn't update",
  };

  // ---------------------------------------------------------------- the status line

  /// The status line of Settings > Weather and alerts and of the Weather screen's whole-page states: the Weather screen's
  /// own line ([freshness], the age and the connection) and, beside it, why the last update failed. These two places show
  /// nothing else of the data, so here the line (and the whole-page states' dot) also says when the data is old: fresh for as
  /// long as a reading stands ([kReadingLasts], the one limit for what speaks for now), a warning after that. It used to warn
  /// once the data was older than the shortest refresh interval (15 minutes for alerts), which between two updates is most
  /// of the time.
  WeatherStatus status() {
    final fresh = freshness();
    final ok = _lastOkAt;
    // nothing on, never updated, or no connection (then that is the reason): the freshness line as it is
    if (enabledSources.isEmpty || ok == null || _kind == ConnectionKind.none) return fresh;
    final failed = _lastFailure != null && _lastRunAt != null && !_lastRunAt!.isBefore(ok);
    if (failed) return WeatherStatus(headline: '${fresh.headline} · ${_lastFailure!}', tone: StatusTone.warn);
    final old = _now().difference(ok) > kReadingLasts;
    return old ? WeatherStatus(headline: fresh.headline, tone: StatusTone.warn) : fresh;
  }

  /// The Weather screen's own freshness line: the age and, as its only reason, the connection. A source that failed is named by
  /// the screen's one plain line and explained in Settings, and age alone is not a warning: updates come about every half hour,
  /// and the screen shows old data in its own ways (no reading after [kReadingLasts], "Last checked").
  WeatherStatus freshness() {
    if (nothingWatched) return const WeatherStatus(headline: kWeatherHereOff, tone: StatusTone.warn);
    if (enabledSources.isEmpty) return const WeatherStatus(headline: 'Nothing switched on yet', tone: StatusTone.quiet);
    final now = _now();
    final reason = _kind == ConnectionKind.none ? 'No connection since ${dayWords(_lastOnlineAt ?? now, now)}' : null;
    final ok = _lastOkAt;
    if (ok == null) return WeatherStatus(headline: reason == null ? 'Not updated yet' : 'Not updated yet · $reason', tone: StatusTone.warn);
    final head = 'Updated ${agoWords(now.difference(ok))}';
    return reason == null ? WeatherStatus(headline: head, tone: StatusTone.ok) : WeatherStatus(headline: '$head · $reason', tone: StatusTone.warn);
  }

  /// The time the weather part goes by (tests set it): the Weather screen works out ages and "today" from it.
  DateTime get clockNow => _now();

  /// "3 on · Updated 12 min ago": the line under the Weather and alerts row of Settings.
  String settingsLine() {
    final on = enabledSources.length;
    final head = on == 0 ? 'Nothing on' : '$on on';
    final ok = _lastOkAt;
    if (on == 0 || ok == null) return head;
    final now = _now();
    final age = now.difference(ok);
    return '$head · Updated ${agoWords(age)}';
  }

  // ---------------------------------------------------------------- a source's details

  /// What the core holds for [c] across the watched places: the newest copy's age, and the last error, if any.
  Future<SourceInfo> infoFor(Connector c) async {
    String? age, at, err;
    int? bestSeconds;
    var expired = false;
    for (final p in await watchedPlaces()) {
      try {
        final g = await core.get({'source': c.id, 'place': placeRequest(p), 'now': isoWithOffset(_now())});
        final secs = (g['age_seconds'] as num?)?.toInt() ?? 0;
        if (bestSeconds == null || secs < bestSeconds) {
          bestSeconds = secs;
          age = g['age'] as String?;
          at = g['fetched_at'] as String?;
          expired = g['expired'] == true;
        }
        final le = g['last_error'];
        if (le is Map && err == null) err = '${le['message']}';
      } on CacheSearchException catch (e) {
        if (e.code != 'not_found' && e.code != 'not_configured' && err == null) err = e.message;
      } catch (_) {}
    }
    err ??= _sourceErrors[c.id];
    return SourceInfo(age: age, fetchedAt: at, lastError: err, expired: expired);
  }

  // ---------------------------------------------------------------- what the Weather screen and Home show

  /// What every switched-on source holds for [p], as stored (expired data is included and flagged). Read from the core, so it
  /// is exactly what the assistant would get.
  Future<List<SourceView>> viewFor(WatchPlace p, {DiagnosticRecorderGetter? diagnostics}) async => [for (final (v, _) in await _answersFor(p, diagnostics: diagnostics)) v];

  /// [viewFor], with each source's answer as the core gave it beside its view (null where the source holds nothing). Home's
  /// card keeps the answers, to be worked out again at a later moment ([homeCardAsOfNow]).
  int _dataRevision = 0;
  int _readGeneration = 0;
  List<Object?> _readInputs = const [];
  final _answerReads = <String, ({String key, Object token, Future<_WeatherAnswers> read})>{};

  int get readRevision {
    final inputs = <Object?>[
      _started, _dataRevision, _placeRevision, _kind, waitingForPosition, _lastOkAt, _lastRunAt,
      ...(settings.watchedPlaces.toList()..sort()),
      for (final c in enabledSources) (c.id, c.defText, keyReady(c)),
    ];
    if (!listEquals(inputs, _readInputs)) {
      _readInputs = inputs;
      _readGeneration++;
    }
    return _readGeneration;
  }

  Future<_WeatherAnswers> _answersFor(WatchPlace p, {DiagnosticRecorderGetter? diagnostics}) {
    final revision = readRevision;
    final key = jsonEncode([revision, placeRequest(p)]);
    final running = _answerReads[p.id];
    if (running != null && running.key == key) return running.read;
    final token = Object();
    bool current() => !_disposed && identical(_answerReads[p.id]?.token, token) && revision == readRevision;
    final read = _readAnswers(p, enabledSources, current, diagnostics: diagnostics).whenComplete(() {
      if (identical(_answerReads[p.id]?.token, token)) _answerReads.remove(p.id);
    });
    _answerReads[p.id] = (key: key, token: token, read: read);
    return read;
  }

  Future<_WeatherAnswers> _readAnswers(WatchPlace p, List<Connector> sources, bool Function() current, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    Future<(SourceView, Map<String, dynamic>?)> one(Connector c) async {
      final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherRead);
      final key = '${c.id} ${p.id}';
      final request = ++_shownRequest;
      final error = _placeSourceErrors[(c.id, p.id, p.key)];
      (SourceView, Map<String, dynamic>)? lastForecast() {
        final last = _shown[key];
        if (last == null || groupOf(c) != LiveGroup.forecast || (last['items'] as List?)?.isNotEmpty != true || !_keptFits(last, p)) return null;
        return (_viewOf(c, p, last, kept: true), last);
      }
      try {
        final g = await _getFor(c, p, diagnostics: () => recorder);
        // A forecast's answer with no items must not wipe the last good one kept for Home at start. For everything that is
        // happening (warnings, fires and the rest) no items is the answer: the core leaves out what has ended and gives an
        // empty list when nothing is active (the "none active" entry is the assistant's tool's, not this call's), so it
        // replaces what was kept; else a warning that ended came back at every start until the core answered.
        final last = lastForecast();
        final existing = _shown[key];
        final previous = DateTime.tryParse('${existing?['fetched_at']}');
        final fetched = DateTime.tryParse('${g['fetched_at']}');
        final empty = (g['items'] as List?)?.isNotEmpty != true;
        final older = previous != null && fetched != null && fetched.isBefore(previous);
        final superseded = (_shownPublished[key] ?? 0) > request &&
            (previous == null || fetched == null || !fetched.isAfter(previous));
        if (existing != null && _keptFits(existing, p) && (older || superseded || !current())) {
          _weatherEnd(span, DiagnosticOutcome.succeeded);
          return (_viewOf(c, p, existing, kept: true), existing);
        }
        if (current() && (last == null || !empty || groupOf(c) == LiveGroup.alerts)) {
          _shownPublished[key] = request;
          if (!mapEquals(existing, g)) {
            _shown[key] = g;
            unawaited(_saveShown());
            notifyListeners();
          }
        }
        final view = _viewOf(c, p, g);
        _weatherEnd(span, DiagnosticOutcome.succeeded);
        return (view, g);
      } on CacheSearchException catch (e) {
        _weatherFailure(span, e);
        // Nothing downloaded for a source that is on without its key: an update skips it, so "Update now to get it" could
        // never come true. It says why instead, in the words a failed update has for it.
        // Nothing downloaded because the last update failed for it: it says why, in that update's words, not that an update
        // will get it.
        return lastForecast() ?? (SourceView(source: c, place: p, missing: true, error: e.code == 'not_found' ? (keyReady(c) ? error : null) : (error ?? e.message)), null);
      } catch (e) {
        _weatherFailure(span, e);
        return lastForecast() ?? (SourceView(source: c, place: p, missing: true, error: error), null);
      }
    }

    // asked all at once (the core answers them one after another, without a round trip between)
    return Future.wait([for (final c in sources) one(c)]);
  }

  /// The farthest "Where I am" borrows another key's data from, when its own key has none (metres).
  static const double kHereBorrowM = 25000;

  /// Keys "Where I am" has had data for, by source: [_noteHere] adds one when a fetch or a read finds data under it.
  final Map<String, Set<String>> _hereData = {};
  static const String _hereDataFile = 'here-keys.json';

  void _noteHere(Connector c, WatchPlace p) {
    final key = p.key;
    if (p.kind != PlaceKind.here || key == null) return;
    final keys = _hereData.putIfAbsent(c.id, () => <String>{});
    if (!keys.add(key)) return;
    // only the nearest few are worth keeping
    if (keys.length > 200) keys.remove(keys.first);
    _saveHereData();
  }

  void _readHereData() {
    try {
      final text = _store?.files.read(_hereDataFile);
      if (text == null) return;
      final j = jsonDecode(text);
      if (j is! Map) return;
      for (final e in j.entries) {
        if (e.value is List) _hereData.putIfAbsent(e.key as String, () => {for (final k in e.value as List) '$k'});
      }
    } catch (_) {}
  }

  void _saveHereData() {
    try {
      _store?.files.write(_hereDataFile, jsonEncode({for (final e in _hereData.entries) e.key: e.value.toList()}));
    } catch (_) {}
  }

  /// The position in a "Where I am" key (`at:42.55,-113.79`), or null.
  static ({double lat, double lon})? _keyPosition(String key) {
    final m = RegExp(r'^at:(-?[\d.]+),(-?[\d.]+)$').firstMatch(key);
    final lat = double.tryParse(m?.group(1) ?? ''), lon = double.tryParse(m?.group(2) ?? '');
    return lat == null || lon == null ? null : (lat: lat, lon: lon);
  }

  static double _metresBetweenKeys(String a, String b) {
    final x = _keyPosition(a), y = _keyPosition(b);
    return x == null || y == null ? double.infinity : distanceM(x.lat, x.lon, y.lat, y.lon);
  }

  /// [c]'s stored data for [p]; for "Where I am", whose own key has none, the nearest key within [kHereBorrowM] that has some. A
  /// car moves a kilometre in a minute and its key never settles long enough to be fetched, but the weather is the same a few
  /// kilometres on. The answer's own age says how old it is. The answer carries `_at`, the key it is from.
  Future<Map<String, dynamic>> _getFor(Connector c, WatchPlace p, {DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherRead);
    try {
      Map<String, dynamic> ask(WatchPlace q) => {'source': c.id, 'place': placeRequest(q), 'now': isoWithOffset(_now())};
      final key = p.key;
      if (p.kind != PlaceKind.here || key == null) { _weatherEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown); return core.get(ask(p)); }
      try {
        final g = await core.get(ask(p));
        _noteHere(c, p);
        _weatherEnd(span, DiagnosticOutcome.succeeded);
        return {...g, '_at': key};
      } on CacheSearchException catch (e) {
        _weatherFailure(span, e);
        if (e.code != 'not_found') rethrow;
        final near = [
          for (final k in _hereData[c.id] ?? const <String>{})
            if (k != key && _metresBetweenKeys(k, key) <= kHereBorrowM) k,
        ]..sort((a, b) => _metresBetweenKeys(a, key).compareTo(_metresBetweenKeys(b, key)));
        for (final k in near) {
          final at = _keyPosition(k)!;
          final borrowed = _weatherSpan(recorder, DiagnosticSuboperation.weatherCacheBorrow);
          try {
            final g = await core.get(ask(WatchPlace(id: p.id, kind: p.kind, name: p.name, subtitle: p.subtitle, lat: at.lat, lon: at.lon, key: k)));
            if (borrowed != null && borrowed.isOpen) borrowed.end(DiagnosticOutcome.succeeded, flags: {DiagnosticFlag.cached: true});
            return {...g, '_at': k};
          } on CacheSearchException catch (e2) {
            _weatherFailure(borrowed, e2);
            if (e2.code == 'not_found') _hereData[c.id]?.remove(k);
          } catch (e2) {
            _weatherFailure(borrowed, e2);
            rethrow;
          }
        }
        rethrow;
      }
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  SourceView _viewOf(Connector c, WatchPlace p, Map<String, dynamic> g, {bool kept = false}) {
    final le = g['last_error'];
    final fetched = DateTime.tryParse('${g['fetched_at']}');
    // A kept answer's "expired" is as of when the core gave it: it is worked out again from the time the data runs to.
    final until = DateTime.tryParse('${g['valid_until']}');
    return SourceView(
      source: c,
      place: p,
      // A kept answer's items are as the core gave them then: an alert whose own "Expires" has passed since is left out (the
      // core would leave it out now; nothing else in a kept item says when it ends).
      // What was taken back is not something happening: a cancel message and the alert it references are left out of the
      // app's lists and pop-ups (see [withoutCancelled]).
      items: [
        for (final i in withoutCancelled([for (final j in (g['items'] as List? ?? const [])) if (j is Map) LiveItem.fromJson(j.cast<String, dynamic>())]))
          if (!(kept && _pastItsExpires(i))) i,
      ],
      // A kept answer's age is worked out again: it is older now than when the core said it.
      age: kept && fetched != null ? setupAge(_now().difference(fetched)) : g['age'] as String?,
      fetchedAt: g['fetched_at'] as String?,
      expired: g['expired'] == true || (kept && until != null && _now().isAfter(until)),
      error: le is Map ? _fetchFailureWords(c, CacheSearchException('${le['code'] ?? 'fetch_failed'}', '${le['message']}')) : _placeSourceErrors[(c.id, p.id, p.key)],
    );
  }

  /// Whether [i] says when it expires ("Expires", as alerts do) and that time has passed.
  bool _pastItsExpires(LiveItem i) {
    if (!RegExp(r'^\d{4}-\d\d-\d\d[ T]\d\d:\d\d').hasMatch(i.fields['Expires'] ?? '')) return false;
    final span = alertSpan(i);
    return span != null && _now().isAfter(span.to);
  }

  /// The last answer the core gave for each source and place, also kept in a file: the core answers one call at a time, and while
  /// it downloads (a weather update, map sizes, a library) the Weather screen waited minutes for what is already on the phone.
  final Map<String, Map<String, dynamic>> _shown = {};
  final Map<String, int> _shownPublished = {};
  int _shownRequest = 0;

  /// What [viewFor] last gave for [p], at once and without the core, with each copy's age as of now; null when nothing is kept.
  List<SourceView>? keptViewFor(WatchPlace p) {
    final out = [
      for (final c in enabledSources)
        if (_shown['${c.id} ${p.id}'] case final g? when _keptFits(g, p))
          _viewOf(c, p, g, kept: true)
        else if (_placeSourceErrors[(c.id, p.id, p.key)] case final error?)
          SourceView(source: c, place: p, missing: true, error: error),
    ];
    return out.isEmpty ? null : out;
  }

  /// A kept answer for "Where I am" is from the key it was read at: it stands for the place now only within [kHereBorrowM] of it.
  static bool _keptFits(Map<String, dynamic> g, WatchPlace p) {
    final at = g['_at'], key = p.key;
    if (p.kind != PlaceKind.here || at is! String || key == null) return true;
    return _metresBetweenKeys(at, key) <= kHereBorrowM;
  }

  static const String _shownFile = 'last-shown.json';

  Future<void> _readShown() async {
    try {
      final text = await _store?.files.readAsync(_shownFile);
      if (text == null) return;
      final j = text.length < 64 * 1024 ? jsonDecode(text) : await compute(jsonDecode, text);
      if (j is! Map) return;
      for (final e in j.entries) {
        if (e.value is Map) _shown.putIfAbsent(e.key as String, () => (e.value as Map).cast<String, dynamic>());
      }
    } catch (_) {}
  }

  Future<void>? _writingShown;
  bool _shownDirty = false;

  Future<void> _saveShown() {
    _shownDirty = true;
    return _writingShown ??= _writeShown().whenComplete(() async {
      _writingShown = null;
      if (_shownDirty) await _saveShown();
    });
  }

  Future<void> _writeShown() async {
    while (_shownDirty) {
      _shownDirty = false;
      final snapshot = Map<String, Map<String, dynamic>>.of(_shown);
      try {
        await _store?.files.writeAsync(_shownFile, await compute(jsonEncode, snapshot));
      } catch (_) {}
    }
  }

  /// Pops up what is new near the watched places (warnings and fires; see [pickNewAlerts]) as the person's "Pop up for" says, silent in
  /// quiet hours unless it is serious. Everything checked is remembered as told, shown or not, so choosing more pop-ups later does not
  /// bring back old alerts. Returns how many were shown.
  ///
  /// One check at a time: a check reads what was told, shows, then writes, so two at once (the update's and the one after
  /// "Where I am" moved) both saw the same alert as new and it sounded twice. A second check waits for the first, then sees what
  /// the first told.
  Future<int> checkAlerts({DiagnosticRecorderGetter? diagnostics}) {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _weatherSpan(recorder, DiagnosticSuboperation.weatherAlertsCheck);
    // Only a check that is still running is waited for. A future that is already complete is never chained on: its listeners
    // are told in the zone it was made in, which need not be the caller's (a widget test makes this object in its fake-time
    // zone and updates in real time, and an update waiting on such a future never came back).
    final before = _alertChecksOpen > 0 ? _alertChecks : null;
    final run = before == null ? _checkAlerts(recorder, span) : before.then((_) => _checkAlerts(recorder, span));
    _alertChecksOpen++;
    _alertChecks = run.then<void>((_) {}, onError: (_) {}).whenComplete(() => _alertChecksOpen--);
    return run;
  }

  /// The last alert check asked for, and how many have not finished.
  Future<void>? _alertChecks;
  int _alertChecksOpen = 0;

  Future<int> _checkAlerts(DiagnosticRecorder? recorder, DiagnosticSpan? span) async {
    try {
      final desktop = desktopAlerts;
      if (desktop != null) {
        // A local tab uses the same delivery and told list as the closed-tab timer.
        // Servers predating desktop notifications continue to use the browser.
        try {
          final shown = await desktop.check();
          if (shown != null) {
            _weatherEnd(span, DiagnosticOutcome.succeeded);
            return shown;
          }
        } on CacheSearchException catch (e) {
          if (!e.message.startsWith('Unknown call desktopAlerts.') &&
              !const {'unknown_op', 'unsupported', 'forbidden', 'unavailable'}.contains(e.code)) {
            rethrow;
          }
        }
      }
      final n = notifier, t = told;
      if (n == null || t == null) { _weatherEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable); return 0; }
      await placeAlerts?.load();
      final byPlace = <WatchPlace, List<SourceView>>{};
      for (final p in await watchedPlaces()) {
        final feeds = [for (final c in enabledSources) if (watchesAlertsFrom(c, _alertRule(p))) c];
        final replies = await _readAnswers(p, feeds, () => !_disposed, diagnostics: () => recorder);
        byPlace[p] = [for (final (view, _) in replies) view];
      }
      final before = await t.load();
      // The told list and the copy beside it are both there and neither can be read (rare, with the copy): nothing is known of
      // what was told. These are safety alerts, and missing a new warning is worse than repeating one: it is taken as nothing
      // told, so what is in force pops up once, the log says so, and the list is written again below.
      if (!before.known) logError('Alerts: the told list and its copy could not be read; what is in force is told again');
      final fresh = pickNewAlerts(byPlace, before.addresses, rules: placeAlerts?.ruleFor, toldAlerts: before.alerts);
      if (fresh.isEmpty) { _weatherEnd(span, DiagnosticOutcome.succeeded); return 0; }
      var shown = 0;
      for (final a in fresh) {
        final delivery = _weatherSpan(recorder, DiagnosticSuboperation.weatherAlertDelivery);
        try {
          final accepted = await n.show(a, deliveryOf(a, settings, _now()));
          if (accepted) shown++;
          _weatherEnd(delivery, accepted ? DiagnosticOutcome.succeeded : DiagnosticOutcome.completedUnknown,
              accepted ? DiagnosticReason.none : DiagnosticReason.unknown);
        } catch (e) {
          _weatherFailure(delivery, e);
          rethrow;
        }
      }
      await t.add([for (final a in fresh) ...a.allAddresses, for (final a in fresh) ...a.marks], alerts: [for (final a in fresh) ...a.told]);
      if (span != null && span.isOpen) {
        span.end(DiagnosticOutcome.succeeded,
            measures: {DiagnosticMeasure.count: fresh.length, DiagnosticMeasure.completed: shown});
      }
      return shown;
    } catch (e) {
      _weatherFailure(span, e);
      rethrow;
    }
  }

  /// How [a] is shown. A place's Custom rule overrides "Pop up for": what it picked pops up (silent in quiet hours unless it
  /// is serious). Otherwise "Pop up for" and quiet hours decide; a place set to Off picked nothing.
  static AlertDelivery deliveryOf(NewAlert a, AppSettings settings, DateTime now) {
    return decideAlertDelivery(settings.popUpFor, settings.quiet, serious: a.serious, custom: a.custom, now: now);
  }

  /// The place Home talks about: "Where I am" when it is watched and known, else the first watched place.
  Future<WatchPlace?> homePlace() async => homePlaceNow() ?? _homeOf(await watchedPlaces());

  /// [homePlace] at once, without the core (see [placeChoicesNow]).
  WatchPlace? homePlaceNow() => _homeOf(watchedPlacesNow());

  static WatchPlace? _homeOf(List<WatchPlace> w) {
    if (w.isEmpty) return null;
    return w.firstWhere((p) => p.kind == PlaceKind.here, orElse: () => w.first);
  }

  /// Weather is not set up for anywhere yet: no forecast switched on, or no watched place with a position. Home then offers
  /// "Turn on weather".
  Future<bool> needsTurnOn() async {
    // Before the weather part has started (it waits for the search core, which can take minutes on the first start after an
    // update) no source is listed yet: what is switched on is read from the settings instead.
    if (!_started) return settings.liveSourcesOn.isEmpty;
    if (!enabledSources.any((c) => groupOf(c) == LiveGroup.forecast)) return true;
    return await homePlace() == null;
  }

  /// The Weather and alerts card on Home, for the place Home talks about ([homePlace]): the forecast now (temperature, conditions,
  /// the day's high and low), and the warnings in force and fires near it. Other watched places are on the Weather screen; so are
  /// earthquakes, rivers and the rest. Several fire sources describe the same fires (incidents and their perimeters): a fire two
  /// of them name is listed once, and every source's fires are listed ([firesOnce]).
  Future<HomeWeather> homeCard() async {
    final early = _homeEarly();
    if (early != null) return early;
    final p = await homePlace();
    if (p == null) return HomeWeather(message: _noPlaceWords);
    final answers = await _answersFor(p);
    await _writingShown;
    return _homeFrom(p, [for (final (v, _) in answers) v], answer: HomeAnswer._(p, answers));
  }

  /// [h], a card [homeCard] gave at an earlier moment, as it is to be shown now. Home keeps its last card while the next one
  /// is awaited; after a night in memory that card is hours old, and what it said was the weather now is not. It is worked
  /// out again from the answers it was made from ([HomeWeather.answer]), as a copy the app kept is: each source's age,
  /// whether it has expired and which alerts have ended as of now, and the reading and the periods by the rule that says
  /// what stands for now ([readingOf]). A card of words alone is returned as it is.
  HomeWeather homeCardAsOfNow(HomeWeather h) {
    final a = h.answer;
    if (a == null) return h;
    final early = _homeEarly();
    if (early != null) return early;
    return _homeFrom(a.place, [
      for (final (v, g) in a._answers)
        if (isOn(v.source.id)) g == null ? v : _viewOf(v.source, a.place, g, kept: true),
    ], answer: a);
  }

  /// [homeCard] at once, without the core: what was last shown for the place Home talks about, with its age as of now; null while
  /// nothing is kept for it (Home then waits for [homeCard]). At start the core can be busy for seconds (build 46: 13-20 s
  /// before the card filled).
  HomeWeather? homeCardNow() {
    final early = _homeEarly();
    if (early != null) return early;
    final p = homePlaceNow();
    if (p == null) return null;
    final answers = [
      for (final c in enabledSources)
        if (_shown['${c.id} ${p.id}'] case final g? when _keptFits(g, p)) (_viewOf(c, p, g, kept: true), g),
    ];
    if (answers.isEmpty) return null;
    return _homeFrom(p, [for (final (v, _) in answers) v], answer: HomeAnswer._(p, answers));
  }

  /// What the card says before it is about a place: getting ready, off, or not set up.
  HomeWeather? _homeEarly() {
    // Not started yet: sources that are on are not listed until the catalogues are read at start. Saying "Not set up yet" then
    // read as weather switched off by the update (1.0.28 feedback); it is still getting ready.
    if (!_started) return HomeWeather(message: settings.liveSourcesOn.isEmpty ? 'Not set up yet' : firstForecastStatus);
    if (nothingWatched) return const HomeWeather(message: kWeatherHereOff, off: true, hereOff: true);
    final forecast = [for (final c in enabledSources) if (groupOf(c) == LiveGroup.forecast) c];
    final counted = [for (final c in enabledSources) if (c.category == 'alerts' || c.category == 'fire' || c.id == 'alerts') c];
    // Every source switched off after weather was on (its defaults were applied once): "Weather is off", not "Not set up yet".
    if (enabledSources.isEmpty && settings.liveDefaultsSeen.isNotEmpty) return const HomeWeather(message: 'Weather is off', off: true);
    if (forecast.isEmpty && counted.isEmpty) return const HomeWeather(message: 'Not set up yet');
    return null;
  }

  HomeWeather _homeFrom(WatchPlace p, List<SourceView> views, {HomeAnswer? answer}) {
    final forecast = [for (final c in enabledSources) if (groupOf(c) == LiveGroup.forecast) c];
    final counted = [for (final c in enabledSources) if (c.category == 'alerts' || c.category == 'fire' || c.id == 'alerts') c];
    String? temperature, conditions, high, low, age;
    DateTime? forecastFetchedAt;
    var forecastExpired = false;
    // Each forecast source gives its reading by the rule the Weather screen goes by ([readingOf]): a forecast's own /now item,
    // else (a weather station list, as NWS current conditions) the nearest station that reports a temperature. A source that
    // lists no temperature (a station with only wind and pressure) must not hide the one after it, so every source is scanned
    // and temperature and conditions each come from the best source that has them. Forecast /now items rank before station
    // lists.
    // A source can hold no reading: its "Now" has ended (three hours after it was taken, in the core's answer and in a copy
    // the app kept alike, so last night's temperature is never this morning's), or it is a forecast written in periods, whose
    // temperatures are forecasts (NWS by point: tonight's low is not the temperature now). It still gives the source's age.
    final now = _now();
    final nows = <(LiveItem?, SourceView)>[];
    final stations = <(LiveItem?, SourceView)>[];
    for (final v in views) {
      if (v.group != LiveGroup.forecast || v.items.isEmpty) continue;
      final reading = readingOf(v, now).reading;
      (v.items.any((i) => i.address.endsWith('/now')) ? nows : stations).add((reading, v));
    }
    final ranked = [...nows, ...stations];
    for (final (i, v) in ranked) {
      if (i == null) continue;
      if (temperature == null && i.fields['Temperature'] != null) {
        temperature = i.fields['Temperature'];
        age = v.age;
        forecastExpired = v.expired;
        forecastFetchedAt = DateTime.tryParse(v.fetchedAt ?? '');
      }
      if (conditions == null && i.fields['Conditions'] != null) {
        conditions = i.fields['Conditions'];
        forecastFetchedAt ??= DateTime.tryParse(v.fetchedAt ?? '');
      }
    }
    // A source's periods that have not passed, by the Weather screen's rule: in a copy the app kept, yesterday's day is still
    // listed, and its high and low are not today's. A list of stations has no periods.
    List<LiveItem> periodsOf(SourceView v) => periodsNotPassed(readingOf(v, now).periods, now, placeToday(now, v.fetchedAt));
    // No reading: "Now" has ended (a forecast's own lasts 3 hours, and the next download can be hours away) or was never
    // given, and no station reports. The forecast period that covers now stands in, under its own label and with its source's
    // age, as the Weather screen lists it. It is a forecast, not a reading, so no temperature stands in for the one that ended.
    // A period's conditions are read as the Weather screen reads them ([conditionsOf]): a forecast written in named periods
    // calls them "Summary" (NWS by point), and without that Home said "no forecast yet" with a week of forecast stored.
    String? period;
    var ranOut = false;
    if (temperature == null && conditions == null) {
      for (final v in views) {
        if (v.group != LiveGroup.forecast) continue;
        final found = _periodNow(v, periodsOf(v));
        ranOut = ranOut || found.ranOut;
        final i = found.period;
        if (i == null) continue;
        period = i.label;
        conditions = conditionsOf(i);
        // the high and low of that same period, never another day's under its label
        high = i.fields['Daytime high'] ?? i.fields['High'];
        low = i.fields['Low (early morning)'] ?? i.fields['Low'];
        age = v.age;
        forecastExpired = v.expired;
        forecastFetchedAt = DateTime.tryParse(v.fetchedAt ?? '');
        break;
      }
    }
    // the day's high and low from the first source that has them; the names before "Daytime high" and "Low (early morning)" too,
    // for a definition not updated yet
    for (final v in views) {
      if (period != null) break;
      if (v.group != LiveGroup.forecast) continue;
      for (final i in periodsOf(v)) {
        final h = i.fields['Daytime high'] ?? i.fields['High'];
        final l = i.fields['Low (early morning)'] ?? i.fields['Low'];
        if (h == null && l == null) continue;
        high = h;
        low = l;
        forecastFetchedAt ??= DateTime.tryParse(v.fetchedAt ?? '');
        break;
      }
      if (high != null || low != null) break;
    }
    age ??= [for (final (_, v) in ranked) v.age].firstOrNull;
    if (period == null) forecastExpired = temperature == null && ranked.isNotEmpty ? ranked.first.$2.expired : forecastExpired;
    // A forecast in named periods whose copy is older than one period, and nothing else to show: the stored forecast has run
    // out, as when every stored day has passed ("forecast expired, needs a connection").
    if (ranOut && temperature == null && conditions == null && high == null && low == null) forecastExpired = true;
    final warnings = <HomeAlert>[];
    HomeAlert line(LiveItem i, SourceView v) => HomeAlert(
      focus: AlertFocus(placeId: p.id, address: i.address),
      fire: v.source.category == 'fire',
      label: i.label,
      detail: [?i.distance, if (i.summary.isNotEmpty) i.summary, if (v.source.provider.isNotEmpty) v.source.provider].join(' · '),
    );
    // one line per alert: NWS and FEMA IPAWS often carry the same one (see sameAlert)
    final listed = <(LiveItem, String)>[];
    final fireViews = <SourceView>[];
    var anyAlerts = false, alertsExpired = false;
    String? checked;
    for (final v in views) {
      if (!counted.any((c) => c.id == v.source.id) || v.missing) continue;
      anyAlerts = true;
      alertsExpired = alertsExpired || v.expired;
      checked ??= v.age;
      if (v.source.category == 'fire') {
        fireViews.add(v);
        continue;
      }
      warnings.addAll([
        for (final i in v.active)
          if (!listed.any((l) => sameAlert(l.$1, p, true, i, p, true, sourceA: l.$2, sourceB: v.source.id))) line(i, v),
      ]);
      listed.addAll([for (final i in v.active) (i, v.source.id)]);
    }
    // every fire source's fires, a fire two of them name listed once, the sources in turn (see firesOnce)
    final fires = [for (final (i, v) in firesOnce(fireViews)) line(i, v)];
    return HomeWeather(
      place: p.name,
      temperature: temperature,
      conditions: conditions,
      period: period,
      high: high,
      low: low,
      age: age,
      expired: forecastExpired,
      // "no forecast yet" only when there is nothing to show: never beside a high and low
      forecastMissing: forecast.isNotEmpty && temperature == null && conditions == null && high == null && low == null,
      forecastFetchedAt: forecastFetchedAt,
      alerts: [...warnings, ...fires],
      alertsKnown: anyAlerts,
      alertsExpired: alertsExpired,
      checked: checked,
      answer: answer,
    );
  }

  /// The forecast period of [v] that covers now, for Home when there is no reading: of its [periods] (its items but the "Now"
  /// item; none for a list of stations, see [readingOf]) that give conditions ([conditionsOf]), the one that started last. A
  /// day ("2026-11-11") covers that date at the place and no other, so a day that has passed is never shown as today. A named
  /// period (one with a start time) covers from then on, and carries no end to check here: the core leaves out the periods
  /// that have ended, but a copy the app kept is as the core gave it then, so a named period is taken only from a copy no
  /// older than one period ([kNamedPeriodLasts]). `period` is null when no item is known to cover now; `ranOut` says that
  /// was because the copy is too old for its named periods.
  ({LiveItem? period, bool ranOut}) _periodNow(SourceView v, List<LiveItem> periods) {
    final now = _now();
    final fetched = DateTime.tryParse(v.fetchedAt?.trim() ?? '');
    final oldCopy = fetched != null && now.difference(fetched) > kNamedPeriodLasts;
    var withheld = false;
    // the place's clock: the offset the core writes this source's times in, else the device's
    final stamp = RegExp(r'([+-])(\d\d):(\d\d)$').firstMatch(v.fetchedAt?.trim() ?? '');
    final offset = stamp == null
        ? now.timeZoneOffset.inMinutes
        : (stamp.group(1) == '-' ? -1 : 1) * (int.parse(stamp.group(2)!) * 60 + int.parse(stamp.group(3)!));
    final there = now.toUtc().add(Duration(minutes: offset));
    LiveItem? pick;
    DateTime? best;
    for (final i in periods) {
      if (conditionsOf(i) == null) continue;
      final t = i.time?.trim();
      if (t == null) continue;
      final DateTime from;
      final day = RegExp(r'^(\d{4})-(\d\d)-(\d\d)$').firstMatch(t);
      if (day != null) {
        final y = int.parse(day.group(1)!), m = int.parse(day.group(2)!), d = int.parse(day.group(3)!);
        if (y != there.year || m != there.month || d != there.day) continue;
        from = DateTime.utc(y, m, d).subtract(Duration(minutes: offset));
      } else {
        final at = DateTime.tryParse(t);
        if (at == null || at.isAfter(now)) continue;
        if (oldCopy) {
          withheld = true;
          continue;
        }
        from = at.toUtc();
      }
      if (best == null || from.isAfter(best)) {
        pick = i;
        best = from;
      }
    }
    return (period: pick, ranOut: pick == null && withheld);
  }

  // ---------------------------------------------------------------- what is remembered between starts

  static const String _statusFile = 'status.json';

  void _readStatus() {
    try {
      final text = _store?.files.read(_statusFile);
      if (text == null) return;
      final j = jsonDecode(text) as Map<String, dynamic>;
      DateTime? t(Object? v) => v is int ? DateTime.fromMillisecondsSinceEpoch(v) : null;
      _lastOkAt = t(j['ok']);
      _lastRunAt = t(j['run']);
      _lastOnlineAt = t(j['online']);
      _lastFailure = j['failure'] as String?;
      final src = j['sources'];
      if (src is Map) {
        _health.clear();
        for (final e in src.entries) {
          final h = SourceHealth.fromJson(e.value);
          if (h != null) _health['${e.key}'] = h;
        }
      }
    } catch (_) {}
  }

  void _saveStatus() {
    try {
      _store?.files.write(_statusFile, jsonEncode({
        'ok': _lastOkAt?.millisecondsSinceEpoch,
        'run': _lastRunAt?.millisecondsSinceEpoch,
        'online': _lastOnlineAt?.millisecondsSinceEpoch,
        'failure': _lastFailure,
        'sources': {for (final e in _health.entries) e.key: e.value.toJson()},
      }));
    } catch (_) {}
  }

  bool _disposed = false;

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _firstForecastTimer?.cancel();
    _openWatch?.cancel();
    _hereTimer?.cancel();
    settings.removeListener(_onSettings);
    _sub?.cancel();
    super.dispose();
  }
}

DiagnosticSpan? _weatherSpan(DiagnosticRecorder? recorder, DiagnosticSuboperation suboperation) =>
    diagnosticBegin(() => recorder, DiagnosticOperation.sourceFetch, suboperation: suboperation);

void _weatherEnd(DiagnosticSpan? span, DiagnosticOutcome outcome,
    [DiagnosticReason reason = DiagnosticReason.none]) {
  if (span != null && span.isOpen) span.end(outcome, reason: reason);
}

void _weatherFailure(DiagnosticSpan? span, Object error) {
  final cancelled = error is CacheSearchException && diagnosticCoreFailureIsCancellation(error.code);
  _weatherEnd(span, cancelled ? DiagnosticOutcome.cancelled
      : error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed,
      error is CacheSearchException ? diagnosticCoreFailureReason(error.code)
          : error is TimeoutException ? DiagnosticReason.timeout : DiagnosticReason.exception);
}

void _weatherFetchResult(DiagnosticSpan? span, Map<String, dynamic> result) {
  if (span == null || !span.isOpen) return;
  final fetched = result['fetched'];
  span.end(fetched is bool ? DiagnosticOutcome.succeeded : DiagnosticOutcome.completedUnknown,
      reason: fetched is bool ? DiagnosticReason.none : DiagnosticReason.unknown,
      flags: {if (fetched is bool) DiagnosticFlag.cached: !fetched});
}

void _weatherReport(DiagnosticSpan? span, UpdateReport report) {
  if (span == null || !span.isOpen) return;
  span.end(report.offline ? DiagnosticOutcome.held : report.nothingToDo != null
      ? DiagnosticOutcome.skipped : report.failures.isNotEmpty ? DiagnosticOutcome.failed : DiagnosticOutcome.completedUnknown,
      reason: report.offline ? DiagnosticReason.offline : DiagnosticReason.unknown,
      measures: {DiagnosticMeasure.count: report.failures.length,
        DiagnosticMeasure.completed: report.fetched + report.upToDate,
        DiagnosticMeasure.total: report.fetched + report.upToDate + report.failures.length});
}

DiagnosticSpan? _weatherKeySpan(DiagnosticRecorder? recorder, DiagnosticSuboperation operation, {bool write = false}) =>
    diagnosticBegin(() => recorder, write ? DiagnosticOperation.settingsWrite : DiagnosticOperation.settingsRead, suboperation: operation);
