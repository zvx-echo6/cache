import 'dart:async';

import 'package:cache_search/cache_search.dart' show CacheSearchException;
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../groups/groups_env.dart';
import '../groups/groups_pages.dart' show JoinGroupPage;
import '../groups/groups_controller.dart' show GroupsController;
import '../models/model_downloads.dart';
import '../screens/ask_off.dart' show askOffDetail;
import '../sharing/link_url.dart' show GroupInviteLink;
import '../theme.dart';
import 'layout_state.dart';
import 'modules.dart';
import 'adaptive.dart' show ContentWidth, kContentMaxWidth, showFittedSheet;

void _say(BuildContext context, String text) {
  final m = ScaffoldMessenger.of(context);
  m.hideCurrentSnackBar();
  m.showSnackBar(SnackBar(content: Text(text)));
}

/// Adds [s] to Home's Shortcuts and says so (or that it is already there).
void addToHome(BuildContext context, LayoutState layout, Shortcut s) {
  _say(context, layout.addShortcut(s) ? 'Added to Home' : 'Already on Home');
}

Future<void> openGroupJoin(BuildContext context, GroupsEnv env, LayoutState layout, {GroupInviteLink? invite}) =>
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => JoinGroupPage(
        env: env,
        invite: invite,
        turnsOnGroups: () => !layout.modulesSeeded || !layout.optionalOn(OptionalModule.groups) || env.groups.sharing.groupsOff == true,
        beforeJoin: () => _setUpGroupJoin(env.groups, layout),
      ),
    ));

const _joinSettingsUnavailable = CacheSearchException('sync', 'Groups settings could not be read. Try again.');

Future<void> _setUpGroupJoin(GroupsController groups, LayoutState layout) async {
  if (!layout.ready) await layout.reload();
  if (!layout.ready) throw _joinSettingsUnavailable;
  final sharing = groups.sharing;
  await groups.setUpModule(enableForJoin: () async {
    final settings = Listenable.merge([layout, sharing]);
    bool ready() => layout.ready && layout.modulesSeeded && !sharing.groupsHeldForLayout;
    if (!ready()) {
      final done = Completer<void>();
      void changed() {
        if (ready() && !done.isCompleted) done.complete();
      }
      settings.addListener(changed);
      try {
        await done.future.timeout(GroupsController.kEngineWait, onTimeout: () => throw _joinSettingsUnavailable);
      } finally {
        settings.removeListener(changed);
      }
    }
    if (layout.optionalOn(OptionalModule.groups) && sharing.groupsOff == false) return;
    await sharing.enableGroupsForJoin();
    try {
      await layout.persistOptionalOn(OptionalModule.groups, true);
    } catch (_) {
      await sharing.setGroupsEnabled(false);
      throw const CacheSearchException('sync', 'The Groups setting could not be saved. Try again.');
    }
  });
}

/// The Modules screen: a grid of app icons, each the module's line icon (the one the bottom bar shows) on a rounded square.
/// A tap opens the module; tap and hold offers Pin to bar / Unpin from bar and Add to Home. A dot under the name marks the
/// modules on the bar. Settings > Appearance makes the icons small (64 px, three across) or large (two across, each as wide
/// as its column, the size the module cards had; the grid scrolls). With no model on this device Ask is greyed, with "Needs a model"
/// (or how far a model's download has got) under its name; a tap opens Ask's page, which says what it needs.
class ModulesScreen extends StatelessWidget {
  const ModulesScreen({super.key, required this.layout, required this.app, required this.onOpen, this.downloads, this.groups});

  final GroupsEnv? groups;
  final LayoutState layout;
  final AppState app;
  final void Function(ModuleId) onOpen;

  /// The model downloads (for "Model downloading 40%"); the app's when null.
  final ModelDownloads? downloads;

  /// The options sheet for [m] (Cache on Linux's sidebar opens it from a right-click).
  Future<void> moduleOptions(BuildContext context, ModuleId m) => _actions(context, m);

  Future<void> _actions(BuildContext context, ModuleId m) async {
    final pinned = layout.isPinned(m);
    final choice = await showFittedSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(m.label, style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: ctx.t.text)),
              ),
            ),
            ListTile(
              minTileHeight: 56,
              leading: Icon(pinned ? Icons.push_pin : Icons.push_pin_outlined, color: ctx.t.text),
              title: Text(pinned ? 'Unpin from bar' : 'Pin to bar', style: TextStyle(fontSize: 18, color: ctx.t.text)),
              onTap: () => Navigator.pop(ctx, pinned ? 'unpin' : 'pin'),
            ),
            ListTile(
              minTileHeight: 56,
              leading: Icon(Icons.add_home_outlined, color: ctx.t.text),
              title: Text('Add to Home', style: TextStyle(fontSize: 18, color: ctx.t.text)),
              onTap: () => Navigator.pop(ctx, 'home'),
            ),
          ],
        ),
      ),
    );
    if (!context.mounted || choice == null) return;
    switch (choice) {
      case 'unpin':
        layout.unpin(m);
      case 'pin':
        if (!layout.pin(m)) await _barFull(context, m);
      case 'home':
        addToHome(context, layout, Shortcut.module(m));
    }
  }

  /// The bar holds 3; offers to replace one of them.
  Future<void> _barFull(BuildContext context, ModuleId m) async {
    final old = await showDialog<ModuleId>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('The bar is full (3 max)'),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text('Replace one to pin ${m.label}.', style: TextStyle(fontSize: 16, color: ctx.t.secondary)),
          ),
          for (final p in layout.pinned)
            SimpleDialogOption(
              padding: EdgeInsets.zero,
              onPressed: () => Navigator.pop(ctx, p),
              child: ListTile(
                minTileHeight: 56,
                leading: Icon(p.icon, color: ctx.t.text),
                title: Text('Replace ${p.label}', style: const TextStyle(fontSize: 18)),
              ),
            ),
          SimpleDialogOption(
            padding: EdgeInsets.zero,
            onPressed: () => Navigator.pop(ctx),
            child: const ListTile(minTileHeight: 56, title: Text('Cancel', style: TextStyle(fontSize: 18))),
          ),
        ],
      ),
    );
    if (old != null) layout.replace(old, m);
  }

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Scaffold(
      appBar: AppBar(title: const Text('Modules')),
      body: ListenableBuilder(
        listenable: Listenable.merge([layout, app, ?(downloads ?? ModelDownloads.shared)]),
        builder: (context, _) => LayoutBuilder(builder: (context, c) => _grid(context, k, c.maxWidth)),
      ),
    );
  }

  Widget _grid(BuildContext context, CacheTokens k, double page) {
    final large = app.largeModuleIcons;
    // A wide window keeps the grid to the content width, centred; the small icons take a column per 150 there (3 on a phone).
    final width = page < kContentMaxWidth ? page : kContentMaxWidth;
    final columns = large ? 2 : ((width - 32) / 150).floor().clamp(3, 6);
    // Large: two columns 12 apart inside the 16 side margins, each square as wide as its column.
    final box = large ? ((width - 32 - 12) / 2).clamp(64.0, 240.0) : 64.0;
    // No model: Ask is greyed, with a line (up to two) under its name.
    final askOff = !app.askAvailable;
    final offDetail = askOff ? askOffDetail(app, downloads) : null;
    return ListView(
      padding: ContentWidth.padFor(page).copyWith(top: 20, bottom: 24),
      children: [
        if (groups case final env?)
          ListTile(
            key: const ValueKey('modules-join-group'),
            leading: const Icon(Icons.group_add_outlined),
            title: const Text('Join a group'),
            onTap: () => openGroupJoin(context, env, layout),
          ),
        GridView(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisSpacing: 20,
            crossAxisSpacing: 12,
            mainAxisExtent: box + (askOff ? 74 : 48),
          ),
          children: [
            for (final m in layout.activeModules)
              Semantics(
                button: true,
                label: askOff && m == ModuleId.ask
                    ? '${m.label}, $offDetail'
                    : layout.isPinned(m)
                    ? '${m.label}, on the bar'
                    : m.label,
                onLongPressHint: 'Options',
                // The spoken label replaces the tile's own; its actions come with it, so a screen reader can open it.
                onTap: () => onOpen(m),
                onLongPress: () => _actions(context, m),
                excludeSemantics: true,
                child: InkWell(
                  key: ValueKey('module-${m.name}'),
                  borderRadius: BorderRadius.circular(16),
                  onTap: () => onOpen(m),
                  onLongPress: () => _actions(context, m),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(height: 4),
                      Container(
                        key: ValueKey('module-icon-${m.name}'),
                        width: box,
                        height: box,
                        decoration: BoxDecoration(color: k.surface, borderRadius: BorderRadius.circular(large ? 36 : 16)),
                        child: Icon(m.icon, size: large ? 80 : 32, color: askOff && m == ModuleId.ask ? k.secondary.withValues(alpha: 0.45) : k.secondary),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        m.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: large ? 18 : 15, fontWeight: large ? FontWeight.w600 : FontWeight.w500, color: askOff && m == ModuleId.ask ? k.secondary : k.text),
                      ),
                      if (askOff && m == ModuleId.ask)
                        Text(
                          offDetail!,
                          key: const ValueKey('module-ask-detail'),
                          maxLines: 2,
                          textAlign: TextAlign.center,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: k.secondary),
                        )
                      else ...[
                      const SizedBox(height: 4),
                      // On the bar: a small dot in the accent colour, as the bar's selected label is.
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: layout.isPinned(m) ? k.accent : Colors.transparent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      ],
                    ],
                  ),
                ),
              ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: 24),
          child: Text(
            'Tap and hold an icon for its options',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 15, color: k.secondary),
          ),
        ),
      ],
    );
  }
}
