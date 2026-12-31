import 'package:flutter/material.dart';

import '../../app_state.dart';
import '../../chat/chat_controller.dart';
import '../../chat/litert_test_options.dart';
import '../../platform/app_log.dart';
import '../../settings/app_settings.dart';
import 'widgets.dart';

/// "LiteRT test options" in Ask settings: internal-acceptance builds only ([AppSettings.testOptions]); nothing otherwise.
class LiteRtTestOptions extends StatelessWidget {
  const LiteRtTestOptions({super.key, required this.settings, required this.app, required this.chat});

  final AppSettings settings;
  final AppState app;
  final ChatController chat;

  static const _backends = [
    ('gpu', 'GPU', 'The phone\'s graphics chip. Falls back to the CPU if it cannot load.'),
    ('cpu', 'CPU', 'The phone\'s main processor, for comparison.'),
  ];

  static const _tries = [
    (FinalTry.flattened, 'Flattened', 'The last try gets the sources and question as one plain message.'),
    (FinalTry.noTools, 'Flattened, no tools in the instructions', 'Also removes every mention of tools from the instructions.'),
    (FinalTry.prefill, 'Flattened, thinking already closed', 'Also starts the answer after an empty thinking block.'),
    (FinalTry.noToolsPrefill, 'Both of these', 'No tools in the instructions and thinking already closed.'),
  ];

  @override
  Widget build(BuildContext context) {
    if (!settings.testOptions || !app.liteRtEnabled) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: Listenable.merge([settings, app, chat]),
      builder: (context, _) {
        // A change of backend lets the model go, so not while it loads or answers.
        final busy = chat.busy || app.loading != null;
        final backend = app.liteRtBackend;
        SettingsRow row(String key, String title, String text, bool selected, VoidCallback? onTap) => SettingsRow(
              key: ValueKey(key),
              title: title,
              status: [Part(text)],
              statusLines: 3,
              selected: selected,
              trailing: selected ? const Icon(Icons.check) : null,
              chevron: false,
              onTap: onTap,
            );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SettingsGroup(
              label: 'LiteRT test options',
              rows: [
                for (final (id, title, text) in _backends)
                  // The chosen one can be tapped too: it lifts the crash guard's pin and lets the loaded engine go.
                  row('litert-backend-$id', 'Backend: $title', text, backend == id, busy ? null : () {
                    logInfo('LiteRT backend switch: $id');
                    settings.setLiteRtBackend(id);
                    app.liteRtBackendChanged();
                  }),
              ],
            ),
            SettingsGroup(
              label: 'Final try (text tools only, after an answer came back empty)',
              rows: [
                for (final (mode, title, text) in _tries)
                  row('litert-try-${mode.logName}', title, text, settings.liteRtFinalTry == mode, () => settings.setLiteRtFinalTry(mode)),
              ],
            ),
            const NoteText("A token ban (blocking the tool-call token) isn't available on the engine path Cache uses."),
          ],
        );
      },
    );
  }
}
