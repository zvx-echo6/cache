import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache_search/diagnostics.dart';
import 'package:cache_ocr/cache_ocr.dart' show deviceOcrEngine;

import '../../app_fs.dart';
import '../../background/background_lock.dart';
import '../../background/background_tasks.dart';
import '../../background/fgs_add.dart';
import '../../notebook/sync/folder.dart' show FolderFile;
import '../../pdf/pdfium_init.dart' show installNativePdfFonts;
import '../../platform/app_log.dart';
import '../../search/index_scheduler.dart' show IndexScheduler;
import '../../platform/battery.dart';
import '../../search/index_throttle.dart';
import '../../settings/app_settings.dart';
import '../../weather/background.dart' show backgroundReady;
import 'add_pdf_calls.dart';
import 'add_pdf_engines.dart';
import 'add_pdf_slice.dart';
import 'add_pdf_state.dart';
import 'watch_folders.dart';

// Watched folders in the background (Android only; iOS checks only when Cache opens):
// - watch-folder-detect, a few times a day: lists each watched folder and counts the files that are new or changed since its
//   last check (name, size and time). It reads no file, adds nothing and shows nothing; when it counts any, it queues one
//   watch-folder-add.
// - watch-folder-add, once, while charging and not on a low battery: the watched folders' check (content hashes, as when Cache
//   opens), then Add PDF's jobs in slices of about 8 minutes, each slice queueing the next while there is more. It holds the
//   one lock: it never runs while Cache is open, and stops when Cache comes to the front. Heat and the battery are checked
//   during it by the indexing rules.

/// How often Android counts new files in the watched folders with Cache closed.
const Duration kWatchDetectEvery = Duration(hours: 6);

/// How long a slice held by heat or the battery waits before the next try.
const Duration kWatchAddRetry = Duration(minutes: 30);

/// The folder under the app's support folder the background layer keeps its files in.
String backgroundDir(String support) => '$support${Platform.pathSeparator}background';

/// The detect task's record (`watch-detect.json`): per folder, how many new files it counted and when.
File watchDetectFile(String support) => File('${backgroundDir(support)}${Platform.pathSeparator}watch-detect.json');

/// What the add task needs from the app that it cannot work out itself (`add-context.json`, written by the app): the
/// `bookshelves` argument of the core's ingest job (the Bookshelves folder, this device's id, the libraries).
File watchAddContextFile(String support) => File('${backgroundDir(support)}${Platform.pathSeparator}add-context.json');

/// The files of [listed] that are PDFs and new or changed since [f]'s last check (by name, size and time; nothing is read).
int countNewFiles(WatchedFolder f, List<FolderFile> listed) {
  var n = 0;
  for (final x in listed) {
    if (!isWatchedPdf(x.path)) continue;
    final k = f.files[x.path];
    if (k == null || k.size != x.size || k.mtime != x.mtime) n++;
  }
  return n;
}

/// Schedules the detect task while folders are watched, and cancels it when none are. Android only.
Future<void> scheduleWatchDetect({required bool anyFolders, bool? android, DiagnosticRecorderGetter? diagnostics}) async {
  final recorder = diagnosticRecorder(diagnostics);
  DiagnosticRecorder? recording() => recorder;
  final span = diagnosticBegin(recording, DiagnosticOperation.job, suboperation: DiagnosticSuboperation.watchScheduleDetect);
  try {
  if (!(android ?? Platform.isAndroid)) {
    span?.end(DiagnosticOutcome.skipped, reason: DiagnosticReason.unsupported);
    return;
  }
  try {
    await backgroundReady;
    if (!anyFolders) {
      await backgroundScheduler.cancel(kWatchDetectTask);
      await backgroundScheduler.cancel(kWatchAddTask);
      return;
    }
    await backgroundScheduler.periodic(kWatchDetectTask, every: kWatchDetectEvery, constraints: BackgroundPresets.light());
  } catch (e) {
    span?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
    logError('Watch a folder: the background check could not be scheduled', error: e);
  }

  } catch (error) {
    span?.end(error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed,
        reason: error is TimeoutException ? DiagnosticReason.timeout : error is FileSystemException ? DiagnosticReason.io : DiagnosticReason.exception);
    rethrow;
  } finally {
    if (span?.isOpen ?? false) span?.end(DiagnosticOutcome.completedUnknown);
  }
}

/// Queues one add task (while charging, not on a low battery). [next]: a slice queues the one after it; [delay]: held by heat or
/// the battery, it tries again later. Android only.
Future<void> scheduleWatchAdd({bool next = false, Duration delay = Duration.zero, bool? android, DiagnosticRecorderGetter? diagnostics}) async {
  final recorder = diagnosticRecorder(diagnostics);
  DiagnosticRecorder? recording() => recorder;
  final span = diagnosticBegin(recording, DiagnosticOperation.job, suboperation: DiagnosticSuboperation.watchScheduleAdd);
  try {
  if (!(android ?? Platform.isAndroid)) {
    span?.end(DiagnosticOutcome.skipped, reason: DiagnosticReason.unsupported);
    return;
  }
  try {
    await backgroundReady;
    await backgroundScheduler.once(kWatchAddTask, constraints: BackgroundPresets.charging(), delay: delay, after: next);
  } catch (e) {
    span?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
    logError('Watch a folder: adding in the background could not be scheduled', error: e);
  }

  } catch (error) {
    span?.end(error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed,
        reason: error is TimeoutException ? DiagnosticReason.timeout : error is FileSystemException ? DiagnosticReason.io : DiagnosticReason.exception);
    rethrow;
  } finally {
    if (span?.isOpen ?? false) span?.end(DiagnosticOutcome.completedUnknown);
  }
}

/// How long Cache, going to the back, waits for its index work to stop before handing off anyway (a PDF step in flight cannot
/// be cut short; a job folder still in use is then a hold and a retry for the background run, never a failure).
const Duration kHandOffWait = Duration(seconds: 30);

/// Closes the app's index work for the hand-off and says when it has really stopped. The hand-off must close it itself: Android's
/// "left" (Recents, Home) reaches Dart before the lifecycle's "hidden" (the only other place that closes it), and the scheduler's
/// `closed` is the old, finished one until then, so the hand-off saw "index work stopped" in 3 ms while the run was still in its
/// step, released the lock, and the service started beside a run that went on and ended it ("added 0, more to do (app)") when the
/// run's step ended and the still-open scheduler asked for the lock back (Pixel round 3, 2026-11-14).
Future<void> closeIndexForHandOff(IndexScheduler indexing) {
  indexing.setOpen(false);
  return indexing.closed;
}

/// Cache going to the back hands Add PDF's work to the background: it waits for its index work to stop (at most [wait]), saves,
/// lets go of the lock and queues the background add when the watched folders have PDFs still to add. Each step is logged.
/// Returns what happened: "front" (back at the front meanwhile: nothing handed off), "nothing" (nothing to add), "queued", or
/// "queued after wait" (the work was still stopping after [wait]).
Future<String> backgroundHandOff({
  required Future<void> closed,
  required Future<void> Function() save,
  required bool Function() atFront,
  required void Function() release,
  required bool Function() hasWork,
  required Future<void> Function() queueAdd,
  Duration wait = kHandOffWait,
 DiagnosticRecorderGetter? diagnostics,
}) async {
  final recorder = diagnosticRecorder(diagnostics);
  DiagnosticRecorder? recording() => recorder;
  final span = diagnosticBegin(recording, DiagnosticOperation.job, suboperation: DiagnosticSuboperation.watchHandOff);
  try {
  logInfo('Background hand-off: waiting for index work to stop');
  final stopped = await closed.then((_) => true).timeout(wait, onTimeout: () => false);
  logInfo(stopped
      ? 'Background hand-off: index work stopped'
      : 'Background hand-off: index work still stopping after ${wait.inSeconds} s; handing off anyway');
  await save();
  if (atFront()) {
    logInfo('Background hand-off: Cache is at the front again; nothing handed off');
    return 'front';
  }
  release();
  if (!hasWork()) {
    logInfo('Background hand-off: lock released; nothing to add');
    return 'nothing';
  }
  await queueAdd();
  span?.event(DiagnosticPhase.queued, reason: stopped ? DiagnosticReason.none : DiagnosticReason.timeout);
  logInfo('Background hand-off: lock released; adding queued for the background while charging');
  return stopped ? 'queued' : 'queued after wait';

  } catch (error) {
    span?.end(error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed,
        reason: error is TimeoutException ? DiagnosticReason.timeout : error is FileSystemException ? DiagnosticReason.io : DiagnosticReason.exception);
    rethrow;
  } finally {
    if (span?.isOpen ?? false) span?.end(DiagnosticOutcome.completedUnknown);
  }
}

/// The detect job: counts what is new in each watched folder that can be reached, records it, and queues an add when there is
/// any. Not while Cache is open (Cache checks for itself then).
Future<String> watchDetectJob({required String support, BackgroundLock? lock, WatchFolderAccess access = const WatchFolderAccess(), Future<void> Function()? queueAdd, DateTime Function()? clock, DiagnosticRecorderGetter? diagnostics}) async {
  final recorder = diagnosticRecorder(diagnostics);
  DiagnosticRecorder? recording() => recorder;
  final span = diagnosticBegin(recording, DiagnosticOperation.backgroundRun, suboperation: DiagnosticSuboperation.watchDetect);
  try {
  final l = lock ?? BackgroundLock(Directory(backgroundDir(support)));
  if (l.appOpen) {
    span?.end(DiagnosticOutcome.skipped, reason: DiagnosticReason.lifecycle);
    return 'skipped: Cache is open';
  }
  final folders = await readWatchedFolders(support, diagnostics: recording);
  if (folders.isEmpty) return 'no folders';
  final record = <String, Object?>{};
  var total = 0, looked = 0;
  for (final f in folders) {
    if (f.unreachable) continue;
    try {
      if (!await access.reachable(f.root)) continue;
      final n = countNewFiles(f, await access.list(f.root));
      looked++;
      total += n;
      record[f.id] = {'new': n, 'at': (clock ?? DateTime.now)().toIso8601String()};
    } catch (e) {
      span?.event(DiagnosticPhase.decided, reason: DiagnosticReason.io);
      logError('Watch a folder: a folder could not be listed in the background', error: e);
    }
  }
  try {
    final out = watchDetectFile(support);
    await out.parent.create(recursive: true);
    await out.writeAsString(jsonEncode(record), flush: true);
  } catch (_) {
    span?.event(DiagnosticPhase.decided, reason: DiagnosticReason.io);
  }
  if (total > 0) await (queueAdd ?? scheduleWatchAdd)();
  span?.event(DiagnosticPhase.decided, measures: {DiagnosticMeasure.count: looked, DiagnosticMeasure.completed: total});
  return '$total new in $looked of ${folders.length} folders';

  } catch (error) {
    span?.end(error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed,
        reason: error is TimeoutException ? DiagnosticReason.timeout : error is FileSystemException ? DiagnosticReason.io : DiagnosticReason.exception);
    rethrow;
  } finally {
    if (span?.isOpen ?? false) span?.end(DiagnosticOutcome.completedUnknown);
  }
}

/// The watched folders as `watched.json` keeps them (read only).
Future<List<WatchedFolder>> readWatchedFolders(String support, {DiagnosticRecorderGetter? diagnostics}) async {
  final recorder = diagnosticRecorder(diagnostics);
  DiagnosticRecorder? recording() => recorder;
  final span = diagnosticBegin(recording, DiagnosticOperation.settingsRead, suboperation: DiagnosticSuboperation.watchReadFolders);
  try {
  try {
    final f = File('$support${Platform.pathSeparator}ingest${Platform.pathSeparator}watched.json');
    if (!f.existsSync()) {
      span?.end(DiagnosticOutcome.skipped, reason: DiagnosticReason.unavailable);
      return const [];
    }
    final j = jsonDecode(await f.readAsString()) as Map;
    final found = [for (final e in (j['folders'] as List? ?? const [])) WatchedFolder.fromJson((e as Map).cast<String, dynamic>())];
    span?.end(DiagnosticOutcome.succeeded, measures: {DiagnosticMeasure.count: found.length});
    return found;
  } catch (e) {
    span?.end(DiagnosticOutcome.failed, reason: e is FileSystemException ? DiagnosticReason.io : DiagnosticReason.decode);
    logError('Watch a folder: the list could not be read in the background', error: e);
    return const [];
  }

  } catch (error) {
    span?.end(error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed,
        reason: error is TimeoutException ? DiagnosticReason.timeout : error is FileSystemException ? DiagnosticReason.io : DiagnosticReason.exception);
    rethrow;
  } finally {
    if (span?.isOpen ?? false) span?.end(DiagnosticOutcome.completedUnknown);
  }
}

/// The add job: holds the lock, checks the watched folders (folders whose library does not exist yet are left to Cache, which
/// makes it), then runs one slice of Add PDF's jobs and queues the next slice while there is more. [state] and [watch]: tests
/// give their own; on a phone they are made here over the real core.
Future<String> watchAddJob({
  required String support,
  BackgroundLock? lock,
  BatteryReader battery = readBattery,
  AddPdfState? state,
  WatchFoldersState? watch,
  Duration budget = kAddPdfSliceBudget,
  Future<void> Function({bool next, Duration delay})? queue,
  IndexThrottle? throttle,
 DiagnosticRecorderGetter? diagnostics,
}) async {
  final recorder = diagnosticRecorder(diagnostics);
  DiagnosticRecorder? recording() => recorder;
  final span = diagnosticBegin(recording, DiagnosticOperation.backgroundRun, suboperation: DiagnosticSuboperation.watchAdd);
  var terminal = DiagnosticOutcome.completedUnknown;
  var terminalReason = DiagnosticReason.unknown;
  Map<DiagnosticMeasure, num> terminalMeasures = const {};
  try {
  final l = lock ?? BackgroundLock(Directory(backgroundDir(support)));
  final again = queue ?? ({bool next = false, Duration delay = Duration.zero}) => scheduleWatchAdd(next: next, delay: delay);
  // the app's own indexing rules: its throttle (thermal headroom and status, battery, the person's speed) over cache_device's
  // readings, the same as adding a PDF in the app
  final th = throttle ?? IndexThrottle(read: battery, mobile: Platform.isAndroid || Platform.isIOS, speed: await _indexSpeed());
  final first = await addPdfHeldNow(th);
  if (first != null) {
    if (throttle == null) th.dispose();
    await again(delay: kWatchAddRetry);
    span?.end(DiagnosticOutcome.held, reason: DiagnosticReason.policyHeld);
    return 'held: $first';
  }
  if (!l.hold(kAddPdfWork)) {
    if (throttle == null) th.dispose();
    span?.end(DiagnosticOutcome.held, reason: DiagnosticReason.lifecycle);
    return l.appOpen ? 'skipped: Cache is open' : 'skipped: another run is adding';
  }
  final before = indexThrottleShared;
  indexThrottleShared = th;
  final refresh = Timer.periodic(BackgroundLock.refreshEvery, (_) => l.refresh(kAddPdfWork));
  final ingest = Directory('$support${Platform.pathSeparator}ingest');
  final s = state ?? await _backgroundAddPdfState(support, ingest);
  final w = watch ?? WatchFoldersState(addPdf: s, dir: () async => ingest);
  try {
    await w.load();
    for (final f in w.folders) {
      if (l.stopAsked(kAddPdfWork)) break;
      if (f.unreachable || f.libraryPath == null) continue;
      await w.check(f);
    }
    final r = await AddPdfSlice(
      s,
      budget: budget,
      stopAsked: () => l.stopAsked(kAddPdfWork),
      // only what the watched folders found: a PDF added by hand is added while Cache is open, as always
      only: (j) => j.watchId != null,
      throttle: th,
      lookEvery: kFgsLookEvery,
      held: () async => addPdfHeld(th),
    ).run();
    terminal = r.stopped > 0 ? DiagnosticOutcome.failed : r.more ? DiagnosticOutcome.held : DiagnosticOutcome.succeeded;
    terminalReason = r.stopped > 0 ? DiagnosticReason.unknown : !r.more ? DiagnosticReason.none
        : r.why == 'time' ? DiagnosticReason.budget : r.why == 'app' ? DiagnosticReason.lifecycle : DiagnosticReason.policyHeld;
    terminalMeasures = {DiagnosticMeasure.completed: r.added, DiagnosticMeasure.count: r.stopped};
    span?.event(DiagnosticPhase.decided, reason: r.more ? (r.why == 'time' ? DiagnosticReason.budget : r.why == 'app' ? DiagnosticReason.lifecycle : DiagnosticReason.policyHeld) : DiagnosticReason.none,
        measures: {DiagnosticMeasure.completed: r.added, DiagnosticMeasure.count: r.stopped});
    // more to do: the next slice, unless Cache took over (it carries on itself)
    if (r.more && r.why != 'app') await again(next: r.why == 'time', delay: r.why == 'time' ? Duration.zero : kWatchAddRetry);
    return r.words;
  } finally {
    indexThrottleShared = before;
    if (throttle == null) th.dispose();
    refresh.cancel();
    await s.save();
    await w.save();
    if (watch == null) w.dispose();
    if (state == null) s.dispose();
    l.release(kAddPdfWork);
  }

  } catch (error) {
    span?.end(error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed,
        reason: error is TimeoutException ? DiagnosticReason.timeout : error is FileSystemException ? DiagnosticReason.io : DiagnosticReason.exception);
    rethrow;
  } finally {
    if (span?.isOpen ?? false) span?.end(terminal, reason: terminalReason, measures: terminalMeasures);
  }
}

/// How long the foreground service's add may run: the slice's budget (it has no 8-minute slice; Android 15's own limit, 6 hours in
/// 24, ends it with `onTimeout`, handled by the service).
const Duration kFgsAddBudget = Duration(hours: 7);

/// How long the service waits for Cache to finish going to the back (it is started while Cache is still in front, and the app's
/// hand-off then lets go of the lock) before it gives up.
const Duration kFgsWaitForBack = Duration(seconds: 90);

/// How often the service's run looks for a Pause (or a stop): the Pause waits at most this and then one piece of the core's work.
const Duration kFgsLookEvery = Duration(seconds: 1);

/// How long the service waits for a charging run that holds the lock to stop when asked (it looks at the stop every few seconds).
const Duration kFgsTakeOverWait = Duration(seconds: 45);

/// When Cache has gone to the back and the add service is starting, the unprotected charging run is queued this far ahead, as
/// the service's own safety net (it holds the lock; the run is skipped while it does, and the service queues one when it ends
/// with work left). Without the service (it could not start) the charging run picks the work up after this wait.
const Duration kFgsHandOffRetry = Duration(minutes: 10);

/// What the hand-off queues for the background: the charging run at once, or, while the service is starting, only later
/// ([kFgsHandOffRetry]) so the unprotected run does not take the lock before the service.
Future<void> queueAddAfterHandOff({required bool serviceStarting, Future<void> Function({bool next, Duration delay})? queue}) {
  final q = queue ?? ({bool next = false, Duration delay = Duration.zero}) => scheduleWatchAdd(next: next, delay: delay);
  return serviceStarting ? q(delay: kFgsHandOffRetry) : q();
}

/// The service's side of a run: what it is told (stop, with why: "person" Pause, "timeout" Android's limit) and what it tells.
class FgsAddControl {
  FgsAddControl({this.onProgress});

  /// Set by a stop message; read by the slice's checks.
  String? stopWhy;

  final Completer<void> _stopped = Completer<void>();

  /// Completes when a stop message comes: the slice looks at once (Pause is heard within the piece the run is in, not after the next poll).
  Future<void> get stopped => _stopped.future;

  /// How the run ended, set when it does (also written to the result file for the in-app notice).
  FgsAddResult? result;

  /// When exactly one PDF could not be added: its name and the Add PDF page's own words for the error (title and body).
  (String, String, String)? failedWords;

  /// A change of progress (at most one a second).
  final void Function(FgsProgress p)? onProgress;

  void stop(String why) {
    stopWhy ??= why;
    if (!_stopped.isCompleted) _stopped.complete();
  }
}

/// How the service's add ended, in a few words for the log (the result is on [FgsAddControl.result]).
class FgsAddEnd {
  const FgsAddEnd(this.words);
  final String words;
}

/// The foreground service's add job: the same Add PDF slice as [watchAddJob], over the same lock (`run-pdf-add`: it never runs
/// at the same time as the charging run, and Cache coming to the front stops it), with three differences: it runs on the battery
/// too (above the low-battery threshold), it takes every PDF the person left pending (not only the watched folders'), and it has no
/// 8-minute slice. It waits (at most [waitForBack]) for Cache to finish going to the back, since it is started while Cache is
/// still in front. What is left when it ends falls to the charging run ([queue]).
Future<FgsAddEnd> fgsAddJob({
  required String support,
  required FgsAddControl control,
  BackgroundLock? lock,
  BatteryReader battery = readBattery,
  AddPdfState? state,
  IndexThrottle? throttle,
  Duration budget = kFgsAddBudget,
  Duration waitForBack = kFgsWaitForBack,
  Duration takeOverWait = kFgsTakeOverWait,
  Duration look = const Duration(milliseconds: 500),
  Duration progressEvery = const Duration(seconds: 1),
  // how often it looks at the stop, the battery and the heat: Pause answers within this
  Duration lookEvery = kFgsLookEvery,
  bool resume = false,
  bool anyway = false,
  Future<void> Function({bool next, Duration delay})? queue,
 DiagnosticRecorderGetter? diagnostics,
}) async {
  final recorder = diagnosticRecorder(diagnostics);
  DiagnosticRecorder? recording() => recorder;
  final span = diagnosticBegin(recording, DiagnosticOperation.backgroundRun, suboperation: DiagnosticSuboperation.watchAdd);
  var terminal = DiagnosticOutcome.completedUnknown;
  var terminalReason = DiagnosticReason.unknown;
  Map<DiagnosticMeasure, num> terminalMeasures = const {};
  try {
  final l = lock ?? BackgroundLock(Directory(backgroundDir(support)));
  final again = queue ?? ({bool next = false, Duration delay = Duration.zero}) => scheduleWatchAdd(next: next, delay: delay);
  final th = throttle ?? IndexThrottle(read: battery, mobile: Platform.isAndroid || Platform.isIOS, speed: await _indexSpeed());
  void dispose() {
    if (throttle == null) th.dispose();
  }

  // the battery rule: held only below the low-battery threshold (or by heat), not for being unplugged
  // Resume anyway: a low battery does not hold this run (heat still does)
  String? ok(String? w) => anyway && w == 'battery' ? null : w;
  final first = ok(await addPdfHeldNow(th, unplugged: true));
  if (first != null) {
    dispose();
    control.result = FgsAddResult(at: DateTime.now(), why: first, total: 0, added: 0, failedIds: const [], leftIds: const [], batteryPercent: th.reading?.percent, warm: th.reading?.thermal.hot ?? false);
    span?.end(DiagnosticOutcome.held, reason: DiagnosticReason.policyHeld);
    return FgsAddEnd('held: $first');
  }
  // The one lock. Cache is still in front as the service starts (its hand-off lets go in a moment), and the hand-off may have
  // queued a charging run that took the lock first: the service never skips for that. It asks that run to stop (the same way the
  // app does when it comes to the front: `stop-pdf-add`), waits for it to let go (at most [takeOverWait]), and takes over. Pixel,
  // 2026-11-14: the old skip left the add to the unprotected run, in the background CPU group, with no notification.
  final end = DateTime.now().add(waitForBack);
  while (!l.hold(kAddPdfWork)) {
    if (l.runs(kAddPdfWork)) {
      if (!await l.takeOver(kAddPdfWork, wait: takeOverWait, look: look)) {
        dispose();
        return const FgsAddEnd('skipped: another run is adding');
      }
      continue;
    }
    if (control.stopWhy != null || !DateTime.now().isBefore(end)) {
      dispose();
      return FgsAddEnd(control.stopWhy != null ? 'stopped before it started' : 'skipped: Cache is open');
    }
    await Future<void>.delayed(look);
  }
  final before = indexThrottleShared;
  indexThrottleShared = th;
  final refresh = Timer.periodic(BackgroundLock.refreshEvery, (_) => l.refresh(kAddPdfWork));
  final ingest = Directory('$support${Platform.pathSeparator}ingest');
  final s = state ?? await _backgroundAddPdfState(support, ingest);
  Timer? tick;
  void Function()? sendNow;
  var ids = <String>{};
  AddPdfSliceResult? r;
  try {
    await s.load();
    // the notification's Resume (and Resume anyway: the low battery does not hold it) started this run
    // Only the PDFs the notification's own Pause paused: one the person paused in the app stays paused (Pixel round 1: Resume
    // started the owner's own paused book).
    if (resume) {
      final mine = await takeFgsPausedIds(backgroundDir(support));
      for (final j in s.active) {
        if (!mine.contains(j.id)) continue;
        j.pausedByPerson = false;
        if (anyway) {
          j.anyway = true;
          j.startNow = true;
        }
      }
    }
    ids = {for (final j in s.active) if (fgsJobMayRun(j, th.reading)) j.id};
    if (ids.isEmpty) return const FgsAddEnd('nothing to add');
    String? lastSent;
    void send() {
      final p = FgsProgress.of(ids, s.jobs);
      if (p == null) return;
      final j = jsonEncode(p.toJson());
      if (j == lastSent) return;
      lastSent = j;
      control.onProgress?.call(p);
    }

    sendNow = send;
    send();
    tick = Timer.periodic(progressEvery, (_) => send());
    r = await AddPdfSlice(
      s,
      budget: budget,
      stopAsked: () => l.stopAsked(kAddPdfWork) || control.stopWhy != null,
      // everything the person left pending that may run now, not only the watched folders' PDFs
      only: (j) => ids.contains(j.id) && fgsJobMayRun(j, th.reading),
      throttle: th,
      lookEvery: lookEvery,
      wake: control.stopped,
      held: () async => ok(addPdfHeld(th, unplugged: true)),
    ).run();
    return FgsAddEnd(r.words);
  } finally {
    tick?.cancel();
    // the last state is always said, whatever the timer last saw (a run that ends between two ticks left the notification, and a test,
    // at the step before the last)
    sendNow?.call();
    indexThrottleShared = before;
    refresh.cancel();
    final why = control.stopWhy ?? r?.why ?? 'stopped';
    // Pause: what was running is paused the way the card's Pause pauses it, so it shows "Paused by you" and the charging run leaves it
    if (why == 'person') {
      final paused = <String>{};
      for (final j in s.active) {
        if (!ids.contains(j.id)) continue;
        j.pausedByPerson = true;
        paused.add(j.id);
      }
      // remembered (on disk: Resume is a later run, maybe another process) so Resume lifts these and no other Pause
      await addFgsPausedIds(backgroundDir(support), paused);
    }
    await s.save();
    final jobs = s.jobs;
    final result = FgsAddResult(
      at: DateTime.now(),
      why: why,
      total: ids.length,
      added: [for (final j in jobs) if (ids.contains(j.id) && j.status == AddPdfStatus.done) j].length,
      failedIds: [for (final j in jobs) if (ids.contains(j.id) && j.status == AddPdfStatus.failed) j.id],
      leftIds: [for (final j in jobs) if (ids.contains(j.id) && j.status == AddPdfStatus.active) j.id],
      batteryPercent: th.reading?.percent,
      warm: th.reading?.thermal.hot ?? false,
      library: switch (jobs.where((j) => ids.contains(j.id)).firstOrNull) { final j? => fgsLibraryWords(j), _ => 'Bookshelves' },
    );
    if (result.failedIds.length == 1) {
      final j = jobs.firstWhere((j) => j.id == result.failedIds.first);
      final w = addPdfErrorWords(j);
      control.failedWords = (j.title, w.title, w.body);
    }
    if (ids.isNotEmpty) {
      await writeFgsResult(backgroundDir(support), result);
      control.result = result;
    }
    // what is left falls to the charging run (watched folders' PDFs; the rest waits for Cache)
    final left = result.leftIds.isNotEmpty;
    if (left && why != 'app' && why != 'person') {
      try {
        await again(delay: kWatchAddRetry);
      } catch (_) {}
    }
    if (throttle == null) th.dispose();
    if (state == null) s.dispose();
    l.release(kAddPdfWork);
    terminal = result.failedIds.isNotEmpty ? DiagnosticOutcome.failed : result.leftIds.isNotEmpty ? DiagnosticOutcome.held
        : ids.isEmpty ? DiagnosticOutcome.skipped : DiagnosticOutcome.succeeded;
    terminalReason = result.failedIds.isNotEmpty ? DiagnosticReason.unknown : result.leftIds.isNotEmpty ? DiagnosticReason.policyHeld
        : ids.isEmpty ? DiagnosticReason.unknown : DiagnosticReason.none;
    terminalMeasures = {DiagnosticMeasure.total: result.total, DiagnosticMeasure.completed: result.added, DiagnosticMeasure.count: result.failedIds.length};
  }

  } catch (error) {
    span?.end(error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed,
        reason: error is TimeoutException ? DiagnosticReason.timeout : error is FileSystemException ? DiagnosticReason.io : DiagnosticReason.exception);
    rethrow;
  } finally {
    if (span?.isOpen ?? false) span?.end(terminal, reason: terminalReason, measures: terminalMeasures);
  }
}

/// Add PDF over the real core in the background engine: the same ingest calls, engines and OCR engine as the app, and the
/// Bookshelves argument the app left in `add-context.json`.
Future<AddPdfState> _backgroundAddPdfState(String support, Directory ingest) async {
  // the core's one PDFium font mapper, before the first PDF is read (pdfrx is not started in the background run)
  await installNativePdfFonts();
  Map<String, dynamic>? shelves;
  try {
    final f = watchAddContextFile(support);
    if (f.existsSync()) shelves = ((jsonDecode(await f.readAsString()) as Map)['bookshelves'] as Map?)?.cast<String, dynamic>();
  } catch (_) {}
  return AddPdfState(
    calls: const CoreIngestCalls.withoutPdfrx(),
    dir: () async => ingest,
    engines: () async => addPdfEngines(support: Directory(support), modelsDir: Directory('${await appFilesPath()}${Platform.pathSeparator}models')),
    ocrEngine: deviceOcrEngine,
    bookshelves: () async => shelves,
    // no permit of its own: the jobs follow the throttle the job set up (indexThrottleShared), as in the app
  );
}

/// The person's indexing speed (Settings > Storage), as the app's throttle uses it.
Future<IndexSpeed> _indexSpeed() async {
  try {
    final s = AppSettings();
    await s.init();
    return s.indexingNormal ? IndexSpeed.normal : IndexSpeed.gentle;
  } catch (_) {
    return IndexSpeed.gentle;
  }
}

/// The app writes what the add task needs (see [watchAddContextFile]).
Future<void> writeWatchAddContext({required String support, Map<String, dynamic>? bookshelves, DiagnosticRecorderGetter? diagnostics}) async {
  final recorder = diagnosticRecorder(diagnostics);
  DiagnosticRecorder? recording() => recorder;
  final span = diagnosticBegin(recording, DiagnosticOperation.settingsWrite, suboperation: DiagnosticSuboperation.watchContextWrite);
  try {
  try {
    final f = watchAddContextFile(support);
    await f.parent.create(recursive: true);
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode({'bookshelves': bookshelves}), flush: true);
    await tmp.rename(f.path);
    span?.event(DiagnosticPhase.published);
    span?.end(DiagnosticOutcome.succeeded);
  } catch (e) {
    span?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.io);
    logError('Watch a folder: what the background needs could not be written', error: e);
  }

  } catch (error) {
    span?.end(error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed,
        reason: error is TimeoutException ? DiagnosticReason.timeout : error is FileSystemException ? DiagnosticReason.io : DiagnosticReason.exception);
    rethrow;
  } finally {
    if (span?.isOpen ?? false) span?.end(DiagnosticOutcome.completedUnknown);
  }
}
