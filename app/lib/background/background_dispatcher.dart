import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/widgets.dart';
import 'package:workmanager/workmanager.dart';
import 'package:cache_search/diagnostics.dart';

import '../app_fs.dart';
import '../library/add_pdf/watch_background.dart';
import '../platform/app_log.dart';
import 'fgs_add.dart';
import '../weather/background.dart';
import 'background_tasks.dart';
import 'sync_background.dart';

/// The jobs of the shared background layer, by task name.
Map<String, BackgroundJob> backgroundJobs({
  DiagnosticRecorderGetter? diagnostics,
  Future<String> Function(Duration, DiagnosticRecorderGetter) runSync = _runSync,
}) => {
  kWeatherTask: (input) => weatherBackgroundJob(input, diagnostics: diagnostics),
  kWatchDetectTask: (_) async {
    final recorder = diagnosticRecorder(diagnostics);
    return watchDetectJob(support: await appSupportPath(), diagnostics: () => recorder);
  },
  kWatchAddTask: (_) async {
    final recorder = diagnosticRecorder(diagnostics);
    return watchAddJob(support: await appSupportPath(), diagnostics: () => recorder);
  },
  kSyncTask: (_) async {
    final recorder = diagnosticRecorder(diagnostics);
    return runSync(kSyncBudgetAndroid, () => recorder);
  },
  kSyncRefreshTask: (_) async {
    final recorder = diagnosticRecorder(diagnostics);
    try {
      return await syncRefreshRun(diagnostics: () => recorder,
          sync: () => runSync(kSyncBudgetRefresh, () => recorder));
    } on BackgroundRetry {
      try {
        await backgroundScheduler.periodic(kSyncRefreshTask, every: kSyncEvery, constraints: BackgroundPresets.network());
      } catch (error) {
        logInfo('Background sync: could not submit the refresh retry (${error.runtimeType})');
      }
      rethrow;
    }
  },
  kSyncProcessingTask: (_) async {
    final recorder = diagnosticRecorder(diagnostics);
    var retry = false;
    try {
      return await runSync(kSyncBudgetProcessing, () => recorder);
    } on BackgroundRetry {
      retry = true;
      rethrow;
    } finally {
      // a processing task runs once: the next is asked for as this one ends
      final schedule = diagnosticBegin(() => recorder, DiagnosticOperation.backgroundRun,
          suboperation: DiagnosticSuboperation.syncBackgroundSchedule);
      try {
        await scheduleProcessing(kSyncProcessingTask, constraints: BackgroundPresets.syncCharging(),
            delay: retry ? const Duration(minutes: 1) : kSyncEvery);
        schedule?.end(DiagnosticOutcome.completedUnknown, reason: DiagnosticReason.unknown);
      } catch (error) {
        schedule?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
        // The scheduler-facing result must still report contention if the
        // submission failed while propagating BackgroundRetry.
        if (!retry) rethrow;
        logInfo('Background sync: could not submit the processing retry (${error.runtimeType})');
      }
    }
  },
};

Future<String> _runSync(Duration budget, DiagnosticRecorderGetter diagnostics) async =>
    syncBackgroundJob(support: await appSupportPath(), budget: budget, diagnostics: diagnostics);

/// The one entry point the system starts for every background run (WorkManager on Android, BGTaskScheduler on iPhone, which
/// runs the weather and the sync tasks). It opens the app's log, so each run's one line lands where the app's lines do.
@pragma('vm:entry-point')
void cacheBackgroundDispatcher({DiagnosticRecorderGetter? diagnostics}) {
  Workmanager().executeTask((task, input) async {
    WidgetsFlutterBinding.ensureInitialized();
    DartPluginRegistrant.ensureInitialized();
    // Default-null is not OS-isolate recording activation. Root owns that lifecycle.
    final recorder = diagnosticRecorder(diagnostics);
    final dispatch = diagnosticBegin(() => recorder, DiagnosticOperation.backgroundRun,
        suboperation: DiagnosticSuboperation.backgroundDispatch);
    try {
      await appLog.open(Directory('${await appSupportPath()}${Platform.pathSeparator}logs'));
    } catch (_) {}
    try {
      final acknowledged = await BackgroundTasks(jobs: backgroundJobs(diagnostics: () => recorder),
          diagnostics: () => recorder).run(task, input);
      dispatch?.end(DiagnosticOutcome.completedUnknown, reason: DiagnosticReason.unknown);
      return acknowledged;
    } catch (_) {
      dispatch?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
      rethrow;
    } finally {
      try {
        await appLog.close();
      } catch (_) {}
    }
  });
}

/// The foreground service's Dart entry point (FgsAddService.kt starts an engine on it). It runs the same background add as
/// WorkManager's `watch-folder-add` ([fgsAddJob] and [watchAddJob] share the Add PDF slice, the state over the real core and the
/// `run-pdf-add` lock), with the service's differences. The service talks to it on [kFgsRunChannel]: it sends `progress` (at most
/// once a second) and `finished`; it is told `stop` with a reason ("person" for Pause, "timeout" for Android's time limit).
@pragma('vm:entry-point')
Future<void> cacheFgsAddEntry() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  final control = FgsAddControl(onProgress: (p) => unawaited(_say('progress', p.toJson())));
  var resume = false, anyway = false;
  kFgsRunChannel.setMethodCallHandler((call) async {
    switch (call.method) {
      case 'stop':
        control.stop((call.arguments as Map?)?['why'] as String? ?? 'stopped');
    }
    return null;
  });
  String outcome;
  try {
    await appLog.open(Directory('${await appSupportPath()}${Platform.pathSeparator}logs'));
  } catch (_) {}
  // told before the add starts whether this start is Resume
  try {
    final ready = await kFgsRunChannel.invokeMethod<Map>('ready');
    resume = ready?['resume'] == true;
    anyway = ready?['anyway'] == true;
    // a stop that came before this side was listening
    if (ready?['stop'] is String) control.stop(ready!['stop'] as String);
  } catch (_) {}
  try {
    outcome = (await fgsAddJob(support: await appSupportPath(), control: control, resume: resume, anyway: anyway)).words;
  } catch (e, st) {
    logError('Background add (service) failed', error: e, stack: st);
    outcome = 'failed: $e';
  }
  logInfo('Background add (service): $outcome');
  await _say('finished', {'outcome': outcome, ..._finish(control.result, control.failedWords)});
  try {
    await appLog.close();
  } catch (_) {}
}

Future<void> _say(String method, Map<String, Object?> args) async {
  try {
    await kFgsRunChannel.invokeMethod<void>(method, args);
  } catch (_) {}
}

/// What the notification that ends the run says, from how it ended.
Map<String, Object?> _finish(FgsAddResult? r, (String, String, String)? failedWords) {
  if (r == null) return {'kind': 'none'};
  return {
    'kind': r.total == 0 ? 'none' : (r.failedIds.isNotEmpty ? 'failed' : (r.leftIds.isNotEmpty && r.why != 'done' && r.why != 'app' ? 'paused' : (r.leftIds.isNotEmpty ? 'none' : 'added'))),
    'why': r.why,
    'done': r.total - r.leftIds.length,
    'total': r.total,
    'added': r.added,
    'failed': r.failedIds.length,
    'battery': r.batteryPercent,
    'warm': r.warm,
    'library': r.library,
    if (failedWords != null) ...{'failedName': failedWords.$1, 'failedTitle': failedWords.$2, 'failedBody': failedWords.$3},
  };
}
