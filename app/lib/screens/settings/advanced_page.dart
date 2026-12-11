import 'package:flutter/material.dart';

import 'api_keys_page.dart';
import 'deps.dart';
import 'storage_page.dart';
import 'widgets.dart';

/// "2 keys saved", "1 key needs attention", "No keys yet".
List<Part> apiKeysStatus(SettingsDeps d) {
  final k = d.hub.apiKeys;
  if (k.needAttention > 0) return [Part('${k.needAttention} ${k.needAttention == 1 ? 'key needs' : 'keys need'} attention', Tone.warn)];
  final n = k.saved.length;
  return [Part(n == 0 ? 'No keys yet' : '$n ${n == 1 ? 'key' : 'keys'} saved')];
}

/// Settings > Advanced: API keys as one list (they serve Ask, Maps and Weather), the background indexing speed, Technical recording and
/// Cache's own log.
class AdvancedPage extends StatelessWidget {
  const AdvancedPage({super.key, required this.deps});

  final SettingsDeps deps;

  @override
  Widget build(BuildContext context) {
    return IndexingSpeedPage(
      settings: deps.hub.settings,
      recording: deps.recording,
      top: ListenableBuilder(
        listenable: deps.hub.apiKeys,
        builder: (context, _) => SettingsGroup(
          rows: [
            SettingsRow(
              key: const ValueKey('settings-api-keys'),
              icon: Icons.key_outlined,
              title: 'API keys',
              status: apiKeysStatus(deps),
              onTap: () => openApiKeys(context, deps),
            ),
          ],
        ),
      ),
    );
  }
}
