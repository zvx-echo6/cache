import 'dart:async';

import 'package:flutter/material.dart';

import '../../discover/discover_state.dart';
import '../../discover/ui/wizard.dart' show openSetupAgain;
import '../../guide/guide_reader.dart' show openGuide;
import 'widgets.dart';

/// Settings > Help's line: "The Cache guide · run setup again" (no setup line where Cache has no setup to run).
String helpLine() => DiscoverState.shared == null ? 'The Cache guide' : 'The Cache guide · run setup again';

/// Settings > Help: the Cache guide, and the setup wizard again (Discover's first-run wizard, with what is chosen now picked).
class HelpPage extends StatelessWidget {
  const HelpPage({super.key});

  @override
  Widget build(BuildContext context) {
    return SettingsPage(
      title: 'Help',
      children: [
        SettingsGroup(
          rows: [
            SettingsRow(
              key: const ValueKey('help-guide'),
              icon: Icons.menu_book_outlined,
              title: 'The Cache guide',
              status: const [Part('How Cache works, with pictures')],
              onTap: () => unawaited(openGuide(context)),
            ),
            if (DiscoverState.shared case final discover?)
              SettingsRow(
                key: const ValueKey('settings-setup-again'),
                icon: Icons.restart_alt,
                title: 'Run setup again',
                status: const [Part('Your place, activities and a linked device')],
                onTap: () => openSetupAgain(context, discover),
              ),
          ],
        ),
      ],
    );
  }
}
