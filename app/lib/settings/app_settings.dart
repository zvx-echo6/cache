import 'dart:convert';
import 'dart:io';
import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException;

import 'package:flutter/foundation.dart';

import '../app_fs.dart';
import '../chat/litert_test_options.dart';
import '../internal_acceptance.dart';
import '../notebook/recovery_preferences.dart';
import '../weather/alert_preferences.dart';
import 'retention.dart';

export '../weather/alert_preferences.dart';

/// Where connectors are published: the catalogue the app starts with (configurable in Advanced).
const String kDefaultCatalogueUrl = 'https://data.cached.info/connectors/catalogue.json';

/// The id of "Where I am" among the watched places: the place follows the phone.
const String kWatchHere = 'here';

/// The format of preferences.json's `weatherWatch` (1.0.29).
const int kWeatherWatchFormat = 1;

/// The choices a person makes in Settings that the rest of the app reads: which alerts pop up, quiet hours, whether big downloads
/// may use mobile data, and the web search switch. Saved in preferences.json beside the app's other
/// settings and read back at start. (The key to a service is not here: keys live in secure storage.)
class AppSettings extends ChangeNotifier {
  AppSettings({this.settingsDirOverride, this.diagnostics, this.testOptions = internalAcceptanceEnabled});

  /// The internal-acceptance build's test-only options are on. Off (every other build), they are neither shown nor read.
  final bool testOptions;

  /// Test hook.
  final Directory? settingsDirOverride;
  final DiagnosticRecorderGetter? diagnostics;

  PopUpFor _popUpFor = PopUpFor.serious;
  bool _toldNoPopUps = false;
  QuietHours _quiet = const QuietHours();
  bool _mobileForDownloads = false;
  bool _indexingNormal = false;
  bool _webSearchOn = false;
  bool _carSeen = false;
  bool _carVoiceCardDone = false;
  DeletedItemRetention _deletedItemRetention = DeletedItemRetention.defaultValue;
  Set<String> _liveOn = {};
  Set<String> _watched = {kWatchHere};
  Set<String>? _seenPlaces;
  Set<String> _defaultsSeen = {};
  String? _catalogueUrl;
  List<String> _extraCatalogues = [];
  List<Map<String, dynamic>> _roadSources = [];
  AppFs? _fs;

  /// Which alerts near the person's places pop up.
  PopUpFor get popUpFor => _popUpFor;

  /// The one-time warning for "None" (Cache will not interrupt for evacuations) has been shown.
  bool get toldNoPopUps => _toldNoPopUps;

  /// When alerts that are not serious arrive silently. Serious ones still ring.
  QuietHours get quiet => _quiet;

  /// Weather, alerts and the other small updates always use any connection, mobile data too.
  bool get mobileForUpdates => true;

  /// Large downloads (maps, library, models, videos) may use mobile data. Off by default: they wait for Wi-Fi.
  bool get mobileForDownloads => _mobileForDownloads;

  /// Background indexing speed (Storage > Advanced): Gentle (false, the default) or Normal (true). The throttle eases either off
  /// for heat, a low battery and the person using Cache.
  bool get indexingNormal => _indexingNormal;

  /// The person's switch for searching the web. Only has an effect once a search service has a key.
  bool get webSearchOn => _webSearchOn;

  /// A CarPlay screen has connected to this phone (iPhone only). The one-time voice search card waits for this.
  bool get carSeen => _carSeen;

  /// The one-time voice search card from the car was answered (Allow or Not now): it never shows again.
  bool get carVoiceCardDone => _carVoiceCardDone;

  DeletedItemRetention get deletedItemRetention => _deletedItemRetention;
  bool _preferencesReadable = false;

  String? _liteRtBackend;
  FinalTry _liteRtFinalTry = FinalTry.flattened;

  /// The LiteRT backend chosen in the test options ('cpu' or 'gpu'); null: not chosen, or not a test build.
  String? get liteRtBackendChoice => testOptions ? _liteRtBackend : null;

  /// The LiteRT final try chosen in the test options; [FinalTry.flattened] outside test builds.
  FinalTry get liteRtFinalTry => testOptions ? _liteRtFinalTry : FinalTry.flattened;

  void setLiteRtBackend(String v) {
    if (!testOptions || v == _liteRtBackend || (v != 'cpu' && v != 'gpu')) return;
    _liteRtBackend = v;
    _save();
  }

  void setLiteRtFinalTry(FinalTry v) {
    if (!testOptions || v == _liteRtFinalTry) return;
    _liteRtFinalTry = v;
    _save();
  }

  /// Confirm the write before exposing a new deletion policy to callers.
  Future<void> setDeletedItemRetention(DeletedItemRetention value) async {
    if (value == _deletedItemRetention) return;
    final fs = _fs ?? (throw StateError('Preferences have not been opened'));
    final text = jsonEncode(_json(retention: value));
    if (kIsWeb) {
      await fs.writeStringAtomic(AppRoot.support, _name, text);
    } else {
      fs.writeStringAtomicSync(AppRoot.support, _name, text);
    }
    _deletedItemRetention = value;
    _preferencesReadable = true;
    notifyListeners();
  }

  /// The live data sources that are switched on (weather, alerts, fires...), by source id. Nothing is downloaded for a source that
  /// is not here. A source and the built-in one it replaces (see liveReplaces in weather/catalogue.dart) are on or off together.
  Set<String> get liveSourcesOn => Set.unmodifiable(_liveOn);

  /// The road sources the person added or that came from the Idaho 511 move (roads/road_state.dart): `{"k": "511", "id": host}` or
  /// `{"k": "wzdx", "id": feed id, "url": address without credentials}`. A source's switch is by the ids of its connectors, in
  /// [liveSourcesOn].
  List<Map<String, dynamic>> get roadSources => List.unmodifiable(_roadSources);

  /// The places weather, alerts and fires are kept for: [kWatchHere] ("Where I am"), `place:<key>` (a saved place) or `region:<name>`
  /// (a downloaded region). "Where I am" is watched until the person unchecks it.
  Set<String> get watchedPlaces => Set.unmodifiable(_watched);

  /// Weather watch settings (1.0.29): "Where I am" and the downloaded regions belong to Weather and alerts, not to the Places
  /// notebook, which holds only the person's own places. Kept in preferences.json as `weatherWatch` ({format, here, regions,
  /// places}); `watchedPlaces` is still written beside it, so an older build reads the same choices.
  bool get watchHere => _watched.contains(kWatchHere);

  /// The downloaded regions watched, by region name.
  Set<String> get watchedRegions => {for (final id in _watched) if (id.startsWith('region:')) id.substring(7)};

  /// The saved places watched, by place key.
  Set<String> get watchedSavedPlaces => {for (final id in _watched) if (id.startsWith('place:')) id.substring(6)};

  void setWatchHere(bool on) => setWatched(kWatchHere, on);

  void setRegionWatched(String regionName, bool on) => setWatched('region:$regionName', on);

  /// The address of the connector catalogue the person set in Advanced, or null for the default ([kDefaultCatalogueUrl]).
  String? get catalogueUrl => _catalogueUrl;

  /// Catalogues the person added from a link, in the order added.
  List<String> get extraCatalogues => List.unmodifiable(_extraCatalogues);

  static const String _name = 'preferences.json';

  Future<void> init() async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _settingsSpan(recorder, DiagnosticSuboperation.settingsInit);
    try {
      final fs = createAppFs(supportOverride: settingsDirOverride);
      await fs.mkdir(AppRoot.support, '');
      _fs = fs;
      await _read(diagnostics: () => recorder);
      notifyListeners();
      _settingsEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) {
      _settingsFailure(span, e);
      rethrow;
    }
  }

  /// Reads preferences.json again (a change from a linked device was applied to the file on the server) and tells listeners,
  /// without saving: the change came from the file.
  Future<void> reload() async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _settingsSpan(recorder, DiagnosticSuboperation.settingsReload);
    try {
      if (_fs == null) { span?.end(DiagnosticOutcome.skipped, reason: DiagnosticReason.unavailable); return; }
      await _read(diagnostics: () => recorder);
      notifyListeners();
      _settingsEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) {
      _settingsFailure(span, e);
      rethrow;
    }
  }

  /// Keys this build does not know (written by a newer or an older build), kept and written back as they were, so moving between
  /// versions never drops a setting.
  Map<String, dynamic> _other = {};

  static const Set<String> _known = {
    'popUpFor', 'alertPopups', 'toldNoPopUps', 'quiet', 'mobileForDownloads', 'indexingSpeed', 'webSearchOn', 'liveSourcesOn', 'watchedPlaces',
    'weatherWatch', 'seenSavedPlaces', 'liveDefaultsSeen', 'catalogueUrl', 'extraCatalogues', 'carSeen', 'carVoiceCardDone', 'roadSources',
    DeletedItemRetention.preferenceKey, 'liteRtBackend', 'liteRtFinalTry',
  };

  /// Each setting is read on its own: one that cannot be read keeps its default and the rest are still read (one bad value used
  /// to leave every setting after it at its default, and the next save wrote those defaults over the person's choices). A file
  /// that is not readable at all is kept beside it (preferences.json.unreadable) before anything is written over it.
  Future<void> _read({DiagnosticRecorderGetter? diagnostics}) async {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _settingsSpan(recorder, DiagnosticSuboperation.settingsRead);
    try {
      final fs = _fs!;
      final bytes = await readSettingsBytes(fs, _name);
      if (bytes == null) {
        _preferencesReadable = true;
        _deletedItemRetention = DeletedItemRetention.defaultValue;
        _settingsEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable);
        return;
      }
      Map<String, dynamic> j;
      final parsing = _settingsSpan(recorder, DiagnosticSuboperation.settingsParse);
      try {
        j = (jsonDecode(utf8.decode(bytes)) as Map).cast<String, dynamic>();
        _settingsEnd(parsing, DiagnosticOutcome.succeeded);
      } catch (e) {
        _preferencesReadable = false;
        _deletedItemRetention = DeletedItemRetention.defaultValue;
        _settingsFailure(parsing, e);
        _settingsFailure(span, e);
        final preservation = _settingsSpan(recorder, DiagnosticSuboperation.settingsUnreadablePreserve, write: true);
        try {
          await fs.copy(AppRoot.support, _name, '$_name.unreadable');
          _settingsEnd(preservation, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
        } catch (e) { _settingsFailure(preservation, e); }
        return;
      }
      _preferencesReadable = true;
      var parseFailures = 0;
      void each(void Function() read) {
        try {
          read();
        } catch (_) { parseFailures++; }
      }

      // Before the one choice there was a pop-up switch: off reads as None.
      each(() => _popUpFor = j['popUpFor'] != null ? PopUpFor.byName(j['popUpFor']) : (j['alertPopups'] == false ? PopUpFor.none : PopUpFor.serious));
      each(() => _toldNoPopUps = j['toldNoPopUps'] == true);
      each(() {
        final q = j['quiet'];
        if (q is Map) {
          _quiet = QuietHours(
            on: q['on'] != false,
            from: ((q['from'] as num?)?.toInt() ?? 22 * 60).clamp(0, 1439),
            to: ((q['to'] as num?)?.toInt() ?? 6 * 60).clamp(0, 1439),
          );
        }
      });
      each(() => _mobileForDownloads = j['mobileForDownloads'] == true);
      each(() => _indexingNormal = j['indexingSpeed'] == 'normal');
      each(() => _webSearchOn = j['webSearchOn'] == true);
      each(() => _liteRtBackend = j['liteRtBackend'] == 'cpu' || j['liteRtBackend'] == 'gpu' ? j['liteRtBackend'] as String : null);
      each(() => _liteRtFinalTry = FinalTry.byName(j['liteRtFinalTry']));
      each(() => _carSeen = j['carSeen'] == true);
      each(() => _carVoiceCardDone = j['carVoiceCardDone'] == true);
      _deletedItemRetention = DeletedItemRetention.read(j[DeletedItemRetention.preferenceKey]);
      each(() => _liveOn = _strings(j['liveSourcesOn']).toSet());
      each(() => _roadSources = [for (final m in (j['roadSources'] is List ? j['roadSources'] as List : const [])) if (m is Map) m.cast<String, dynamic>()]);
      each(() {
        final ww = j['weatherWatch'];
        if (ww is Map && ww['format'] == kWeatherWatchFormat) {
          _watched = {
            if (ww['here'] != false) kWatchHere,
            for (final r in _strings(ww['regions'])) 'region:$r',
            for (final k in _strings(ww['places'])) 'place:$k',
          };
        } else if (j['watchedPlaces'] is List) {
          // 1.0.28 and before: one list of ids, which the Places notebook showed. Read as it is (the choices are the person's).
          _watched = _strings(j['watchedPlaces']).toSet();
        }
      });
      each(() {
        if (j['seenSavedPlaces'] is List) _seenPlaces = _strings(j['seenSavedPlaces']).toSet();
      });
      each(() => _defaultsSeen = _strings(j['liveDefaultsSeen']).toSet());
      each(() {
        final u = j['catalogueUrl'];
        _catalogueUrl = u is String && u.trim().isNotEmpty ? u.trim() : null;
      });
      each(() => _extraCatalogues = _strings(j['extraCatalogues']));
      _other = {for (final e in j.entries) if (!_known.contains(e.key)) e.key: e.value};
      span?.end(parseFailures == 0 ? DiagnosticOutcome.succeeded : DiagnosticOutcome.completedUnknown,
          reason: parseFailures == 0 ? DiagnosticReason.none : DiagnosticReason.decode,
          measures: {if (parseFailures > 0) DiagnosticMeasure.count: parseFailures});
    } catch (e) {
      _settingsFailure(span, e);
      rethrow;
    }
  }

  static List<String> _strings(Object? v) => v is List ? [for (final e in v) if (e is String && e.isNotEmpty) e] : <String>[];

  Map<String, dynamic> _json({DeletedItemRetention? retention}) => {
        ..._other,
        'popUpFor': _popUpFor.name,
        if (_toldNoPopUps) 'toldNoPopUps': true,
        'quiet': {'on': _quiet.on, 'from': _quiet.from, 'to': _quiet.to},
        'mobileForDownloads': _mobileForDownloads,
        'indexingSpeed': _indexingNormal ? 'normal' : 'gentle',
        'webSearchOn': _webSearchOn,
        if (_liteRtBackend != null) 'liteRtBackend': _liteRtBackend,
        if (_liteRtFinalTry != FinalTry.flattened) 'liteRtFinalTry': _liteRtFinalTry.logName,
        if (_carSeen) 'carSeen': true,
        if (_carVoiceCardDone) 'carVoiceCardDone': true,
        DeletedItemRetention.preferenceKey: (retention ?? _deletedItemRetention).days,
        'liveSourcesOn': _liveOn.toList()..sort(),
        'watchedPlaces': _watched.toList()..sort(),
        'weatherWatch': {
          'format': kWeatherWatchFormat,
          'here': watchHere,
          'regions': watchedRegions.toList()..sort(),
          'places': watchedSavedPlaces.toList()..sort(),
        },
        if (_seenPlaces != null) 'seenSavedPlaces': _seenPlaces!.toList()..sort(),
        if (_defaultsSeen.isNotEmpty) 'liveDefaultsSeen': _defaultsSeen.toList()..sort(),
        'catalogueUrl': _catalogueUrl,
        'extraCatalogues': _extraCatalogues,
        if (_roadSources.isNotEmpty) 'roadSources': _roadSources,
      };

  void _save() {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _settingsSpan(recorder, DiagnosticSuboperation.settingsWrite, write: true);
    try {
      notifyListeners();
      try {
        final fs = _fs;
        if (fs == null) { _settingsEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable); return; }
        fs.writeStringAtomicSync(AppRoot.support, _name, jsonEncode(_json()));
        _preferencesReadable = true;
      } catch (e) { _settingsFailure(span, e); }
      _settingsEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } catch (e) {
      _settingsFailure(span, e);
      rethrow;
    }
  }

  void setPopUpFor(PopUpFor v) {
    if (v == _popUpFor) return;
    _popUpFor = v;
    _save();
  }

  void setToldNoPopUps() {
    if (_toldNoPopUps) return;
    _toldNoPopUps = true;
    _save();
  }

  void setQuiet(QuietHours q) {
    if (q.on == _quiet.on && q.from == _quiet.from && q.to == _quiet.to) return;
    _quiet = q;
    _save();
  }

  void setMobileForDownloads(bool v) {
    if (v == _mobileForDownloads) return;
    _mobileForDownloads = v;
    _save();
  }

  void setIndexingNormal(bool v) {
    if (v == _indexingNormal) return;
    _indexingNormal = v;
    _save();
  }

  void setWebSearchOn(bool v) {
    if (v == _webSearchOn) return;
    _webSearchOn = v;
    _save();
  }

  /// A CarPlay screen connected: remembered (see [carSeen]).
  void setCarSeen() {
    if (_carSeen) return;
    _carSeen = true;
    _save();
  }

  /// The voice search card was answered: it is not shown again.
  void setCarVoiceCardDone() {
    if (_carVoiceCardDone) return;
    _carVoiceCardDone = true;
    _save();
  }

  /// Switches live data sources on or off, by id (all of [ids] at once).
  void setLiveSourcesOn(Iterable<String> ids, bool on) {
    final next = {..._liveOn};
    on ? next.addAll(ids) : next.removeAll(ids);
    if (next.length == _liveOn.length && next.containsAll(_liveOn)) return;
    _liveOn = next;
    _save();
  }

  /// The sources whose default ("on by default") has been applied once: after that only the person switches them.
  Set<String> get liveDefaultsSeen => Set.unmodifiable(_defaultsSeen);

  /// Notes that the defaults of [ids] were applied.
  void noteLiveDefaults(Iterable<String> ids) {
    final next = {..._defaultsSeen, ...ids};
    if (next.length == _defaultsSeen.length) return;
    _defaultsSeen = next;
    _save();
  }

  /// The live sources switched on, exactly [ids] (a linked device's settings).
  void replaceLiveSourcesOn(Iterable<String> ids) {
    final next = ids.toSet();
    if (next.length == _liveOn.length && next.containsAll(_liveOn)) return;
    _liveOn = next;
    _save();
  }

  /// The watched places whose ids start with [prefix] (`region:`, `place:`), exactly [ids] (a linked device's settings); the
  /// others stay as they are.
  void replaceWatched(String prefix, Iterable<String> ids) {
    final next = {for (final id in _watched) if (!id.startsWith(prefix)) id, for (final id in ids) if (id.startsWith(prefix)) id};
    if (next.length == _watched.length && next.containsAll(_watched)) return;
    _watched = next;
    _save();
  }

  /// Replaces the road sources list (roads/road_state.dart keeps it).
  void setRoadSources(List<Map<String, dynamic>> next) {
    if (jsonEncode(next) == jsonEncode(_roadSources)) return;
    _roadSources = [for (final m in next) Map<String, dynamic>.of(m)];
    _save();
  }

  /// The source links added from a link, exactly [urls] (a linked device's settings).
  void replaceCatalogues(Iterable<String> urls) {
    final next = urls.toList();
    if (listEquals(next, _extraCatalogues)) return;
    _extraCatalogues = next;
    _save();
  }

  /// Watches or stops watching a place (see [watchedPlaces]).
  void setWatched(String placeId, bool on) {
    if (on == _watched.contains(placeId)) return;
    _watched = on ? {..._watched, placeId} : ({..._watched}..remove(placeId));
    _save();
  }

  /// Takes the saved places there are now (by watched-place id). One that was not there last time is new and is watched. The first
  /// time, the places there already are only remembered: places saved before this was kept stay as the person set them.
  void noteSavedPlaces(Iterable<String> ids, {Iterable<String> held = const []}) {
    final heldIds = held.toSet();
    final now = {...ids, ...heldIds};
    final seen = _seenPlaces;
    if (seen != null && seen.length == now.length && seen.containsAll(now)) return;
    if (seen != null) _watched = {..._watched, ...now.difference(seen).difference(heldIds)};
    _seenPlaces = now;
    _save();
  }

  /// Forgets a watched place that no longer exists (a deleted saved place).
  void forgetWatched(Iterable<String> ids) {
    final next = {..._watched}..removeAll(ids);
    if (next.length == _watched.length) return;
    _watched = next;
    _save();
  }

  bool? recoveryWatch(String key) => _preferencesReadable ? _watched.contains('place:$key') : null;

  /// The device replays this through the same state used by its other saves.
  /// A failed write propagates so the recovery effect stays in the queue.
  void applyRecoveryWatch(String key, {required bool watched}) {
    final fs = _fs ?? (throw StateError('Preferences have not been opened'));
    if (!_preferencesReadable) throw StateError('Preferences could not be read');
    final id = 'place:$key';
    _watched = watched ? {..._watched, id} : ({..._watched}..remove(id));
    _seenPlaces?.add(id);
    if (fs is RecoveryPreferenceWriter) {
      (fs as RecoveryPreferenceWriter).writeRecoveryEffect(_name, _json(),
        (json) => applyPlaceWatch(json, {'place_key': key, 'watched': watched}, true));
    } else {
      fs.writeStringAtomicSync(AppRoot.support, _name, jsonEncode(_json()));
    }
    _preferencesReadable = true;
    notifyListeners();
  }

  /// The catalogue address from Advanced; null or empty puts the default back.
  void setCatalogueUrl(String? url) {
    final v = url == null || url.trim().isEmpty ? null : url.trim();
    if (v == _catalogueUrl) return;
    _catalogueUrl = v;
    _save();
  }

  void addCatalogue(String url) {
    if (_extraCatalogues.contains(url)) return;
    _extraCatalogues = [..._extraCatalogues, url];
    _save();
  }

  void removeCatalogue(String url) {
    if (!_extraCatalogues.contains(url)) return;
    _extraCatalogues = [..._extraCatalogues]..remove(url);
    _save();
  }

  /// What the alert notification code does with an alert arriving at [now]. [serious] is an evacuation, an extreme or a severe
  /// warning. None: nothing pops up; Serious only: only serious ones do. Inside quiet hours the rest arrive silently; serious ones
  /// still ring.
  AlertDelivery deliveryFor({required bool serious, DateTime? now}) {
    return decideAlertDelivery(_popUpFor, _quiet, serious: serious, now: now ?? DateTime.now());
  }
}

DiagnosticSpan? _settingsSpan(DiagnosticRecorder? recorder, DiagnosticSuboperation operation, {bool write = false}) =>
    diagnosticBegin(() => recorder, write ? DiagnosticOperation.settingsWrite : DiagnosticOperation.settingsRead, suboperation: operation);
void _settingsEnd(DiagnosticSpan? span, DiagnosticOutcome outcome, [DiagnosticReason reason = DiagnosticReason.none]) {
  if (span != null && span.isOpen) span.end(outcome, reason: reason);
}
void _settingsFailure(DiagnosticSpan? span, Object error) => _settingsEnd(span,
    error is CacheSearchException && diagnosticCoreFailureIsCancellation(error.code) ? DiagnosticOutcome.cancelled : DiagnosticOutcome.failed,
    error is CacheSearchException ? diagnosticCoreFailureReason(error.code)
        : error is FileSystemException ? DiagnosticReason.io : error is FormatException ? DiagnosticReason.decode : DiagnosticReason.exception);
