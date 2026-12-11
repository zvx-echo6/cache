import 'package:flutter/material.dart';

import '../../layout/layout_state.dart';
import '../../layout/modules.dart';
import '../../theme.dart';
import 'widgets.dart';

/// What Groups' turn-off sheet says (picture 13 of the lean modules design).
const String kGroupsOffConfirm = 'This stops sharing your location in every group first. Your groups and their places stay until you delete them.';

/// Asks before a switch changes; true goes ahead. Null means no question.
typedef ModuleGate = Future<bool> Function(BuildContext context, OptionalModule module);

/// Settings > More modules: one switch each for Ask, Groups and Videos, with a line on what it is and what it costs. A module that is
/// off is hidden (the Modules list and the bar); its data stays until it is deleted.
class MoreModulesPage extends StatelessWidget {
  const MoreModulesPage({super.key, required this.layout, this.beforeOn, this.beforeOff, this.afterOn, this.afterOff});

  final LayoutState layout;

  /// Run before a module turns on / off; false leaves it as it is (the confirm for Ask's download, the Groups sheet).
  final ModuleGate? beforeOn;
  final ModuleGate? beforeOff;

  /// Run after it changed (Groups sets up sharing; Groups off has already stopped sharing in [beforeOff]).
  final Future<void> Function(OptionalModule module)? afterOn;
  final Future<void> Function(OptionalModule module)? afterOff;

  Future<void> _set(BuildContext context, OptionalModule o, bool on) async {
    final gate = on ? beforeOn : beforeOff;
    if (gate != null && !await gate(context, o)) return;
    layout.setOptionalOn(o, on);
    await (on ? afterOn : afterOff)?.call(o);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: layout,
      builder: (context, _) => SettingsPage(
        title: 'More modules',
        children: [
          SettingsGroup(
            rows: [
              for (final o in OptionalModule.values)
                SwitchRow(
                  key: ValueKey('module-switch-${o.name}'),
                  title: o.label,
                  status: [Part(o.blurb), Part(o.sizeLine)],
                  value: layout.optionalOn(o),
                  onChanged: (v) => _set(context, o, v),
                ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(kCoreModulesNote, key: const ValueKey('core-modules-note'), style: TextStyle(fontSize: 15, color: context.t.secondary)),
          ),
        ],
      ),
    );
  }
}

/// Turning Groups off: asks (picture 13), then stops sharing your location in every group through [stopSharing] before the switch
/// goes off. Your groups and their places stay. True when the module may turn off.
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
  await stopSharing();
  return true;
}

/// The More modules page as Settings opens it: Groups off asks and stops sharing in every group first; Groups on sets up sharing
/// (this device's identity) when it is not set up yet. [stopSharing] and [setUpSharing] are the app's; null where there is none.
MoreModulesPage buildMoreModulesPage({
  required LayoutState layout,
  Future<void> Function()? stopSharing,
  Future<void> Function()? setUpSharing,
}) =>
    MoreModulesPage(
      layout: layout,
      beforeOff: (context, o) async => o != OptionalModule.groups || await confirmGroupsOff(context, stopSharing ?? () async {}),
      afterOn: (o) async {
        if (o == OptionalModule.groups) await setUpSharing?.call();
      },
    );
