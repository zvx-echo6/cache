import 'dart:convert';
import 'dart:io';

import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';
import '../app_fs.dart';

import '../background/background_tasks.dart';

import '../maps/layers/starter_defs.dart' show readLiveSourceAssets;
import 'package:flutter/services.dart' show rootBundle;
import '../roads/road_sources.dart' show kRoadSourcesAsset;
import '../roads/road_state.dart';
import '../search/core_config.dart';
import '../settings/app_settings.dart';
import '../settings/data_policy.dart';
import '../video/token_store.dart';
import 'alert_notifier.dart';
import 'alert_watch.dart';
import 'live_core.dart';
import 'place_alerts.dart';
import 'places.dart';
import 'weather_state.dart';
import '../platform/app_log.dart';
import '../platform.dart' as plat;

/// The background task's name (the shared layer's weather task). On iPhone it is also the BGTaskScheduler identifier, so it is
/// listed in Info.plist.
const String kBackgroundTask = kWeatherTask;

/// How often Android may run it (Android's minimum is 15 minutes; it picks the moment). iOS decides on its own.
const Duration kBackgroundEvery = Duration(minutes: 30);

/// The plugin's set-up (started in main); scheduling waits for it, since the system refuses a task from a plugin that has
/// not stored the background entry point yet.
Future<void>? backgroundReady;

/// Where the phone was and which regions are downloaded, as the app last knew them, for "Where I am" and the regions in a
/// background run (which has no GPS of its own and no map state).
class LastPlace {
  const LastPlace({this.here, this.regions = const []});

  final Position? here;
  final List<WatchRegion> regions;

  static File fileIn(Directory support) => File('${support.path}/last_place.json');

  Map<String, Object?> toJson() => {
    if (here != null) 'here': {'lat': here!.lat, 'lon': here!.lon},
    'regions': [for (final r in regions) {'name': r.name, 'lat': r.lat, 'lon': r.lon, if (r.boxes.isNotEmpty) 'boxes': r.boxes}],
  };

  static LastPlace fromJson(Object? j) {
    if (j is! Map) return const LastPlace();
    final h = j['here'];
    return LastPlace(
      here: h is Map && h['lat'] is num && h['lon'] is num ? (lat: (h['lat'] as num).toDouble(), lon: (h['lon'] as num).toDouble()) : null,
      regions: [
        for (final r in (j['regions'] as List? ?? const []))
          if (r is Map && r['name'] is String && r['lat'] is num && r['lon'] is num)
            WatchRegion(
              name: r['name'] as String,
              lat: (r['lat'] as num).toDouble(),
              lon: (r['lon'] as num).toDouble(),
              boxes: [
                for (final b in (r['boxes'] as List? ?? const []))
                  if (b is List && b.length == 4 && b.every((x) => x is num)) [for (final x in b) (x as num).toDouble()],
              ],
            ),
      ],
    );
  }

  static Future<LastPlace> read(File f) async {
    try {
      return fromJson(jsonDecode(await f.readAsString()));
    } catch (_) {
      return const LastPlace();
    }
  }

  Future<void> write(File f) async {
    try {
      await f.parent.create(recursive: true);
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(jsonEncode(toJson()), flush: true);
      await tmp.rename(f.path);
    } catch (_) {}
  }
}

/// The weather job of the shared background layer (background/background_dispatcher.dart routes the weather task here).
Future<String> weatherBackgroundJob(Map<String, dynamic>? input, {DiagnosticRecorderGetter? diagnostics}) async {
  final recorder = diagnosticRecorder(diagnostics);
  await runBackgroundUpdate(diagnostics: () => recorder);
  return 'done';
}

/// One background run: the same update as Update now, for the sources that are on and the watched places, then the alert check.
/// It opens its own search core with only the saved places and live data (no library, maps or routing), so it is light.
///
/// [onlyIfDue]: the update runs only when the last good one is older than [kBackgroundEvery] (the iPhone's sync round asks it
/// this way, since it comes at iOS's own times; Android's own weather task has its schedule and always updates).
Future<void> runBackgroundUpdate({bool onlyIfDue = false, DiagnosticRecorderGetter? diagnostics}) async {
  final recorder = diagnosticRecorder(diagnostics);
  final span = diagnosticBegin(() => recorder, DiagnosticOperation.backgroundRun,
      suboperation: DiagnosticSuboperation.weatherBackgroundRun);
  try {
    final support = Directory(await appSupportPath());
    final files = Directory(await appFilesPath());
    final settings = AppSettings();
    await settings.init();
    if (settings.liveSourcesOn.isEmpty) { span?.end(DiagnosticOutcome.skipped, reason: DiagnosticReason.unavailable); return; }
    final last = await LastPlace.read(LastPlace.fileIn(support));
    final extras = buildCoreExtras(filesDir: files, supportDir: support);
    final core = await SearchCore.open(const [], extra: {
      'user': extras['user'], 'live': extras['live'], 'notebook': extras['notebook'],
    }, diagnostics: () => recorder);
    try {
      await LocalAlertNotifier.instance.init();
      final weather = WeatherState(
        settings: settings,
        diagnostics: () => recorder,
        policy: DataPolicy(settings: settings),
        core: SearchLiveCore(() async => core),
        heldPlaceKeys: () async => ((await core.notebook('recovery_place_keys'))['keys'] as List).cast<String>(),
        secrets: const SecureTokenStore(),
        catalogueDir: () async => Directory('${support.path}/live-catalogues'),
        liveDir: () async => Directory('${files.path}/live-defs'),
        builtIns: readLiveSourceAssets,
        position: () => last.here,
        regions: () => last.regions,
        roads: RoadSources(settings: settings, loadShipped: () => rootBundle.loadString(kRoadSourcesAsset)),
        notifier: LocalAlertNotifier.instance,
        told: ToldStore(File('${support.path}/alerts_told.json')),
      )..placeAlerts = PlaceAlerts(() async => File('${support.path}/$kPlaceAlertsFile'));
      await weather.start(diagnostics: () => recorder);
      if (onlyIfDue) {
        await weather.updateIfDue(kBackgroundEvery, diagnostics: () => recorder);
      } else {
        await weather.updateNow(diagnostics: () => recorder);
      }
    } finally {
      await core.close();
    }
    if (span != null && span.isOpen) span.end(DiagnosticOutcome.completedUnknown, reason: DiagnosticReason.unknown);
  } catch (_) {
    if (span != null && span.isOpen) span.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
    rethrow;
  }
}

/// Schedules the background run when anything is switched on, and cancels it when nothing is. Safe to call often. [mobile]:
/// a test's stand-in for "on a phone".
Future<bool> scheduleBackgroundUpdates({required bool anythingOn, bool? mobile, DiagnosticRecorderGetter? diagnostics}) async {
  final recorder = diagnosticRecorder(diagnostics);
  final span = diagnosticBegin(() => recorder, DiagnosticOperation.backgroundRun,
      suboperation: DiagnosticSuboperation.weatherBackgroundSchedule);
  if (!(mobile ?? (plat.isAndroid || plat.isIOS))) { span?.end(DiagnosticOutcome.skipped, reason: DiagnosticReason.unsupported); return false; }
  try {
    await backgroundReady;
    if (!anythingOn) {
      await backgroundScheduler.cancel(kBackgroundTask);
      span?.end(DiagnosticOutcome.completedUnknown, reason: DiagnosticReason.unknown);
      return false;
    }
    await backgroundScheduler.periodic(kBackgroundTask, every: kBackgroundEvery, constraints: BackgroundPresets.network());
    span?.event(DiagnosticPhase.admitted);
    span?.end(DiagnosticOutcome.completedUnknown, reason: DiagnosticReason.unknown);
    return true;
  } catch (e) {
    span?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
    logError('Background updates could not be scheduled', error: e);
    return false;
  }
}
