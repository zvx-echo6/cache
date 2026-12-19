import 'dart:async';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';

import '../../groups/group_sync_rows.dart';
import '../../groups/group_sync_status_lines.dart';
import '../../groups/groups_env.dart';
import '../../platform/device_lock.dart';
import '../../platform/fresh_auth.dart';
import '../../platform/owner_check.dart';
import '../../sharing/settings_sync.dart';
import '../../sharing/groups_models.dart';
import '../../sharing/sharing_state.dart';
import '../../theme.dart';
import 'widgets.dart';
import '../../guide/place_link.dart' show LinkText;

Future<OwnerProof?> checkDeviceLinkOwner(
  BuildContext context,
  SharingState sharing, {
  Future<DeviceLockResult> Function(String, String)? lock,
  Future<FreshAuthAnswer> Function(String)? serverPassword,
}) => sharing.checkLinkOwner(() => confirmSharingOwner(
  context,
  browser: sharing.onServer,
  title: 'Link a device',
  action: 'link a device',
  lock: lock,
  serverPassword: serverPassword,
));

/// Group choices stay under the named group on Sharing and on a member's
/// link page. A link never grants access to a group's sharing.
class SharedGroupsSection extends StatefulWidget {
  const SharedGroupsSection({super.key, required this.env, this.peer});

  final GroupsEnv env;
  final String? peer;

  @override
  State<SharedGroupsSection> createState() => _SharedGroupsSectionState();
}

class _SharedGroupsSectionState extends State<SharedGroupsSection> {
  Map<String, int> _rosters = const {};
  Set<String> _common = const {};
  String? _open;

  @override
  void initState() {
    super.initState();
    widget.env.groups.addListener(_changed);
    _changed();
  }

  @override
  void dispose() {
    widget.env.groups.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    final rosters = {for (final group in widget.env.groups.groups) group.id: group.version};
    if (mapEquals(rosters, _rosters)) {
      setState(() {});
      return;
    }
    setState(() => _rosters = rosters);
    final peer = widget.peer;
    if (peer != null) unawaited(_findCommon(rosters, peer));
  }

  Future<void> _findCommon(Map<String, int> rosters, String peer) async {
    final previous = _common;
    final common = await Future.wait(rosters.keys.map((id) async {
      try {
        final members = await widget.env.groups.members(id);
        return members.any((member) => member.dev == peer) ? id : null;
      } catch (_) {
        return previous.contains(id) ? id : null;
      }
    }));
    if (mounted && identical(rosters, _rosters)) {
      setState(() => _common = common.nonNulls.toSet());
    }
  }

  @override
  Widget build(BuildContext context) {
    final groups = widget.env.groups.groups.where((group) => widget.peer == null || _common.contains(group.id));
    if (groups.isEmpty) return const SizedBox.shrink();
    return SettingsGroup(
      label: widget.peer == null ? 'Shared with groups' : 'Groups with this device',
      rows: [
        for (final group in groups) ...[
          SettingsRow(
            key: ValueKey('share-group-${group.id}'),
            title: group.name,
            icon: Icons.group_outlined,
            trailing: Icon(_open == group.id ? Icons.expand_less : Icons.expand_more),
            onTap: () => setState(() => _open = _open == group.id ? null : group.id),
          ),
          if (_open == group.id) GroupSyncRows(key: ValueKey(group.id), env: widget.env, group: group),
        ],
      ],
    );
  }
}

AskOwner linkedSharingOwner(BuildContext context) => () {
  if (!context.mounted) return Future.value(null);
  return confirmSharingOwner(context, browser: true, title: 'Change linked sharing', action: 'change what this device syncs');
};

/// A linked device's page, its Settings section: how settings go between the two (Match both ways, Send mine, Take theirs, Off), then What's included
/// and API keys while they go. The device it is chosen on is where settings come from. On the device that follows the other's
/// settings, the middle choice says so ("Follows Desk's settings").
class DeviceSettingsSection extends StatelessWidget {
  const DeviceSettingsSection({super.key, required this.sync, required this.peer, required this.name, this.known = true, this.busy = false, this.label = 'Settings'});

  /// The heading over the choices (a device's page calls it "This link").
  final String label;

  final SettingsSync sync;
  final String peer;
  final String name;

  /// The other device has this version (it keeps links); until then this one's choice waits for it.
  final bool known;
  final bool busy;

  Future<void> _pick(BuildContext context, SettingsLink to) async {
    try {
      await sync.setLink(peer, to, askOwner: linkedSharingOwner(context));
    } catch (e) {
      if (context.mounted) say(context, '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final k = context.t;
        final link = sync.linkWith(peer);
        final receiving = link == SettingsLink.receiving;
        Widget choice(String id, SettingsLink value, String title, String text, {bool on = false}) {
          final selected = on || link == value;
          return SettingsRow(
            key: ValueKey('link-$id'),
            title: title,
            status: [Part(text)],
            statusLines: null,
            leading: Icon(selected ? Icons.radio_button_checked : Icons.radio_button_off, color: selected ? k.accent : k.secondary),
            chevron: false,
            onTap: busy || selected ? null : () => _pick(context, value),
          );
        }

        final groups = sync.groupsOn(peer);
        final total = SettingsGroupId.values.length;
        final keys = sync.keys();
        final keysOn = sync.keysOn(peer);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GroupLabel(label),
            SettingsGroup(
              rows: [
                choice('match', SettingsLink.match, 'Match both ways', 'Changes on either device go to both.'),
                choice('send', SettingsLink.sending, 'Send mine to $name', '$name follows my settings. Its own changes stay on $name.'),
                choice('receive', SettingsLink.receiving, "Take $name's settings", "Changes on $name come here. Changes you make here stay here."),
                choice('off', SettingsLink.off, 'Off', 'Each keeps its own.'),
                if (link != SettingsLink.off) ...[
                  SettingsRow(
                    key: const ValueKey('link-included'),
                    icon: Icons.tune,
                    title: "What's included",
                    status: [Part(groups == total ? '$total groups of settings' : (groups == 0 ? 'Nothing included' : '$groups of $total groups'))],
                    onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => WhatsIncludedPage(sync: sync, peer: peer, name: name))),
                  ),
                  if (receiving)
                    SettingsRow(
                      key: const ValueKey('link-keys'),
                      icon: Icons.key_outlined,
                      title: 'API keys',
                      status: [Part('Keys come from $name if $name includes them')],
                      statusLines: null,
                      chevron: false,
                    )
                  else
                    SettingsRow(
                      key: const ValueKey('link-keys'),
                      icon: Icons.key_outlined,
                      title: 'API keys',
                      status: [Part(keys.isEmpty ? 'No keys saved here' : (keysOn == 0 ? 'None included' : '$keysOn of ${keys.length} included'))],
                      statusLines: null,
                      onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ApiKeysPage(sync: sync, peer: peer, name: name))),
                    ),
                ],
              ],
            ),
            if (!known) ...[const SizedBox(height: 8), NoteText('Settings go once $name has this version of Cache.')],
          ],
        );
      },
    );
  }
}

/// What the pair's answer is, as the device that did not answer reads it ("Pixel is sending its settings to this phone").
String settingsLinkNotice(SettingsLink link, String name) => switch (link) {
  SettingsLink.receiving => '$name is sending its settings to this phone',
  SettingsLink.sending => '$name is taking this phone\'s settings',
  SettingsLink.match => 'Match both ways is on',
  SettingsLink.off => 'Settings stay separate',
};

/// Asked once, right after a new link: one question for the pair, how settings go between this device and [name]
/// ([SettingsSync.answer]). The first answer from either device sets both sides; when the other device answers first this turns
/// into a plain notice of what it chose, with OK, and cannot override it. Until answered nothing goes; closing it is Off, unless
/// the other device has answered meanwhile.
///
/// [openDevice] opens [name]'s page in Sharing and sync: the notice's words point there and link to it.
Future<void> askSettingsLink(BuildContext context, SettingsSync sync, String peer, String name, {VoidCallback? openDevice}) async {
  final askOwner = linkedSharingOwner(context);
  final to = await showDialog<SettingsLink>(
    context: context,
    builder: (ctx) {
      Widget choice(String id, SettingsLink value, IconData icon, String title, String text) => SettingsRow(
        key: ValueKey('ask-$id'),
        icon: icon,
        title: title,
        status: [Part(text)],
        statusLines: null,
        chevron: false,
        onTap: () => Navigator.pop(ctx, value),
      );
      return ListenableBuilder(
        listenable: sync,
        builder: (ctx, _) {
          if (sync.decidedByOther(peer)) {
            return AlertDialog(
              key: const ValueKey('settings-link-notice'),
              title: Text(settingsLinkNotice(sync.linkWith(peer), name)),
              content: openDevice == null
                  ? Text("Change this any time on $name's page in Sharing and sync.")
                  : LinkText("Change this any time on $name's page in Sharing and sync.", onTap: () {
                      Navigator.pop(ctx);
                      openDevice();
                    }),
              actions: [TextButton(key: const ValueKey('notice-ok'), onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
            );
          }
          return AlertDialog(
            key: const ValueKey('ask-settings-link'),
            title: Text('Sync Cache settings with $name?'),
            contentPadding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
            content: SizedBox(
              width: 400,
              child: SingleChildScrollView(
                child: SettingsGroup(
                  rows: [
                    choice('match', SettingsLink.match, Icons.sync, 'Match both ways', 'Changes on either device go to both.'),
                    choice('send', SettingsLink.sending, Icons.north_east, 'Send mine to $name', '$name follows my settings.'),
                    choice('receive', SettingsLink.receiving, Icons.south_west, "Take $name's settings", 'This device follows $name.'),
                    choice('off', SettingsLink.off, Icons.block, 'Off', "Each keeps its own. You can change this on $name's page."),
                  ],
                ),
              ),
            ),
          );
        },
      );
    },
  );
  try {
    await sync.answer(peer, to, askOwner: askOwner);
  } catch (e) {
    if (context.mounted) say(context, '$e');
  }
}

/// "Theme, module icons, dark PDF pages", "2 of 3 settings", "Not included".
List<Part> groupSummary(SettingsSync sync, String peer, SettingsGroupId g) {
  final all = sync.settingsOf(g);
  final on = all.where((s) => sync.settingOn(peer, s.key)).length;
  if (!sync.groupOn(peer, g) || on == 0) return const [Part('Not included', Tone.quiet)];
  if (on == all.length) return [Part(g.summary)];
  return [Part('$on of ${all.length} settings')];
}

/// Settings > Sharing and sync > a device > What's included: six groups, each with its switch and a page for its single
/// settings, and what is never synced.
class WhatsIncludedPage extends StatelessWidget {
  const WhatsIncludedPage({super.key, required this.sync, required this.peer, required this.name});

  final SettingsSync sync;
  final String peer;
  final String name;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final k = context.t;
        return SettingsPage(
          title: "What's included",
          children: [
            SettingsGroup(
              rows: [
                for (final g in SettingsGroupId.values)
                  SettingsRow(
                    key: ValueKey('group-${g.name}'),
                    title: g.label,
                    status: groupSummary(sync, peer, g),
                    chevron: false,
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.chevron_right, color: k.secondary.withValues(alpha: 0.8)),
                        const SizedBox(width: 10),
                        Switch(
                          value: sync.groupOn(peer, g) && sync.settingsOf(g).any((s) => sync.settingOn(peer, s.key)),
                          onChanged: (v) => sync.setGroupOn(peer, g, v, askOwner: linkedSharingOwner(context)),
                        ),
                      ],
                    ),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(builder: (_) => SettingsGroupPage(sync: sync, peer: peer, name: name, group: g)),
                    ),
                  ),
              ],
            ),
            Material(
              key: const ValueKey('never-synced'),
              color: k.surface,
              borderRadius: BorderRadius.circular(16),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Never synced', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: k.text)),
                    const SizedBox(height: 4),
                    Text(kNeverSynced, style: TextStyle(fontSize: 14, height: 1.35, color: k.secondary)),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// One group's settings, each ticked on its own. A model the other device uses that is not here says so, with Download (it
/// never downloads on its own); the watched places count only the ones this device has.
class SettingsGroupPage extends StatefulWidget {
  const SettingsGroupPage({super.key, required this.sync, required this.peer, required this.name, required this.group});

  final SettingsSync sync;
  final String peer;
  final String name;
  final SettingsGroupId group;

  @override
  State<SettingsGroupPage> createState() => _SettingsGroupPageState();
}

class _SettingsGroupPageState extends State<SettingsGroupPage> {
  SettingsSync get sync => widget.sync;
  Set<String>? _placesHere;

  @override
  void initState() {
    super.initState();
    if (widget.group == SettingsGroupId.weather) {
      sync.placesHere?.call().then((p) {
        if (mounted) setState(() => _placesHere = p);
      }).catchError((Object _) {});
    }
  }

  List<Part> _status(SyncedSetting s) {
    final shows = s.shows?.call() ?? '';
    if (s.key == kModelSettingKey) {
      final w = sync.waiting(s.key);
      if (w != null) return [Part('Uses ${waitingModelName(w)}, not downloaded here', Tone.warn)];
    }
    if (s.key == kWatchPlacesKey) {
      // only the places this device has; one it does not have stays in the setting and is not mentioned
      final n = sync.watchedPlacesHere(_placesHere);
      if (n != null) return [Part(n == 1 ? '1 place' : '$n places')];
    }
    return [Part(shows)];
  }

  @override
  Widget build(BuildContext context) {
    final g = widget.group;
    return ListenableBuilder(
      listenable: Listenable.merge([sync, for (final s in sync.settingsOf(g)) s.listenable]),
      builder: (context, _) {
        final on = sync.groupOn(widget.peer, g) && sync.settingsOf(g).any((s) => sync.settingOn(widget.peer, s.key));
        return SettingsPage(
          title: g.label,
          children: [
            SettingsGroup(
              rows: [
                SettingsRow(
                  key: const ValueKey('group-switch'),
                  title: 'Include ${g.label}',
                  status: groupSummary(sync, widget.peer, g),
                  trailing: Switch(value: on, onChanged: (v) => sync.setGroupOn(widget.peer, g, v, askOwner: linkedSharingOwner(context))),
                  onTap: () => sync.setGroupOn(widget.peer, g, !on, askOwner: linkedSharingOwner(context)),
                ),
              ],
            ),
            SettingsGroup(
              label: 'Settings',
              rows: [
                for (final s in sync.settingsOf(g))
                  SettingsRow(
                    key: ValueKey('setting-${s.key}'),
                    title: s.label,
                    statusWidget: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        statusText(context, _status(s), maxLines: null),
                        GroupSyncStatusLine(
                          sharing: sync.sharing,
                          kind: GroupSyncKind.settings,
                          itemTitle: s.label,
                          higherPriorityStatus: s.key == kModelSettingKey && sync.waiting(s.key) != null,
                        ),
                      ],
                    ),
                    statusLines: null,
                    onTap: () => sync.setSettingOn(widget.peer, s.key, !sync.settingOn(widget.peer, s.key), askOwner: linkedSharingOwner(context)),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (s.key == kModelSettingKey && sync.waiting(s.key) != null && sync.downloadModel != null)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: RowButton(
                              key: const ValueKey('model-download'),
                              label: 'Download',
                              onPressed: waitingModelDownload(sync.waiting(s.key)!) == null
                                  ? null
                                  : () async {
                                      try {
                                        await sync.downloadModel!(waitingModelDownload(sync.waiting(s.key)!)!);
                                        if (context.mounted) say(context, 'Downloading ${waitingModelName(sync.waiting(s.key)!)}');
                                      } catch (e) {
                                        if (context.mounted) say(context, '$e');
                                      }
                                    },
                            ),
                          ),
                        Switch(value: sync.settingOn(widget.peer, s.key), onChanged: (v) => sync.setSettingOn(widget.peer, s.key, v, askOwner: linkedSharingOwner(context))),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        );
      },
    );
  }
}

/// The line under "Include API keys" while it is on: "All keys shared", or "3 keys, 2 shared" when some are left out.
String _sharedLine(int keys, int shared) => shared >= keys ? 'All keys shared' : '$keys keys, $shared shared';

/// Settings > Sharing and sync > a device > API keys: one "Include API keys" switch (off for a newly linked device), and under it each key
/// that can be left out. Keys saved later follow the switch. Keys are never written to a synced folder.
class ApiKeysPage extends StatelessWidget {
  const ApiKeysPage({super.key, required this.sync, required this.peer, required this.name});

  final SettingsSync sync;
  final String peer;
  final String name;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final keys = sync.keys();
        final on = sync.includeKeys(peer);
        return SettingsPage(
          title: 'API keys',
          children: [
            SettingsGroup(
              rows: [
                SwitchRow(
                  key: const ValueKey('include-keys'),
                  title: 'Include API keys',
                  status: [Part(on ? _sharedLine(keys.length, sync.keysOn(peer)) : 'No keys go to $name')],
                  value: on,
                  onChanged: (v) => sync.setIncludeKeys(peer, v, askOwner: linkedSharingOwner(context)),
                ),
              ],
            ),
            if (keys.isEmpty)
              const NoteText('No keys are saved on this device.')
            else
              SettingsGroup(
                rows: [
                  for (final key in keys)
                    SwitchRow(
                      key: ValueKey('key-${key.name}'),
                      title: key.label,
                      value: sync.keyOn(peer, key.name),
                      onChanged: (v) => sync.setKeyOn(peer, key.name, v, askOwner: linkedSharingOwner(context)),
                    ),
                ],
              ),
            NoteText(
              '${on ? 'Keys you add later are included too. ' : ''}A key that goes to $name is encrypted for it alone and kept in its secure '
              'storage. Keys are never written to a synced folder.',
            ),
          ],
        );
      },
    );
  }
}
