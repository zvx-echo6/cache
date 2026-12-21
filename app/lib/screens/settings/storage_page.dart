import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show MatrixUtils, RenderAbstractViewport;
import 'package:cache_search/cache_search.dart' show CacheSearchException;
import '../../platform/app_recording_base.dart';
import 'package:share_plus/share_plus.dart';

import '../../browse/web/device_api.dart' show DeviceException;
import '../../desktop/desktop.dart';
import '../../desktop/fact_table.dart';
import '../../linux_ui.dart';
import '../../platform/app_log.dart';
import '../../platform/app_log_io.dart' show appLogSize, shareAppLog;
import '../../platform/owner_check.dart';
import '../../settings/app_settings.dart';
import '../../settings/data_kinds.dart';
import '../../settings/recently_deleted.dart';
import '../../settings/retention.dart';
import '../../settings/storage_usage.dart';
import '../../theme.dart';
import '../../platform/server_log.dart';
import '../../platform/share_or_copy.dart' show shareTextOrCopy;
import '../../video/format.dart';
import 'deps.dart';
import 'widgets.dart';

/// Opens the existing Storage page at a held item, from anywhere Sharing is shown.
void Function(BuildContext context, String itemKey)? openRecentlyDeleted;

/// Settings > Storage: what Cache uses and what is free, Clean up, the mobile-data switch for big downloads, the space always kept
/// for the phone (information, not a setting), and one row per kind that opens a list to remove items from.
class StoragePage extends StatefulWidget {
  const StoragePage({super.key, required this.deps, this.itemKey});

  final SettingsDeps deps;
  final String? itemKey;

  @override
  State<StoragePage> createState() => _StoragePageState();
}

class _StoragePageState extends State<StoragePage> {
  SettingsDeps get d => widget.deps;
  StorageUsage get u => d.hub.storage;
  RecentlyDeleted? get _deleted => u.recentlyDeleted;
  bool _cleaning = false;
  bool _freeing = false;
  bool _savingRetention = false;
  final _restoring = <String>{};
  final _restoreErrors = <String, String>{};
  final _failedItems = <String, RecentlyDeletedItem>{};
  RecentlyDeletedItem? _restoredWithLaterEdit;
  bool _restoredLaterEdit = false;
  bool _restoredLocally = false;
  final _recoveryHeading = GlobalKey();
  final _focusRow = GlobalKey();
  final _earlyExpiryNote = GlobalKey();
  bool _focusLoaded = false;
  bool _focusScheduled = false;
  bool _focusMissing = false;
  int _earlyFileExpiryCount = 0;
  bool _earlyFileExpiryShown = false;
  bool _earlyExpiryCheckScheduled = false;
  String? _highlightedItem;
  Timer? _highlightTimer;

  @override
  void initState() {
    super.initState();
    u.measure();
    final deleted = _deleted;
    if (deleted != null) unawaited(_loadEarlyFileExpiry(deleted));
    if (deleted?.hosted == true) {
      unawaited(d.hub.settings.reload().catchError((Object error) {
        logError('Storage retention could not be refreshed', error: error);
      }));
      deleted!.resume();
    }
    if (widget.itemKey != null) {
      unawaited(_loadFocus(deleted));
    } else if (deleted?.hosted != true) {
      deleted?.refresh();
    }
  }

  Future<void> _loadFocus(RecentlyDeleted? deleted) async {
    await deleted?.refresh();
    if (mounted) setState(() => _focusLoaded = true);
  }

  Future<void> _loadEarlyFileExpiry(RecentlyDeleted deleted) async {
    final count = await deleted.earlyFileExpiryCount();
    if (mounted && count > 0) setState(() => _earlyFileExpiryCount = count);
  }

  void _checkEarlyExpiryVisibility() {
    if (_earlyFileExpiryCount == 0 || _earlyFileExpiryShown || _earlyExpiryCheckScheduled) return;
    _earlyExpiryCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _earlyExpiryCheckScheduled = false;
      final noticeContext = _earlyExpiryNote.currentContext;
      if (!mounted || noticeContext == null || ModalRoute.of(noticeContext)?.isCurrent == false) return;
      final notice = noticeContext.findRenderObject();
      if (notice == null || !notice.attached) return;
      final viewport = RenderAbstractViewport.maybeOf(notice);
      if (viewport == null) return;
      final bounds = MatrixUtils.transformRect(notice.getTransformTo(viewport), notice.paintBounds);
      if (!viewport.paintBounds.overlaps(bounds)) return;
      _earlyFileExpiryShown = true;
      final deleted = _deleted;
      if (deleted != null) unawaited(deleted.markEarlyFileExpirySeen());
    });
  }

  void _focusRecovery(RecentlyDeleted? deleted) {
    final key = widget.itemKey;
    if (key == null || !_focusLoaded || _focusScheduled || deleted?.unavailable == true) return;
    _focusScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final row = deleted != null && deleted.items.any((item) => item.key == key && item.expiresAt.isAfter(deleted.now()))
          ? _focusRow.currentContext : null;
      final target = row ?? _recoveryHeading.currentContext;
      setState(() {
        _focusMissing = row == null;
        _highlightedItem = row == null ? null : key;
      });
      if (target != null) {
        unawaited(Scrollable.ensureVisible(target, alignment: 0.18, duration: const Duration(milliseconds: 300), curve: Curves.easeOut));
      }
      if (row != null) {
        _highlightTimer = Timer(const Duration(seconds: 3), () {
          if (mounted) setState(() => _highlightedItem = null);
        });
      }
    });
  }

  @override
  void dispose() {
    _highlightTimer?.cancel();
    if (_deleted?.hosted == true) _deleted?.pause();
    super.dispose();
  }

  /// A list was opened to delete from: measure again when it closes.
  Future<void> _open(Widget page) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
    if (mounted) u.measure();
  }

  Future<void> _cleanUp() async {
    if (u.busy()) {
      say(context, 'Wait for the downloads to finish, then clean up.');
      return;
    }
    setState(() => _cleaning = true);
    try {
      final freed = await u.cleanUp();
      if (!mounted) return;
      final result = freed > 0 ? 'Freed ${formatBytes(freed)}' : 'Clean up finished';
      say(context, u.cleanupRecoveryWarning
          ? '$result\nSome recently deleted items could not be removed. Clean up will retry.'
          : result);
    } catch (error) {
      if (mounted) {
        say(context, error is DeviceException && error.status == 409
            ? 'Wait for the downloads to finish, then clean up.'
            : 'Clean up could not finish. Try again.');
      }
    } finally {
      if (mounted) setState(() => _cleaning = false);
    }
  }

  Future<void> _retention(DeletedItemRetention value) async {
    setState(() => _savingRetention = true);
    try {
      await d.hub.settings.setDeletedItemRetention(value);
    } catch (_) {
      if (mounted) say(context, 'Could not save the retention setting.');
    } finally {
      if (mounted) setState(() => _savingRetention = false);
    }
  }

  Future<void> _restore(RecentlyDeletedItem item) async {
    setState(() {
      _restoring.add(item.key);
      _restoreErrors.remove(item.key);
      _failedItems.remove(item.key);
      _restoredWithLaterEdit = null;
      _restoredLaterEdit = false;
      _restoredLocally = false;
    });
    try {
      final result = await _deleted!.restore(item, askOwner: _confirmFileRestore);
      if (!mounted || result == null) return;
      if (result.laterEdit || result.restoredLocally) {
        setState(() {
          _restoredWithLaterEdit = item;
          _restoredLaterEdit = result.laterEdit;
          _restoredLocally = result.restoredLocally;
        });
      }
      unawaited(u.measure());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _failedItems[item.key] = item;
        _restoreErrors[item.key] = switch (e) {
          CacheSearchException(code: 'conflict') =>
            'A conflict prevented this item from being restored. Rename it, then restore again.',
          CacheSearchException(code: 'expired' || 'not_found') when !item.expiresAt.isAfter(_deleted!.now()) =>
            'That item is no longer in Recently deleted.',
          CacheSearchException(:final message) => message,
          _ => 'Could not restore this item. Try again.',
        };
      });
    } finally {
      if (mounted) setState(() => _restoring.remove(item.key));
    }
  }

  Future<OwnerProof?> _confirmFileRestore() async {
    if (!mounted) return null;
    final groups = d.hub.groups;
    final sharing = d.hub.sharing;
    return confirmSharingOwner(
      context,
      browser: sharing?.onServer ?? _deleted?.hosted == true,
      title: 'Restore and share again',
      action: 'restore this item to group sharing',
      lock: groups?.confirmLock,
      serverPassword: groups?.serverPassword,
      onNoLock: sharing?.groupWideningScreenLockAbsent,
    );
  }

  Future<void> _freeSpace() async {
    setState(() => _freeing = true);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Free the space now?'),
          content: const Text('This permanently deletes all recently deleted items. You will no longer be able to restore them.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Free the space now')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      try {
        await _deleted!.purge(expired: false);
        if (mounted) setState(_failedItems.clear);
      } finally {
        await u.measure();
      }
    } catch (_) {
      if (mounted) say(context, 'Some items could not be removed. Try again.');
    } finally {
      if (mounted) setState(() => _freeing = false);
    }
  }

  String _timeLeft(RecentlyDeletedItem item, DateTime now) {
    final time = item.expiresAt.difference(now);
    if (time <= Duration.zero) return 'Expired';
    if (time.inDays >= 1) return '${time.inDays} ${time.inDays == 1 ? 'day' : 'days'} left';
    if (time.inHours >= 1) return '${time.inHours} ${time.inHours == 1 ? 'hour' : 'hours'} left';
    if (time.inMinutes >= 1) return '${time.inMinutes} min left';
    return 'Less than a minute left';
  }

  String _displayTitle(RecentlyDeletedItem item) => item.title.trim().isEmpty
      ? 'Untitled ${item.kind.toLowerCase()}'
      : String.fromCharCodes(item.title.runes.take(100));

  Widget _recoverySection(RecentlyDeleted? deleted, AppSettings settings, bool desktop) {
    final heldItems = deleted?.items ?? const <RecentlyDeletedItem>[];
    final now = deleted?.now() ?? DateTime.now();
    final items = [
      for (final item in {..._failedItems, for (final item in heldItems) item.key: item}.values)
        if (item.key != widget.itemKey || item.expiresAt.isAfter(now)) item,
      ?_restoredWithLaterEdit,
    ]
      ..sort((a, b) => b.deletedAt.compareTo(a.deletedAt));
    _focusRecovery(deleted);
    final held = deleted?.heldBytes ?? 0;
    final next = heldItems.where((item) => item.expiresAt.isAfter(now)).fold<RecentlyDeletedItem?>(null, (earliest, item) =>
        earliest == null || item.expiresAt.isBefore(earliest.expiresAt) ? item : earliest);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        GroupLabel('Recently deleted', key: _recoveryHeading),
        if (_focusMissing) Semantics(liveRegion: true, child: const NoteText('That item is no longer in Recently deleted.')),
        if (_earlyFileExpiryCount > 0)
          NoteText(
            _earlyFileExpiryCount == 1
                ? '1 item was removed early to keep free space'
                : '$_earlyFileExpiryCount items were removed early to keep free space',
            key: _earlyExpiryNote,
          ),
        Wrap(
          spacing: 12, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('${formatBytes(held)} of used space held',
              semanticsLabel: 'About ${formatBytes(held)} held, included in space used by Cache'),
            RowButton(label: 'Free the space now', onPressed:
                heldItems.isEmpty || _freeing || _restoring.isNotEmpty || _cleaning ? null : _freeSpace),
          ],
        ),
        if (next != null) NoteText('Next expiry · ${_timeLeft(next, now)}'),
        const SizedBox(height: 8),
        const Text('Keep deleted items for'),
        SegmentedButton<DeletedItemRetention>(
          showSelectedIcon: false,
          segments: [
            for (final value in DeletedItemRetention.values) ButtonSegment(value: value, label: Text('${value.days} days')),
          ],
          selected: {settings.deletedItemRetention},
          onSelectionChanged: _savingRetention ? null : (selection) => _retention(selection.single),
        ),
        const NoteText('Applies to items deleted from now on.'),
        if (deleted?.unavailable == true) const NoteText('Could not read recently deleted items.'),
        if (items.isEmpty && deleted?.unavailable != true)
          NoteText(deleted != null && !deleted.loaded ? 'Loading recently deleted items…' : 'Nothing recently deleted.'),
        if (items.isNotEmpty)
          SettingsGroup(rows: [
            for (final item in items)
              if (item.key == _restoredWithLaterEdit?.key)
                Semantics(liveRegion: true, child: NoteText([
                  if (_restoredLaterEdit)
                    'Restored with the later edit from another device. The earlier version was kept as a copy.',
                  if (_restoredLocally) 'Restored on this device only${_restoredLaterEdit ? '.' : ''}',
                ].join(' ')))
              else
                KeyedSubtree(
                  key: item.key == widget.itemKey ? _focusRow : null,
                  child: SettingsRow(
                    key: ValueKey(item.key),
                    compact: desktop,
                    selected: item.key == _highlightedItem,
                    icon: switch (item.kind) {
                      'Book' => Icons.menu_book_outlined,
                      'Notebook' || 'Notebook file' => Icons.book_outlined,
                      'Saved place' => Icons.place_outlined,
                      'Map area' => Icons.map_outlined,
                      'Model' => Icons.memory,
                      'Video' => Icons.play_circle_outline,
                      'Chat' => Icons.chat_bubble_outline,
                      'Folder' => Icons.folder_outlined,
                      _ => Icons.description_outlined,
                    },
                    title: _displayTitle(item),
                    statusLines: null,
                    status: [
                      Part([
                        item.kind,
                        ?item.parent,
                        if (item.entryCount case final count?) '$count ${count == 1 ? 'entry' : 'entries'}',
                        _timeLeft(item, now),
                        'About ${formatBytes(item.bytes)}',
                      ].join(' · ')),
                      if (_restoreErrors[item.key] case final error?) Part(error),
                    ],
                    trailing: RowButton(
                      label: 'Restore', semanticLabel: 'Restore ${_displayTitle(item)}',
                      onPressed: _restoring.contains(item.key) || _freeing || _cleaning ? null : () => _restore(item),
                    ),
                  ),
                ),
          ]),
      ],
    );
  }

  /// One colour per kind for the bar; the rows carry the names, so the colour is never the only sign.
  List<Color> _colors(CacheTokens k) => [k.accent, k.ok, k.warning, k.primary, k.secondary];

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final s = d.hub.settings;
    return ListenableBuilder(
      listenable: Listenable.merge([u, s, _deleted]),
      builder: (context, _) {
        final kinds = u.kinds;
        final colors = _colors(k);
        final free = u.freeBytes;
        final clean = u.cleanupBytes;
        final desktop = isLinuxDesktop(context);
        // The Clean up and Kept free rows: on the desktop one card of flat 44-pixel rows, in the table's own row language.
        final rows = <Widget>[
                SettingsRow(
                  key: const ValueKey('clean-up'),
                  compact: desktop,
                  icon: Icons.cleaning_services_outlined,
                  title: clean > 0 ? 'Clean up · ${formatBytes(clean)}' : 'Clean up',
                  status: [Part([
                    if (clean > 0) 'Unfinished downloads, damaged files and temporary files',
                    if (u.hasDue) 'Expired recently deleted items or files awaiting removal',
                    if (clean == 0 && !u.hasDue) 'Nothing to clean up',
                  ].join(' · '))],
                  trailing: _cleaning
                      ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5))
                      : RowButton(label: 'Clean up', onPressed: (clean > 0 || u.hasDue) && !_freeing && _restoring.isEmpty ? _cleanUp : null),
                ),
                if (!linuxUi)
                  SwitchRow(
                  title: 'Mobile data downloads',
                  status: [Part(s.mobileForDownloads ? 'On: big downloads use mobile data too' : 'Off: big downloads wait for Wi-Fi')],
                  value: s.mobileForDownloads,
                  onChanged: s.setMobileForDownloads,
                ),
                SettingsRow(
                  key: const ValueKey('kept-free'),
                  compact: desktop,
                  icon: linuxUi ? Icons.dns_outlined : Icons.phone_android,
                  title: linuxUi ? 'Kept free on this computer' : 'Kept free for the device',
                  status: const [Part('10% of storage, 5 to 20 GB')],
                  trailing: Text(formatBytes(u.reserveBytes), style: TextStyle(fontSize: 14, color: k.secondary)),
                ),
              ];
        _checkEarlyExpiryVisibility();
        final page = SettingsPage(
          title: 'Storage',
          eager: widget.itemKey != null,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _Bar(
                  sizes: [for (final kind in kinds) u.bytesOf(kind.id)],
                  colors: colors, free: free ?? 0, heldFiles: _deleted?.heldFileBytes ?? 0,
                ),
                const SizedBox(height: 6),
                Text(
                  [
                    u.measured ? '${formatBytes(u.usedBytes)} used by Cache' : 'Measuring…',
                    free == null ? 'free space unknown' : '${formatBytes(free)} free on ${linuxUi ? 'this computer' : 'this device'}',
                  ].join(' · '),
                  key: const ValueKey('storage-line'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, color: k.secondary),
                ),
              ],
            ),
            if (desktop)
              Material(
                color: k.surface,
                borderRadius: BorderRadius.circular(14),
                clipBehavior: Clip.antiAlias,
                child: Column(children: [for (var i = 0; i < rows.length; i++) ...[if (i > 0) Divider(height: 1, color: k.secondary.withValues(alpha: 0.2)), rows[i]]]),
              )
            else
              SettingsGroup(rows: rows),
            if (!linuxUi) const NoteText('Weather and alerts always update, on any connection.'),
            _recoverySection(_deleted, s, desktop),
            // The Linux desktop shows the kinds as a table; every other window keeps the rows.
            if (isLinuxDesktop(context))
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const GroupLabel('What Cache stores'),
                  FactTable(
                    headers: const ['Kind', 'Items', 'Size'],
                    rows: [for (var i = 0; i < kinds.length; i++) _factRow(kinds[i], colors[i % colors.length])],
                  ),
                ],
              )
            else
              SettingsGroup(
                rows: [
                  for (var i = 0; i < kinds.length; i++) _kind(kinds[i], colors[i % colors.length]),
                ],
              ),
          ],
        );
        return NotificationListener<Notification>(
          onNotification: (notice) {
            if (notice is ScrollNotification || notice is ScrollMetricsNotification) _checkEarlyExpiryVisibility();
            return false;
          },
          child: page,
        );
      },
    );
  }

  FactRow _factRow(DataKind kind, Color color) {
    final k = context.t;
    final n = kind.count?.call();
    final list = kind.list;
    return FactRow(
      key: ValueKey('kind-${kind.id}'),
      leading: Stack(
        clipBehavior: Clip.none,
        children: [
          Icon(kind.icon, size: 22, color: k.secondary),
          Positioned(right: -3, bottom: -3, child: Container(width: 9, height: 9, decoration: BoxDecoration(color: color, shape: BoxShape.circle))),
        ],
      ),
      label: kind.label,
      items: n?.toString(),
      size: u.measured ? formatBytes(u.bytesOf(kind.id)) : 'Measuring…',
      onTap: list == null ? null : () => _open(list()),
    );
  }

  Widget _kind(DataKind kind, Color color) {
    final k = context.t;
    final n = kind.count?.call();
    final size = u.measured ? formatBytes(u.bytesOf(kind.id)) : 'Measuring…';
    final list = kind.list;
    return SettingsRow(
      key: ValueKey('kind-${kind.id}'),
      leading: Stack(
        clipBehavior: Clip.none,
        children: [
          Icon(kind.icon, size: 22, color: k.secondary),
          Positioned(right: -3, bottom: -3, child: Container(width: 9, height: 9, decoration: BoxDecoration(color: color, shape: BoxShape.circle))),
        ],
      ),
      title: kind.label,
      status: [Part(n == null ? size : '$n · $size')],
      onTap: list == null ? null : () => _open(list()),
    );
  }
}

/// The usage bar: each kind in its colour, then held files and free space.
class _Bar extends StatelessWidget {
  const _Bar({required this.sizes, required this.colors, required this.free, required this.heldFiles});

  final List<int> sizes;
  final List<Color> colors;
  final int free;
  final int heldFiles;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final total = sizes.fold<int>(heldFiles + free, (a, b) => a + b);
    final bar = ClipRRect(
      borderRadius: BorderRadius.circular(5),
      child: Container(
        height: 10,
        color: k.secondary.withValues(alpha: 0.3),
        child: Row(
          children: [
            for (var i = 0; i < sizes.length; i++)
              if (total > 0 && sizes[i] > 0)
                Flexible(
                  flex: (sizes[i] * 10000 / total).round().clamp(1, 10000),
                  child: Container(margin: const EdgeInsets.only(right: 2), color: colors[i % colors.length]),
                ),
            if (heldFiles > 0)
              Flexible(
                flex: (heldFiles * 10000 / total).round().clamp(1, 10000),
                child: Container(margin: const EdgeInsets.only(right: 2), color: k.text),
              ),
            Spacer(flex: total > 0 ? (free * 10000 ~/ total).clamp(1, 10000) : 1),
          ],
        ),
      ),
    );
    if (heldFiles == 0) return bar;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        bar,
        const SizedBox(height: 4),
        Row(
          children: [
            SizedBox.square(dimension: 8, child: ColoredBox(color: k.text)),
            const SizedBox(width: 6),
            Flexible(child: Text('Recently deleted files · ${formatBytes(heldFiles)}',
              style: TextStyle(fontSize: 12, color: k.secondary))),
          ],
        ),
      ],
    );
  }
}

/// Settings > Advanced (below the API keys row): how fast search indexes are made in the background (either way the work eases off
/// when the device warms up, the battery is low or the person is using Cache, and stops while the model writes an answer), Technical
/// recording, and Cache's own log: how much it keeps, Share log and Clear log. [top] is shown above them (the API keys row).
class IndexingSpeedPage extends StatefulWidget {
  const IndexingSpeedPage({super.key, required this.settings, this.log, this.serverLog, this.recording, this.top});

  /// Shown first on the page (the API keys row).
  final Widget? top;

  final AppSettings settings;
  final AppRecording? recording;

  /// The log (the app's own by default).
  final AppLog? log;


  /// In a browser: Cache Server's own log, which the log rows then use (a browser has no log file). Null on a phone.
  final ServerLog? serverLog;

  @override
  State<IndexingSpeedPage> createState() => _IndexingSpeedPageState();
}

String _technicalRecordingStatus(AppRecordingStatus status) {
  if (status.phase == AppRecordingPhase.unsupported) return 'Not available in this browser';
  final phase = switch (status.phase) {
    AppRecordingPhase.off => 'Off', AppRecordingPhase.busy => 'Working',
    AppRecordingPhase.recording => 'Recording', AppRecordingPhase.stillStopping => 'Still stopping',
    AppRecordingPhase.unsupported => 'Not available',
  };
  final failure = switch (status.failure) {
    AppRecordingFailure.none => null, AppRecordingFailure.capacity => 'Recording storage is protected',
    AppRecordingFailure.io => 'Recording storage unavailable',
    AppRecordingFailure.invalidData => 'Saved recording unavailable',
    AppRecordingFailure.unavailable => 'Recording unavailable',
    AppRecordingFailure.shareFailed => 'Could not share recording',
    AppRecordingFailure.saveFailed => 'Could not save recording',
  };
  return [phase, ?failure,
    if (status.phase == AppRecordingPhase.recording && !status.nativeAvailable) 'Native details unavailable',
    if (status.hasLoss) 'Some events omitted or not saved'].join(' · ');
}

class _IndexingSpeedPageState extends State<IndexingSpeedPage> {
  AppSettings get settings => widget.settings;
  late final ServerLog? _server = widget.serverLog ?? (linuxUi ? ServerLog() : null);

  @override
  void initState() {
    super.initState();
    _server?.refresh();
    widget.recording?.prepare();
  }

  Future<void> _shareServerLog(BuildContext context) async {
    final text = await _server!.text();
    if (!context.mounted) return;
    if (text == null) return say(context, "Couldn't read the log.");
    // The Copy and Download sheet (Download saves the text with the browser's own save); a browser with a share sheet uses that.
    await shareTextOrCopy(context, 'Cache Server log', text, (title, t) => SharePlus.instance.share(ShareParams(text: t, title: title)));
  }

  Future<void> _clearServerLog(BuildContext context) async {
    final ok = await _server!.clear();
    if (context.mounted) say(context, ok ? 'Log cleared' : "Couldn't clear the log.");
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final log = widget.log ?? appLog;
    final server = _server;
    final recording = widget.recording;
    return ListenableBuilder(
      listenable: Listenable.merge([settings, log, ?server, ?recording]),
      builder: (context, _) {
        final level = server?.level ?? log.level;
        Widget choice(String key, String title, String status, bool normal) => SettingsRow(
              key: ValueKey(key),
              title: title,
              status: [Part(status)],
              trailing: settings.indexingNormal == normal ? Icon(Icons.check, color: k.accent) : null,
              chevron: false,
              onTap: () => settings.setIndexingNormal(normal),
            );
        return SettingsPage(
          title: 'Advanced',
          children: [
            ?widget.top,
            SettingsGroup(
              label: 'Background indexing speed',
              rows: [
                choice('indexing-gentle', 'Gentle', linuxUi ? 'Leaves more time for other work' : 'Keeps the device cool and the battery longer', false),
                choice('indexing-normal', 'Normal', linuxUi ? 'Finishes sooner, uses more CPU' : 'Finishes sooner, uses more battery', true),
              ],
            ),
            if (recording != null) ...[
              SettingsGroup(
                label: 'Technical recording',
                rows: [
                  SettingsRow(
                    key: const ValueKey('technical-recording-start'),
                    title: 'Start recording',
                    status: [Part(_technicalRecordingStatus(recording.status))],
                    chevron: false,
                    onTap: recording.canStart ? recording.start : null,
                  ),
                  SettingsRow(
                    key: const ValueKey('technical-recording-stop'),
                    title: 'Stop recording',
                    chevron: false,
                    onTap: recording.canStop ? recording.stop : null,
                  ),
                  SettingsRow(
                    key: const ValueKey('technical-recording-save'),
                    icon: Icons.save_alt,
                    title: 'Save recording',
                    chevron: false,
                    onTap: recording.canShare ? recording.save : null,
                  ),
                  Builder(builder: (shareContext) => SettingsRow(
                    key: const ValueKey('technical-recording-share'),
                    icon: Icons.ios_share,
                    title: 'Share recording',
                    chevron: false,
                    onTap: recording.canShare ? () => recording.share(shareContext) : null,
                  )),
                ],
              ),
              NoteText(linuxUi
                  ? 'Records supported technical events on the Linux host. All signed-in tabs share this recording; it continues until stopped, even after a tab closes. Sharing and saving use a snapshot of the available data.'
                  : 'Records supported technical events. Sharing and saving use a snapshot of the available data.'),
            ],
            SettingsGroup(
              label: 'Log level',
              rows: [
                for (final l in LogLevel.values)
                  SettingsRow(
                    key: ValueKey('log-${l.name}'),
                    title: l == LogLevel.standard ? '${logLevelTitle(l)} (default)' : logLevelTitle(l),
                    status: [Part(logLevelDetail(l))],
                    trailing: level == l ? Icon(Icons.check, color: k.accent) : null,
                    chevron: false,
                    onTap: () => server != null ? server.setLevel(l) : log.setLevel(l),
                  ),
              ],
            ),
            NoteText('The log stays on ${linuxUi ? 'this computer' : 'this device'}. Nothing leaves it unless you tap Share log.'),
            SettingsGroup(
              rows: [
                SettingsRow(
                  key: const ValueKey('log-share'),
                  icon: Icons.ios_share,
                  title: 'Share log',
                  status: [Part(server != null ? (server.bytes == 0 ? 'No log yet' : formatBytes(server.bytes)) : log.dir == null ? 'No log yet' : appLogSize())],
                  onTap: server != null
                      ? (server.bytes == 0 ? null : () => _shareServerLog(context))
                      : log.dir == null
                      ? null
                      : () => shareAppLog(context),
                ),
                SettingsRow(
                  key: const ValueKey('log-clear'),
                  icon: Icons.delete_outline,
                  title: 'Clear log',
                  chevron: false,
                  onTap: server != null ? () => _clearServerLog(context) : (log.dir == null ? null : log.clear),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

