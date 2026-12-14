import 'dart:async';

import 'package:flutter/material.dart';

import '../../maps/ui/format.dart' show formatBytes;
import '../../regions/regions_state.dart' show RegionPhase;
import '../../regions/ui/region_actions.dart' show regionSizeLine;
import '../../screens/download_confirm.dart';
import '../words.dart' show itemTitle;

import '../discover_state.dart';
import '../recipe.dart';
import 'kit.dart';

import 'sheets.dart';

/// An activity changes several things together. Review it, then stay where it was chosen.
Future<void> getActivity(BuildContext context, DiscoverState d, Activity a) async {
  final data = await activitySheetData(d, a);
  if (!context.mounted) return;
  if (!await showGetSheet(context, data) || !context.mounted) return;
  await d.get(a);
}

/// Update on an activity: the same sheet, saying what the newer recipe adds and changes.
Future<void> updateActivity(BuildContext context, DiscoverState d, Activity a) async {
  final data = await activitySheetData(d, a, verb: 'Update');
  if (!context.mounted) return;
  if (!await showGetSheet(context, data) || !context.mounted) return;
  await d.updateActivity(a);
}

/// Remove on an added activity: the Remove sheet first.
Future<void> removeActivity(BuildContext context, DiscoverState d, Activity a) async {
  final data = await removeSheetData(d, a);
  if (!context.mounted) return;
  if (!await showRemoveSheet(context, data) || !context.mounted) return;
  await d.remove(a);
  if (!context.mounted) return;
  final m = ScaffoldMessenger.of(context);
  m.hideCurrentSnackBar();
  m.showSnackBar(SnackBar(content: Text('${a.title} removed')));
}

/// Get on a library tile or a collection: the person's own, after the same sheet.
Future<void> getItems(BuildContext context, DiscoverState d, {required String title, required String icon, required List<RecipeItem> items}) async {
  final data = await itemsSheetData(d, title: title, icon: discoverIcon(icon), items: items);
  if (!context.mounted) return;
  if (data.downloads.isEmpty) return;
  if (!await showGetSheet(context, data) || !context.mounted) return;
  await d.getOwn(await d.missing(items));
  if (!context.mounted) return;
  final m = ScaffoldMessenger.of(context);
  m.hideCurrentSnackBar();
  m.showSnackBar(SnackBar(content: Text('Downloading $title. It shows in the Library.')));
}

/// The row already names the resource, size and source. Only a changed or uncertain cost,
/// limited storage or a mobile-data choice needs a second step.
Future<void> _getSingle(
  BuildContext context,
  DiscoverState d, {
  required String title,
  required String source,
  String action = 'Download',
  required int? bytes,
  required bool costShown,
  Future<DownloadUpdate?> Function()? updatedSize,
  required Future<void> Function({required bool mobile, required bool wifi}) start,
}) async {
  final blocked = await d.device.mobileBlocked();
  if (!context.mounted) return;
  final space = d.device.downloadSpace;
  var mobile = false;
  var wifi = false;
  if (blocked || !costShown || bytes == null || space.usable == null || space.shortBy(bytes) > 0) {
    final live = ValueNotifier<DownloadUpdate?>(null);
    var closed = false;
    if (updatedSize != null) {
      unawaited(updatedSize().then((cost) {
        if (!closed && cost != null) live.value = cost;
      }).catchError((_) {}));
    }
    final choice = await confirmDownload(context,
      title: '$action $title?', action: action, lines: const [], space: space, mobileBlocked: blocked,
      name: title, bytes: bytes, summary: [source, bytes == null ? 'Size unknown' : 'About ${formatBytes(bytes)} to download'],
      updates: updatedSize == null ? null : live,
    );
    closed = true;
    live.dispose();
    if (choice == DownloadChoice.cancel || !context.mounted) return;
    mobile = blocked && choice == DownloadChoice.now;
    wifi = choice == DownloadChoice.whenWifi;
  }
  try {
    await start(mobile: mobile, wifi: wifi);
  } catch (_) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not start $title. Try again.')));
  }
}

Future<void> getLibrary(BuildContext context, DiscoverState d, RecipeItem item) async {
  if (await d.device.isPresent(item) || !context.mounted) return;
  final live = d.device.sizeOf(item);
  final source = d.device.providerOf(item) ?? 'Kiwix';
  final known = live != null && live > 0;
  await _getSingle(context, d,
    title: itemTitle(d, item), source: source, bytes: known ? live : (item.approxBytes > 0 ? item.approxBytes : null),
    costShown: known,
    updatedSize: known ? null : () async {
      await d.device.resolve([item]);
      final bytes = d.device.sizeOf(item);
      return bytes == null || bytes <= 0 ? null : (bytes: bytes, summary: [source, '${formatBytes(bytes)} to download']);
    },
    start: ({required mobile, required wifi}) => d.getOwn([item], allowMobile: mobile),
  );
}

Future<void> getMap(BuildContext context, DiscoverState d, MapOffer o) => _getSingle(context, d,
  title: o.title, source: 'Cache · ${o.subtitle}', bytes: (o.bytes ?? 0) > 0 ? o.bytes : null, costShown: (o.bytes ?? 0) > 0,
  action: switch (o.phase) { RegionPhase.stopped => 'Carry on', RegionPhase.failed => 'Try again', _ => 'Download' },
  updatedSize: () async {
    final cost = await d.device.mapSize(o);
    return cost == null ? null : (bytes: cost.disk, summary: ['Cache · ${o.subtitle}', regionSizeLine(onDevice: cost.disk, download: cost.transfer)]);
  },
  start: ({required mobile, required wifi}) => d.device.getMap(o, allowMobile: mobile, whenWifi: wifi),
);

/// Done in Customize on an added activity: what is switched on now is approved on the Get sheet before it installs; what is
/// switched off is released. False when the person cancelled.
Future<bool> applyCustomize(BuildContext context, DiscoverState d, Activity a) async {
  final data = await activitySheetData(d, a);
  if (!context.mounted) return false;
  if (data.downloads.isNotEmpty || data.changes.isNotEmpty) {
    if (!await showGetSheet(context, data)) return false;
  }
  await d.get(a);
  return true;
}
