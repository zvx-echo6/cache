import 'dart:async';

import 'package:workmanager/workmanager.dart';
import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException;

import '../platform/app_log.dart';
import '../platform/battery.dart';
import '../platform/proc_diag.dart';

/// The background layer the app's jobs share: one WorkManager dispatcher (background_dispatcher.dart) that routes each task by
/// its name, the constraint presets, the one lock (background_lock.dart) and one log line per run. The tasks:
/// - weather: the live data update and the alert check (weather/background.dart). Its name is the one it always had, since it is
///   also the iPhone's BGTaskScheduler identifier (Info.plist) and existing phones have it scheduled under that name;
/// - watch-folder-detect: Android, a few times a day, counts new files in the watched folders (no reading, no adding);
/// - watch-folder-add: Android, once, while charging: adds the new PDFs through Add PDF in slices;
/// - sync: a round with the linked devices (background/sync_background.dart): on Android a periodic WorkManager job, on iPhone
///   a BGAppRefreshTask (`sync-refresh`) and, while charging, a BGProcessingTask (`sync-processing`), each as far as iOS lets it.
const String kWeatherTask = 'com.happylittle.cache.live-update';
const String kWatchDetectTask = 'com.happylittle.cache.watch-folder-detect';
const String kWatchAddTask = 'com.happylittle.cache.watch-folder-add';

const String kSyncTask = 'com.happylittle.cache.sync';
const String kSyncRefreshTask = 'com.happylittle.cache.sync-refresh';
const String kSyncProcessingTask = 'com.happylittle.cache.sync-processing';

/// The short names the log uses.
const Map<String, String> kBackgroundTaskNames = {
  kWeatherTask: 'weather',
  kWatchDetectTask: 'watch-folder-detect',
  kWatchAddTask: 'watch-folder-add',
  kSyncTask: 'sync',
  kSyncRefreshTask: 'sync-refresh',
  kSyncProcessingTask: 'sync-processing',
};

/// The constraints the jobs are scheduled with.
class BackgroundPresets {
  const BackgroundPresets._();

  /// Weather: a network connection (as it always was).
  static Constraints network() => Constraints(networkType: NetworkType.connected);

  /// A light look (listing folders): only not on a low battery.
  static Constraints light() => Constraints(networkType: NetworkType.notRequired, requiresBatteryNotLow: true);

  /// Sync with linked devices: any network (on mobile data with downloads not allowed the round runs metered: notes and files up to
  /// 10 MB, the rest waits for Wi-Fi), and not on a low battery. Charging is not needed: a round
  /// is short and bounded; a long fetch waits for the next one.
  static Constraints sync() => Constraints(networkType: NetworkType.connected, requiresBatteryNotLow: true);

  /// Sync's iPhone processing task: while charging, with a network.
  static Constraints syncCharging() => Constraints(networkType: NetworkType.connected, requiresCharging: true);

  /// Heavy work (adding PDFs): only while charging, and not on a low battery. Heat is checked by the job itself (the same rules
  /// as the app's index work), since WorkManager has no constraint for it.
  static Constraints charging() => Constraints(networkType: NetworkType.notRequired, requiresCharging: true, requiresBatteryNotLow: true);
}

/// Where the jobs are scheduled: WorkManager on a phone; tests record the calls.
abstract class BackgroundScheduler {
  /// Every [every] (WorkManager picks the moment), under [constraints]; scheduling again updates it.
  Future<void> periodic(String task, {required Duration every, required Constraints constraints});

  /// Once, under [constraints], after [delay]. [after]: added after a run of it already queued or running (a slice queues the
  /// next one); else a run already queued is kept.
  Future<void> once(String task, {required Constraints constraints, Duration delay = Duration.zero, bool after = false});

  Future<void> cancel(String task);
}

/// A scheduler that can also ask for an iPhone BGProcessingTask (kept apart so the other schedulers need not).
abstract class ProcessingScheduler {
  /// Once, under [constraints] (iOS picks the moment, usually overnight while charging).
  Future<void> processing(String task, {required Constraints constraints, Duration delay = Duration.zero});
}

/// Asks the app's scheduler for a processing task; a scheduler without them does nothing.
Future<void> scheduleProcessing(String task, {required Constraints constraints, Duration delay = Duration.zero}) async {
  final s = backgroundScheduler;
  if (s is ProcessingScheduler) await (s as ProcessingScheduler).processing(task, constraints: constraints, delay: delay);
}

/// [BackgroundScheduler] on WorkManager: each task under its own unique name.
class WorkmanagerScheduler implements BackgroundScheduler, ProcessingScheduler {
  const WorkmanagerScheduler();

  @override
  Future<void> periodic(String task, {required Duration every, required Constraints constraints}) => Workmanager().registerPeriodicTask(
    task,
    task,
    frequency: every,
    constraints: constraints,
    existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
  );

  @override
  Future<void> once(String task, {required Constraints constraints, Duration delay = Duration.zero, bool after = false}) => Workmanager().registerOneOffTask(
    task,
    task,
    constraints: constraints,
    initialDelay: delay,
    existingWorkPolicy: after ? ExistingWorkPolicy.append : ExistingWorkPolicy.keep,
  );

  @override
  Future<void> cancel(String task) => Workmanager().cancelByUniqueName(task);

  @override
  Future<void> processing(String task, {required Constraints constraints, Duration delay = Duration.zero}) => Workmanager().registerProcessingTask(
    task,
    task,
    initialDelay: delay,
    constraints: constraints,
  );
}

/// The app's scheduler (tests set their own).
BackgroundScheduler backgroundScheduler = const WorkmanagerScheduler();

/// One background job: does its work and says how it ended, in a few words ("2 new in 1 folder", "added 3, more to do",
/// "skipped: Cache is open").
typedef BackgroundJob = Future<String> Function(Map<String, dynamic>? input);

/// The job could not acquire its native owner within its admission window.
class BackgroundRetry implements Exception {
  const BackgroundRetry();
}

/// Runs a task the system started: routes it to its job by name and writes one log line for the run (the task, start, end, how
/// it ended, the battery, charging and heat at the start). An ordinary failure
/// is acknowledged. [BackgroundRetry] asks the scheduler for another attempt.
class BackgroundTasks {
  BackgroundTasks({required this.jobs, this.battery = readBattery, DateTime Function()? clock, this.diagnostics}) : _clock = clock ?? DateTime.now;

  final Map<String, BackgroundJob> jobs;
  final DiagnosticRecorderGetter? diagnostics;
  final BatteryReader battery;
  final DateTime Function() _clock;

  /// The log line of the last run (tests read it).
  String? lastLine;

  Future<bool> run(String task, Map<String, dynamic>? input) async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = diagnosticBegin(() => recorder, DiagnosticOperation.backgroundRun,
        suboperation: DiagnosticSuboperation.backgroundTaskRun);
    final start = _clock();
    unawaited(logProcessDiag('background run start: ${kBackgroundTaskNames[task] ?? task}'));
    final runClock = StepClock();
    BatteryReading? b;
    try {
      b = await battery();
    } catch (_) {
      span?.event(DiagnosticPhase.ignored, reason: DiagnosticReason.exception);
    }
    final job = jobs[task];
    String outcome;
    var retry = false;
    final invocation = diagnosticBegin(() => recorder, DiagnosticOperation.backgroundRun,
        suboperation: _backgroundSuboperation(task), parent: span?.context);
    if (job == null) {
      invocation?.end(DiagnosticOutcome.skipped, reason: DiagnosticReason.unsupported);
      span?.end(DiagnosticOutcome.skipped, reason: DiagnosticReason.unsupported);
      outcome = 'no such task';
    } else {
      try {
        outcome = await runWithDiagnosticContext(invocation, () => job(input));
        invocation?.end(DiagnosticOutcome.completedUnknown, reason: DiagnosticReason.unknown);
      } on BackgroundRetry {
        retry = true;
        outcome = 'retry: sync folder still in use';
        invocation?.end(DiagnosticOutcome.held, reason: DiagnosticReason.coreBusy);
        span?.end(DiagnosticOutcome.held, reason: DiagnosticReason.coreBusy);
      } catch (e, st) {
        final failureOutcome = e is CacheSearchException && diagnosticCoreFailureIsCancellation(e.code)
            ? DiagnosticOutcome.cancelled : DiagnosticOutcome.failed;
        final reason = e is CacheSearchException ? diagnosticCoreFailureReason(e.code) : DiagnosticReason.exception;
        invocation?.end(failureOutcome, reason: reason);
        span?.end(failureOutcome, reason: reason);
        logError('Background ${kBackgroundTaskNames[task] ?? task} failed', error: e, stack: st);
        outcome = 'failed: $e';
      }
    }
    final end = _clock();
    final line = 'Background run: task ${kBackgroundTaskNames[task] ?? task}, start ${start.toIso8601String()}, end ${end.toIso8601String()}, '
        'outcome $outcome, battery ${b == null ? 'unknown' : '${b.percent}%'}, charging ${b == null ? 'unknown' : (b.charging ? 'yes' : 'no')}, '
        'thermal ${b?.thermal.name ?? 'unknown'}, ${runClock.took()}';
    lastLine = line;
    logInfo(line);
    if (span != null && span.isOpen) span.end(DiagnosticOutcome.completedUnknown, reason: DiagnosticReason.unknown);
    return !retry;
  }
}

// Only the six source-defined machine task constants are classified. Unknown
// registered jobs still run; neither their task name nor String result is copied.
DiagnosticSuboperation _backgroundSuboperation(String task) => switch (task) {
  kWeatherTask => DiagnosticSuboperation.weatherBackgroundRun,
  kWatchDetectTask => DiagnosticSuboperation.watchDetect,
  kWatchAddTask => DiagnosticSuboperation.watchAdd,
  kSyncTask || kSyncProcessingTask => DiagnosticSuboperation.syncBackgroundRun,
  kSyncRefreshTask => DiagnosticSuboperation.syncBackgroundRefresh,
  _ => DiagnosticSuboperation.unknown,
};
