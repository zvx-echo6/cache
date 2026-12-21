import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../platform/file_worker.dart';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../app_fs.dart';
import '../downloads/download_row.dart' show DlMeter;
import '../settings/data_policy.dart';
import '../settings/space.dart';
import '../sources/libraries_state.dart';
import '../sources/sources_state.dart';
import 'opds.dart';
import 'web/device_library.dart';
import 'zim_download.dart';
import '../net/fetch.dart';
import '../platform/app_log.dart';
import '../platform/byte_units.dart';

enum TransferPhase {
  /// Waiting for Wi-Fi: the phone is on mobile data and mobile data downloads are off. It starts by itself on Wi-Fi.
  blockedByMobileData,

  /// Paused by the person; the partly downloaded file stays and Resume continues it.
  paused,
  starting,
  downloading,
  verifying,
  adding,
  failed,
}

/// One ZIM being downloaded (or waiting to).
class ZimTransfer {
  ZimTransfer(this.entry, {this.replaces, this.allowMobile = false});

  final CatalogEntry entry;

  /// The installed ZIM this one will replace once it is downloaded and indexed (an update).
  final ZimFile? replaces;
  final bool allowMobile;
  TransferPhase phase = TransferPhase.starting;
  int done = 0;
  int total = 0;
  String? error;
  CancelToken? token;

  /// Ends once the download loop is over and has closed the partial file; null while it has not started.
  Future<void>? loop;

  double? get fraction => total <= 0 ? null : (done / total).clamp(0.0, 1.0);
}

/// The Browse tab's state: the Kiwix catalogue being browsed, the downloads, the updates found, and the
/// one small setting the Browse tab has (language).
class BrowseState extends ChangeNotifier {
  BrowseState({
    required this.sources,
    KiwixCatalog? catalog,
    ZimDownloader? downloader,
    this.policy,
    this.libraries,
    this.settingsDirOverride,
    Future<Uint8List?> Function(Uri url)? iconFetch,
    String? phoneLanguage,
    this.device,
  }) : catalog = catalog ?? KiwixCatalog(),
       downloader = downloader ?? ZimDownloader(freeSpace: usableBytesOnDisk),
       _iconFetch = iconFetch ?? _fetchIcon,
       // ignore: prefer_initializing_formals
       _phoneLanguage = phoneLanguage {
    sources.addListener(_onSources);
    // Downloads waiting for Wi-Fi start by themselves once the connection (or the switch) allows them.
    _net = policy?.probe.changes.listen((_) => _policyChanged());
    policy?.settings.addListener(_policyChanged);
    device?.addListener(notifyListeners);
  }

  /// In a browser: the Library on the device, which downloads for this tab (it goes on with the tab closed). Null on a phone.
  final DeviceLibrary? device;

  /// The transfer the device runs for [e] (waiting, running or failed), shaped as a phone's transfer, or null.
  ZimTransfer? deviceTransfer(CatalogEntry e) {
    final j = device?.jobForUrl(e.downloadUrl.toString());
    if (j == null) return null;
    return ZimTransfer(e)
      ..done = j.bytes
      ..total = j.total > 0 ? j.total : e.size
      ..phase = j.failed ? TransferPhase.failed : (j.paused ? TransferPhase.paused : j.state == 'queued' ? TransferPhase.starting : TransferPhase.downloading)
      ..error = j.failed ? deviceJobWords(j) : null;
  }

  StreamSubscription<ConnectionKind>? _net;

  void _policyChanged() {
    unawaited(_applyTransferPolicy());
    if (_updateTimer != null) unawaited(maintainInstalled());
  }

  int _policyGeneration = 0;
  Future<void> _applyTransferPolicy() async {
    final rule = policy;
    if (rule == null || transfers.isEmpty) return;
    final generation = ++_policyGeneration;
    final kind = await rule.probe.current();
    if (_disposed || generation != _policyGeneration) return;
    final allowed = kind != ConnectionKind.none && (kind != ConnectionKind.mobile || rule.settings.mobileForDownloads);
    for (final t in List.of(transfers.values)) {
      if (allowed && t.phase == TransferPhase.blockedByMobileData) {
        unawaited(download(t.entry, replaces: t.replaces));
      } else if (!allowed && t.replaces != null && !t.allowMobile &&
          (t.phase == TransferPhase.downloading || t.phase == TransferPhase.starting)) {
        _waitForConnection(t);
        t.token?.cancel();
      }
    }
  }

  void _waitForConnection(ZimTransfer t) {
    t.phase = TransferPhase.blockedByMobileData;
    _pending[t.entry.id]?['policy_wait'] = true;
    unawaited(_save());
    notifyListeners();
  }

  final SourcesState sources;
  final KiwixCatalog catalog;
  final ZimDownloader downloader;
  /// The mobile data rule (Settings > Storage and data); null: no rule.
  final DataPolicy? policy;

  /// The libraries on the device (the Library screen's Libraries row); null leaves the row out.
  final LibrariesState? libraries;
  final Directory? settingsDirOverride;
  final Future<Uint8List?> Function(Uri url) _iconFetch;
  final String? _phoneLanguage;

  AppFs? _fs;

  /// A `zim:` address a citation asked to open; the Browse tab takes it and clears it.
  String? requestedAddress;

  /// The cited passage that goes with [requestedAddress] (a PDF page's quote), when the citation has one.
  String? requestedQuote;

  /// Asks the Browse tab to open the article at [address]; for a PDF entry, at its `#page=N` with [quote] highlighted.
  void openAddress(String address, {String? quote}) {
    requestedAddress = address;
    requestedQuote = quote;
    notifyListeners();
  }

  // ---- settings

  /// The catalogue language filter (ISO 639-3); empty means all languages.
  String language = 'eng';

  /// Files that replace older ones: the new file's name -> the old file's path. Kept across restarts so an
  /// update finishes (the old file goes) even if the app is closed while the new one is indexed.
  final Map<String, String> _replacements = {};

  static const String _name = 'browse.json';

  Future<void> init() async {
    final fs = createAppFs(supportOverride: settingsDirOverride);
    await fs.mkdir(AppRoot.support, '');
    _fs = fs;
    var hadLanguage = false;
    try {
      final text = await fs.readString(AppRoot.support, _name);
      if (text != null) {
        final j = (jsonDecode(text) as Map)
            .cast<String, dynamic>();
        if (j['language'] is String) {
          language = j['language'] as String;
          hadLanguage = true;
        }
        for (final e in ((j['replacements'] as Map?) ?? const {}).entries) {
          _replacements[e.key as String] = e.value as String;
        }
        for (final e in ((j['downloads'] as Map?) ?? const {}).entries) {
          if (e.value is Map) _pending[e.key as String] = (e.value as Map).cast<String, dynamic>();
        }
      }
    } catch (_) {
      // A damaged file is ignored; defaults apply.
    }
    if (!hadLanguage) {
      language = catalogLanguageFor(
        _phoneLanguage ?? ui.PlatformDispatcher.instance.locale.languageCode,
      );
    }
    _settingsRestored = true;
    _restorePending();
    notifyListeners();
  }

  /// The last write of browse.json; each write waits for the one before, so they land in the order they were asked for (an
  /// older state never overwrites a newer one).
  Future<void> _saving = Future<void>.value();

  /// Ends when every write of browse.json asked for so far is on disk (tests).
  @visibleForTesting
  Future<void> get saved => _saving;

  Future<void> _save() {
    final fs = _fs;
    if (fs == null) return _saving;
    final String text;
    try {
      text = jsonEncode({
        'language': language,
        'replacements': _replacements,
        'downloads': _pending,
      });
    } catch (_) {
      return _saving;
    }
    return _saving = _saving.then((_) async {
      try {
        await fs.writeStringAtomic(AppRoot.support, _name, text);
      } catch (_) {}
    });
  }

  // ---- the catalogue

  List<CatalogCategory> categories = const [];
  List<CatalogLanguage> languages = const [];
  String query = '';
  String? category;
  String? tag;
  final List<CatalogEntry> entries = [];
  int total = 0;
  bool loading = false;
  String? catalogError;
  int _generation = 0;
  bool _facetsLoaded = false;

  /// Reads the categories and languages once.
  Future<void> loadFacets() async {
    if (_facetsLoaded) return;
    try {
      final r = await Future.wait([catalog.categories(), catalog.languages()]);
      categories = r[0] as List<CatalogCategory>;
      languages = r[1] as List<CatalogLanguage>;
      _facetsLoaded = true;
      notifyListeners();
    } on CatalogException catch (e) {
      catalogError = e.message;
      notifyListeners();
    }
  }

  /// Changes what is shown and reads the first page again. Pass [clearCategory] to remove the category.
  Future<void> setFilter({
    String? query,
    String? category,
    bool clearCategory = false,
    String? tag,
    bool clearTag = false,
    String? language,
  }) async {
    if (query != null) this.query = query;
    if (category != null) this.category = category;
    if (clearCategory) this.category = null;
    if (tag != null) this.tag = tag;
    if (clearTag) this.tag = null;
    if (language != null) {
      this.language = language;
      await _save();
    }
    await loadFirstPage();
  }

  /// How many catalogue entries were read so far (the list can hold fewer: see [inLanguage]).
  int _fetched = 0;

  /// An entry for the chosen language. Kiwix's `lang` filter also returns collections tagged with several languages that include
  /// it. A pair ("eng,jpn" for the Japanese Stack Overflow, whose pages are Japanese) is mostly the other language, so it is left
  /// out; a truly multi-language collection (three or more languages, or "mul": the TED collections, "eng,ara,spa,fra,...") has
  /// the chosen language among many and is listed. Everything stays under All languages.
  bool inLanguage(CatalogEntry e) {
    if (language.isEmpty || e.language.isEmpty) return true;
    final codes = [for (final c in e.language.split(',')) if (c.trim().isNotEmpty) c.trim()];
    if (codes.contains('mul')) return true;
    if (!codes.contains(language)) return false;
    return codes.length == 1 || codes.length >= 3;
  }

  Future<void> loadFirstPage() async {
    final gen = ++_generation;
    entries.clear();
    _fetched = 0;
    total = 0;
    loading = true;
    catalogError = null;
    notifyListeners();
    try {
      final p = await catalog.entries(
        query: query,
        language: language,
        category: category,
        tag: tag,
      );
      if (gen != _generation) return;
      _fetched += p.entries.length;
      entries.addAll(p.entries.where(inLanguage));
      total = p.total;
    } on CatalogException catch (e) {
      if (gen != _generation) return;
      catalogError = e.message;
    } finally {
      if (gen == _generation) {
        loading = false;
        notifyListeners();
      }
    }
  }

  bool get hasMore => _fetched > 0 && _fetched < total;

  Future<void> loadMore() async {
    if (loading || !hasMore) return;
    final gen = _generation;
    loading = true;
    notifyListeners();
    try {
      final p = await catalog.entries(
        query: query,
        language: language,
        category: category,
        tag: tag,
        start: _fetched,
      );
      if (gen != _generation) return;
      _fetched += p.entries.length;
      entries.addAll(p.entries.where(inLanguage));
      total = p.total;
    } on CatalogException catch (e) {
      if (gen == _generation) catalogError = e.message;
    } finally {
      if (gen == _generation) {
        loading = false;
        notifyListeners();
      }
    }
  }

  // ---- what is installed

  /// The installed ZIM that is this entry (same name and variant, any release), or null.
  ZimFile? installedFor(CatalogEntry e) {
    for (final z in sources.zims) {
      final o = sources.originOf(z);
      if (o != null && o.name == e.name && o.flavour == e.flavour) return z;
    }
    return null;
  }

  // ---- updates

  /// Newer releases of installed ZIMs, by the installed file's path.
  final Map<String, CatalogEntry> updates = {};
  bool checkingUpdates = false;
  String? updateError;

  DateTime? lastUpdateCheck;

  /// Get icon from source: the catalogue's picture for [z] again (its catalogue entry is found by the saved record, then fetched and
  /// saved as `.icon.png`); else, or if that fails, the ZIM's own icon is read again. A picture the person chose is replaced only by
  /// the catalogue's, never by the ZIM's own. True when the row now shows a picture that came from the source; false keeps what it had
  /// (a letter, or the saved picture).
  Future<bool> getIconFromSource(ZimFile z) async {
    final o = sources.originOf(z);
    if (o != null) {
      try {
        final list = (await catalog.entries(name: o.name, count: 30)).entries;
        CatalogEntry? entry;
        for (final e in list) {
          if (o.catalogId.isNotEmpty && e.id == o.catalogId) {
            entry = e;
            break;
          }
        }
        entry ??= list.where((e) => e.flavour == o.flavour && e.release == o.release).firstOrNull;
        entry ??= list.where((e) => e.flavour == o.flavour).firstOrNull;
        final url = entry?.iconUrl;
        if (url != null) {
          final png = await _iconFetch(url);
          if (png != null && png.isNotEmpty) {
            if (device case final host?) {
              await host.icons.save('zim', z.fileName, png);
            } else {
              await sources.saveIcon(z, png);
            }
            return true;
          }
        }
      } on CatalogException catch (e) {
        logInfo('Get icon: catalogue not reached (${e.message})', detail: z.path);
      } catch (e) {
        logError('Get icon', error: e);
      }
    }
    if (device case final host?) {
      try {
        return await host.icons.refreshIllustration(z.fileName, () => sources.illustrationBytes(z));
      } catch (_) {
        return false;
      }
    }
    final own = await sources.refreshIllustration(z);
    return own && !sources.hasSavedIcon(z);
  }

  /// Asks the catalogue whether a newer dated release exists for each installed ZIM (same name and variant). An update check is small
  /// and uses any connection.
  Future<void> checkUpdates() => _updateCheck ??= _checkUpdates().whenComplete(() => _updateCheck = null);

  Future<void>? _updateCheck;
  Future<void>? _maintenance;
  Timer? _updateTimer;
  bool _disposed = false;
  static const _checkEvery = Duration(hours: 6);

  /// The app calls this after settings, sources and saved transfers have been restored.
  void startInstalledUpdates() {
    if (_disposed || _updateTimer != null) return;
    _updateTimer = Timer.periodic(_checkEvery, (_) => unawaited(maintainInstalled()));
    _policyChanged();
  }

  /// Update only the same catalogue source and edition variant the person installed.
  /// An imported archive without a saved origin can still be updated explicitly.
  Future<void> maintainInstalled() => _maintenance ??= _maintainInstalled().whenComplete(() => _maintenance = null);

  Future<bool> _allowedForUpdates() async {
    if (_disposed) return false;
    final rule = policy;
    if (rule == null) return true;
    final connection = await rule.probe.current();
    return !_disposed && connection != ConnectionKind.none &&
        (connection != ConnectionKind.mobile || rule.settings.mobileForDownloads);
  }

  Future<void> _maintainInstalled() async {
    try {
      if (sources.zims.isEmpty || !await _allowedForUpdates()) return;
      await _adopting;
      final last = lastUpdateCheck;
      if (last == null || DateTime.now().difference(last) >= _checkEvery) await checkUpdates();
      final host = device;
      if (_disposed || updates.isEmpty) return;
      if (host != null) {
        await host.refresh();
        if (host.problem != null) return;
      }
      for (final z in List.of(sources.zims)) {
        try {
          await _updateIfChosen(z);
        } catch (e) {
          logInfo('Installed library update deferred', detail: '${z.fileName}: $e');
        }
      }
    } catch (e) {
      logInfo('Installed library update deferred', detail: '$e');
    }
  }

  Future<void> _updateIfChosen(ZimFile z) async {
    final host = device;
    final entry = updates[z.path];
    if (entry == null || entry.size <= 0 || !await _allowedForUpdates()) return;
    // A matching filename alone does not enroll an imported copy in catalogue replacements.
    final ZimOrigin? origin;
    if (host == null) {
      origin = sources.originOf(z);
    } else {
      final side = await host.fs.readString(AppRoot.docs, 'zims/${z.fileName}.origin.json');
      origin = side == null ? null : ZimOrigin.fromJson((jsonDecode(side) as Map).cast<String, dynamic>());
    }
    if (origin == null || origin.catalogId.isEmpty || !origin.isOlderThan(entry)) return;
    if (sources.zims.any((other) => other.fileName == entry.fileName) ||
        !sources.zims.any((current) => current.path == z.path)) {
      return;
    }
    // A pause or failure for this variant belongs to its owner, including an earlier release.
    if (transfers.values.any((t) => t.entry.name == entry.name && t.entry.flavour == entry.flavour) ||
        host?.jobs.any((j) {
          final from = ZimOrigin.fromFileName(j.name);
          return (j.active || j.paused || j.failed) &&
              (j.url == entry.downloadUrl.toString() || (from?.name == entry.name && from?.flavour == entry.flavour));
        }) == true) {
      return;
    }
    final dir = sources.zimsDir;
    final usable = host != null ? host.spaceForDialog.usable : dir == null ? null : downloader.freeSpace(dir.path);
    final reserved = host?.stillToDownload ??
        transfers.values.fold<int>(0, (sum, t) => sum + (t.total - t.done).clamp(0, t.total));
    if (usable == null || usable - reserved < entry.size + downloadMargin(entry.size)) return;
    await download(entry, replaces: z);
  }

  /// The longest one question to the catalogue may take before the check says so.
  static const Duration _updateCheckTimeout = Duration(seconds: 25);

  Future<void> _checkUpdates() async {
    checkingUpdates = true;
    updateError = null;
    notifyListeners();
    try {
      final found = <String, CatalogEntry>{};
      final seen = <String, List<CatalogEntry>>{};
      for (final z in List.of(sources.zims)) {
        if (_disposed) return;
        final o = sources.originOf(z);
        if (o == null) continue;
        if (!seen.containsKey(o.name)) {
          try {
            seen[o.name] = (await catalog.entries(name: o.name, count: 20)
                .timeout(_updateCheckTimeout, onTimeout: () => throw const CatalogException('The Kiwix library took too long to answer.'))).entries;
          } on CatalogException catch (e) {
            seen[o.name] = [];
            updateError = e.message;
          } catch (e) {
            seen[o.name] = [];
            updateError = 'The library could not be read.';
            logInfo('Could not check for a library update', detail: '${o.name}: $e');
          }
        }
        CatalogEntry? best;
        for (final e in seen[o.name]!) {
          if (o.isOlderThan(e) && (best == null || e.release.compareTo(best.release) > 0)) best = e;
        }
        if (best != null) found[z.path] = best;
      }
      updates
        ..clear()
        ..addAll(found);
      if (updateError == null) lastUpdateCheck = DateTime.now();
    } on CatalogException catch (e) {
      updateError = e.message;
    } catch (e) {
      // Anything else still ends in words for the person, never in silence.
      logError('Check for updates', error: e);
      updateError = 'The library could not be read.';
    } finally {
      checkingUpdates = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// Downloads the newer release; the old file stays until the new one is indexed.
  Future<void> update(ZimFile z) async {
    final e = updates[z.path];
    if (e == null) return;
    await download(e, replaces: z);
  }

  // ---- downloads

  final Map<String, ZimTransfer> transfers = {};

  /// The downloads not finished, kept in browse.json (entry, and the ZIM an update replaces), so one stopped by a crash, a
  /// force stop or the system comes back on the next start as a paused download with its partial file: Resume carries on.
  final Map<String, Map<String, dynamic>> _pending = {};
  bool _settingsRestored = false;
  bool _restored = false;
  Future<void>? _adopting;

  /// The partial files of the downloads that can be carried on: Storage never offers them as leftovers to clean up. With them
  /// the partial files with no record that may still be (see [_adoptOrphans]).
  Set<String> get resumableParts => sources.zimsDir == null
      ? const {}
      : {for (final t in transfers.values) '${sources.partialDir.path}/${t.entry.fileName}.part', ..._orphans};

  /// Partial files with no record, not matched to the catalogue yet (it could not be reached): kept, tried again next start.
  final Set<String> _orphans = {};

  /// Brings back the downloads a stopped app left (once the ZIMs folder is known): each whose partial file is still there is a
  /// paused download at its size so far; one whose file is gone is forgotten.
  void _restorePending() {
    if (!_settingsRestored || _restored || sources.zimsDir == null) return;
    _restored = true;
    var changed = false;
    for (final e in _pending.entries.toList()) {
      try {
        final entry = CatalogEntry.fromJson((e.value['entry'] as Map).cast<String, dynamic>());
        final part = File('${sources.partialDir.path}/${entry.fileName}.part');
        final hasPart = part.existsSync();
        final policyWait = e.value['policy_wait'] == true;
        if (!hasPart && !policyWait && e.value['paused'] != true) {
          _pending.remove(e.key);
          changed = true;
          continue;
        }
        if (transfers.containsKey(entry.id)) continue;
        final replacesPath = e.value['replaces'] as String?;
        final replaces = replacesPath == null ? null : sources.zims.where((z) => z.path == replacesPath).firstOrNull;
        transfers[entry.id] = ZimTransfer(entry, replaces: replaces)
          ..phase = policyWait && (replacesPath == null || replaces != null) ? TransferPhase.blockedByMobileData : TransferPhase.paused
          ..done = hasPart ? part.lengthSync() : 0
          ..total = entry.size;
      } catch (_) {
        _pending.remove(e.key);
        changed = true;
      }
    }
    if (changed) unawaited(_save());
    notifyListeners();
    _adopting = _adoptOrphans();
  }

  /// Partial ZIM files with no download record (stopped by a crash in a build that did not keep one) are adopted: a file named
  /// as Kiwix names its files ({name}_{flavour}_{YYYY-MM}.zim) is looked up in the catalogue by that name, and the entry of
  /// exactly that file comes back as a paused download at the file's size; Resume carries on from there. A file the catalogue
  /// no longer has (or not a Kiwix name) is a leftover for Storage's clean-up; while the catalogue cannot be reached it is kept.
  Future<void> _adoptOrphans() async {
    final Directory dir;
    final List<File> parts;
    try {
      dir = sources.partialDir;
      final known = {for (final t in transfers.values) '${t.entry.fileName}.part'};
      parts = await inventoryFileWorker.run((dir.path, known), _orphanParts);
    } catch (_) {
      return;
    }
    if (parts.isEmpty) return;
    _orphans.addAll([for (final f in parts) f.path]);
    final byName = <String, List<CatalogEntry>>{};
    for (final f in parts) {
      final fileName = f.uri.pathSegments.last.substring(0, f.uri.pathSegments.last.length - '.part'.length);
      final o = ZimOrigin.fromFileName(fileName);
      if (o == null) {
        _orphans.remove(f.path);
        continue;
      }
      try {
        final list = byName[o.name] ??= (await catalog.entries(name: o.name, count: 30)).entries;
        final e = list.where((e) => e.fileName == fileName).firstOrNull;
        _orphans.remove(f.path);
        if (e == null || transfers.containsKey(e.id) || !f.existsSync()) continue;
        final installed = installedFor(e);
        final o2 = installed == null ? null : sources.originOf(installed);
        // the same release is already on the device: a leftover
        if (installed != null && (o2 == null || o2.release.compareTo(e.release) >= 0)) continue;
        transfers[e.id] = ZimTransfer(e, replaces: installed)
          ..phase = TransferPhase.paused
          ..done = f.lengthSync()
          ..total = e.size;
        _remember(e, installed);
        logInfo('Adopted the partial download ${e.title}: ${mbOf(f.lengthSync())} of ${mbOf(e.size)} MB');
      } on CatalogException catch (e) {
        logInfo('A partial download is not matched yet (catalog: ${e.message}); kept', detail: fileName);
      } catch (e) {
        logError('A partial download is not matched yet; kept', error: e, detail: fileName);
      }
    }
    notifyListeners();
  }

  static List<File> _orphanParts((String, Set<String>) input) {
    final (path, known) = input;
    final dir = Directory(path);
    return dir.existsSync() ? [
      for (final f in dir.listSync(followLinks: false).whereType<File>())
        if (f.path.toLowerCase().endsWith('.zim.part') && !known.contains(f.uri.pathSegments.last)) f,
    ] : const [];
  }

  void _remember(CatalogEntry entry, ZimFile? replaces) {
    _pending[entry.id] = {'entry': entry.toJson(), 'replaces': ?replaces?.path};
    unawaited(_save());
  }

  /// While a download runs, its rows are drawn again every second even when no bytes come (a slow or stalled server sends
  /// nothing for seconds): the speed and time left keep up instead of the row freezing at "1.7 of 73 MB".
  Timer? _rowTicker;

  void _tickRows() {
    _rowTicker ??= Timer.periodic(const Duration(seconds: 1), (_) {
      final running = [for (final t in transfers.values) if (t.phase == TransferPhase.downloading) t];
      if (running.isEmpty) {
        _rowTicker?.cancel();
        _rowTicker = null;
        return;
      }
      for (final t in running) {
        DlMeter.speed('zim:${t.entry.id}', t.done);
      }
      notifyListeners();
    });
  }

  /// Drops the record of a download; the returned future ends when browse.json says so.
  Future<void> _forget(String id) => _pending.remove(id) != null ? _save() : _saving;

  /// How many downloads of each entry have been started, so a cancel can tell that a new one has taken over the file.
  final Map<String, int> _starts = {};

  /// The download loop of each entry that last ran.
  final Map<String, Future<void>> _loops = {};

  /// Downloads [entry]. With [replaces] it is an update: the old ZIM goes only after the new one is ready.
  Future<void> download(
    CatalogEntry entry, {
    ZimFile? replaces,
    bool allowMobile = false,
  }) async {
    final onDevice = device;
    if (onDevice != null) {
      // The device downloads it and puts it in place, with the tab open or not. An update is finished by [_onSources] once the new
      // file is ready, as on a phone.
      if (replaces != null) {
        _replacements[entry.fileName] = replaces.path;
        await _save();
      }
      await onDevice.downloadZim(entry);
      updates.remove(replaces?.path);
      notifyListeners();
      return;
    }
    final existing = transfers[entry.id];
    if (existing != null &&
        existing.phase != TransferPhase.failed &&
        existing.phase != TransferPhase.paused &&
        existing.phase != TransferPhase.blockedByMobileData) {
      return;
    }
    final t = ZimTransfer(entry, replaces: replaces, allowMobile: allowMobile)..total = entry.size;
    transfers[entry.id] = t;
    _starts[entry.id] = (_starts[entry.id] ?? 0) + 1;
    _remember(entry, replaces);
    notifyListeners();
    final started = DateTime.now();
    final previous = _loops[entry.id];
    final loop = Completer<void>();
    _loops[entry.id] = t.loop = loop.future;
    try {
      final blocked = !allowMobile && policy != null && await policy!.blocksDownload();
      if (transfers[entry.id] != t || t.phase != TransferPhase.starting) return;
      if (blocked) {
        _waitForConnection(t);
        return;
      }
      final token = t.token = CancelToken();
      final part = File('${sources.partialDir.path}/${entry.fileName}.part');
      // A cancelled download of this entry may still be closing the file.
      if (previous != null) await previous;
      final from = part.existsSync() ? part.lengthSync() : 0;
      logInfo('Download ${from > 0 ? 'resumes' : 'starts'}: ${entry.title} (${mbOf(from)} of ${mbOf(entry.size)} MB)', detail: entry.downloadUrl.toString(), job: 'download/${entry.id}');
      await part.parent.create(recursive: true);
      if (transfers[entry.id] != t || t.phase != TransferPhase.starting) return;
      t.phase = TransferPhase.downloading;
      notifyListeners();
      final r = await downloader.download(
        url: entry.downloadUrl,
        part: part,
        sha256Url: entry.sha256Url,
        md5Url: entry.md5Url,
        cancel: token,
        onProgress: (d, tot) {
          t.done = d;
          t.total = tot;
          // The speed is measured from the download's own reports (every quarter second), not only when a row happens to be on
          // screen, so a row opened later shows its speed and time left at once.
          DlMeter.speed('zim:${entry.id}', d);
          _tickRows();
          notifyListeners();
        },
        onVerifying: () {
          t.phase = TransferPhase.verifying;
          notifyListeners();
        },
      );
      t.phase = TransferPhase.adding;
      notifyListeners();
      Uint8List? icon;
      if (entry.iconUrl != null) icon = await _iconFetch(entry.iconUrl!);
      if (replaces != null) {
        _replacements[entry.fileName] = replaces.path;
        await _save();
      }
      await sources.installDownloaded(
        r.file,
        entry: entry,
        icon: icon,
        fileName: entry.fileName,
      );
      if (transfers[entry.id] == t) transfers.remove(entry.id);
      final secs = DateTime.now().difference(started).inSeconds;
      logInfo('Download done: ${entry.title} (${mbOf(entry.size)} MB in $secs s${secs > 0 ? ', ${((entry.size - from) / secs / (1 << 20)).toStringAsFixed(1)} MB/s' : ''})', job: 'download/${entry.id}');
      final forgotten = _forget(entry.id);
      updates.remove(replaces?.path);
      notifyListeners();
      _onSources();
      // A finished download returns once its record is gone from browse.json, not while that write is still going.
      await forgotten;
    } on DownloadException catch (e) {
      if (e.code == 'cancelled') {
        // Only this transfer: a new download of the entry may already be in its place. A paused one stays, to resume.
        if (transfers[entry.id] == t && t.phase != TransferPhase.paused && t.phase != TransferPhase.blockedByMobileData) transfers.remove(entry.id);
      } else {
        t.phase = TransferPhase.failed;
        t.error = e.message;
        logError('Download failed: ${entry.title} (${e.code}, at ${mbOf(t.done)} MB)', error: e.message, job: 'download/${entry.id}');
      }
      notifyListeners();
    } catch (e) {
      t.phase = TransferPhase.failed;
      t.error = 'Could not finish the download: $e';
      logError('Download failed: ${entry.title}', error: e, job: 'download/${entry.id}');
      notifyListeners();
    } finally {
      loop.complete();
      if (_loops[entry.id] == loop.future) _loops.remove(entry.id);
    }
  }

  /// Pauses a download: it stops and keeps the partly downloaded file; [resume] continues it.
  void pause(CatalogEntry entry) {
    final onDevice = device;
    if (onDevice != null) {
      // In a browser the device runs the download; it keeps the part and Resume continues it.
      final j = onDevice.jobForUrl(entry.downloadUrl.toString());
      if (j != null && j.active) unawaited(onDevice.pauseJob(j));
      return;
    }
    final t = transfers[entry.id];
    if (t == null || (t.phase != TransferPhase.downloading && t.phase != TransferPhase.starting)) return;
    t.phase = TransferPhase.paused;
    _pending[entry.id]?['paused'] = true;
    unawaited(_save());
    logInfo('Download paused: ${entry.title} at ${mbOf(t.done)} of ${mbOf(t.total)} MB', job: 'download/${entry.id}');
    // resumed later, the speed is measured afresh (not across the pause)
    DlMeter.reset('zim:${entry.id}');
    t.token?.cancel();
    notifyListeners();
  }

  /// Continues a paused download from where it stopped.
  Future<void> resume(CatalogEntry entry) async {
    final onDevice = device;
    if (onDevice != null) {
      final j = onDevice.jobForUrl(entry.downloadUrl.toString());
      if (j != null && j.paused) await onDevice.resumeJob(j);
      return;
    }
    final t = transfers[entry.id];
    if (t == null || t.phase != TransferPhase.paused) return;
    // The paused loop closes the file first; the new one waits for it and continues the file (on mobile data with mobile data
    // downloads off, it waits for Wi-Fi).
    await download(entry, replaces: t.replaces);
  }

  /// Stops a download and throws away the partly downloaded file.
  Future<void> cancel(CatalogEntry entry) async {
    final onDevice = device;
    if (onDevice != null) {
      final j = onDevice.jobForUrl(entry.downloadUrl.toString());
      if (j != null) await onDevice.cancelJob(j);
      return;
    }
    final t = transfers[entry.id];
    if (t == null) return;
    t.token?.cancel();
    transfers.remove(entry.id);
    logInfo('Download canceled: ${entry.title}', job: 'download/${entry.id}');
    final forgotten = _forget(entry.id);
    notifyListeners();
    final started = _starts[entry.id];
    // The download loop notices the cancel and closes the file. The file goes once it has, and only if no new download of
    // this entry was started meanwhile (that one continues the file).
    await t.loop;
    await forgotten;
    if (_starts[entry.id] != started) return;
    try {
      final part = File('${sources.partialDir.path}/${entry.fileName}.part');
      if (part.existsSync()) part.deleteSync();
    } catch (_) {}
  }

  void dismissFailure(CatalogEntry entry) {
    final t = transfers[entry.id];
    if (t != null && t.phase == TransferPhase.failed) {
      transfers.remove(entry.id);
      notifyListeners();
    }
  }

  // ---- finishing an update

  bool _removing = false;

  /// An update is finished when the new ZIM's index is ready: then the old file and its index are removed.
  void _onSources() {
    _restorePending();
    if (_replacements.isEmpty || _removing) return;
    final done = <String>[];
    final toRemove = <ZimFile>[];
    for (final e in _replacements.entries.toList()) {
      final fresh = sources.zims.where((z) => z.fileName == e.key).firstOrNull;
      if (fresh == null) {
        // The replacement can still be downloading on the server or waiting for a rescan.
        if (!sources.zims.any((z) => z.path == e.value) && sources.zims.isNotEmpty) done.add(e.key);
        continue;
      }
      if (sources.isReadyPath(fresh.path)) {
        final old = sources.zims.where((z) => z.path == e.value).firstOrNull;
        if (old != null && old.path != fresh.path) toRemove.add(old);
        done.add(e.key);
      }
    }
    if (done.isEmpty) return;
    _removing = true;
    () async {
      try {
        for (final z in toRemove) {
          await sources.remove(z, groupDelete: false);
        }
        for (final k in done) {
          _replacements.remove(k);
        }
        await _save();
      } finally {
        _removing = false;
      }
    }();
  }

  /// Whether this ZIM is the old half of an update that is waiting for the new one to be indexed.
  bool isBeingReplaced(ZimFile z) => _replacements.containsValue(z.path);

  @override
  void dispose() {
    _disposed = true;
    _updateTimer?.cancel();
    _rowTicker?.cancel();
    device?.removeListener(notifyListeners);
    _net?.cancel();
    policy?.settings.removeListener(_policyChanged);
    sources.removeListener(_onSources);
    for (final t in transfers.values) {
      t.token?.cancel();
    }
    super.dispose();
  }
}

Future<Uint8List?> _fetchIcon(Uri url) async {
  try {
    return Uint8List.fromList(await fetchBytes(url, maxBytes: 512 * 1024, httpsOnly: false, timeout: const Duration(seconds: 15), scope: FetchScope.user));
  } catch (_) {
    return null;
  }
}
