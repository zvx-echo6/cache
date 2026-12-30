import 'dart:async';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';

import '../../app_state.dart';
import '../../layout/layout_state.dart';
import '../../layout/modules.dart';
import '../../models/model_downloads.dart';
import '../../models/recommendations.dart';
import '../../platform/app_log.dart' show logError;
import '../../platform.dart' as plat;
import '../../theme.dart';
import '../../video/format.dart' show formatBytes;
import '../download_confirm.dart';
import 'deps.dart';
import 'widgets.dart';

/// What Groups' turn-off sheet says (picture 13 of the lean modules design).
const String kGroupsOffConfirm = "This stops sharing your location with every group. You stay in your groups. While Groups is off, Cache shows no invites and doesn't tell you about requests or arrivals; turn Groups back on to see them.";

/// What the page says under its switches about what turning a module off does.
const String kOffKeepsNote = 'Turning a module off hides it. What it saved stays until you delete it.';

/// Asks before a switch changes; true goes ahead. Null means no question.
typedef ModuleGate = Future<bool> Function(BuildContext context, OptionalModule module);

/// Settings > More modules: one switch each for Ask, Groups and Videos, with a line on what it is and what it costs. A module that is
/// off is hidden (the Modules list and the bar); its data stays until it is deleted.
class MoreModulesPage extends StatelessWidget {
  const MoreModulesPage({
    super.key,
    required this.layout,
    this.beforeOn,
    this.beforeOff,
    this.afterOn,
    this.afterOff,
    this.alsoListen,
    this.statusFor,
    this.statusWidgetFor,
    this.rowsAfter,
  });

  final LayoutState layout;

  /// Run before a module turns on / off; false leaves it as it is (the confirm for Ask's download, the Groups sheet).
  final ModuleGate? beforeOn;
  final ModuleGate? beforeOff;

  /// Run after it changed (Groups sets up sharing; Groups off has already stopped sharing in [beforeOff]).
  final Future<void> Function(OptionalModule module)? afterOn;
  final Future<void> Function(OptionalModule module)? afterOff;

  /// Something else the rows show (Ask's download), so the page redraws with it.
  final Listenable? alsoListen;

  /// The status line of a module's row in place of its blurb (null: the blurb and the size line).
  final List<Part>? Function(OptionalModule module, bool on)? statusFor;

  /// A widget in place of the status line (Ask's progress bar under its line).
  final Widget? Function(BuildContext context, OptionalModule module, bool on)? statusWidgetFor;

  /// Rows right under a module's row (Ask's red "Delete Ask's data").
  final List<Widget> Function(BuildContext context, OptionalModule module, bool on)? rowsAfter;

  Future<void> _set(BuildContext context, OptionalModule o, bool on) async {
    final gate = on ? beforeOn : beforeOff;
    if (gate != null && !await gate(context, o)) return;
    layout.setOptionalOn(o, on);
    await (on ? afterOn : afterOff)?.call(o);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([layout, ?alsoListen]),
      builder: (context, _) => SettingsPage(
        title: 'More modules',
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final o in OptionalModule.values) ...[
                if (o != OptionalModule.values.first) const SizedBox(height: 2),
                SettingsGroup(
                  rows: [
                    SwitchRow(
                      key: ValueKey('module-switch-${o.name}'),
                      icon: o.module?.icon,
                      title: o.label,
                      status: statusFor?.call(o, layout.optionalOn(o)) ?? [Part(o.blurb), Part(o.sizeLine)],
                      statusWidget: statusWidgetFor?.call(context, o, layout.optionalOn(o)),
                      value: layout.optionalOn(o),
                      onChanged: (v) => _set(context, o, v),
                    ),
                    ...?rowsAfter?.call(context, o, layout.optionalOn(o)),
                  ],
                ),
              ],
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(kCoreModulesNote, key: const ValueKey('core-modules-note'), style: TextStyle(fontSize: 15, color: context.t.secondary)),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(kOffKeepsNote, key: const ValueKey('off-keeps-note'), style: TextStyle(fontSize: 15, color: context.t.secondary)),
          ),
        ],
      ),
    );
  }
}

/// Turning Groups off: asks (picture 13), then turns Groups off in the engine through [stopSharing] (nothing goes out to any group, and
/// that holds across a restart) before the switch goes off. The groups stay. True when the module may turn off. When the engine refused,
/// it says why and the switch stays on. When the engine cannot be told now (sharing not running), the switch goes off and the app tells
/// the engine once it runs (GroupsController.reconcileModule).
Future<bool> confirmGroupsOff(BuildContext context, Future<void> Function() stopSharing) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Turn off Groups?'),
      content: const Text(kGroupsOffConfirm, key: ValueKey('groups-off-confirm')),
      actions: [
        TextButton(key: const ValueKey('groups-off-cancel'), onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        TextButton(key: const ValueKey('groups-off-go'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Turn off')),
      ],
    ),
  );
  if (ok != true) return false;
  try {
    await stopSharing();
  } catch (e) {
    if (context.mounted) say(context, 'Groups could not be turned off: ${moduleWhy(e)} Try again.');
    return false;
  }
  return true;
}

/// Turning Groups on: sets up sharing and turns Groups on in the engine through [setUpSharing] before the switch moves. A refusal says
/// why and leaves it off.
Future<bool> turnGroupsOn(BuildContext context, Future<void> Function() setUpSharing) async {
  try {
    await setUpSharing();
  } catch (e) {
    if (context.mounted) say(context, 'Groups could not be turned on: ${moduleWhy(e)} Try again.');
    return false;
  }
  return true;
}

/// The reason in a refusal, as a sentence.
String moduleWhy(Object e) {
  final m = e is CacheSearchException ? e.message.trim() : '';
  if (m.isEmpty) return 'Cache could not reach its sharing engine.';
  return m.endsWith('.') ? m : '$m.';
}

/// The More modules page as Settings opens it: Groups off asks and turns Groups off in the engine first; Groups on sets up sharing (this
/// device's identity) when it is not set up yet and turns Groups on in the engine first. Either way the switch moves only once that went
/// through. [stopSharing] and [setUpSharing] are the app's; null where there is none. [groupsNote]: a line under Groups (the engine could
/// not be told it is off). [ask] wires Ask's own flow (its model download, the kept data and the red delete row); null leaves Ask as a
/// plain switch.
MoreModulesPage buildMoreModulesPage({
  required LayoutState layout,
  Future<void> Function()? stopSharing,
  Future<void> Function()? setUpSharing,
  List<Part>? Function(bool on)? groupsNote,
  Listenable? groupsListen,
  AskModule? ask,
}) =>
    MoreModulesPage(
      layout: layout,
      alsoListen: Listenable.merge([?ask?.listenable, ?groupsListen]),
      beforeOn: (context, o) async {
        if (o == OptionalModule.groups) return setUpSharing == null || await turnGroupsOn(context, setUpSharing);
        return o != OptionalModule.ask || ask == null || await ask.confirmOn(context);
      },
      beforeOff: (context, o) async {
        if (o == OptionalModule.groups) return confirmGroupsOff(context, stopSharing ?? () async {});
        if (o == OptionalModule.ask && ask != null) return ask.confirmOff(context);
        return true;
      },
      statusFor: (o, on) => o == OptionalModule.ask ? ask?.status(on) : (o == OptionalModule.groups ? groupsNote?.call(on) : null),
      statusWidgetFor: (context, o, on) => o == OptionalModule.ask ? ask?.progress(context, on) : null,
      rowsAfter: (context, o, on) => o == OptionalModule.ask && ask != null && !on ? ask.deleteRows(context) : const [],
    );

/// Ask's part of the More modules page: turning it on shows the model's size and the free space, then downloads it with its progress
/// in the row; turning it off says its data is kept, and a separate red row deletes that data after its own confirm.
class AskModule {
  AskModule({required this.deps, RecommendedModels? recommended, ModelDownloads? downloads})
      : _recommended = recommended ?? RecommendedModels.shared,
        _downloads = downloads ?? ModelDownloads.shared;

  final SettingsDeps deps;
  final RecommendedModels _recommended;
  final ModelDownloads? _downloads;

  AppState get _app => deps.app;

  Listenable get listenable => Listenable.merge([_app, ?_downloads, deps.chat.historyRevision]);

  /// The chat model being downloaded (not the search model), or null.
  bool get _downloading {
    final d = _downloads;
    final f = d?.current;
    return d != null && f != null && !d.isSearchModel(f);
  }

  int get _modelBytes => _app.models.fold<int>(0, (s, m) => s + m.size);
  int get _chats => deps.chat.store?.conversationCountForWipe ?? 0;
  bool get _hasData => _app.models.isNotEmpty || _chats > 0;

  /// "Model and 14 conversations".
  String get _dataWords => [
        if (_app.models.isNotEmpty) _app.models.length == 1 ? 'Model' : '${_app.models.length} models',
        if (_chats > 0) '$_chats ${_chats == 1 ? 'conversation' : 'conversations'}',
      ].join(' and ');

  /// The recommended model Ask turns on with: the first recommended one that does not overflow this device's memory (the first one
  /// when the memory is not known). Null when no list is known (offline with no built-in copy).
  Future<ModelRecommendation?> _pick() async {
    await _recommended.ready();
    final all = [for (final r in _recommended.offered) if (r.section == RecommendationSection.recommended) r];
    if (all.isEmpty) return null;
    final memory = await totalMemoryBytes();
    return all.firstWhere((r) => ModelFit.of(r.size, memory) != ModelFit.tooBig, orElse: () => all.first);
  }

  /// Turning Ask on: with no model on the device, the confirm (name, size, free space), then the download starts. Cancel leaves Ask off.
  Future<bool> confirmOn(BuildContext context) async {
    final downloads = _downloads;
    final dir = _app.modelsDir;
    if (_app.models.isNotEmpty || downloads == null || (dir == null && !plat.isWeb) || _downloading) return true;
    final r = await _pick();
    if (r == null || !context.mounted) return r == null;
    return _offerDownload(context, r, downloads);
  }

  /// A Home question waits for this particular model, even if other models arrive first.
  Future<String?> modelForQuestion(BuildContext context) async {
    final installed = _app.models.where((e) => !_app.isUnsupported(e));
    if (installed.isNotEmpty) {
      return installed.where((e) => e.fileName == _app.chosenModelFile).firstOrNull?.fileName ?? installed.first.fileName;
    }
    final downloads = _downloads;
    if (downloads != null && (_app.modelsDir != null || plat.isWeb)) {
      final pending = [downloads.current, downloads.waiting, ...downloads.queue].nonNulls.where((f) => !downloads.isSearchModel(f)).firstOrNull;
      if (pending != null) return pending.fileName;
      final r = await _pick();
      if (!context.mounted) return null;
      if (r != null) {
        return await _offerDownload(context, r, downloads) ? r.hfFile.fileName : null;
      }
    }
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('A chat model is unavailable. Your question is still in search.')));
    return null;
  }

  Future<bool> _offerDownload(BuildContext context, ModelRecommendation r, ModelDownloads downloads) async {
    final search = downloads.searchModel;
    final withSearch = search != null && !downloads.hasSearchModel && !downloads.searchModelQueued;
    final bytes = r.size + (withSearch ? search.size : 0);
    final choice = await askToDownload(
      context,
      title: 'Turn on Ask?',
      lines: [
        DownloadLine(r.name, r.size),
        if (withSearch) DownloadLine('Search model (once, for searching by meaning)', search.size),
      ],
      dir: _app.modelsDir?.path ?? '',
      policy: deps.hub.policy,
      action: 'Download ${formatBytes(bytes)}',
      name: r.name,
      footnote: plat.isWeb ? 'The model downloads to your Cache server.' : 'Once the model is on this device, Ask works with no connection.',
    );
    if (choice == DownloadChoice.cancel) return false;
    unawaited(downloads.start(r.hfFile, anyway: choice == DownloadChoice.now));
    return true;
  }

  /// Turning Ask off: says it is hidden and its data is kept (so turning it on again needs no download).
  Future<bool> confirmOff(BuildContext context) async {
    final kept = _modelBytes;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Turn off Ask?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _hasData
                  ? 'Ask is hidden. Its model and saved conversations stay on this device, so turning it on again needs no download.'
                  : 'Ask is hidden. Turning it on again brings it back.',
              key: const ValueKey('ask-off-confirm'),
            ),
            if (kept > 0) ...[
              const SizedBox(height: 12),
              Text('Kept on this device: ${formatBytes(kept)}', key: const ValueKey('ask-off-kept')),
            ],
          ],
        ),
        actions: [
          TextButton(key: const ValueKey('ask-off-cancel'), onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(key: const ValueKey('ask-off-go'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Turn off')),
        ],
      ),
    );
    return ok == true;
  }

  /// The Ask row's status: the download's line while it runs, "On · model ready" once it is there, and when off, that its data is kept.
  List<Part>? status(bool on) {
    if (on) {
      if (_downloading) return const [Part('Downloading the model')];
      if (_app.models.isEmpty) return const [Part('On', Tone.ok), Part(' · needs a model', Tone.warn)];
      return [const Part('On', Tone.ok), Part(' · model ready, ${formatBytes(_modelBytes)}')];
    }
    if (_hasData) return [Part(OptionalModule.ask.blurb), Part('Off · its data is kept: ${formatBytes(_modelBytes)}')];
    return null;
  }

  /// "0.2 of 3.4 GB · 6%" with its bar while the model downloads; null otherwise.
  Widget? progress(BuildContext context, bool on) {
    final d = _downloads;
    if (!on || !_downloading || d == null) return null;
    final f = d.current!;
    final pct = d.total > 0 ? d.done / d.total : null;
    final k = context.t;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        statusText(context, [const Part('Downloading the model')]),
        const SizedBox(height: 2),
        Text(
          '${formatBytes(d.done)} of ${formatBytes(d.total > 0 ? d.total : f.size)}${pct == null ? '' : ' · ${(pct * 100).floor()}%'}',
          key: const ValueKey('ask-download-line'),
          style: TextStyle(fontSize: 13, color: k.secondary),
        ),
        const SizedBox(height: 6),
        LinearProgressIndicator(key: const ValueKey('ask-download-bar'), value: pct, minHeight: 4, color: k.accent, backgroundColor: k.background),
      ],
    );
  }

  /// The red "Delete Ask's data" row (only while Ask is off and it has data).
  List<Widget> deleteRows(BuildContext context) {
    if (!_hasData) return const [];
    return [
      SettingsRow(
        key: const ValueKey('delete-ask-data'),
        icon: Icons.delete_outline,
        title: "Delete Ask's data",
        status: [Part('$_dataWords · ${formatBytes(_modelBytes)}')],
        danger: true,
        chevron: false,
        onTap: () => _confirmDelete(context),
      ),
    ];
  }

  Future<void> _confirmDelete(BuildContext context) async {
    final bytes = _modelBytes;
    final chats = _chats;
    final k = context.t;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("Delete Ask's data?"),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'This permanently deletes ${_app.models.isEmpty ? '' : 'the model${chats > 0 ? ' and ' : ''}'}'
              '${chats > 0 ? '$chats saved ${chats == 1 ? 'conversation' : 'conversations'}' : ''}'
              ' from ${plat.isWeb ? 'this computer' : 'this device'}. '
              '${chats > 0 ? 'Recently deleted chats are deleted too. ' : ''}Ask stays off.',
              key: const ValueKey('ask-delete-confirm'),
            ),
            if (bytes > 0) ...[
              const SizedBox(height: 12),
              Text('Frees ${formatBytes(bytes)}'),
            ],
          ],
        ),
        actions: [
          TextButton(key: const ValueKey('ask-delete-cancel'), onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            key: const ValueKey('ask-delete-go'),
            style: FilledButton.styleFrom(backgroundColor: k.emergency, foregroundColor: k.background),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(bytes > 0 ? 'Delete ${formatBytes(bytes)}' : 'Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final failures = <String>[];
    for (final m in List.of(_app.models)) {
      if (await _app.deleteModel(m)) {
        continue;
      }
      final name = _app.displayName(m);
      if (_app.active?.path == m.path) {
        failures.add("Couldn't delete $name: it's in use.");
      } else if (_app.loading != null) {
        failures.add("Couldn't delete $name: it's still loading.");
      } else {
        logError('Ask model could not be deleted', error: _app.loadError, detail: name);
        failures.add("Couldn't delete $name: its file couldn't be removed.");
      }
    }
    try {
      await deps.chat.deleteAllConversations();
    } catch (_) {
      failures.add("Couldn't delete conversations.");
    }
    if (failures.isNotEmpty && context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(failures.join('\n'))));
    }
  }
}

/// The More modules page as Settings and the module screens open it, wired to the app: Groups' stop and set-up come from the hub,
/// and Ask has its own flow.
MoreModulesPage buildSettingsMoreModules(SettingsDeps d, LayoutState layout) {
  final groups = d.hub.groups?.groups;
  final sharing = d.hub.sharing;
  return buildMoreModulesPage(
    layout: layout,
    ask: AskModule(deps: d),
    stopSharing: groups?.moduleOff,
    setUpSharing: groups?.setUpModule ?? (sharing == null ? null : () async {
      if (!sharing.enabled) await sharing.setUp();
    }),
    groupsListen: groups,
    groupsNote: (on) {
      final why = groups?.offError;
      if (why == null || on) return null;
      return [Part('Off here, but the sharing engine has not taken it yet ($why). Cache keeps trying.', Tone.warn)];
    },
  );
}
