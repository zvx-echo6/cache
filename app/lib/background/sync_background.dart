import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException, SearchCore;

import '../app_fs.dart';
import '../files.dart' show writeStringAtomic;
import '../layout/layout_state.dart';
import '../library/group_library_metadata.dart';
import '../notebook/media.dart' show storePhoto;
import '../notebook/notebook_state.dart';
import '../notebook/sync/group_notebook_sync.dart';
import '../platform/app_log.dart';
import '../platform/battery.dart';
import '../search/index_throttle.dart' show kHeatPause;
import '../search/core_config.dart' show notebookConfig;
import '../settings/app_settings.dart';
import '../settings/data_policy.dart';
import '../sharing/sharing_state.dart' show SyncCoreLike, SyncOpener, drainSyncLogToLog, openSyncCore, reticulumMetered;
import '../sharing/groups_models.dart';
import '../sharing/share_rules.dart' show kNotebookShareDir;
import '../video/video_prefs.dart';
import '../weather/place_alerts.dart';
import '../platform.dart' as plat;
import '../weather/background.dart' show backgroundReady, runBackgroundUpdate;
import 'background_lock.dart';
import 'background_tasks.dart';

// Background sync (minimal, 1.1): a bounded sync window with the app closed. Design: DESIGN-background-sync.
// - Android: a periodic WorkManager job (about hourly, a network, not on a low battery). iPhone: a BGAppRefreshTask and, while
//   charging, a BGProcessingTask, whenever iOS chooses to run them.
// - The run opens the same sync engine the app opens, from the settings the app last gave it (sync-config.json), runs ONE round
//   (the engine's first), waits for it to finish within a time budget, and closes the engine.
// - It never runs beside the app's engine (the one lock: the app's mark `engine-sync`, the run's `run-sync`), nor beside Add PDF.

/// How often Android may run it (WorkManager picks the moment; its least is 15 minutes).
const Duration kSyncEvery = Duration(hours: 1);

/// How long a round may take: Android's job, the iPhone processing task, and the iPhone refresh task (iOS gives about 30 s).
const Duration kSyncBudgetAndroid = Duration(minutes: 4);
const Duration kSyncBudgetProcessing = Duration(minutes: 4);
const Duration kSyncBudgetRefresh = Duration(seconds: 20);

/// The engine stops itself this long after the budget, in case the system stopped the run before it could close the engine.
const Duration kSyncEngineGrace = Duration(seconds: 90);

/// How long opening the engine may take before the round gives up on it (it opens in well under a second; an open that waits on
/// something, such as another engine's store, never came back on a Pixel, so the round's own time limit never began).
const Duration kSyncOpenLimit = Duration(seconds: 60);

String syncBackgroundDir(String support) => '$support${Platform.pathSeparator}background';

/// What the app last opened its engine with (the open call's settings, `only` and `off` as last given), kept for the background run.
File syncConfigFile(String support) => File('${syncBackgroundDir(support)}${Platform.pathSeparator}sync-config.json');

File groupAppCheckpointFile(String support) => File('$support/sync/group-app-checkpoint.json');

Future<GroupCheckpoint?> readGroupAppCheckpoint(String support, Object? device) async {
  try {
    final data = jsonDecode(await groupAppCheckpointFile(support).readAsString()) as Map;
    if (device is String && data['device'] == device) {
      return (epoch: data['epoch'] as String, cursor: data['cursor'] as int);
    }
  } catch (_) {
    // A lost or unreadable checkpoint requires a full snapshot.
  }
  return null;
}

/// Writes the settings the background run opens the engine with.
Future<void> writeSyncConfig(String support, Map<String, Object?> config, {DiagnosticRecorderGetter? diagnostics}) async {
  final recorder = diagnosticRecorder(diagnostics);
  final span = _syncSpan(recorder, DiagnosticSuboperation.syncBackgroundConfigWrite);
  try {
    final f = syncConfigFile(support);
    await f.parent.create(recursive: true);
    await writeStringAtomic(f, jsonEncode(config));
    _syncEnd(span, DiagnosticOutcome.succeeded);
  } catch (e) {
    _syncFailure(span, e);
    logError('Background sync: the settings it needs could not be written', error: e);
  }
}

Map<String, Object?>? readSyncConfig(String support, {DiagnosticRecorderGetter? diagnostics}) {
  final recorder = diagnosticRecorder(diagnostics);
  final span = _syncSpan(recorder, DiagnosticSuboperation.syncBackgroundConfigRead);
  try {
    final f = syncConfigFile(support);
    if (!f.existsSync()) {
      _syncEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable);
      return null;
    }
    final j = jsonDecode(f.readAsStringSync());
    if (j is! Map) {
      _syncEnd(span, DiagnosticOutcome.failed, DiagnosticReason.decode);
      return null;
    }
    final value = j.cast<String, Object?>();
    _syncEnd(span, DiagnosticOutcome.succeeded);
    return value;
  } catch (e) {
    _syncFailure(span, e);
    return null;
  }
}

/// Everything that decides whether a run goes ahead.
class SyncFacts {
  const SyncFacts({
    this.configured = true,
    this.enabled = true,
    this.linked = true,
    this.group = false,
    this.readable = true,
    this.appOpen = false,
    this.engineRuns = false,
    this.addRuns = false,
    this.syncRuns = false,
    this.held,
    this.connection = ConnectionKind.wifi,
    this.mobileData = false,
  });

  /// The app has left its settings (sync-config.json), and sharing is switched on.
  final bool configured, enabled;

  /// At least one device is linked.
  final bool linked;
  final bool group;

  /// The shared folders and the links file can be read (an iPhone woken before its first unlock cannot: reading nothing there
  /// must never look like every file deleted).
  final bool readable;
  final bool appOpen, engineRuns, addRuns, syncRuns;

  /// Why the battery or heat hold it ("battery low (12%)", "the phone is hot"), or null.
  final String? held;
  final ConnectionKind connection;

  /// Mobile data is allowed for downloads (Settings > Storage); sync follows the same rule as downloads.
  final bool mobileData;
}

/// Why a run does not go ahead (the words the log gets), or null when it may. The order is the order of the checks.
String? syncSkipReason(SyncFacts f,
    {void Function(DiagnosticOutcome, DiagnosticReason)? onDiagnosticSkip}) {
  String skip(String words, DiagnosticOutcome outcome, DiagnosticReason reason) {
    try { onDiagnosticSkip?.call(outcome, reason); } catch (_) {}
    return words;
  }
  if (!f.configured || !f.enabled) return skip('skipped: sharing is not set up', DiagnosticOutcome.skipped, DiagnosticReason.unavailable);
  if (!f.linked && !f.group) return skip('skipped: no linked devices', DiagnosticOutcome.skipped, DiagnosticReason.unavailable);
  if (!f.readable) return skip('skipped: the shared folders cannot be read yet (the phone has not been unlocked since it started)', DiagnosticOutcome.skipped, DiagnosticReason.io);
  if (f.appOpen) return skip('skipped: Cache is open', DiagnosticOutcome.skipped, DiagnosticReason.lifecycle);
  if (f.engineRuns) return skip("skipped: the app's own sync is running", DiagnosticOutcome.held, DiagnosticReason.policyHeld);
  if (f.addRuns) return skip('skipped: Add PDF is running', DiagnosticOutcome.held, DiagnosticReason.policyHeld);
  if (f.syncRuns) return skip('skipped: another background sync is running', DiagnosticOutcome.held, DiagnosticReason.policyHeld);
  if (f.held != null) return skip('held: ${f.held}', DiagnosticOutcome.held, DiagnosticReason.policyHeld);
  if (f.connection == ConnectionKind.none) return skip('skipped: no network', DiagnosticOutcome.skipped, DiagnosticReason.offline);
  // On mobile data with downloads not allowed the round still runs, metered ([reticulumMetered]): notes and files up to 10 MB sync,
  // the big kinds wait for Wi-Fi.
  return null;
}

/// The battery and heat rules the other background jobs follow: under 20% and not charging, or a hot phone, holds it.
String? syncHeld(BatteryReading? b) {
  if (b == null) return null;
  if (b.low) return 'battery low (${b.percent}%)';
  if (b.thermal.index >= Thermal.severe.index || (b.headroom ?? 0) >= kHeatPause) return 'the phone is hot';
  return null;
}

/// How a bounded round ended. [why] can be `done`, `alone`, `group`, `time`, `asked`, `held` or `paused`.
class RoundResult {
  const RoundResult(this.why, this.words, {this.arrived = 0, this.left = 0});

  final String why;
  final String words;

  /// Files here after the round minus before it (never below 0), and the files still to fetch when it ended.
  final int arrived, left;
}

int _sum(Map<String, dynamic> st, String key) {
  var n = 0;
  for (final s in (st['shares'] as List? ?? const [])) {
    if (s is Map) n += (s[key] as num?)?.toInt() ?? 0;
  }
  return n;
}

/// Waits for the engine's first round (the engine starts one at once; callers set a long interval so there is no second) and
/// returns when it has finished fetching, when [budget] is used, when [stopAsked] says so, or when [held] gives a reason (looked
/// at every [heldEvery]). In [groupOnly] mode, the group step decides whether to keep waiting for group transfers.
/// The caller closes the engine.
Future<RoundResult> runBoundedRound({
  required SyncCoreLike core,
  required Duration budget,
  bool Function()? stopAsked,
  Future<String?> Function()? held,
  void Function()? alive,
  Future<bool> Function(Map<String, dynamic> status)? groupActive,
  bool groupOnly = false,
  Duration look = const Duration(seconds: 1),
  Duration heldEvery = const Duration(seconds: 10),
  DateTime Function()? clock,
  Future<void> Function(Duration)? sleep,
  DiagnosticRecorderGetter? diagnostics,
}) async {
  final recorder = diagnosticRecorder(diagnostics);
  final span = _syncSpan(recorder, DiagnosticSuboperation.syncBackgroundRound);
  try {
    final now = clock ?? DateTime.now;
    final nap = sleep ?? (Duration d) => Future<void>.delayed(d);
    final start = now();
    final end = start.add(budget);
    var nextHeld = start.add(heldEvery);
    var st = await core.call('status');
    final before = _sum(st, 'files');
    RoundResult finish(String why, String words) {
      final files = _sum(st, 'files');
      final result = RoundResult(why, words, arrived: files > before ? files - before : 0, left: _sum(st, 'pending_files'));
      _syncRoundEnd(span, result);
      return result;
    }

    while (true) {
      final t = now();
      if (!t.isBefore(end)) {
        final left = _sum(st, 'pending_files');
        return finish('time', 'out of time (${budget.inSeconds} s)${left > 0 ? ', $left files still to fetch' : ''}');
      }
      if (stopAsked?.call() ?? false) return finish('asked', 'stopped: Cache needs the engine');
      if (held != null && !t.isBefore(nextHeld)) {
        nextHeld = t.add(heldEvery);
        final why = await held();
        if (why != null) return finish('held', 'stopped: $why');
      }
      await nap(look);
      if (stopAsked?.call() ?? false) return finish('asked', 'stopped: Cache needs the engine');
      st = await core.call('status');
      alive?.call();
      if (await groupActive?.call(st) == true) continue;
      if (groupOnly) return finish('group', 'group sync window closed');
      final rounds = (st['rounds'] as num?)?.toInt() ?? 0;
      if (rounds < 1) continue;
      final pending = _sum(st, 'pending_files');
      final busy = st['transfer'] != null;
      if (!busy && pending == 0) {
        final live = [for (final p in (st['peers'] as List? ?? const [])) if (p is Map && p['live'] == true && p['error'] == null) p].length;
        if (live == 0) return finish('alone', 'no linked device in reach');
        final got = _sum(st, 'files') - before;
        return finish('done', got > 0 ? 'synced with $live of ${(st['peers'] as List).length} devices, $got more files here' : 'synced with $live of ${(st['peers'] as List).length} devices, nothing new');
      }
      final paused = st['paused'];
      if (!busy && paused is String) return finish('paused', 'paused: $paused');
    }
  } catch (e) {
    _syncFailure(span, e);
    rethrow;
  }
}

/// What the files on disk say: whether a device is linked, and whether the links file and the shared folders can be read.
({bool linked, bool readable}) readSyncFiles(String support, {DiagnosticRecorderGetter? diagnostics}) {
  final recorder = diagnosticRecorder(diagnostics);
  final span = _syncSpan(recorder, DiagnosticSuboperation.syncBackgroundFilesRead);
  ({bool linked, bool readable}) finish(bool linked, bool readable,
      DiagnosticOutcome outcome, DiagnosticReason reason) {
    _syncEnd(span, outcome, reason);
    return (linked: linked, readable: readable);
  }
  try {
    final f = File('$support${Platform.pathSeparator}sync${Platform.pathSeparator}sync.json');
    if (!f.existsSync()) return finish(false, true, DiagnosticOutcome.skipped, DiagnosticReason.unavailable);
    final String text;
    try {
      text = f.readAsStringSync();
    } catch (_) {
      return finish(true, false, DiagnosticOutcome.failed, DiagnosticReason.io);
    }
    Object? j;
    try {
      j = jsonDecode(text);
    } catch (_) {
      return finish(true, true, DiagnosticOutcome.failed, DiagnosticReason.decode);
    }
    if (j is! Map) return finish(true, true, DiagnosticOutcome.failed, DiagnosticReason.decode);
    final peers = j['peers'];
    final linked = peers is! List || peers.isNotEmpty;
    for (final s in (j['shares'] as List? ?? const [])) {
      final path = s is Map ? s['path'] : null;
      if (path is! String) continue;
      try {
        final d = Directory(path);
        if (!d.existsSync()) return finish(linked, false, DiagnosticOutcome.failed, DiagnosticReason.io);
        d.listSync(followLinks: false).take(1).toList();
      } catch (_) {
        return finish(linked, false, DiagnosticOutcome.failed, DiagnosticReason.io);
      }
    }
    return finish(linked, true, DiagnosticOutcome.succeeded, DiagnosticReason.none);
  } catch (_) {
    return finish(true, false, DiagnosticOutcome.failed, DiagnosticReason.io);
  }
}

bool _sharingOn(String support) {
  try {
    final f = File('$support${Platform.pathSeparator}sharing.json');
    return f.existsSync() && (jsonDecode(f.readAsStringSync()) as Map)['enabled'] == true;
  } catch (_) {
    return false;
  }
}

Future<bool> _mobileDataAllowed() async {
  try {
    final s = AppSettings();
    await s.init();
    return s.mobileForDownloads;
  } catch (_) {
    return false;
  }
}

/// Linked background sync is off until the board step "Background sync over Reticulum".
/// Groups can run independently through the same scheduled job.
bool backgroundSyncAvailable = false;
bool _loggedBackgroundOff = false;

/// The background sync job: decides (see [syncSkipReason]), holds the lock, opens the engine from the app's last settings, runs one
/// bounded round, closes the engine and lets go. Returns how it ended, in a few words, for the one log line of the run.
Future<String> syncBackgroundJob({
  required String support,
  Duration budget = kSyncBudgetAndroid,
  Duration openLimit = kSyncOpenLimit,
  void Function()? drainLog,
  BackgroundLock? lock,
  SyncOpener opener = openSyncCore,
  BatteryReader battery = readBattery,
  Future<ConnectionKind> Function()? connection,
  bool? mobileData,
  Duration look = const Duration(seconds: 1),
  DateTime Function()? clock,
  Future<void> Function(Duration)? sleep,
  DiagnosticRecorderGetter? diagnostics,
  Future<void> Function(SyncCoreLike core, GroupSyncUpdate update)? applyGroups,
}) async {
  final recorder = diagnosticRecorder(diagnostics);
  final span = _syncSpan(recorder, DiagnosticSuboperation.syncBackgroundRun);
  final config = readSyncConfig(support, diagnostics: () => recorder);
  final groupEnabled = config != null && config['groups_off'] != true && config['groups_hold'] != true;
  final groupOnly = !backgroundSyncAvailable;
  if (groupOnly && !groupEnabled) {
    if (!_loggedBackgroundOff) {
      _loggedBackgroundOff = true;
      logInfo('Background sync: Linked sync over Reticulum is not available yet');
    }
    _syncEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unavailable);
    return 'skipped: background sync is not available yet';
  }
  final l = lock ?? BackgroundLock(Directory(syncBackgroundDir(support)));
  // The group worker uses its own inventory roots. Linked folders can be absent.
  final files = groupOnly
      ? (linked: false, readable: true)
      : readSyncFiles(support, diagnostics: () => recorder);
  final admission = _syncSpan(recorder, DiagnosticSuboperation.syncBackgroundAdmission);
  BatteryReading? b;
  try {
    b = await battery();
  } catch (e) {
    admission?.event(DiagnosticPhase.ignored, reason: _syncReason(e));
  }
  ConnectionKind kind;
  try {
    kind = await (connection ?? ConnectivityProbe().current)();
  } catch (e) {
    admission?.event(DiagnosticPhase.ignored, reason: _syncReason(e));
    kind = ConnectionKind.other;
  }
  final facts = SyncFacts(
    configured: config != null,
    enabled: _sharingOn(support),
    linked: files.linked,
    group: groupEnabled,
    readable: files.readable,
    appOpen: l.appOpen,
    engineRuns: l.engineRuns(kSyncWork),
    addRuns: l.runs(kAddPdfWork),
    syncRuns: l.runs(kSyncWork),
    held: syncHeld(b),
    connection: kind,
    mobileData: mobileData ?? await _mobileDataAllowed(),
  );
  final skip = syncSkipReason(facts, onDiagnosticSkip: (outcome, reason) {
    _syncEnd(admission, outcome, reason);
    _syncEnd(span, outcome, reason);
  });
  if (skip != null) return skip;
  // No bump of the generation: a sync round changes no state the app keeps; it reads the folders as it opens.
  if (!l.hold(kSyncWork, bump: false)) {
    _syncEnd(admission, DiagnosticOutcome.held, DiagnosticReason.policyHeld);
    _syncEnd(span, DiagnosticOutcome.held, DiagnosticReason.policyHeld);
    return l.appOpen ? 'skipped: Cache is open' : "skipped: the app's own sync or another run holds it";
  }
  admission?.event(DiagnosticPhase.admitted);
  _syncEnd(admission, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
  final refresh = Timer.periodic(BackgroundLock.refreshEvery, (_) => l.refresh(kSyncWork));
  SyncCoreLike? core;
  // The engine's own lines about its start are taken every second, while it opens and while it runs, so a start that hangs leaves
  // its last step in the log (the engine never calls into Dart; the lines are asked for).
  final drain = drainLog ?? drainSyncLogToLog;
  final drainTimer = Timer.periodic(const Duration(seconds: 1), (_) => drain());
  var finalOutcome = DiagnosticOutcome.completedUnknown;
  var finalReason = DiagnosticReason.unknown;
  DiagnosticSpan? openingSpan, policySpan;
  bool handoffRequested() => l.stopAsked(kSyncWork) || l.runs(kAddPdfWork);
  const handoffMessage = 'skipped: sync admission changed while the engine opened';
  try {
    logInfo('Background sync: a round starts (${budget.inSeconds} s at most)');
    try {
      openingSpan = _syncSpan(recorder, DiagnosticSuboperation.syncBackgroundOpen);
      var metered = reticulumMetered(facts.connection, facts.mobileData);
      final elapsed = Stopwatch()..start();
      Duration openLeft() => openLimit - elapsed.elapsed;
      Future<SyncCoreLike> open(Duration remaining) => opener({
        // A snapshot written by an older build can still contain its retired flag.
        for (final entry in config!.entries)
          if (entry.key != 'group_exchange') entry.key: entry.value,
        if (groupOnly) 'group_only': true,
        // The stored entry points only: no Wi-Fi discovery, as the Wi-Fi multicast lock is held by the app and a round has none, so no
        // multicast runs without it. Bluetooth is not started here either.
        'reticulum': 'entries',
        'network': false,
        'defer_network_start': true,
        'startup_timeout_ms': remaining.inMilliseconds,
        // The default entry point is offered here too (once, as in the app).
        'default_entry': true,
        'dir': '$support${Platform.pathSeparator}sync',
        // one automatic round (the engine's first); the engine stops itself shortly after the budget if this run is cut off
        'interval_secs': 3600,
        // On mobile data with downloads not allowed the engine starts metered (notes and files up to 10 MB go, the rest waits for Wi-Fi).
        'metered': metered,
        'lifetime_secs': (budget + kSyncEngineGrace).inSeconds,
        // Never a new identity here: a key missing from the folder is brought back (or, when every copy is gone, made) by the app's
        // own start, which can reach the second copy beside the install marker (sharing/identity_keep.dart). The open fails and the
        // round is skipped until then.
        'make_identity': false,
      });
      const busyWindow = Duration(seconds: 5);
      final first = clock?.call();
      Duration left() => busyWindow - (first == null ? elapsed.elapsed : clock!().difference(first));
      while (core == null) {
        final remaining = openLeft();
        if (remaining <= Duration.zero) throw TimeoutException('sync startup deadline');
        final opening = Future<SyncCoreLike>.sync(() => open(remaining));
        try {
          core = await opening.timeout(remaining);
          _syncEnd(openingSpan, DiagnosticOutcome.succeeded);
        } on TimeoutException {
          // An engine that opens after this timeout is closed when it returns.
          unawaited(opening.then((c) => _requestLateSyncClose(c, recorder), onError: (Object _) {}));
          rethrow;
        } on CacheSearchException catch (e) {
          if (e.code == 'expired') throw TimeoutException('sync startup deadline');
          if (e.code != 'busy') rethrow;
          final busyLeft = left();
          if (busyLeft <= Duration.zero) throw const BackgroundRetry();
          const tick = Duration(milliseconds: 250);
          await (sleep ?? l.waitForSyncStop)(busyLeft < tick ? busyLeft : tick);
          if (handoffRequested() || !_sharingOn(support)) {
            finalOutcome = DiagnosticOutcome.held;
            finalReason = DiagnosticReason.policyHeld;
            return 'skipped: sync admission changed while waiting for the engine';
          }
          final held = syncHeld(await battery());
          if (held != null) {
            finalOutcome = DiagnosticOutcome.held;
            finalReason = DiagnosticReason.policyHeld;
            return 'held: $held';
          }
          final current = await (connection ?? ConnectivityProbe().current)();
          if (current == ConnectionKind.none) {
            finalOutcome = DiagnosticOutcome.skipped;
            finalReason = DiagnosticReason.offline;
            return 'skipped: no network';
          }
          metered = reticulumMetered(current, mobileData ?? await _mobileDataAllowed());
        }
      }
      if (handoffRequested()) {
        finalOutcome = DiagnosticOutcome.held;
        finalReason = DiagnosticReason.policyHeld;
        return handoffMessage;
      }
      policySpan = _syncSpan(recorder, DiagnosticSuboperation.syncBackgroundAdmission);
      if (!await _admitBackgroundCarrier(core, metered, openLeft(), handoffRequested)) {
        finalOutcome = DiagnosticOutcome.held;
        finalReason = DiagnosticReason.policyHeld;
        _syncEnd(policySpan, finalOutcome, finalReason);
        return handoffMessage;
      }
      _syncEnd(policySpan, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    } on TimeoutException {
      finalOutcome = DiagnosticOutcome.timedOut;
      finalReason = DiagnosticReason.timeout;
      _syncEnd(openingSpan, finalOutcome, finalReason);
      _syncEnd(policySpan, finalOutcome, finalReason);
      drain();
      logInfo('Background sync: the engine did not open within ${openLimit.inSeconds} s; the round is given up');
      return 'skipped: the engine did not open in time';
    } on BackgroundRetry {
      finalOutcome = DiagnosticOutcome.held;
      finalReason = DiagnosticReason.coreBusy;
      _syncEnd(openingSpan, finalOutcome, finalReason);
      rethrow;
    } catch (e) {
      _syncFailure(openingSpan, e);
      _syncFailure(policySpan, e);
      finalOutcome = _syncFailureOutcome(e);
      finalReason = _syncReason(e);
      // most likely another engine holds the folder: nothing was started, and the next run tries again
      logInfo('Background sync: the engine could not be opened ($e)');
      return 'skipped: the engine could not be opened';
    }
    GroupCheckpoint? observed;
    GroupSyncSnapshot? current;
    Object? groupRevision;
    var readCheckpoint = false;
    Future<bool> groupActive(Map<String, dynamic> status) async {
      if (status['groups_off'] == true || l.stopAsked(kSyncWork)) return false;
      try {
        if (!readCheckpoint) {
          observed = await readGroupAppCheckpoint(support, status['id']);
          readCheckpoint = true;
        }
        final revision = status['groups_rev'];
        final update = await GroupSyncUpdate.read(
          core!.call, observed, current: current, refreshSnapshot: revision != groupRevision,
          log: logInfo,
        );
        if (update == null || !update.snapshot.enabled) return false;
        if (update.kinds.isNotEmpty) {
          final apply = applyGroups;
          if (apply != null) {
            await apply(core, update);
          } else {
            await _applyBackgroundGroupChanges(support, core, update);
          }
        }
        observed = update.appliedCheckpoint;
        current = update.snapshot;
        groupRevision = revision;
        // A Linked round finishing says nothing about the independent group
        // loop. Keep its already bounded window open for offers and transfers.
        return update.snapshot.groups.values.any((g) => g.on && g.kinds.values.any((k) => k.on));
      } catch (error) {
        logInfo('Background group sync step failed (${error.runtimeType})');
        return false;
      }
    }
    final r = await runBoundedRound(
      core: core,
      budget: budget,
      look: look,
      clock: clock,
      sleep: sleep ?? l.waitForSyncStop,
      diagnostics: () => recorder,
      stopAsked: () => l.stopAsked(kSyncWork) || l.runs(kAddPdfWork),
      held: () async => syncHeld(await battery()),
      alive: () => l.refresh(kSyncWork),
      groupActive: groupEnabled ? groupActive : null,
      groupOnly: groupOnly,
    );
    logInfo('Background sync: ${r.words}');
    return r.words;
  } on BackgroundRetry {
    rethrow;
  } catch (e) {
    finalOutcome = _syncFailureOutcome(e);
    finalReason = _syncReason(e);
    rethrow;
  } finally {
    drainTimer.cancel();
    drain();
    refresh.cancel();
    final closing = _syncSpan(recorder, DiagnosticSuboperation.syncBackgroundClose);
    try {
      await core?.close().timeout(const Duration(seconds: 10));
      _syncEnd(closing, core == null ? DiagnosticOutcome.skipped : DiagnosticOutcome.succeeded,
          core == null ? DiagnosticReason.unavailable : DiagnosticReason.none);
    } catch (e) {
      _syncFailure(closing, e);
    }
    l.release(kSyncWork);
    _syncEnd(span, finalOutcome, finalReason);
  }
}

/// Race carrier admission against the time left from local open and foreground
/// intent. A Dart timeout alone would leave the native call on its worker.
Future<bool> _admitBackgroundCarrier(
    SyncCoreLike core, bool metered, Duration remaining, bool Function() handoffRequested) async {
  if (remaining <= Duration.zero) throw TimeoutException('sync startup deadline');
  if (handoffRequested()) return false;
  final handoff = Completer<bool>();
  final watch = Timer.periodic(const Duration(milliseconds: 250), (_) {
    if (!handoff.isCompleted && handoffRequested()) handoff.complete(false);
  });
  final elapsed = Stopwatch()..start();
  var cancel = false;
  try {
    final admitted = await Future.any([
      core.call('set_policy', {'network': true, 'metered': metered}).then((_) => !handoffRequested()),
      handoff.future,
    ]).timeout(remaining);
    cancel = !admitted;
    return admitted;
  } on TimeoutException {
    cancel = true;
    rethrow;
  } on CacheSearchException catch (e) {
    if (e.code == 'startup_timeout' || (e.code == 'cancelled' && elapsed.elapsed >= remaining)) {
      cancel = true;
      throw TimeoutException('sync startup deadline');
    }
    if (handoffRequested()) {
      cancel = true;
      return false;
    }
    rethrow;
  } finally {
    watch.cancel();
    if (cancel) {
      try {
        await core.call('cancel_startup').timeout(const Duration(seconds: 1));
      } catch (_) {
        // The native deadline also stops admission if the handle is already expiring.
      }
    }
  }
}

/// The sync engine has already installed the file packages in their app
/// folders. The app's readers reopen them from the durable journal; only
/// persistent notebook rows and preferences need a headless pass here.
Future<void> _applyBackgroundGroupChanges(String support, SyncCoreLike sync, GroupSyncUpdate update) async {
  if (update.kinds.contains(GroupSyncKind.library)) {
    cleanHeldLibraryMetadata(update, Directory('${await appFilesPath()}/libraries'));
  }
  if (update.kinds.contains(GroupSyncKind.videos)) {
    final prefs = VideoPrefs(file: File('$support/${VideoPrefs.fileName}'));
    await prefs.applyGroupDeletes(update, videosRoot: Directory('${await appFilesPath()}/videos'));
  }
  if (!update.kinds.contains(GroupSyncKind.notebooks) ||
      !update.snapshot.groups.values.any((g) => g.kinds[GroupSyncKind.notebooks]?.on == true)) {
    return;
  }

  final root = Directory(support);
  final layout = LayoutState(settingsDirOverride: root);
  final settings = AppSettings(settingsDirOverride: root);
  final alerts = PlaceAlerts.appFs(createAppFs(supportOverride: root));
  SearchCore? core;
  NotebookState? notebooks;
  try {
    await Future.wait([layout.init(), settings.init(), alerts.reload()]);
    final search = core = await SearchCore.open(const [], extra: {'notebook': notebookConfig(root)});
    final nb = NotebookState(
      backend: CoreNotebookBackend(() async => search),
      mediaDir: () async => Directory('$support/notebook'),
      retention: () => settings.deletedItemRetention,
      captureRecoveryEffects: (op, id) async {
        if (op == 'notebook_delete') return layout.recoveryShortcuts(id);
        final entry = await notebooks?.entry(id);
        final key = entry?.place?.key;
        if (key == null || entry!.draft || (await notebooks?.storedNotebook(entry.notebookId))?.savedPlaces != true) {
          return null;
        }
        return {'place_key': key, 'watched': settings.recoveryWatch(key), 'alert_rule': await alerts.recoveryRule(key)};
      },
      capturePendingRecoveryEffect: (id) async => layout.capturePendingRecoveryShortcuts(id),
      applyRecoveryEffect: (payload, restore) async {
        if (payload['notebook_id'] is String) layout.applyRecoveryShortcuts(payload, restore: restore);
        if (payload['place_key'] case final String key) {
          settings.applyRecoveryWatch(key, watched: restore && payload['watched'] == true);
          await alerts.applyRecoveryRule(key, restore ? PlaceAlertRule.fromJson(payload['alert_rule']) : PlaceAlertRule.same);
        }
      },
    );
    notebooks = nb;
    await nb.replayRecoveryEffects();
    await GroupNotebookSync(
      notebooks: nb,
      core: nb.groupSyncCall,
      exchange: sync.call,
      directory: Directory('$support/notebook-sync'),
      linkedFolder: Directory('$support/$kNotebookShareDir'),
      storePhoto: (id, bytes) async { await storePhoto(nb, bytes, id: id); },
      holdDelete: nb.holdIncomingDelete,
      log: logInfo,
    ).run();
  } finally {
    notebooks?.dispose();
    alerts.dispose();
    settings.dispose();
    layout.dispose();
    await core?.close();
  }
}

/// Keeps the background sync scheduled while sharing is set up, and cancelled when it is not. Safe to call often. Android: the
/// periodic job, its network rule following "mobile data for downloads". iPhone: the app-refresh task and the processing task
/// (iOS decides when, if at all). [android] and [ios] are tests' stand-ins for the platform.
Future<void> scheduleBackgroundSync({required bool enabled, required bool mobileData, bool? android, bool? ios, DiagnosticRecorderGetter? diagnostics}) async {
  final recorder = diagnosticRecorder(diagnostics);
  final span = _syncSpan(recorder, DiagnosticSuboperation.syncBackgroundSchedule);
  final a = android ?? Platform.isAndroid;
  final i = ios ?? Platform.isIOS;
  if (!a && !i) { _syncEnd(span, DiagnosticOutcome.skipped, DiagnosticReason.unsupported); return; }
  try {
    await backgroundReady;
    if (!enabled) {
      for (final t in [if (a) kSyncTask, if (i) ...[kSyncRefreshTask, kSyncProcessingTask]]) {
        await backgroundScheduler.cancel(t);
      }
      _syncEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
      return;
    }
    if (a) await backgroundScheduler.periodic(kSyncTask, every: kSyncEvery, constraints: BackgroundPresets.sync());
    if (i) {
      await backgroundScheduler.periodic(kSyncRefreshTask, every: kSyncEvery, constraints: BackgroundPresets.network());
      await scheduleProcessing(kSyncProcessingTask, constraints: BackgroundPresets.syncCharging(), delay: kSyncEvery);
    }
    span?.event(DiagnosticPhase.admitted);
    _syncEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
  } catch (e) {
    _syncFailure(span, e);
    logError('Background sync could not be scheduled', error: e);
  }
}

/// The iPhone's refresh task (the one background run iOS gives for the app, no new task name): the sync round, then the weather
/// update if it is due (nothing else runs weather on an iPhone with Cache closed). Android has its own weather job, so there
/// this is only the sync round. A weather update that throws is logged and never changes how the sync round ends.
/// [sync], [weather] and [ios] are a test's stand-ins.
Future<String> syncRefreshRun({
  required Future<String> Function() sync,
  Future<void> Function()? weather,
  bool? ios,
  DiagnosticRecorderGetter? diagnostics,
}) async {
  final recorder = diagnosticRecorder(diagnostics);
  final span = _syncSpan(recorder, DiagnosticSuboperation.syncBackgroundRefresh);
  String outcome;
  try {
    outcome = await runWithDiagnosticContext(span, sync);
  } on BackgroundRetry {
    _syncEnd(span, DiagnosticOutcome.held, DiagnosticReason.coreBusy);
    rethrow;
  } catch (e) {
    _syncFailure(span, e);
    rethrow;
  } finally {
    if (ios ?? plat.isIOS) {
      final weatherSpan = _syncSpan(recorder, DiagnosticSuboperation.weatherBackgroundRun);
      try {
        await (weather ?? () => runBackgroundUpdate(onlyIfDue: true, diagnostics: () => recorder))();
        _syncEnd(weatherSpan, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
      } catch (e, st) {
        _syncFailure(weatherSpan, e);
        logError('Background weather update (with the sync round) failed', error: e, stack: st);
      }
    }
  }
  _syncEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
  return outcome;
}

DiagnosticSpan? _syncSpan(DiagnosticRecorder? recorder, DiagnosticSuboperation suboperation) =>
    diagnosticBegin(() => recorder, DiagnosticOperation.backgroundRun, suboperation: suboperation);

void _syncEnd(DiagnosticSpan? span, DiagnosticOutcome outcome,
    [DiagnosticReason reason = DiagnosticReason.none]) {
  if (span != null && span.isOpen) span.end(outcome, reason: reason);
}

DiagnosticReason _syncReason(Object error) => error is CacheSearchException ? diagnosticCoreFailureReason(error.code)
    : error is TimeoutException ? DiagnosticReason.timeout
    : error is FormatException ? DiagnosticReason.decode
    : error is FileSystemException ? DiagnosticReason.io : DiagnosticReason.exception;

DiagnosticOutcome _syncFailureOutcome(Object error) => error is CacheSearchException && diagnosticCoreFailureIsCancellation(error.code)
    ? DiagnosticOutcome.cancelled : error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed;

void _syncFailure(DiagnosticSpan? span, Object error) => _syncEnd(span, _syncFailureOutcome(error), _syncReason(error));

void _syncRoundEnd(DiagnosticSpan? span, RoundResult result) {
  if (span == null || !span.isOpen) return;
  final (outcome, reason) = switch (result.why) {
    'done' => (DiagnosticOutcome.succeeded, DiagnosticReason.none),
    'alone' => (DiagnosticOutcome.completedUnknown, DiagnosticReason.unavailable),
    'time' => (DiagnosticOutcome.timedOut, DiagnosticReason.timeout),
    'asked' => (DiagnosticOutcome.cancelled, DiagnosticReason.lifecycle),
    'held' || 'paused' => (DiagnosticOutcome.held, DiagnosticReason.policyHeld),
    _ => (DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown),
  };
  span.end(outcome, reason: reason,
      measures: {DiagnosticMeasure.completed: result.arrived, DiagnosticMeasure.count: result.left});
}

// Preserve the exact close Future and its original unawaited error behavior.
// This is request admission only, never an asynchronous close acknowledgement.
Future<void> _requestLateSyncClose(SyncCoreLike core, DiagnosticRecorder? recorder) {
  final span = _syncSpan(recorder, DiagnosticSuboperation.syncBackgroundLateClose);
  try {
    final closing = core.close();
    span?.event(DiagnosticPhase.admitted);
    _syncEnd(span, DiagnosticOutcome.completedUnknown, DiagnosticReason.unknown);
    return closing;
  } catch (e) {
    _syncFailure(span, e);
    rethrow;
  }
}
