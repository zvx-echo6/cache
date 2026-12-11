import 'dart:async';

import 'package:flutter/material.dart';

import '../browse/web/device_api.dart' show readRunInstallerAgain;
import '../car/car_voice_access.dart';
import '../discover/discover_state.dart';
import '../discover/ui/wizard.dart' show openSetupAgain;
import '../models/model_downloads.dart' show ModelDownloads, modelDownloadLine;
import '../search/index_overview.dart';

import '../nav/units.dart';
import '../layout/adaptive.dart';
import '../linux_ui.dart';
import '../theme.dart';
import '../settings/app_settings.dart';
import '../sharing/sharing_state.dart';
import '../video/format.dart';
import 'settings/appearance_page.dart';
import 'settings/api_keys_page.dart';
import 'settings/assistant_page.dart';
import 'settings/deps.dart';
import 'settings/maps_page.dart';
import 'settings/more_modules_page.dart';
import '../layout/layout_state.dart';
import '../layout/modules.dart';
import 'settings/notifications_page.dart';
import 'settings/run_installer_card.dart';
import 'settings/sharing_page.dart';
import 'settings/storage_page.dart';
import 'settings/weather_page.dart';
import 'settings/widgets.dart';

/// Settings: only things that can be changed, each row with its state in one line and opening one page. What's new and Credits
/// and licences are in Library > Cache Documentation (1.1: each has one home).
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
  Widget _moreModules(LayoutState layout) {
    final groups = d.hub.groups?.groups;
    final sharing = d.hub.sharing;
    return buildMoreModulesPage(
      layout: layout,
      stopSharing: groups == null
          ? null
          : () async {
              for (final g in groups.groups) {
                if (g.sharing.isSharing || g.sharing.isPaused) await groups.stop(g.id);
              }
            },
      setUpSharing: sharing == null
          ? null
          : () async {
              if (!sharing.enabled) await sharing.setUp();
            },
    );
  }

  /// Opens a Settings page: beside the list on a tablet (the two panes), else as a page of its own.
  Future<void> _open(BuildContext context, String key, Widget page) async {
    await openDetail(context, key: key, builder: (_) => page);
    // Something may have been added or deleted on the page: measure again so every size agrees.
    if (mounted) d.hub.storage.measure();
  }

  /// "Gemma 4 E2B · web search off".
  List<Part> _model() {
    final app = d.app;
    return joinParts([
      if (app.loading != null)
        const [Part('Loading…')]
      else if (app.active == null && modelDownloadLine() != null)
        [Part(modelDownloadLine()!)]
      else if (app.active == null && app.resting != null)
        // the chosen model, not in memory now (let go, or too big for the memory free at start): still the one chosen
        [Part(app.headerName(app.resting!))]
      else if (app.active == null)
        const [Part('Choose a model', Tone.warn)]
      else
        [Part(app.headerName(app.active!))],
      [Part(d.hub.webSearch.active ? 'web search on' : 'web search off')],
    ]);
  }

  /// "Idaho Falls, Twin Falls · miles".
  List<Part> _maps() {
    if (d.maps.engine.problem != null) return const [Part('Not available', Tone.warn)];
    final names = [for (final r in d.hub.regions?.local ?? const []) r.name];
    final units = unitsForLocale(WidgetsBinding.instance.platformDispatcher.locale) == UnitSystem.imperial ? 'miles' : 'kilometers';
    return joinParts([
      [Part(names.isEmpty ? 'No regions yet' : names.join(', '))],
      [Part(units)],
    ]);
  }

  /// "All 6 working" or "2 need attention" (a source that is off is not either).
  List<Part> _weather() {
    final n = d.hub.weather.sourceCounts;
    if (n.attention > 0) return [Part('${n.attention} need${n.attention == 1 ? 's' : ''} attention', Tone.warn)];
    if (n.working == 0) return const [Part('Nothing on')];
    return [Part('All ${n.working} working')];
  }

  /// "2 keys saved", "1 key needs attention", "No keys yet".
  List<Part> _keys() {
    final k = d.hub.apiKeys;
    if (k.needAttention > 0) return [Part('${k.needAttention} ${k.needAttention == 1 ? 'key needs' : 'keys need'} attention', Tone.warn)];
    final n = k.saved.length;
    return [Part(n == 0 ? 'No keys yet' : '$n ${n == 1 ? 'key' : 'keys'} saved')];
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

  /// "Linked to iPhone".
  List<Part> _sharing(SharingState s) {
    if (!s.enabled) return const [Part('Off')];
    if (!s.running) return [Part(s.error ?? 'Starting…', s.error == null ? Tone.normal : Tone.warn)];
    final peers = s.peers;
    if (peers.isEmpty) return const [Part('Not linked yet')];
    if (peers.length == 1) return [Part('Linked to ${peers.single['name'] ?? 'one device'}')];
    return [Part('Linked to ${peers.length} devices')];
  }

  /// "Off" (not yet asked), "Blocked in the device's settings" (refused before), "On" (both granted). Words copied from the sharing
  /// row ("Off"), the location row on the assistant page and the source switch ("On").
  List<Part> _carVoice(CarVoiceAccess v) {
    if (v.granted) return const [Part('On', Tone.ok)];
    if (v.blocked) return const [Part("Blocked in the device's settings", Tone.warn)];
    return const [Part('Off')];
  }

  @override
  Widget build(BuildContext context) {
    // A tablet shows the pages beside the list, the first one chosen.
    return TwoPane(
      id: 'settings',
      listName: 'Settings',
      initialKey: 'settings-model',
      initial: (_) => AssistantPage(deps: d),
      list: Builder(builder: _list),
    );
  }

  Widget _list(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings'), actions: [?paneHideButton(context)]),
      body: ListenableBuilder(
        listenable: Listenable.merge([d.app, d.maps, d.hub.changes, d.hub.weather, d.hub.apiKeys, ?d.hub.regions, ?ModelDownloads.shared, ?d.carVoice]),
        builder: (context, _) => ListView(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
          children: [
            if (_runInstaller) const Padding(padding: EdgeInsets.only(bottom: 12), child: RunInstallerCard()),
            SettingsGroup(
              rows: [
                SettingsRow(
                  key: const ValueKey('settings-model'),
                  icon: Icons.lightbulb_outline,
                  title: 'Cache model and web search',
                  status: _model(),
                  selected: isPaneSelected(context, 'settings-model'),
                  onTap: () => _open(context, 'settings-model', AssistantPage(deps: d)),
                ),
                SettingsRow(key: const ValueKey('settings-maps'), icon: Icons.map_outlined, title: 'Maps', status: _maps(), selected: isPaneSelected(context, 'settings-maps'),
                  onTap: () => _open(context, 'settings-maps', MapsPage(deps: d))),
                SettingsRow(
                  key: const ValueKey('settings-weather'),
                  icon: Icons.cloud_outlined,
                  title: 'Weather and alerts',
                  status: _weather(),
                  selected: isPaneSelected(context, 'settings-weather'),
                  onTap: () => _open(context, 'settings-weather', WeatherPage(deps: d)),
                ),
                SettingsRow(
                  key: const ValueKey('settings-api-keys'),
                  icon: Icons.key_outlined,
                  title: 'API keys',
                  status: _keys(),
                  selected: isPaneSelected(context, 'settings-api-keys'),
                  onTap: () => _open(context, 'settings-api-keys', ApiKeysScreen(deps: d)),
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
                if (d.layout case final layout?)
                  ListenableBuilder(
                    listenable: layout,
                    builder: (context, _) => SettingsRow(
                      key: const ValueKey('settings-more-modules'),
                      icon: Icons.apps,
                      title: 'More modules',
                      status: [Part('${OptionalModule.values.length} more, ${layout.optionalOnCount} on')],
                      selected: isPaneSelected(context, 'settings-more-modules'),
                      onTap: () => _open(context, 'settings-more-modules', _moreModules(layout)),
                    ),
                  ),
                SettingsRow(
                  key: const ValueKey('settings-appearance'),
                  icon: Icons.contrast,
                  title: 'Appearance',
                  status: [Part(d.app.theme.label)],
                  selected: isPaneSelected(context, 'settings-appearance'),
                  onTap: () => _open(context, 'settings-appearance', AppearancePage(app: d.app)),
                ),
              ],
            ),
            // Voice search from the car: iPhone with the car screen only. Tapping asks iOS for the microphone and speech recognition; when
            // one was refused before, it opens iOS's Settings for Cache.
            if (d.carVoice case final v? when v.available)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: SettingsGroup(
                  rows: [
                    SettingsRow(
                      key: const ValueKey('settings-car-voice'),
                      icon: Icons.mic_none,
                      title: 'Search by voice from the car',
                      status: _carVoice(v),
                      onTap: () => unawaited(v.rowTapped()),
                    ),
                  ],
                ),
              ),
            // The setup wizard again, with what is chosen now picked (Discover's first-run wizard).
            if (DiscoverState.shared case final discover?)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: SettingsGroup(
                  rows: [
                    SettingsRow(
                      key: const ValueKey('settings-setup-again'),
                      icon: Icons.restart_alt,
                      title: 'Run setup again',
                      status: const [Part('Your place, activities and a linked device')],
                      onTap: () => openSetupAgain(context, discover),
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
