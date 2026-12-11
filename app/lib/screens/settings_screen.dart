import 'dart:async';

import 'package:flutter/material.dart';

import '../browse/web/device_api.dart' show readRunInstallerAgain;
import '../search/index_overview.dart';

import '../layout/adaptive.dart';
import '../linux_ui.dart';
import '../theme.dart';
import '../settings/app_settings.dart';
import '../sharing/sharing_state.dart';
import '../video/format.dart';
import 'settings/appearance_page.dart';
import 'settings/advanced_page.dart';
import 'settings/deps.dart';
import 'settings/help_page.dart';
import 'settings/more_modules_page.dart';
import '../layout/layout_state.dart';
import '../layout/modules.dart';
import 'settings/notifications_page.dart';
import 'settings/run_installer_card.dart';
import 'settings/sharing_page.dart';
import 'settings/storage_page.dart';
import 'settings/widgets.dart';

/// Settings: only what belongs to the whole app (Appearance, Notifications, Storage, Sharing and sync, More modules, Help, Advanced),
/// each row with its state in one line and opening one page. What belongs to one module is in that module's own settings (its gear):
/// Ask, Maps, Weather, Library, Groups. What's new and Credits and licences are in Library > Cache Documentation.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.deps, this.runInstallerAgain = readRunInstallerAgain});

  final SettingsDeps deps;

  /// Cache on Linux: whether the "Run the installer again" card shows at the top (the server's answer; the tests give their own).
  final Future<bool> Function() runInstallerAgain;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  SettingsDeps get d => widget.deps;

  /// Cache on Linux: the "Run the installer again" card shows at the top (asked once each time Settings opens; never on a phone).
  bool _runInstaller = false;

  @override
  void initState() {
    super.initState();
    d.hub.storage.readFree();
    d.hub.storage.measure();
    if (linuxUi) {
      unawaited(widget.runInstallerAgain().then((v) {
        if (mounted && v != _runInstaller) setState(() => _runInstaller = v);
      }));
    }
  }

  /// Settings > More modules, with Groups wired: off stops sharing in every group first, on sets up sharing.
  Widget _moreModules(LayoutState layout) => buildSettingsMoreModules(d, layout);

  /// Opens a Settings page: beside the list on a tablet (the two panes), else as a page of its own.
  Future<void> _open(BuildContext context, String key, Widget page) async {
    await openDetail(context, key: key, builder: (_) => page);
    // Something may have been added or deleted on the page: measure again so every size agrees.
    if (mounted) d.hub.storage.measure();
  }

  /// "Serious alerts · quiet 10 PM–7 AM".
  List<Part> _notifications() {
    final s = d.hub.settings;
    return joinParts([
      [
        switch (s.popUpFor) {
          PopUpFor.serious => const Part('Serious alerts'),
          PopUpFor.all => const Part('All alerts'),
          PopUpFor.none => const Part('No pop-ups', Tone.warn),
        },
      ],
      if (s.quiet.on && s.popUpFor != PopUpFor.none) [Part('quiet ${formatMinutes(s.quiet.from)}–${formatMinutes(s.quiet.to)}')],
    ]);
  }

  /// "118 GB used · 103 GB free".
  List<Part> _storage() {
    final u = d.hub.storage;
    return joinParts([
      if (u.measured) [Part('${formatBytes(u.usedBytes)} used')],
      [Part(u.freeBytes == null ? 'Free space unknown' : '${formatBytes(u.freeBytes!)} free')],
    ]);
  }

  /// "2 linked devices". Sharing and sync is always on (core), so there is no "on" or "off": only who is linked.
  List<Part> _sharing(SharingState s) {
    if (!s.enabled) return const [Part('No linked devices')];
    if (!s.running && s.error != null) return [Part(s.error!, Tone.warn)];
    return [Part(linkedDevicesLine(s.peers.length))];
  }

  /// "3 more, all off" / "3 more, 2 on".
  String _moreLine(LayoutState layout) {
    final n = layout.optionalOnCount;
    return '${OptionalModule.values.length} more, ${n == 0 ? 'all off' : '$n on'}';
  }

  @override
  Widget build(BuildContext context) {
    // A tablet shows the pages beside the list, the first one chosen.
    return TwoPane(
      id: 'settings',
      listName: 'Settings',
      initialKey: 'settings-appearance',
      initial: (_) => AppearancePage(app: d.app),
      list: Builder(builder: _list),
    );
  }

  Widget _list(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings'), actions: [?paneHideButton(context)]),
      body: ListenableBuilder(
        listenable: Listenable.merge([d.app, d.maps, d.hub.changes, d.hub.weather, d.hub.apiKeys, ?d.hub.regions]),
        builder: (context, _) => ListView(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
          children: [
            if (_runInstaller) const Padding(padding: EdgeInsets.only(bottom: 12), child: RunInstallerCard()),
            SettingsGroup(
              rows: [
                SettingsRow(
                  key: const ValueKey('settings-appearance'),
                  icon: Icons.contrast,
                  title: 'Appearance',
                  status: [Part(d.app.theme.label)],
                  selected: isPaneSelected(context, 'settings-appearance'),
                  onTap: () => _open(context, 'settings-appearance', AppearancePage(app: d.app)),
                ),
                SettingsRow(
                  key: const ValueKey('settings-notifications'),
                  icon: Icons.notifications_none,
                  title: 'Notifications',
                  status: _notifications(),
                  selected: isPaneSelected(context, 'settings-notifications'),
                  onTap: () => _open(context, 'settings-notifications', NotificationsPage(deps: d)),
                ),
                SettingsRow(
                  key: const ValueKey('settings-storage'),
                  icon: Icons.sd_storage_outlined,
                  title: 'Storage',
                  status: _storage(),
                  selected: isPaneSelected(context, 'settings-storage'),
                  onTap: () => _open(context, 'settings-storage', StoragePage(deps: d)),
                ),
                if (d.hub.sharing case final sharing?)
                  ListenableBuilder(
                    listenable: sharing,
                    builder: (context, _) => SettingsRow(
                      key: const ValueKey('settings-sharing'),
                      icon: Icons.sync_alt,
                      title: 'Sharing and sync',
                      status: _sharing(sharing),
                      selected: isPaneSelected(context, 'settings-sharing'),
                      onTap: () => _open(context, 'settings-sharing', SharingPage(sharing: sharing, settingsSync: d.hub.settingsSync, onOpenItem: d.hub.openShareItem, groups: d.hub.groups)),
                    ),
                  ),
              ],
            ),
            if (d.layout case final layout?)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: SettingsGroup(
                  rows: [
                    ListenableBuilder(
                      listenable: layout,
                      builder: (context, _) => SettingsRow(
                        key: const ValueKey('settings-more-modules'),
                        icon: Icons.apps,
                        title: 'More modules',
                        status: [Part(_moreLine(layout))],
                        selected: isPaneSelected(context, 'settings-more-modules'),
                        onTap: () => _open(context, 'settings-more-modules', _moreModules(layout)),
                      ),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: SettingsGroup(
                rows: [
                  SettingsRow(
                    key: const ValueKey('settings-help'),
                    icon: Icons.help_outline,
                    title: 'Help',
                    status: [Part(helpLine())],
                    selected: isPaneSelected(context, 'settings-help'),
                    onTap: () => _open(context, 'settings-help', const HelpPage()),
                  ),
                  SettingsRow(
                    key: const ValueKey('settings-advanced'),
                    icon: Icons.tune,
                    title: 'Advanced',
                    status: const [Part('API keys, logs, indexing speed')],
                    selected: isPaneSelected(context, 'settings-advanced'),
                    onTap: () => _open(context, 'settings-advanced', AdvancedPage(deps: d)),
                  ),
                ],
              ),
            ),
            // While search indexes are being made or sealed for sync: the same progress bar as at the top of the Library.
            if (d.hub.indexing case final indexing?)
              Padding(
                key: const ValueKey('index-status'),
                padding: const EdgeInsets.only(top: 12),
                child: IndexOverviewLine(scheduler: indexing),
              ),
          ],
        ),
      ),
    );
  }
}
